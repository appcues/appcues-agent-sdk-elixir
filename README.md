# appcues_agent

Appcues agent SDK, for a chat agent you already own. It has two parts:

- **Listen**: send your agent's conversations to Appcues, for agent analytics and insights.
- **Act**: let Appcues change what the agent does, with context for this user, on this page, in this conversation, and a tool the model calls. It uses the targeting you already configure for Flows and Banners (segments, event history, user and group properties, page URL).

Start with Listen, and add Act when you're ready. A full install has both, and is what we recommend. You keep the model, the chat UI and the conversation store.

**Elixir 1.18+ on OTP 26+.** HTTP goes through [Req](https://hex.pm/packages/req) (`~> 0.5`: any 0.x from 0.5, not 1.0), which follows no redirect and retries nothing itself (the SDK retries trace exports, and a context call once), and JSON through the standard library's `JSON`; traces go through OpenTelemetry.

Runnable examples (OpenAI, Anthropic and LangChain terminal chats, and a streaming Plug server) are in [`examples/`](examples/).

**Server only.** The SDK authenticates with your agent app's key, `<app_id>:<secret>`. Run it on the server that calls your model. Never ship the key to a browser or a mobile app: nothing but the secret protects your account's data.

## Install

Add the package with the OpenTelemetry SDK and exporter that Listen sends traces through. Add them yourself: this package doesn't pull them in.

```elixir
{:appcues_agent, "~> 0.1"},
{:opentelemetry, "~> 1.5"},
{:opentelemetry_exporter, "~> 1.8"}
```

Any 1.x from these on works (`~> 1.5` and `~> 1.8` stop before 2.0): CI runs the oldest (`opentelemetry` 1.5, `opentelemetry_exporter` 1.8) and the newest (1.7 and 1.11 today), and the examples pin `~> 1.7.0` and `~> 1.10.0 or ~> 1.11.0`.

## Prerequisites

1. An **Agent** app in Appcues (Settings → Apps → Agent → Add app). Note the app's **key**: it names your account and the app.
2. For Act, published agent experiences. Drafts do not qualify.

## Step 1: Listen

### Out of the box

Install the SDK, set the `config :appcues_agent` block, and add the SDK's processor to your `:opentelemetry` config, beside any processors you already have. An app with no tracing yet adds the `opentelemetry` packages from [Install](#install), and this line is its tracing setup. The AI tracing your app already has (your framework's, your model client's) then reaches Appcues' agent analytics as it is, with no other code.

```elixir
# config/runtime.exs
import Config

if config_env() == :prod do
  config :appcues_agent, app_key: System.get_env("APPCUES_APP_KEY")

  config :opentelemetry, processors: [Appcues.Agent.Tracing.processor()]
end
```

The processor sends a span only if it has a `gen_ai.*` attribute, or `user.id` or `session.id`: your AI spans and the SDK's, not your web requests or database queries (see [What is sent](#what-is-sent)).

The block holds everything, `on_error: &MyApp.Appcues.report/1` included. Every function reads it; there is no client to keep. The keys are in [Options](#options). Requests go to `https://otlp.appcues.net`. For an EU account, add `endpoint: "https://otlp.eu.appcues.net"` to the block; `endpoint:` also takes another host, such as a local test server. Without the variable there is no key, and the SDK is off until one comes: a key your app sets in the application environment after boot (`Application.put_env(:appcues_agent, :app_key, key)`, from a secrets store) is picked up, since the block is read at every call and export.

**Dev and test.** The block above is for prod only, so dev and test need no key. Without a key the SDK is off, silently: turns run your function and return its result, `context/2` returns no items, the tool answers that Appcues is unavailable, writes do nothing, and nothing is sent or reported. In `config/test.exs`, give the block a stub `http:` module (see [Testing](#testing)), so your code's calls run without a network, and keep OpenTelemetry from exporting:

```elixir
# config/test.exs
config :appcues_agent, app_key: "test-app:secret", http: MyApp.FakeAppcues
config :opentelemetry, traces_exporter: :none
```

`traces_exporter: :none` stops the stock exporter only, never the Appcues processor: keep `Appcues.Agent.Tracing.processor()` out of the processors your tests run, as the prod-only block above does, and keep any others you need.

In dev, set the same block with your own app's key from the environment, or the stub.

For a second agent app, give each app its own block, with the same keys, and name it as `client:` on its sessions and `config:` on its processor:

```elixir
# config/runtime.exs
if config_env() == :prod do
  config :my_app, :appcues_sales, app_key: System.get_env("APPCUES_SALES_KEY")
  config :my_app, :appcues_support, app_key: System.get_env("APPCUES_SUPPORT_KEY")

  config :opentelemetry,
    processors: [
      Appcues.Agent.Tracing.processor(config: {:my_app, :appcues_sales}),
      Appcues.Agent.Tracing.processor(config: {:my_app, :appcues_support})
    ]
end
```

```elixir
session = Agent.session(user_id, session_id: conversation.id, client: {:my_app, :appcues_support})
```

Every call with that session uses that block; pass `client:` to one call to use another. A session keeps the block's name, not its client: the block is read at every call, as `config :appcues_agent` is, so a session held open (a chat over a long connection) sees `enabled: false` or a rotated key at its next call. For a test, `client:` also takes a client from `Agent.init(app_key: ..., ...)`, the same keys.

### Name the user and the conversation

Set `user.id` and `session.id` on any span of the trace. Where a request span is current, as in a Plug or Phoenix app with OpenTelemetry instrumentation (`opentelemetry_phoenix`, `opentelemetry_bandit`), set them on it at the start of the handler:

```elixir
OpenTelemetry.Tracer.set_attributes(%{"user.id" => user_id, "session.id" => chat.id})
```

That span goes to Appcues with all its attributes, so a request span brings its HTTP ones too: the URL with its query string, the route, and any headers your instrumentation records. If those can carry tokens or other secrets, put the ids on a span you start yourself around the reply (below) or use a turn, or choose what is sent with `processor(should_export_span: fun)` (see [What is sent](#what-is-sent)).

`set_attributes` does nothing when no span is current. In an app with no request span, wrap the reply in a span that carries them, or use a [turn](#more-control-with-turns), which names them for you:

```elixir
require OpenTelemetry.Tracer

OpenTelemetry.Tracer.with_span "chat", %{attributes: %{"user.id" => user_id, "session.id" => chat.id}} do
  reply(chat, user_message)
end
```

`session.id` is your conversation's id, the same on every request of that conversation. Observability tools such as Langfuse set their own identity keys, which Appcues reads too. Without any ids, conversations still arrive, with no user, and each trace counts as its own session.

### More control, with turns

Turns are optional. A turn records one chat request yourself: the exact reply as your app sees it, a failure status, and a trace id to [score](#scores) the answer by, and it covers an app with no AI tracing. It names the user and the conversation for you. Wrap the reply in `with_turn/3`, or, where no function can wrap it, use [`start_turn/2`](#a-turn-across-callbacks) with `end_turn/2` and `fail_turn/2`.

```elixir
alias Appcues.Agent

session = Agent.session(chat.user_id, session_id: chat.id)

Agent.with_turn(session, [input: user_message], fn turn ->
  answer = run_model(instructions: system_prompt, messages: chat.messages ++ [%{role: "user", content: user_message}])
  Agent.record(turn, output: answer.text, model: "gpt-6-luna", provider: "openai", usage: answer.usage)
  answer.text
end)
```

**When a framework already traces your model calls, don't also start SDK model-call spans (`start_model_call/2`) for them, or the model calls are counted twice.**

Each request rebuilds the session from the ids you store with the conversation. `session/2` does no I/O.

- **`session(user_id, session_id: id, group_id: id)`**: the conversation's id is required (a new one each request would split the conversation). `group_id` is the user's group (account), if any. A `group_id` that isn't a string is dropped and reported (`:session`); the session still works.
- **`with_turn(session, opts \\ [], fun)`** runs `fun` inside an `invoke_agent` span (kind `SERVER`) carrying `user.id`, `session.id`, `gen_ai.conversation.id`, `gen_ai.agent.id` and the group, and returns what `fun` returns. The span is the process's active span for `fun`, so your framework's spans and the SDK's calls nest under it. If `fun` raises, the span is marked `ERROR` and the error is raised again. Options: `input`, `metadata`. Without the tracing setup it still runs `fun`, and sends nothing.
- **`record(turn, opts)`** sets the turn's messages and totals: `input`, `output`, `model`, `provider`, `usage` (the usage your model's SDK returned, as it came: see [the shapes](#api-reference)), `cost`, `tools`, `metadata`. Any part may be left out; a later call overrides what it sets. Usage on the turn replaces the sum of its model-call spans, so: when a framework or your model's SDK traces the model calls, pass `output`, `model` and `provider` but not `usage`, and Appcues sums those spans. Otherwise pass the turn's complete usage (every model call in it), or give each call its own `start_model_call/2` span with that call's usage and leave the turn's out. Don't mix the two: one call's usage on the turn counts only that call.
- **`turn.trace_id`** is the id of the turn's trace: keep it with the assistant message, to score that message later (see [Scores](#scores)). It is `nil` when tracing is off.

OpenTelemetry's context lives in the process dictionary. Work you hand to another process inside the turn (a `Task`) starts outside the turn: its spans are a trace of their own, outside the turn (and its app). To keep them in the turn, pass the context along: `ctx = OpenTelemetry.Ctx.get_current()` in the turn, `OpenTelemetry.Ctx.attach(ctx)` in the task.

### Streamed replies

Stream inside `with_turn/3`, so the turn lasts as long as the reply, and record after the loop:

```elixir
def chat(conn, %{"chat_id" => chat_id, "message" => message}) do
  session = Agent.session(conn.assigns.user_id, session_id: chat_id)
  conn = send_chunked(conn, 200)

  Agent.with_turn(session, [input: message], fn turn ->
    {conn, reply} =
      Enum.reduce_while(MyApp.LLM.stream(message), {conn, ""}, fn text, {conn, reply} ->
        case chunk(conn, text) do
          {:ok, conn} -> {:cont, {conn, reply <> text}}
          {:error, :closed} -> {:halt, {conn, reply}}
        end
      end)

    Agent.record(turn, output: reply, model: "gpt-6-luna", provider: "openai")
    conn
  end)
end
```

For a whole streamed chat server with both steps, see the [Plug example](examples/plug); a Phoenix controller uses the same `Plug.Conn` chunk loop.

On Bandit, a closed connection stops the loop, and the turn ends without an error. Cowboy instead shuts the request process down when the client disconnects, so the loop and `record/2` never finish: the SDK ends the turn for it, with what was recorded so far and its status unset. A stream read in another process needs the turn's context passed along, as for any `Task`.

### A turn across callbacks

When a turn starts in one callback and ends in another, as in a GenServer that starts the model in a task and hears its answer in `handle_info/2`, start it with `start_turn/2` and end it with `end_turn/2` or `fail_turn/2`:

```elixir
def handle_continue(:reply, state) do
  turn = Agent.start_turn(state.session, input: state.message)
  context = Agent.context(state.session, traceparent: turn.traceparent)
  task = Task.Supervisor.async_nolink(MyApp.Tasks, fn -> MyApp.LLM.reply(state, context) end)
  {:noreply, %{state | turn: turn, task: task.ref}}
end

def handle_info({ref, {:ok, reply, usage}}, %{task: ref} = state) do
  Process.demonitor(ref, [:flush])
  Agent.end_turn(state.turn, output: reply, model: "gpt-6-luna", provider: "openai", usage: usage)
  {:noreply, %{state | turn: nil, task: nil}}
end

def handle_info({ref, {:error, reason}}, %{task: ref} = state) do
  Process.demonitor(ref, [:flush])
  Agent.fail_turn(state.turn, inspect(reason))
  {:noreply, %{state | turn: nil, task: nil}}
end

def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: ref} = state) do
  Agent.fail_turn(state.turn, inspect(reason))
  {:noreply, %{state | turn: nil, task: nil}}
end
```

It is the span `with_turn/3` starts, with the same attributes and options, but it is never the active span, so nothing your process starts later nests under it by accident. Pass the turn instead: to `start_model_call/2` and `start_tool_call/3` (from any process), `traceparent: turn.traceparent` to `context/2` and `handle_tool_call/3`, `turn: turn` to `track/4`, and `turn.trace_id` to `score/3`. `end_turn/2` takes `record/2`'s options. Either can be called from any process, and a second end or fail does nothing. End every turn you start: a turn that is never ended is never sent, and the SDK doesn't end it for you when a process dies, so end it on every path.

### Tracing

`Appcues.Agent.Tracing.processor()` in your `:opentelemetry` config (see [Step 1](#out-of-the-box)) sends Appcues the spans [What is sent](#what-is-sent) describes. A span in another app's turn goes only to that app's processor. The SDK's own requests to Appcues (exports, `context/2`, the tool, writes) are never sent, even when your HTTP instrumentation traces them. Your other processors (Langfuse, your APM) are unaffected and still get every span. It must be config. `opentelemetry` starts with your app, before any of your code runs, and reads its processors once: `Application.put_env(:opentelemetry, :processors, ...)` in code comes too late and leaves the default exporter to `localhost:4318`, which exports nowhere and says nothing.

- **Order.** List the Appcues processor before `:otel_simple_processor`: OpenTelemetry stops calling the processors after one whose span-end callback doesn't return `true`, and the simple processor's doesn't, so a processor after it never sees a span end. The Appcues processor always returns `true`, so the ones after it still get every span:

  ```elixir
  config :opentelemetry,
    processors: [
      Appcues.Agent.Tracing.processor(),
      {:otel_simple_processor, %{exporter: {:otel_exporter_stdout, []}}}
    ]
  ```

- **Two agent apps in one service**: list one processor per app. Turns keep the apps apart: a span the SDK starts (turn, model, tool, MCP tool call) belongs to the client whose session started it, and any other span inside a turn belongs to that turn's app; each goes only to that app's processor. The export rule is only a filter: a span outside any turn belongs to no app, so it goes to every Appcues processor on the provider whose rule accepts it (the default rule accepts a framework's AI spans, and the only-turns rule an outside span carrying both of its attributes). So do each app's AI work inside its own turns. Bind each app's block to its sessions (`session(user_id, session_id: ..., client: {:my_app, :appcues_support})`, as in [Step 1](#out-of-the-box)), so no call falls back to the other app's key. `processor()` is the `config :appcues_agent` block's app; `processor(config: {:my_app, :appcues_support})` reads that block from `Application.get_env(:my_app, :appcues_support)` as each span starts and at each export, through the same client as the sessions, so a key your app puts in the environment after `config/runtime.exs` runs (fetched from a secrets store at boot) is used from the next span (spans started before it is there aren't sent). Changing which app a block's key belongs to needs a restart; a rotated secret for the same app is used from the next export; or pass the values, `processor(app_key: ...)`.

<details>
<summary>How the processor reads its config, batches, retries and forgets spans, and the raw OTLP endpoint</summary>

- It is a plain span processor: list it as it is, not inside a batch processor. It reads the `config :appcues_agent` block as each span starts and at each export, not when `runtime.exs` is evaluated (the block isn't applied yet then), through the same client as the SDK's calls: a late key is used from the next span, a rotated secret or a changed endpoint from the next export, and with `enabled: false`, no key or a bad value, the spans already queued are dropped. Changing which app the key belongs to needs a restart. A processor given explicit values (`processor(app_key: ...)`) with no usable key is a no-op that starts nothing.
- It batches spans as `:otel_batch_processor` does and exports them as OTLP/HTTP protobuf to `/v1/traces`, gzipped, with the key: at most 128 spans a request, and fewer when a request would be over Appcues' 4,000,000-byte limit. A single span over the limit is dropped and reported.
- `on_error` hears each export that fails with `endpoint: :traces`, so a wrong key or a host that refuses spans doesn't go unseen. An export answered 429, 502, 503 or 504, or lost to a connection error, is tried again, at most 3 times in all, after a short jittered backoff or the answer's `Retry-After`, while that fits within about 8 seconds of the batch's start; only the last failure is reported. Every other request, and every other answer (a 401, a 500, a redirect), is sent once.
- It sends exactly the Appcues URL and key, and follows no redirect. It reads no `OTEL_EXPORTER_OTLP_*` variable, so a header or endpoint you set for another destination (Langfuse's docs set the all-signal headers) never reaches Appcues, and the key never goes elsewhere. `OTEL_TRACES_EXPORTER` and `config :opentelemetry, traces_exporter: ...` replace the exporter of the stock `:otel_batch_processor` and `:otel_simple_processor` only, never the Appcues one. To send to another backend too, list its processor beside this one.
- A span still open after OpenTelemetry's sweeper `span_ttl` (30 minutes by default; `OTEL_SPAN_SWEEPER_SPAN_TTL`) is forgotten, so a span that never ends holds no memory. A span open that long may not reach Appcues, even when you set the sweeper's `strategy` to `end_span` or its `interval` to `:infinity`: raise `span_ttl` instead to keep longer spans.
- If an `opentelemetry` version it doesn't fit ever stops it from starting, it logs a warning and OpenTelemetry starts without it; your app and its other processors are unaffected.
- **The raw OTLP endpoint**, for reference: the processor is a preconfigured OTLP export, and the endpoint takes standard OTLP from anything, for platforms that configure exporters only through settings. Use only the trace variables, so the key never reaches another OTLP destination and your metrics and logs are left alone. The endpoint is the full URL, `/v1/traces` included, since the trace-only variable adds no path (EU: `https://otlp.eu.appcues.net/v1/traces`); the protocol is set because some OpenTelemetry SDKs default to gRPC (Appcues takes OTLP/HTTP with protobuf or JSON, uncompressed, gzip or zstd); the header's space is written `%20`; and the batch size is 128 spans, which lowers the chance of a 413 from Appcues' 4,000,000-byte limit but counts spans, not bytes: for very large spans, lower it further:

  ```sh
  OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=https://otlp.appcues.net/v1/traces
  OTEL_EXPORTER_OTLP_TRACES_PROTOCOL=http/protobuf
  OTEL_EXPORTER_OTLP_TRACES_HEADERS="Authorization=Bearer%20<app_id>:<secret>"
  OTEL_BSP_MAX_EXPORT_BATCH_SIZE=128
  ```

</details>

#### What is sent

By default the processor sends a span if it has any `gen_ai.*` attribute, or `user.id` or `session.id` (`Appcues.Agent.Tracing.default_export_span?/1`). That is the SDK's turns, model and tool calls, a framework's spans that follow the OpenTelemetry GenAI conventions, and a span you name the user on; a web request or database query without them stays in your service. The rule reads only standard attribute names. Whatever the rule, the SDK's own requests to Appcues are never sent, and a span in another app's turn goes only to that app.

`processor(should_export_span: fun)` replaces the rule. `fun` gets each span as it ends, a map with `name`, `kind`, `attributes` (string keys) and `instrumentation_scope`, and returns a boolean. A span it raises on, or answers anything else for, isn't sent, and each such failure goes to `on_error` as `{:traces, reason}`.

- **A framework that doesn't use the GenAI conventions**, such as one instrumented with OpenInference: add its attribute to the default.

  ```elixir
  Appcues.Agent.Tracing.processor(
    should_export_span: fn span ->
      Appcues.Agent.Tracing.default_export_span?(span) or
        Map.has_key?(span.attributes, "openinference.span.kind")
    end
  )
  ```

- **Everything**, web requests and database queries included (possible, not recommended: Appcues keeps only what it uses): `processor(should_export_span: fn _span -> true end)`.
- **Only turns**, if you wrap replies in turns: the SDK's own turn, model, tool and MCP spans, which carry both `session.id` and `gen_ai.operation.name`. Framework spans inside a turn are dropped. It is a filter, not an app boundary: turns keep apps apart, and a span outside any turn that carries both attributes goes to every Appcues processor on the provider (see **Two agent apps in one service** under [Tracing](#tracing)).

  ```elixir
  Appcues.Agent.Tracing.processor(
    should_export_span: fn span ->
      Map.has_key?(span.attributes, "session.id") and
        Map.has_key?(span.attributes, "gen_ai.operation.name")
    end
  )
  ```

If you run an OpenTelemetry Collector, you can also filter there.

### Identify and groups

```elixir
Agent.identify(user_id, %{plan: "pro", role: "admin"})        # when your app decides: a login, a new chat
Agent.group(user_id, group_id, %{tier: "enterprise"})         # the user's group (account) and its properties
Agent.track(session, "Report Exported", %{format: "csv"})     # an event in this conversation, at the time of the call
Agent.track(user_id, "Invoice Paid", %{amount: 49}, group_id: group_id)  # an event outside a chat
```

- `track(user_id, ...)` is for a user's events outside a chat (a billing webhook, a background job): no session or trace id.
- `track(session, ...)` is for events in the conversation: it adds the session id, the group and the turn's trace id.

Each is a write to Appcues (`/v1/agent/identify`, `/group`, `/track` or `/score`), sent in the background: it returns `:ok` at once, and a slow or down Appcues never holds up a turn. Writes wait in one queue sent by 4 workers, so they never take more than 4 connections from `context/2` and the tool. When 1000 writes are already waiting, a new one is dropped and `:on_error` hears `:queue_full`. Because it is in the background, it may not be written before the next `context/2` qualifies; put what targeting needs this turn on `context/2`'s `properties:`, which are written first. Inside this session's `with_turn/3`, a `track/4` event with the same client carries the turn's trace id; with `turn:`, it carries that turn's trace id, as given.

### Scores

Scores pass along feedback your app already collects, in its own UI and storage. Keep `turn.trace_id` (or your own tracing's trace id) with the assistant message. When a user rates that message, call `score/3` with it:

```elixir
# Later, when the user rates a message:
session = Agent.session(chat.user_id, session_id: chat.id)
Agent.score(session, "user_feedback", trace_id: message.trace_id, source: :user, value: true, label: "up")
Agent.score(session, "user_feedback", trace_id: message.trace_id, source: :user, retract: true)  # a user clearing their rating
Agent.score(session, "tool_quality", trace_id: trace_id, span_id: span_id, value: 0.25, source: :llm_judge, scorer: "judge-v2")
Agent.score(session, "tone", label: "formal")  # no trace_id: the whole session
```

Give a `value` (a number, or a boolean, which Appcues stores as 1 or 0), a `label`, or both. `data_type` defaults to `:boolean` for a boolean value, `:numeric` for a number and `:categorical` for a label alone; one you give must agree, or `score/3` raises `ArgumentError`: `:boolean` needs a boolean value, `:numeric` a number (not a boolean), `:categorical` a label and no value. A retraction takes any. `source` is `:user`, `:api` (default), `:llm_judge` or `:human_review`, or the same as a string. A later score with the same target, `name`, `source` and `scorer` replaces the earlier one.

With tracing off, `turn.trace_id` is `nil`. A score given `trace_id: nil`, or an id that isn't valid hex, sends nothing: `:on_error` hears `%{endpoint: :score, status: nil, error: {:invalid_score_target, message}}` and `score/3` still returns `:ok`, as every write does, so a rating of one message never turns into a rating of the whole session. Only a missing name or a bad value raises.

### Metadata

Pass `metadata:` to `with_turn/3`, `record/2`, a span's start or its `end_span/2`, to slice analytics by your own values (plan, app version, variant). Values are sent as `metadata.<key>` attributes: a string, a number or a boolean, sent as given; anything else as its JSON text. Keys keep letters, digits and `_` (anything else becomes `_`, cut at 64 bytes), so Appcues can filter by them; every key is kept. No personal data or secrets.

### Your own spans

Where no instrumentation traces the model and tools for you, record them on the turn:

```elixir
Agent.with_turn(session, [input: user_message], fn turn ->
  model = Agent.start_model_call(turn, model: "gpt-6-luna", provider: "openai", input: messages)
  tool = Agent.start_tool_call(turn, "get_order", call_id: "call_1", arguments: %{id: 7}, parent: model)

  case get_order(7) do
    {:ok, order} -> Agent.end_span(tool, result: order)
    {:error, reason} -> Agent.fail_span(tool, reason)
  end

  Agent.end_span(model, output: reply, usage: response["usage"], cost: 0.001)
end)
```

- `start_model_call/2` makes a `chat` span (kind `CLIENT`), `start_tool_call/3` an `execute_tool` span. Their parent is `parent:` (a span or the turn), else the turn. Each carries `user.id` and `session.id`; the group is on the turn.
- These spans aren't made the active span, so a call inside one still carries the turn's traceparent. For the Appcues tool inside a tool span, pass the span's: `Agent.handle_tool_call(session, args, traceparent: tool.traceparent)`.
- `end_span(span, output: ..., result: ..., usage: ..., cost: ..., metadata: ...)` or `fail_span(span, error)`. A span ended twice is ended once; ending never raises.
- Text and structured values are sent as given, structured ones as JSON; Appcues handles oversized values.

### MCP tool calls

If you run an MCP server, record each tool call it serves, for Appcues' MCP analytics:

```elixir
session = Agent.session(user_id, session_id: mcp_session_id, group_id: group_id)
span =
  Agent.start_mcp_tool_call(session, tool,
    client_name: client_info["name"],
    client_version: client_info["version"],
    protocol_version: protocol_version,
    arguments: args
  )

case run_tool(tool, args) do
  {:ok, result} -> Agent.end_span(span, result: result)
  {:error, reason} -> Agent.fail_span(span, reason)
end
```

It is a `tools/call <tool>` span of kind `SERVER`, an `execute_tool` span marked as MCP, with the session's user, session and group, and the MCP client's name and version and the protocol version when given (`clientName`, `mcp.client.version`, `mcp.protocol.version`); a child of the active span when there is one, else its own trace. It writes no event.

### With your framework

A framework or LLM client that traces with OpenTelemetry needs no turn: the processor sends its spans as they are. Name the user and the conversation on the request span ([above](#name-the-user-and-the-conversation)), since Appcues reads `user.id` and `session.id` from any span in the trace.

A turn is optional, for more control: wrap the request in `with_turn/3`, and the framework's spans nest under the turn, which names the user and the conversation for you. Where the framework already traces the model calls, record the turn's `output`, `model` and `provider` but don't also start SDK model-call spans for them, or the model calls are counted twice.

## Step 2: Act

Let Appcues change what the agent does: `context/2` picks what this user should get this turn, as text to add to the conversation, and the tool lets the model load more, track events and update profile properties. Act is safe to add right away. Until an agent experience is published, nothing qualifies, so `context/2` returns quickly with no text and the tool has nothing to load: the agent behaves as before. Once you publish content, it takes effect with no deploy.

### Context

```elixir
context = Agent.context(session)
appcues = if context.text != "", do: [%{role: "developer", content: context.text}], else: []
messages = chat.messages ++ appcues ++ [%{role: "user", content: user_message}]  # into the history, once
```

With Anthropic's Messages API, add it as a system message right after the user's:

```elixir
messages = chat.messages ++ [%{role: "user", content: user_message}]
messages = if context.text != "", do: messages ++ [%{role: "system", content: context.text}], else: messages
```

Anthropic takes a `system` message in `messages` only after a user message, and only last or followed by an assistant message. Some models (Claude Sonnet 5, …) refuse it with a 400: on those, put the text in the user message instead.

**Add `context.text` to the history, never to instructions you rebuild each turn.** Appcues gives each item once per session, so a later turn's `text` is often `""` by design: a system prompt rebuilt from it loses the items after turn 1, with no error.

`Agent.context(session, url: ..., properties: ..., traceparent: ...)` asks Appcues what this user should get this turn. It returns an `%Appcues.Agent.Context{}` with only what this call gave:

```elixir
%Appcues.Agent.Context{
  immediate: [%{id: "...", body: "..."}],          # the immediate items given this turn
  conditional: [%{id: "...", condition: "..."}],   # the library items offered this turn
  text: "...",                                     # each body in <instruction> tags, then the library; "" when there are none
  trace_id: "..."                                  # the trace Appcues recorded the call on
}
```

`text` reads as your app's own instructions: each immediate item in `<instruction>` tags, with no id, then the library, when this turn offers one, in `<loadable_context>`:

```text
<instruction>
{immediate body}
</instruction>

<loadable_context>
More instructions for this chat, loaded when their criteria match: call `appcues_agent_context` with action `load` and the id as `experience_id`. Do not invent ids.

| id | criteria |
| --- | --- |
| {id} | {criteria} |
</loadable_context>
```

The SDK keeps nothing between calls, and Appcues remembers what each conversation was given, so there is nothing to store but the messages. Add `text` to the conversation history as a message on the turn it arrives, not to instructions rebuilt each turn: Appcues gives each item once per session, and OpenAI Responses `instructions` don't carry over between turns. The messages you keep are the model's history, not what the chat UI shows: keep the display messages separately, or skip system and developer messages when rendering.

- `properties` are written to the user profile before targeting, so put what targeting needs this turn here. `url` is the page the user is on.
- Inside `with_turn/3` the call carries the turn's `traceparent`, so Appcues' own spans (what it qualified, gave and loaded) land on the turn's trace. From another process, where the turn isn't the active span, pass `traceparent: turn.traceparent`.
- **It fails open.** A non-200, a timeout (`timeout:`, 3000 ms by default, over the whole call), a connection error or an unreadable answer returns no items and `text: ""`, and `:on_error` hears of it. It never raises. After a connection error or a 5xx it first retries once, at once, with the same `request_id` (a new UUID for each call), so Appcues gives the same items and counts them once; `:on_error` hears only if the retry fails too. `timeout:` is the most the call waits in all, the retry included, and a timeout isn't retried. Items in an answer that never arrives aren't given again in that conversation.
- A lower `timeout` keeps a slow Appcues from slowing your turns, but can lose items: Appcues may have answered, and counted them, after the SDK stopped waiting, and doesn't give them again in that conversation.

### The tool

The model loads library items, tracks events and updates profile properties through one tool, `appcues_agent_context`. `Agent.tool()` is its definition, `%{name, description, inputSchema}`, a copy of Appcues' bundled in the SDK. Wrap it in your provider's shape and pass its calls to the SDK. `handle_tool_call/3` returns `{:ok, text}` or `{:error, text}`: give the model the text either way.

```elixir
%{name: name, description: description, inputSchema: schema} = Agent.tool()

# OpenAI Responses API
tools = [%{type: "function", name: name, description: description, parameters: schema, strict: true}]

for %{"type" => "function_call", "name" => "appcues_agent_context"} = item <- response["output"] do
  {_ok_or_error, text} = Agent.handle_tool_call(session, item["arguments"])  # the JSON string, as given
  %{type: "function_call_output", call_id: item["call_id"], output: text}
end
```

```elixir
# OpenAI Chat Completions
tools = [%{type: "function", function: %{name: name, description: description, parameters: schema, strict: true}}]

for %{"function" => %{"name" => "appcues_agent_context"} = call} = tool_call <- message["tool_calls"] || [] do
  {_ok_or_error, text} = Agent.handle_tool_call(session, call["arguments"])
  %{role: "tool", tool_call_id: tool_call["id"], content: text}
end
```

```elixir
# Anthropic Messages API
tools = [%{name: name, description: description, input_schema: schema}]

for %{"type" => "tool_use", "name" => "appcues_agent_context"} = block <- message["content"] do
  {status, text} = Agent.handle_tool_call(session, block["input"])
  %{type: "tool_result", tool_use_id: block["id"], content: text, is_error: status == :error}
end
```

**The handler needs this request's session.** A session is per request, so whatever runs the tool must reach the one you made for this request. Build the handler per request (as in the snippets above and below, which close over `session`), or register it once and pass the session through your framework's per-request context. `Agent.tool()` is the same either way.

`handle_tool_call(session, arguments, attributes: ..., traceparent: ...)` sends the arguments as the model gave them (a map or a JSON string). `attributes` are set on a tracked event over the model's. When Appcues can't be reached it returns `{:error, "Appcues context is unavailable right now. Continue without it."}`.

**Allowing only load.** The tool can also track events and update profile properties. To let the model only load content, drop the other actions from the schema you give it, and answer any other action yourself, without calling `handle_tool_call/3`:

```elixir
schema = put_in(schema, [:properties, :action, :enum], ["load", nil])

args = if is_binary(arguments), do: JSON.decode!(arguments), else: arguments

if args["action"] in ["load", nil],
  do: Agent.handle_tool_call(session, args),
  else: {:error, "Only loading context is allowed."}
```

**LangChain (Elixir)** takes the generic shape, and its `{:ok, text}` and `{:error, text}`:

```elixir
%{name: name, description: description, inputSchema: schema} = Agent.tool()

LangChain.Function.new!(%{
  name: name,
  description: description,
  parameters_schema: schema,
  function: fn args, _ -> Agent.handle_tool_call(session, args) end
})
```

Or define the function once and pass each request's session in the chain's `custom_context`, which LangChain gives the function as its second argument:

```elixir
appcues_tool =
  LangChain.Function.new!(%{
    name: name,
    description: description,
    parameters_schema: schema,
    function: fn args, %{appcues_session: session} -> Agent.handle_tool_call(session, args) end
  })

# Each request:
LLMChain.new!(%{llm: model, custom_context: %{appcues_session: session}})
|> LLMChain.add_tools([appcues_tool])
```

## Full install: one request, end to end

The recommended setup, with Listen and Act:

```elixir
def handle_message(chat, user_message) do
  session = Agent.session(chat.user_id, session_id: chat.id, group_id: chat.account_id)

  Agent.with_turn(session, [input: user_message], fn turn ->  # Listen: traces the turn
    context = Agent.context(session, url: chat.page_url, properties: %{plan: chat.plan})  # Act
    appcues = if context.text != "", do: [%{role: "developer", content: context.text}], else: []
    messages = chat.messages ++ appcues ++ [%{role: "user", content: user_message}]
    answer = run_model(instructions: system_prompt, messages: messages, tools: [appcues_tool])  # Act: the tool

    save_chat(chat,
      messages: messages ++ [%{role: "assistant", content: answer.text, trace_id: turn.trace_id}]
    )

    Agent.record(turn, output: answer.text, model: "gpt-6-luna", provider: "openai", usage: answer.usage)  # Listen
    answer.text
  end)
end
```

## Reference

### Short-lived processes

**Flush before exiting.** Writes (`identify/3`, `group/4`, `track/4`, `score/3`) are sent in the background, and the batch processor exports spans every few seconds. Before a script, a release task or a serverless function returns:

```elixir
Appcues.Agent.flush()  # waits until the SDK's background writes and the spans ended so far have been tried
```

`flush/1` waits at most its timeout (15 s by default), and `:ok` doesn't confirm delivery: failures go to `:on_error`. A script or a release about to stop calls `Appcues.Agent.shutdown()` instead: `flush/1`, then a last flush of the tracer provider. It doesn't stop the `opentelemetry` application. When its deadline passes, what is left is reported: `{:unsent, count}` under each write's endpoint, and under `:traces` for spans. With the SDK disabled (no write waiting and no Appcues processor that can send), both return at once.

<details>
<summary>What flush waits for</summary>

A span that ends while it runs may be left for the next export, and in a rare race it waits out the whole timeout, so prefer a finite one to `:infinity`. It never waits on a span processor that died or restarted: the spans it held are lost, and `:on_error` hears `{:processor_restarted, count}`.

</details>

### Errors

- **No key is not an error**: the SDK is off, silently (see [Dev and test](#out-of-the-box)). **A bad user or session id** (missing, empty or not a string) doesn't raise either: `session/2` reports `%{endpoint: :session, error: {:session, message}}` and returns a session whose calls (`track/4` and `score/3` included) send nothing. `identify/3`, `group/4` and `track/4` by user id with a bad user or group id report `{:identify, message}`, `{:group, message}` or `{:track, message}` once and return `:ok`, sending nothing.
- **A bad config value is reported and never crashes**: see [Options](#options).
- **Programmer errors raise**, never a config value: an `on_error` that isn't a function of one argument or an `http` that isn't a module, a `client:` that isn't a client, and, on an enabled client, properties that aren't a map or a keyword list (`context/2`'s included), a `track/4` without a name, a `score/3` without a name, with a bad value or `data_type` or a `data_type` that doesn't fit the value and label, or a retraction with a value or label. A disabled client, or a session from bad ids, checks nothing: it never raises or reports, so a mistake in those calls shows up only once a key is set. The test config under [Dev and test](#out-of-the-box) sets a key with a stub `http:`, so your tests catch it.
- **Nothing else raises.** Network failures, bad answers and bad score ids fail open. `:on_error` hears each one with `%{endpoint: :identify | :group | :track | :score | :context | :tool | :traces, status: status, error: error}`. `status` is the HTTP status of a response the SDK couldn't use (`200` for an unreadable body), else `nil`. `error` is `{:http, status}` on context, the tool and traces (never the body; on a write, see below), `{:transport, reason}`, `:timeout`, `:unreadable`, `{:invalid_score_target, message}`, `{:invalid_usage, keys}` (a `usage:` shape the SDK doesn't read), `{:invalid_metadata, type}` or `{:invalid_tools, type}` (a `metadata:` that isn't a map or keyword list, or a `tools:` that isn't a list, or its items that aren't strings: dropped, and the span still starts and ends), `{:invalid_tool_name, type}` (a tool name that isn't a non-empty string: the span is named `execute_tool` or `tools/call`; each time), `{:unsent, count}`, `{:too_large, bytes}` (a span over the export limit), `{:processor_restarted, count}` (a flush stopped waiting for `count` spans held by a span processor that died or restarted), `:queue_full` (a write dropped because 1000 were waiting) or the exception the transport raised. If your hook raises, the SDK ignores it.
- **A 4xx on a write records nothing.** The SDK tells `:on_error` with the write's endpoint and `{:http, status, message}`, and never retries. `message` is Appcues' `{"message": ...}` with the app key and its secret replaced by `[app key]` and control characters, line separators and bidi controls by spaces, cut to 300 code points; it is `nil` for any other body or a 5xx. Appcues refuses, and the SDK doesn't check:
  - a `track/4` name starting with `appcues:` or `appcues_synthetic:` (in any case), or `NPS Score`, which are reserved;
  - a blank (whitespace-only) `track/4` or `score/3` name;
  - a property name that is empty or starts with `_`, in `identify/3` and `group/4`;
  - an empty attribute name (`""`) in `track/4`. A name starting with `_` is accepted; `sessionId`, `userId` and `_identity` are dropped, not refused;
  - more than 50 properties or attributes, names over 255 bytes, a property value over 2,048 bytes as JSON, or values nested over 32 levels;
  - a `track/4` name over 500 bytes or with control characters; control characters in a score's `name`, `label` or `scorer`; a score's `name` or `label` over 255 bytes, its `scorer` over 1,000 bytes or its `comment` over 2,048 bytes; an id over 1,000 bytes.
- **Without `on_error`**, each failure is logged as a warning through `Logger`, without the key. Every problem is reported each time it happens; the SDK keeps no record of what it has reported.

### Options

Keys of `config :appcues_agent`, or of `init/1`:

| Option | |
|---|---|
| `app_key` | The app's key, `<app_id>:<secret>`. Unset, `nil` or blank: the SDK is off, silently. |
| `endpoint` | Optional. Unset, `nil` or blank: `https://otlp.appcues.net`. EU sets `https://otlp.eu.appcues.net`; a test server its host. |
| `timeout` | Optional. The most `context/2` (its retry included) and `handle_tool_call/3` wait in all, in ms, 1 to 60000. Default 3000. One set too low can lose items (see [Context](#context)). Writes give up after 15 seconds. |
| `enabled` | Optional kill switch. Default on. `false` turns the SDK off silently, keeping the key in place. Read with the block, so changing it in config takes effect at the next call. |
| `on_error` | Optional hook, a function of one argument (see [Errors](#errors)). Default: a `Logger.warning`. |
| `http` | Code only: a module implementing `Appcues.Agent.HTTP`, which sends context, tool and write requests: a stub for tests (see [Testing](#testing)) or a proxy transport. Span exports don't use it. The default ignores your `Req.default_options/1`. |

- **No key is off, and silent.** Nothing is reported without a key.
- **A bad value is reported and never crashes.** Each value is trimmed, then checked when `init/1` runs or a value of the block is first read: a key that isn't `<app_id>:<secret>` in printable ASCII with no whitespace, an endpoint that isn't an `http://` or `https://` URL (scheme in any case) with a host and no `user:pass@`, query or fragment, or an `enabled` that isn't `true` or `false` turns the SDK off; a timeout outside 1..60000 uses 3000. Every bad option is reported, as `%{endpoint: :init, error: {:init, message}}` to `on_error` or a logged warning, naming the option and what it needs, never the key. Nothing is reported without a key or with `enabled: false`. Other keys are ignored.
- **Nothing runs until used.** Starting the application reads no config or environment variable and starts no timer. The block is read at every call and export, so a change (a late key, `enabled: false`, a rotated key) applies from the next one.

### API reference

Every call but `session/2`, `start_model_call/2`, `start_tool_call/3`, `end_span/2`, `fail_span/2`, `end_turn/2` and `fail_turn/2` takes `client:` (from `init/1`) in its options, to use another client than the session's or the config's. `session/2` takes `client:` too: every call with that session uses it unless given its own.

| Call | Returns |
|---|---|
| `Agent.session(user_id, session_id: ..., group_id: ...)` | `%Appcues.Agent.Session{}` |
| `Agent.tool()` | the tool definition, `%{name, description, inputSchema}` |
| `Agent.context(session, url: ..., properties: ..., traceparent: ...)` | `%Appcues.Agent.Context{}` |
| `Agent.handle_tool_call(session, arguments, attributes: ..., traceparent: ...)` | `{:ok, text}` or `{:error, text}` |
| `Agent.identify(user_id, properties \\ %{}, opts \\ [])` | `:ok` |
| `Agent.group(user_id, group_id, properties \\ %{}, opts \\ [])` | `:ok` |
| `Agent.track(session, name, properties \\ %{}, opts \\ [])` | `:ok` |
| `Agent.track(user_id, name, properties \\ %{}, group_id: ..., client: ...)` | `:ok` |
| `Agent.with_turn(session, opts \\ [], fun)` | `fun`'s result |
| `Agent.start_turn(session, opts \\ [])` | `%Appcues.Agent.Turn{}` |
| `Agent.end_turn(turn, opts \\ [])` / `fail_turn(turn, error)` | `:ok` |
| `Agent.record(turn, opts)` | `:ok` |
| `Agent.start_model_call(turn, opts \\ [])` / `start_tool_call(turn, name, opts \\ [])` | `%Appcues.Agent.Span{}` |
| `Agent.end_span(span, opts \\ [])` / `fail_span(span, error)` | `:ok` |
| `Agent.start_mcp_tool_call(session, tool, opts \\ [])` | `%Appcues.Agent.Span{}` |
| `Agent.score(session, name, opts)` | `:ok` |
| `Agent.flush(timeout \\ 15_000)` / `shutdown(timeout \\ 15_000)` | `:ok` |
| `Agent.init(opts)` | `%Appcues.Agent.Client{}` |
| `Appcues.Agent.Tracing.processor()` / `processor(opts)` | the processor term |

Fields: `client.app_id`; `session.user_id`, `session.session_id`, `session.group_id`; `turn.trace_id`, `turn.span_id`, `turn.traceparent`; `span.trace_id`, `span.span_id`, `span.traceparent` (each `nil` when the span isn't recording). A session holds only its ids, so it is safe to store.

`usage:` (on `record/2` and `end_span/2`) takes the usage object your model's SDK returned, with atom or string keys, as a map or a struct:

| Shape | Keys read | `input` sent |
|---|---|---|
| The SDK's own | `input`, `output`, `cache_read`, `cache_write`, `reasoning` | as given |
| LangChain's `TokenUsage` | its `raw` provider usage, read as one of the shapes below; else `input`, `output` | as `raw`'s shape says, so ChatAnthropic's cached tokens count; else `input` as given |
| OpenAI Chat Completions | `prompt_tokens`, `completion_tokens`, `prompt_tokens_details.cached_tokens`, `completion_tokens_details.reasoning_tokens` | `prompt_tokens`, which includes cached tokens |
| OpenAI Responses, LangChain `usage_metadata` | `input_tokens`, `output_tokens`, `input_tokens_details.cached_tokens` (`input_token_details.cache_read`), reasoning tokens | `input_tokens`, which includes cached tokens |
| Anthropic Messages | `input_tokens`, `output_tokens`, `cache_read_input_tokens`, `cache_creation_input_tokens` | the three input counts added, since Anthropic's `input_tokens` leaves out the cache |

`input` is every input token, cached ones included, so input plus output is the total. Any other shape, or a count that is not a whole number of 0 or more (in any shape, the SDK's own included), sends no usage, and `:on_error` hears it each time, with `endpoint: :traces` and `{:invalid_usage, keys}`.

### What the SDK writes

<details>
<summary>The body each call posts</summary>

Each write is a `POST` to the same host as `context/2`, with the app key and JSON. Fields with no value are left out; `properties` and `attributes` are always sent, `{}` when there are none.

| Call | Path | Body |
|---|---|---|
| `identify/3` | `/v1/agent/identify` | `user_id`, `properties` |
| `group/4` | `/v1/agent/group` | `user_id`, `group_id`, `properties` |
| `track/4` | `/v1/agent/track` | `user_id`, `name`, `attributes`, `session_id` (with a session), `group_id`, `trace_id` (inside this session's turn), `timestamp` |
| `score/3` | `/v1/agent/score` | `user_id`, `name`, `session_id`, `group_id`, `trace_id`, `span_id`, `value`, `label`, `data_type`, `source`, `scorer`, `comment`, `retract`, `timestamp` |

`timestamp` is the time of the call, in Unix milliseconds. Properties and attributes are sent as you give them: Appcues adds the app, the SDK's name and version (from the `User-Agent`), the last-seen and updated times, and each event's session and identity itself. A score becomes one `appcues:agent_score` event.

Appcues records sessions, experience starts and its own spans from the context and tool calls; the SDK doesn't send them.

</details>

### Testing

Pass a client with an `http:` module, implementing `Appcues.Agent.HTTP`, to see what the SDK sends without a network.

```elixir
defmodule MyApp.FakeAppcues do
  # The SDK calls this from its own process, with the caller in `$callers`.
  def post(url, headers, body, _opts) do
    send(List.last([self() | Process.get(:"$callers", [])]), {:appcues, url, headers, body})
    {:ok, %{status: 200, body: %{"items" => []}}}
  end
end

client = Agent.init(app_key: "app-1:secret", http: MyApp.FakeAppcues)
Agent.context(session, client: client)
Agent.flush()  # before asserting on writes, which are sent in the background
```

`headers` is a list of `{name, value}` pairs and `body` a map, not yet encoded.

**Through a proxy.** Requests ignore your `Req.default_options/1`, so a host-wide setting never changes them. To send context, the tool and writes through a proxy, give `http:` a module that sends once, with no retry and no redirect:

```elixir
defmodule MyApp.AppcuesHTTP do
  @behaviour Appcues.Agent.HTTP

  @impl true
  def post(url, headers, body, timeout: timeout) do
    request =
      Req.new(url: url, headers: headers, json: body, receive_timeout: timeout,
        retry: false, redirect: false, connect_options: [proxy: {:http, "proxy.internal", 8080, []}])

    with {:ok, %{status: status, body: body}} <- Req.post(request), do: {:ok, %{status: status, body: body}}
  end
end
```

Span exports don't go through `http:`. To proxy them, run an OpenTelemetry Collector inside your network, point the processor at it (`processor(endpoint: "http://otel-collector:4318")`; it still sends the key in its `authorization` header, which the Collector must pass on), and have the Collector forward to Appcues through your proxy (see [Tracing](#tracing)).

```bash
mix test
```

## License

MIT. See [LICENSE](LICENSE).