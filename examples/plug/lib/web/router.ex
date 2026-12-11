defmodule Web.Router do
  @moduledoc """
  A chat endpoint that streams the answer as it arrives from OpenAI's Responses API (called with
  Req), with Appcues context, traces and ratings.

    * `POST /chat` with `{"user_id", "conversation_id", "message"}` streams the answer as plain
      text. A new conversation id gets a new conversation. The response headers carry the
      conversation id and the answer's id. A conversation takes one message at a time: another
      while it answers gets a 409.
    * `POST /rate` with `{"user_id", "conversation_id", "answer_id", "up"}` scores an answer that
      completed.

  A Phoenix controller uses the same loop: `send_chunked/2`, then `chunk/2` inside `with_turn`.
  """

  use Plug.Router

  alias Appcues.Agent

  # The model, unless OPENAI_MODEL names another.
  @default_model "gpt-6-luna"
  @instructions "You are the assistant in a travel app. Answer in a few sentences."
  # Model calls in one turn, at most; the last one may not call tools.
  @max_steps 5

  plug(Plug.Parsers, parsers: [:json], json_decoder: JSON)
  plug(:match)
  plug(:dispatch)

  # `user_id` stands in for your app's signed-in user, which it takes from its own auth. A
  # conversation answers only to the user who started it, one message at a time: two turns at
  # once would each save over the other's messages and state.
  post "/chat" do
    with %{"user_id" => user_id, "message" => message}
         when is_binary(user_id) and user_id != "" and is_binary(message) and message != "" <-
           conn.body_params,
         {id, _conversation} <- conversation(user_id, conn.body_params["conversation_id"]),
         :ok <- lock(id) do
      try do
        # Read again under the lock: a turn that just ended may have saved it.
        {^id, conversation} = conversation(user_id, id)
        chat(conn, user_id, message, id, conversation)
      after
        unlock(id)
      end
    else
      :not_found -> send_resp(conn, 404, "")
      :busy -> send_resp(conn, 409, "")
      _bad_request -> send_resp(conn, 400, "")
    end
  end

  # Listen: a thumbs up or down on one answer, by its id, scored on the turn that produced it.
  post "/rate" do
    case conn.body_params do
      %{"user_id" => user_id, "conversation_id" => id, "answer_id" => answer_id, "up" => up}
      when is_binary(user_id) and is_binary(id) and is_binary(answer_id) and is_boolean(up) ->
        rate(conn, user_id, id, answer_id, up)

      _bad_request ->
        send_resp(conn, 400, "")
    end
  end

  match _ do
    send_resp(conn, 404, "")
  end

  # Only an answer that completed has an id here, so a cut-off or failed one can't be rated.
  defp rate(conn, user_id, id, answer_id, up) do
    with [{^id, %{user_id: ^user_id} = conversation}] <- :ets.lookup(:conversations, id),
         %{^answer_id => trace_id} <- conversation.answers do
      # With Appcues off (no key), the turn had no trace id: the rating is taken, with nothing
      # to send.
      if trace_id do
        Agent.score(Agent.session(user_id, session_id: id), "user_feedback",
          trace_id: trace_id,
          source: "user",
          value: up,
          label: if(up, do: "up", else: "down")
        )
      end

      send_resp(conn, 204, "")
    else
      _not_found -> send_resp(conn, 404, "")
    end
  end

  defp chat(conn, user_id, message, id, conversation) do
    # Listen: the session for this request, from the user and the conversation's id. It does no
    # I/O, so every request makes its own.
    session = Agent.session(user_id, session_id: id)

    # Listen: the user's profile, written when your app decides: here, when a chat starts. It
    # is sent in the background, so it may land after this turn's context call.
    if conversation.appcues_state == nil, do: Agent.identify(user_id, profile(user_id))

    # Listen: each message is a turn, traced as an `invoke_agent` span. The answer streams inside
    # it, so the turn ends when the answer has.
    Agent.with_turn(session, [input: message], fn turn ->
      # Act: what Appcues wants the model to know now, given what it gave before (the state). The
      # properties this turn's targeting needs go with it, rather than trusting the identify.
      context =
        Agent.context(session,
          state: conversation.appcues_state,
          properties: profile(user_id)
        )

      # Act: Appcues gives an item once, so its state and text are saved as soon as they arrive,
      # apart from the answer: a failed model call doesn't lose them. The text joins the
      # conversation as a developer message with the next answer that completes.
      conversation = %{
        conversation
        | appcues_state: context.state,
          appcues_text: join(conversation.appcues_text, context.text)
      }

      save(id, conversation)
      answer_id = new_id()

      conn =
        conn
        |> put_resp_content_type("text/plain")
        |> put_resp_header("x-conversation-id", id)
        |> put_resp_header("x-answer-id", answer_id)
        |> send_chunked(200)

      appcues =
        if conversation.appcues_text != "",
          do: [%{role: "developer", content: conversation.appcues_text}],
          else: []

      chat = %{session: session, turn: turn}
      input = conversation.messages ++ appcues ++ [%{role: "user", content: message}]
      {conn, messages, text} = respond(chat, conn, input)

      # Listen: the turn's answer and model. The model call spans carry the tokens.
      Agent.record(turn, output: text, model: model(), provider: "openai")

      if messages != nil and String.trim(text) != "" do
        # Listen: only an answer that completed is kept, with its turn's trace id, so the user can
        # rate it by its id.
        save(id, %{
          conversation
          | messages: messages,
            appcues_text: "",
            answers: Map.put(conversation.answers, answer_id, turn.trace_id)
        })

        conn
      else
        # No answer to keep: a blank or reasoning-only response, one cut off, or a client that
        # went away. The text it streamed isn't kept, and its answer id can't be rated. The
        # conversation stays as it was, but for Appcues' state and text, saved above.
        if text == "", do: notify(conn, "(no answer; ask again)"), else: conn
      end
    end)
  end

  defp notify(conn, text) do
    case chunk(conn, text) do
      {:ok, conn} -> conn
      {:error, _closed} -> conn
    end
  end

  # Appcues' texts not yet in the conversation, one after another.
  defp join(text, ""), do: text
  defp join("", text), do: text
  defp join(text, more), do: text <> "\n\n" <> more

  # The properties your app knows about the user, a mock here.
  defp profile(_user_id), do: %{plan: "pro"}

  # One turn at a time per conversation: a row in `:turns` while it runs.
  defp lock(id), do: if(:ets.insert_new(:turns, {id}), do: :ok, else: :busy)
  defp unlock(id), do: :ets.delete(:turns, id)

  # The conversation the app keeps: its user, its messages, Appcues' state and its answers.
  # Another user's conversation is not found.
  defp conversation(user_id, id) when is_binary(id) and id != "" do
    case :ets.lookup(:conversations, id) do
      [{^id, %{user_id: ^user_id} = conversation}] -> {id, conversation}
      [{^id, _other_users}] -> :not_found
      [] -> new_conversation(user_id, id)
    end
  end

  defp conversation(user_id, _none), do: new_conversation(user_id, new_id())

  defp new_conversation(user_id, id),
    do:
      {id, %{user_id: user_id, messages: [], appcues_state: nil, appcues_text: "", answers: %{}}}

  defp save(id, conversation), do: :ets.insert(:conversations, {id, conversation})

  # Calls the model until it answers, streaming its text to the client and running its tool
  # calls on the way. Returns the conn, the messages with the model's output items and the tool
  # results (nil unless the answer completed), and the text it streamed.
  defp respond(chat, conn, messages, step \\ 1, text \\ "") do
    # Listen: nothing traces Req, so each model call is a span, ended with the usage the API
    # returned on `response.completed`, as it came.
    model_call = Agent.start_model_call(chat.turn, model: model(), provider: "openai")

    stream =
      try do
        stream_model(conn, messages, step)
      rescue
        # Listen: a failed call (a rate limit, a timeout, a 5xx) fails its span, then raises.
        error ->
          Agent.fail_span(model_call, error)
          reraise error, __STACKTRACE__
      end

    text = text <> stream.text

    case stream do
      # The client went away: the turn ends without an error, with no answer to keep.
      %{closed?: true} ->
        Agent.end_span(model_call, output: stream.text)
        {stream.conn, nil, text}

      # Cut off (max_output_tokens): the client saw the text, but it isn't an answer to keep,
      # and a tool call in it may be partial, so none runs.
      %{response: %{"status" => "incomplete"} = response} ->
        Agent.end_span(model_call, output: stream.text, usage: response["usage"])
        {stream.conn, nil, text}

      %{response: response} ->
        Agent.end_span(model_call, output: stream.text, usage: response["usage"])
        messages = messages ++ response["output"]

        case for(%{"type" => "function_call"} = call <- response["output"], do: call) do
          [] ->
            # Reasoning with no message is no answer.
            if Enum.any?(response["output"], &(&1["type"] == "message")),
              do: {stream.conn, messages, text},
              else: {stream.conn, nil, text}

          calls ->
            outputs =
              for call <- calls do
                output = run_tool(chat, call)
                %{type: "function_call_output", call_id: call["call_id"], output: output}
              end

            respond(chat, stream.conn, messages ++ outputs, step + 1, text)
        end
    end
  end

  # One streamed call to the Responses API. Each text delta goes to the client as it arrives;
  # the whole response, with its usage, comes on its last event: `response.completed`, or
  # `response.incomplete` when it was cut off (max_output_tokens), or `response.failed`.
  defp stream_model(conn, messages, step) do
    openai = Application.fetch_env!(:web, :openai)
    start = %{conn: conn, buffer: "", text: "", response: nil, closed?: false}

    response =
      Req.post!(
        url: openai[:url] <> "/responses",
        auth: {:bearer, openai[:api_key]},
        receive_timeout: 60_000,
        json: %{
          model: model(),
          instructions: @instructions,
          input: messages,
          tools: tools(),
          tool_choice: if(step < @max_steps, do: "auto", else: "none"),
          stream: true
        },
        into: fn {:data, data}, {request, response} ->
          stream = Req.Response.get_private(response, :stream, start)
          stream = if response.status == 200, do: events(stream, data), else: stream
          response = Req.Response.put_private(response, :stream, stream)
          {if(stream.closed?, do: :halt, else: :cont), {request, response}}
        end
      )

    stream = Req.Response.get_private(response, :stream, start)

    cond do
      response.status != 200 ->
        raise "OpenAI answered #{response.status}"

      stream.closed? ->
        stream

      stream.response == nil ->
        raise "OpenAI's stream ended before the response did"

      stream.response["status"] == "failed" ->
        raise "OpenAI failed: #{inspect(stream.response["error"])}"

      # A completed response, or an incomplete one, which the caller doesn't keep.
      true ->
        stream
    end
  end

  # Server-sent events: blocks split by a blank line, each with a `data:` line of JSON. Lines
  # may end in CRLF (a proxy can reframe them), so those become LF first.
  defp events(stream, data) do
    text = String.replace(stream.buffer <> data, "\r\n", "\n")
    [rest | blocks] = String.split(text, "\n\n") |> Enum.reverse()

    blocks
    |> Enum.reverse()
    |> Enum.flat_map(fn block ->
      for "data: " <> json <- String.split(block, "\n"), json != "[DONE]", do: JSON.decode!(json)
    end)
    |> Enum.reduce(%{stream | buffer: rest}, &event/2)
  end

  defp event(_event, %{closed?: true} = stream), do: stream

  defp event(%{"type" => "response.output_text.delta", "delta" => delta}, stream) do
    case chunk(stream.conn, delta) do
      {:ok, conn} -> %{stream | conn: conn, text: stream.text <> delta}
      {:error, _closed} -> %{stream | closed?: true}
    end
  end

  defp event(%{"type" => type, "response" => response}, stream)
       when type in ["response.completed", "response.incomplete", "response.failed"],
       do: %{stream | response: response}

  defp event(%{"type" => "error"} = error, _stream), do: raise("OpenAI error: #{inspect(error)}")
  defp event(_other, stream), do: stream

  # The Appcues tool and your app's own, in the Responses API's function shape.
  defp tools do
    # Act: the Appcues tool.
    %{name: name, description: description, inputSchema: schema} = Agent.tool()

    [
      %{type: "function", name: name, description: description, parameters: schema, strict: true},
      %{
        type: "function",
        name: "check_hours",
        description: "Opening hours of a place in the app, by name.",
        parameters: %{
          type: "object",
          properties: %{place: %{type: "string"}},
          required: ["place"],
          additionalProperties: false
        },
        strict: true
      }
    ]
  end

  # Tool calls, routed by name.
  defp run_tool(chat, %{"name" => "appcues_agent_context", "arguments" => arguments}) do
    # Act: Appcues loads the item, tracks the event or updates the profile, and answers with
    # text for the model, even on an error.
    {_status, text} = Agent.handle_tool_call(chat.session, arguments)
    text
  end

  defp run_tool(chat, %{"name" => "check_hours"} = call) do
    # Listen: your app's own tools get a span each; nothing else traces them here. A failed call
    # fails its span and tells the model why.
    span =
      Agent.start_tool_call(chat.turn, "check_hours",
        call_id: call["call_id"],
        arguments: call["arguments"]
      )

    result =
      case JSON.decode(call["arguments"]) do
        {:ok, arguments} -> check_hours(arguments)
        {:error, _reason} -> {:error, "check_hours got arguments that aren't JSON."}
      end

    case result do
      {:ok, text} ->
        Agent.end_span(span, result: text)
        text

      {:error, reason} ->
        Agent.fail_span(span, reason)
        "Error: " <> reason
    end
  end

  # A tool the model made up: an error it can act on, and the turn goes on.
  defp run_tool(_chat, call), do: "Error: there is no tool named #{inspect(call["name"])}."

  # Your app's own tool, a mock here. Arguments the model made up get an error it can act on.
  defp check_hours(%{"place" => place}) when is_binary(place),
    do: {:ok, "#{place} is open 7 am to 10 pm."}

  defp check_hours(_arguments), do: {:error, "check_hours needs a place, as text."}

  defp model do
    case System.get_env("OPENAI_MODEL") do
      name when name in [nil, ""] -> @default_model
      name -> name
    end
  end

  defp new_id, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
end
