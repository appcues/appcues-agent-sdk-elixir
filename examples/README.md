# Examples

Three terminal chats and a web endpoint, each a full install (Listen and Act). The chats take one message per line, several messages in one session, and a thumbs up or down on any answer at the end.

| Example | Model |
|---|---|
| [`openai`](openai/lib/chat.ex) | OpenAI's Responses API, called with [Req](https://hexdocs.pm/req) |
| [`anthropic`](anthropic/lib/chat.ex) | Anthropic's Messages API, called with Req |
| [`langchain`](langchain/lib/chat.ex) | [LangChain](https://hexdocs.pm/langchain) with OpenAI, streamed |
| [`plug`](plug/README.md) | A chat endpoint on Plug and Bandit, streaming from OpenAI's Responses API with Req |

The raw OpenAI and Anthropic chats wait for each whole answer, so the Appcues code stays easy to read. LangChain and `plug` stream.

Each one shows Listen, then Act. Comments marked `Listen:` are the minimum install; `Act:` adds the rest.

**Listen:** send the conversations to Appcues for analytics.

1. **Out of the box.** `config/runtime.exs`: one `config :appcues_agent` block with the app key (the [SDK README](../README.md#options) covers `endpoint` and `on_error`) and the SDK's span processor, beside any others. By default it sends the spans Appcues uses: any with a `gen_ai.*` attribute, or `user.id` or `session.id`; a web request or database query without them stays in your app. The processor must be config: OpenTelemetry reads it once, at startup. `Agent.shutdown/0` before exiting sends what's left. The LangChain example needs no turn code and no rule of its own: LangChain's spans (each model call with its tokens, each tool call) follow the OpenTelemetry GenAI conventions, so they go to Appcues as they are.
2. **Name the user and the conversation.** `user.id` and `session.id` on a span of each trace. A web app sets them on its request span. The LangChain chat has no request span, so it runs each reply inside a plain OpenTelemetry span of its own, `chat`, that carries them, as a request span would. `Agent.identify/3` writes the user's profile, once per chat.
3. **More control, with turns (optional).** The OpenAI, Anthropic and `plug` examples call their models' APIs directly, with nothing else tracing them, so each message is an `Agent.with_turn/3`, with `Agent.record/2` for the answer and the model. A turn names the user and the conversation for you, from `Agent.session/2`. Each model call is a span from `Agent.start_model_call/2`, ended with the `usage` the API returned, as it came.
4. **Scores.** Each answer that completed is kept in `answers`, beside the messages, with its trace id: the turn's `trace_id`, or, in the LangChain chat, the trace id of its `chat` span. The user rates any answer by its number, sent as `Agent.score/3` on that id. A blank, failed or cut-off reply isn't kept and can't be rated, and only a completed response's tool calls run. A streamed response is complete only at its terminal event (`response.completed`), not when its text or a tool call finishes: the LangChain chat runs the chain in a small mode, `Chat.UntilFinished`, that checks it. A model call that fails (a timeout, a reply the client can't read) fails the turn, and the chat goes on.

**Act:** let Appcues change what the agent does.

5. Appcues' `state`, and the context `text` no answer has carried yet, kept with the conversation as soon as `context` returns, apart from the answer. Appcues gives an item once, so a failed or empty answer mustn't lose them. A server app saves them with the conversation record.
6. `Agent.context/2` for each message, from the session (`Agent.session/2`, from the user id and the conversation's id; it does no I/O, so a server app makes one on each request), with the user properties that message's targeting needs: `identify` is sent in the background and may land after it. It gets the stored `state` and returns the new one with this message's items; their `text` goes into the conversation as a message with the next answer that completes (a developer message for OpenAI, a system message right after the user's for Anthropic, a system message for LangChain), so later messages still have it. Claude Sonnet 5 and older models reject a system message in `messages`; on those, put the text in the user's message. The messages are the model's history, not what the chat shows: keep display messages separate, or skip system and developer messages when rendering.
7. The `appcues_agent_context` tool, from `Agent.tool/0` wrapped in the API's shape, beside the app's own `check_hours` (a mock). Tool calls are routed by name; Appcues' go to `Agent.handle_tool_call/3`, and where nothing else traces tools, the app's own gets a span from `Agent.start_tool_call/3`. A reply makes at most 5 model calls. LangChain's tool reads the session from the chain's `custom_context`, so one tool definition serves every request.

The code is in each example's `lib/` and `config/runtime.exs`. The SDK comes from this repository by path (`../..`). If you copy an example into your own app, depend on the published package instead (`{:appcues_agent, "~> 0.1"}`).

## Run one

They run as-is, with no keys: a local stub (`stub/`) stands in for Appcues and for the model. It serves Appcues under `/appcues`, beside `/openai` and `/anthropic`, and prints a `[stub]` line for each call and each span it receives. Elixir 1.18 or later.

```bash
cd examples/openai        # or anthropic, langchain
mix deps.get
mix chat
```

Try a few messages, say "What's a good weekend trip?", then "Any ski resorts with good snow?" (the model loads a library item through the tool), "What are the front desk's hours?" (the app's own tool), then "That's wrong" (it tracks an event). An empty line ends the chat and asks you to rate an answer by its number. Lines marked `[stub]` show what reached the Appcues stub.

The `plug` example is a server; its [README](plug/README.md) shows how to call it with `curl -N`.

## Use the real services

Each service switches from the stub when its key is set. The first line the example prints says what it's using.

| Service | Set |
|---|---|
| Appcues | `APPCUES_APP_KEY` (your agent app's key, `<app_id>:<secret>`) |
| OpenAI (`openai`, `langchain`, `plug`) | `OPENAI_API_KEY`. `OPENAI_MODEL` is optional (default `gpt-6-luna`) |
| Anthropic (`anthropic`) | `ANTHROPIC_API_KEY`. `ANTHROPIC_MODEL` is optional (default `claude-haiku-5-5`) |

Copy `.env.example` to `.env` in the example's folder, fill in what you have, and load it before running:

```bash
cp .env.example .env      # then fill it in
set -a; . ./.env; set +a
mix chat                  # or, in plug, mix run --no-halt
```

`examples/check.sh`, run from the repository root, unsets every `APPCUES_*`, `OPENAI_*` and `ANTHROPIC_*` variable and runs all four against the stub with a scripted chat, as CI does. It checks that the rated answer's trace names the user and the conversation: through the turn in the raw examples, through the `chat` span, with LangChain's spans in the same trace, in the LangChain one. It also runs each example with no Appcues key (`STUB_APPCUES=off`, which only the stub reads): the SDK's client is disabled, and the example must still answer, take a rating and send nothing. It checks that `context` gets the user's properties, and that a turn with no answer, or a failed model call, keeps Appcues' state, and that a LangChain stream that ends before its terminal event keeps nothing and runs no tool call. Like Appcues, the stub gives each item once per conversation, even to a call that lost its state, and says so.

To see context arrive from Appcues, publish an agent experience to the agent app first. The stub is only for running without keys; your app doesn't need it.
