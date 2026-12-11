defmodule Chat do
  @moduledoc """
  A terminal chat on LangChain with OpenAI's Responses API, streamed, with Appcues context, traces
  and a rating. Run it with `mix chat`.
  """

  require OpenTelemetry.Tracer, as: Tracer

  alias Appcues.Agent
  alias LangChain.ChatModels.ChatOpenAIResponses
  alias LangChain.Chains.LLMChain
  alias LangChain.Message
  alias LangChain.MessageDelta
  alias LangChain.Utils.ChainResult

  # The model, unless OPENAI_MODEL names another.
  @default_model "gpt-6-luna"
  @instructions "You are the assistant in a travel app. Answer in a few sentences."
  # What your app knows about the user, a mock here.
  @profile %{plan: "pro", home_city: "Denver"}
  # Model calls in one reply, at most.
  @max_steps 5

  def main do
    # Listen: LangChain's own spans (each model call with its tokens, each tool call). They carry
    # `gen_ai.*` attributes, so the SDK's processor (config/runtime.exs) sends them to Appcues as
    # they are, with no turn code and no rule of its own.
    LangChain.OpenTelemetry.setup()

    # Listen: the user's profile, written when your app decides (a login, a new chat). The user id
    # is the one your app gives Appcues elsewhere. Every Agent call reads `config :appcues_agent`
    # (config/runtime.exs).
    Agent.identify("example-user", @profile)

    # The conversation, which a server app saves with its record. Listen: its id is the
    # `session.id`. Act: `appcues_state` keeps what Appcues gave before.
    conversation = %{
      id: new_id(),
      messages: [Message.new_system!(@instructions)],
      appcues_state: nil,
      # Act: what Appcues gave that no answer has carried into `messages` yet.
      appcues_text: "",
      # Listen: each answer with its trace id, so the user can rate any of them.
      answers: []
    }

    # Act: the session, from the ids stored with the conversation, for context, the tool and
    # scores. It does no I/O, so a server app makes one on each request.
    session = Agent.session("example-user", session_id: conversation.id)

    openai = Application.fetch_env!(:chat, :openai)

    llm =
      ChatOpenAIResponses.new!(%{
        model: model(),
        endpoint: openai[:url] <> "/responses",
        api_key: openai[:api_key],
        stream: true
      })

    # Act: the Appcues tool as a LangChain function. It reads the session from the chain's
    # context, so one definition serves every request. Its answer is text for the model either way.
    %{name: name, description: description, inputSchema: schema} = Agent.tool()

    appcues_tool =
      LangChain.Function.new!(%{
        name: name,
        description: description,
        parameters_schema: schema,
        function: fn args, %{appcues_session: session} ->
          Agent.handle_tool_call(session, args)
        end
      })

    # Your app's own tool, a mock here, beside it.
    hours_tool =
      LangChain.Function.new!(%{
        name: "check_hours",
        description: "Opening hours of a place in the app, by name.",
        parameters_schema: %{
          type: "object",
          properties: %{place: %{type: "string"}},
          required: ["place"]
        },
        function: fn %{"place" => place}, _context -> {:ok, "#{place} is open 7 am to 10 pm."} end
      })

    IO.puts("Ask anything; try a ski trip. An empty line ends the chat.")

    conversation =
      chat(%{session: session, llm: llm, tools: [appcues_tool, hours_tool]}, conversation)

    rate(session, conversation.answers)

    # Listen: spans and scores are sent in the background: send what's left before exiting.
    Agent.shutdown()
  end

  defp chat(%{session: session} = chat, conversation) do
    case IO.gets("> ") do
      line when is_binary(line) and line != "\n" ->
        message = String.trim(line)

        # Listen: name the user and the conversation on a span around the reply. A web app's
        # request span does this for free (set the two attributes on it); a terminal chat has
        # none, so it starts its own. LangChain's spans nest under it.
        conversation =
          Tracer.with_span "chat", %{
            attributes: %{"user.id" => session.user_id, "session.id" => conversation.id}
          } do
            # Act: what Appcues wants the model to know now, given what it gave before (the state),
            # with the properties this turn's targeting needs (the identify above is sent in the
            # background, and may land later). Appcues gives an item once, so the state and text
            # are kept as soon as they arrive, apart from the answer. The text goes into the
            # conversation as a system message with the next answer, so later messages have it.
            context =
              Agent.context(session, state: conversation.appcues_state, properties: @profile)

            conversation = %{
              conversation
              | appcues_state: context.state,
                appcues_text: join(conversation.appcues_text, context.text)
            }

            appcues =
              if conversation.appcues_text != "",
                do: [Message.new_system!(conversation.appcues_text)],
                else: []

            IO.write("[#{length(conversation.answers) + 1}] ")

            # Act: the session reaches the Appcues tool through the chain's context. Only the tool
            # calls of a response that finished run: one whose stream reached its terminal event
            # (Chat.UntilFinished).
            result =
              %{llm: chat.llm, custom_context: %{appcues_session: session}}
              |> LLMChain.new!()
              |> LLMChain.add_tools(chat.tools)
              |> LLMChain.add_callback(%{on_llm_new_delta: &print_deltas/2})
              |> LLMChain.add_messages(conversation.messages ++ appcues)
              |> LLMChain.add_message(Message.new_user!(message))
              |> LLMChain.run(mode: Chat.UntilFinished, max_runs: @max_steps)

            IO.puts("")

            case answer(result) do
              {:ok, chain, text} ->
                # Listen: only a completed answer is kept, with its trace id, read from the
                # span, to score it if the user rates it.
                trace_id = OpenTelemetry.Span.hex_trace_id(Tracer.current_span_ctx())
                answers = conversation.answers ++ [%{text: text, trace_id: trace_id}]
                %{conversation | messages: chain.messages, appcues_text: "", answers: answers}

              :no_answer ->
                # No answer to keep: an error, blank, cut off, a stream that ended early, or still
                # calling tools at the cap.
                # The streamed text isn't kept, and can't be rated. Appcues' state and text stay,
                # for the next message.
                IO.puts("(no answer; ask again)")
                conversation
            end
          end

        chat(chat, conversation)

      _end ->
        conversation
    end
  end

  # The answer, when the chain finished with a complete assistant message that has text.
  defp answer(
         {:ok, %LLMChain{last_message: %Message{role: :assistant, status: :complete}} = chain}
       ) do
    case ChainResult.to_string(chain) do
      {:ok, text} -> if String.trim(text) != "", do: {:ok, chain, text}, else: :no_answer
      _no_text -> :no_answer
    end
  end

  defp answer(_error_or_incomplete), do: :no_answer

  # Appcues' texts not yet in the conversation, one after another.
  defp join(text, ""), do: text
  defp join("", text), do: text
  defp join(text, more), do: text <> "\n\n" <> more

  # Prints the answer's text as it streams in.
  defp print_deltas(_chain, deltas) do
    for %MessageDelta{content: text} <- List.flatten(deltas), is_binary(text), do: IO.write(text)
  end

  defp model do
    case System.get_env("OPENAI_MODEL") do
      name when name in [nil, ""] -> @default_model
      name -> name
    end
  end

  # Listen: a thumbs up or down on any answer, scored on the trace that produced it.
  defp rate(session, answers) do
    with line when is_binary(line) <-
           IO.gets("Rate an answer: its number and y or n (2 y), or Enter to skip: "),
         [number, vote] when vote in ["y", "n"] <- String.split(line),
         {n, ""} when n > 0 <- Integer.parse(number),
         %{trace_id: trace_id} <- Enum.at(answers, n - 1) do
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
