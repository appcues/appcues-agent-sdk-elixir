defmodule Chat do
  @moduledoc """
  A terminal chat on Anthropic's Messages API, called with Req, with Appcues context, traces and
  a rating. Run it with `mix chat`.
  """

  alias Appcues.Agent

  # The model, unless ANTHROPIC_MODEL names another.
  @default_model "claude-haiku-5-5"
  @instructions "You are the assistant in a travel app. Answer in a few sentences."
  # What your app knows about the user, a mock here.
  @profile %{plan: "pro", home_city: "Denver"}
  # Model calls in one turn, at most; the last one may not call tools.
  @max_steps 5

  def main do
    anthropic = Application.fetch_env!(:chat, :anthropic)

    anthropic =
      Req.new(
        base_url: anthropic[:url],
        headers: [{"x-api-key", anthropic[:api_key]}, {"anthropic-version", "2023-06-01"}],
        receive_timeout: 60_000,
        http_errors: :raise
      )

    # Listen: the user's profile, written when your app decides (a login, a new chat). The user id
    # is the one your app gives Appcues elsewhere. Every Agent call reads `config :appcues_agent`
    # (config/runtime.exs).
    Agent.identify("example-user", @profile)

    # Act: the Appcues tool, in the Messages API's tool shape.
    %{name: name, description: description, inputSchema: schema} = Agent.tool()
    # Your app's own tool goes beside it.
    tools = [
      %{name: name, description: description, input_schema: schema},
      %{
        name: "check_hours",
        description: "Opening hours of a place in the app, by name.",
        input_schema: %{
          type: "object",
          properties: %{place: %{type: "string"}},
          required: ["place"],
          additionalProperties: false
        }
      }
    ]

    # The conversation, which a server app saves with its record. Listen: its id names the
    # session. Act: `appcues_state` keeps what Appcues gave before, and `appcues_text` what it
    # gave that no answer has carried yet.
    # Listen: `answers` holds each answer with its turn's trace id, so the user can rate any
    # of them.
    conversation = %{
      id: new_id(),
      messages: [],
      appcues_state: nil,
      appcues_text: "",
      answers: []
    }

    # Listen: the session, from the ids stored with the conversation. It does no I/O, so a server
    # app makes one on each request.
    session = Agent.session("example-user", session_id: conversation.id)

    IO.puts("Ask anything; try a ski trip. An empty line ends the chat.")
    conversation = chat(%{session: session, tools: tools, anthropic: anthropic}, conversation)

    rate(session, conversation.answers)

    # Listen: spans and scores are sent in the background: send what's left before exiting.
    Agent.shutdown()
  end

  defp chat(%{session: session} = chat, conversation) do
    case IO.gets("> ") do
      line when is_binary(line) and line != "\n" ->
        message = String.trim(line)

        # Listen: each message is a turn, traced as an `invoke_agent` span.
        conversation =
          Agent.with_turn(session, [input: message], fn turn ->
            # Act: what Appcues wants the model to know now, given what it gave before (the state),
            # with the properties this turn's targeting needs (the identify above is sent in the
            # background, and may land later). Appcues gives an item once, so the state and text
            # are kept as soon as they arrive, apart from the answer. The text goes in as a system
            # message right after the user's, a channel only the app writes, and stays in the
            # conversation with the next answer, so later turns have it.
            context =
              Agent.context(session, state: conversation.appcues_state, properties: @profile)

            conversation = %{
              conversation
              | appcues_state: context.state,
                appcues_text: join(conversation.appcues_text, context.text)
            }

            appcues =
              if conversation.appcues_text != "",
                do: [%{role: "system", content: conversation.appcues_text}],
                else: []

            case respond(
                   chat,
                   turn,
                   conversation.messages ++ [%{role: "user", content: message}] ++ appcues
                 ) do
              {:ok, messages, response} ->
                answer(turn, conversation, messages, response)

              {:error, error} ->
                # A model call failed (a timeout, a reply it couldn't read): the turn fails, and
                # the chat goes on. Appcues' state and text stay, for the next turn.
                Agent.fail_turn(turn, error)
                IO.puts("(the model failed; ask again)")
                conversation
            end
          end)

        chat(chat, conversation)

      _end ->
        conversation
    end
  end

  defp answer(turn, conversation, messages, response) do
    text = text_of(response)

    # Listen: the turn's answer and model. The model call spans carry the tokens.
    Agent.record(turn, output: text, model: response["model"], provider: "anthropic")

    if answered?(response, messages, text) do
      # Listen: only a completed answer is kept, with its turn's trace id, to score it if
      # the user rates it.
      answers = conversation.answers ++ [%{text: text, trace_id: turn.trace_id}]
      IO.puts("[#{length(answers)}] #{text}")
      %{conversation | messages: messages, appcues_text: "", answers: answers}
    else
      # No answer to keep: blank or cut off. Kept, the conversation could end on the
      # system message, and every later request would fail, so its messages stay as the
      # turn found them. Appcues' state and text stay, for the next turn.
      IO.puts("(no answer; ask again)")
      conversation
    end
  end

  # Whether the model finished with an answer: an assistant message with text, not one cut off
  # at max_tokens.
  defp answered?(response, messages, text) do
    response["stop_reason"] in ["end_turn", "stop_sequence"] and String.trim(text) != "" and
      match?(%{role: "assistant"}, List.last(messages))
  end

  # Appcues' texts not yet in the conversation, one after another.
  defp join(text, ""), do: text
  defp join("", text), do: text
  defp join(text, more), do: text <> "\n\n" <> more

  # Calls the model until it answers, running its calls to the Appcues tool on the way. Returns
  # the messages with the model's, and the last response; or the error of a model call that
  # failed.
  defp respond(chat, turn, messages, step \\ 1) do
    # Listen: each model call is a span, ended with the usage the API returned, as it came.
    model_call = Agent.start_model_call(turn, model: model(), provider: "anthropic")

    result =
      try do
        Req.post(chat.anthropic,
          url: "/messages",
          json: %{
            model: model(),
            max_tokens: 1024,
            system: @instructions,
            messages: messages,
            tools: chat.tools,
            tool_choice: %{type: if(step < @max_steps, do: "auto", else: "none")}
          }
        )
      rescue
        error -> {:error, error}
      end

    case result do
      {:ok, %{body: %{} = response}} ->
        respond_to(chat, turn, model_call, messages, response, step)

      # Listen: a failed call (a timeout, a reply it couldn't read) fails its span.
      {:ok, %{body: body}} ->
        Agent.fail_span(model_call, "unreadable reply: #{inspect(body, limit: 5)}")
        {:error, :unreadable}

      {:error, error} ->
        Agent.fail_span(model_call, error)
        {:error, error}
    end
  end

  defp respond_to(chat, turn, model_call, messages, response, step) do
    Agent.end_span(model_call, output: text_of(response), usage: response["usage"])

    # An empty response adds no message: the API rejects an assistant message with no content.
    messages =
      case content(response) do
        [] -> messages
        content -> messages ++ [%{role: "assistant", content: content}]
      end

    case response["stop_reason"] do
      "tool_use" ->
        results =
          for %{"type" => "tool_use"} = call <- response["content"] do
            {status, text} = run_tool(chat, turn, call)

            %{
              type: "tool_result",
              tool_use_id: call["id"],
              content: text,
              is_error: status == :error
            }
          end

        respond(chat, turn, messages ++ [%{role: "user", content: results}], step + 1)

      _done ->
        {:ok, messages, response}
    end
  end

  # Tool calls, routed by name.
  defp run_tool(chat, _turn, %{"name" => "appcues_agent_context", "input" => input}) do
    # Act: Appcues loads the item, tracks the event or updates the profile, and answers with
    # text for the model, even on an error.
    Agent.handle_tool_call(chat.session, input)
  end

  defp run_tool(_chat, turn, %{"name" => "check_hours"} = call) do
    # Listen: your app's own tools get a span each; nothing else traces them here. A failed call
    # fails its span and tells the model why, as an error result.
    span =
      Agent.start_tool_call(turn, "check_hours", call_id: call["id"], arguments: call["input"])

    case check_hours(call["input"]) do
      {:ok, text} ->
        Agent.end_span(span, result: text)
        {:ok, text}

      {:error, reason} ->
        Agent.fail_span(span, reason)
        {:error, reason}
    end
  end

  # A tool the model made up: an error it can act on, and the turn goes on.
  defp run_tool(_chat, _turn, call),
    do: {:error, "There is no tool named #{inspect(call["name"])}."}

  # Your app's own tool, a mock here. Arguments the model made up get an error it can act on.
  defp check_hours(%{"place" => place}) when is_binary(place),
    do: {:ok, "#{place} is open 7 am to 10 pm."}

  defp check_hours(_arguments), do: {:error, "check_hours needs a place, as text."}

  defp text_of(response) do
    for %{"type" => "text", "text" => text} <- response["content"], into: "", do: text
  end

  # The response's content to keep. A tool call cut off by max_tokens can't be answered, and a
  # tool_use with no tool_result fails the next request, so only the text is kept.
  defp content(%{"stop_reason" => "max_tokens", "content" => content}) do
    case for(%{"type" => "text"} = block <- content, do: block) do
      [] -> [%{type: "text", text: "(cut off)"}]
      text -> text
    end
  end

  defp content(response), do: response["content"]

  defp model do
    case System.get_env("ANTHROPIC_MODEL") do
      name when name in [nil, ""] -> @default_model
      name -> name
    end
  end

  # Listen: a thumbs up or down on any answer, scored on the turn that produced it.
  defp rate(session, answers) do
    with line when is_binary(line) <-
           IO.gets("Rate an answer: its number and y or n (2 y), or Enter to skip: "),
         [number, vote] when vote in ["y", "n"] <- String.split(line),
         {n, ""} when n > 0 <- Integer.parse(number),
         # With Appcues off (no key), a turn has no trace id, so there is nothing to score.
         %{trace_id: trace_id} when is_binary(trace_id) <- Enum.at(answers, n - 1) do
      up = vote == "y"

      Agent.score(session, "user_feedback",
        trace_id: trace_id,
        source: "user",
        value: up,
        label: if(up, do: "up", else: "down")
      )
    end
  end

  defp new_id, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
end
