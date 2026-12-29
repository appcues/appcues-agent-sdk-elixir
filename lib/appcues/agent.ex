defmodule Appcues.Agent do
  @moduledoc """
  Appcues agent SDK for a chat agent you own: Listen sends its conversations to Appcues' analytics,
  and Act lets Appcues change what it does. Configure it once with `config :appcues_agent` (see
  `init/1` for the keys). Each request makes a session with `session/2`, which does no I/O.

  Listen: `with_turn/3` (or `start_turn/2` and `end_turn/2`) runs each turn in an `invoke_agent`
  span; spans go to Appcues through
  OpenTelemetry (see `Appcues.Agent.Tracing`). Act: each turn, `context/2` gets Appcues' context
  and `handle_tool_call/3` runs the model's calls to the `appcues_agent_context` tool (`tool/0`).

  Every function reads its client from `config :appcues_agent`. Pass `client:` to use another:
  a config block's `{app, key}`, for a second agent app, or a struct from `init/1`, for a test.

  With no app key, a bad value or `enabled: false`, the client is off: turns run your function,
  context is empty, the tool is unavailable and writes do nothing, sending nothing (see
  `init/1`). Nothing runs until the SDK is used.

  No config value raises. Only programming errors do: an `:on_error`, `:http` or `client:` of
  the wrong type, a `track/4` or `score/3` without a name, a `score/3` with a bad value.

  ## What `:on_error` hears

  `%{endpoint: endpoint, status: status, error: error}` (`t:failure/0`): `status` is the HTTP
  status of an answer the SDK couldn't use, else `nil`. The `error`, by endpoint:

    * every request (`:context`, `:tool`, `:identify`, `:group`, `:track`, `:score`):
      `:timeout`, `{:transport, reason}`, `{:exit, reason}`, an exception struct (your `:http`
      module raised), `:not_started` (the SDK's application isn't running)
    * `:context`, `:tool`: `{:http, status}` for a non-200 (the body is never reported),
      `:unreadable` for a 200 the SDK couldn't read
    * writes (`:identify`, `:group`, `:track`, `:score`): `{:http, status, message}` for a
      non-2xx, with Appcues' message (the key scrubbed, cut to 300 characters) or `nil`;
      `:queue_full`; `{:unsent, count}` when `shutdown/1`'s deadline passes;
      `{endpoint, message}` for a bad user or group id (`{:identify, _}`, `{:group, _}`,
      `{:track, _}`)
    * `:score`: `{:invalid_score_target, message}` for a bad `trace_id:` or `span_id:`
    * `:session`: `{:session, message}` for a bad user or session id, and for a `group_id:`
      that isn't a string (dropped; the session still works)
    * `:init`: `{:init, message}` for each bad config value, when a client is built (for a
      config block, when a value of it is first read; see `init/1`)
    * `:traces`: `{:invalid_usage, keys}`, `{:invalid_metadata, type}`, `{:invalid_tools, type}`
      and `{:invalid_tool_name, type}`; `{:unsent, count}` when
      `shutdown/1`'s deadline passes; and the processor's, in `Appcues.Agent.Tracing`: an
      export's `{:http, status}`, `{:transport, reason}`, `:timeout`,
      `{:too_large, bytes}`, `{:exception, module}`, `{:processor_restarted, count}`,
      and `{:traces, reason}` for a `should_export_span` that failed. Network failures, bad
  answers and bad score ids fail open and go to `:on_error` (or a logged warning when there is
  none).
  """

  require Logger

  alias Appcues.Agent.{Client, Context, HTTP, Session, Span, Tool, Tracing, Turn, Usage, Writes}

  @default_host "https://otlp.appcues.net"
  @score_sources ["user", "api", "llm_judge", "human_review"]
  @default_timeout 3_000
  @write_timeout 15_000
  @context_path "/v1/agent/context"
  @tool_path "/v1/agent/tools/appcues_agent_context"
  @sdk_name "appcues-agent-elixir"
  @sdk_version Mix.Project.config()[:version]
  @user_agent "#{@sdk_name}/#{@sdk_version}"
  @options [:app_key, :endpoint, :timeout, :on_error, :http, :enabled]
  # The active turn's user, session and trace id, in its OpenTelemetry context.
  @turn {__MODULE__, :turn}

  @typedoc """
  What `:on_error` hears: the endpoint, the HTTP status of a response the SDK couldn't use (else
  `nil`), and the error.
  """
  @type failure :: %{
          endpoint:
            :identify | :group | :track | :score | :context | :tool | :traces | :session | :init,
          status: pos_integer() | nil,
          error: term()
        }

  @doc """
  A client for one agent app, from these options. Every other function reads its client from
  `config :appcues_agent`, which takes the same keys, or the block named by `client: {app, key}`;
  use `init/1` for a test, and pass the result as `client:`.

    * `:app_key` - the agent app's key, `<app_id>:<secret>`. Keep it on your server. Unset,
      `nil` or blank: the client is off, silently.
    * `:endpoint` - optional. Unset, `nil` or blank: `https://otlp.appcues.net`. EU accounts set
      `https://otlp.eu.appcues.net`; or another host, such as a local test server.
    * `:timeout` - optional. The most `context/2` (its retry included) and `handle_tool_call/3`
      wait in all, in milliseconds, 1 to 60000 (default 3000). One set too low can lose items:
      Appcues may have answered, and counted them, after the SDK stopped waiting.
    * `:enabled` - optional kill switch, default on. `false` turns the client off silently,
      with the key left in place.
    * `:on_error` - optional, a function of one argument, called with a `t:failure/0`. If it
      raises, the SDK ignores it. Without it, each failure is logged as a warning.
    * `:http` - code only: a module implementing `Appcues.Agent.HTTP`, which sends context, tool
      and write requests: a stub for tests, or one that sends through a proxy. Default: Req,
      without the host's `Req.default_options/1`.

  The values are checked here, after trimming whitespace around them (for a block, when a value
  of it is first read: a block is read at each call and export, and its client is kept for each
  value). A key that isn't `<app_id>:<secret>` in printable ASCII with no whitespace, an endpoint
  that isn't an `http://` or `https://` URL (scheme in any case) with a host and no `user:pass@`,
  query or fragment, or an `:enabled` that isn't `true`, `false` or `nil` turns the client off; a
  timeout outside 1..60000 uses the default. Every problem is reported, as `{:init, message}` to
  `:on_error` or a logged warning, naming the option and what it needs and never quoting the key.
  Without a key, or with `enabled: false`, nothing is reported. No value raises; an `:on_error` that isn't a function of one argument, or an
  `:http` that isn't a module, does. Other keys are ignored.

  A disabled client sends nothing and makes no span: `with_turn/3` runs its function and returns
  its result, `start_turn/2` returns a turn whose end and fail do nothing, `context/2` returns no
  items and `text: ""`, `handle_tool_call/3` returns the unavailable result, and the writes
  return `:ok`.
  """
  @spec init(keyword()) :: Client.t()
  def init(opts) when is_list(opts) do
    {client, problems} = check(opts)
    tell(client.on_error, problems)
    client
  end

  # The client from these options, and what is wrong with them, to be reported by the caller.
  defp check(opts) do
    on_error = Keyword.get(opts, :on_error)
    http = Keyword.get(opts, :http) || HTTP

    unless on_error == nil or is_function(on_error, 1),
      do: raise(ArgumentError, "on_error must be a function of one argument")

    unless is_atom(http), do: raise(ArgumentError, "http must be a module")

    key = trim(Keyword.get(opts, :app_key))
    enabled = Keyword.get(opts, :enabled)
    {host, endpoint_ok?} = host(trim(Keyword.get(opts, :endpoint)))
    {timeout, timeout_ok?} = timeout(Keyword.get(opts, :timeout))
    key_ok? = is_binary(key) and key =~ ~r/\A[\x21-\x39\x3b-\x7e]+:[\x21-\x7e]+\z/

    off = %Client{
      app_key: nil,
      app_id: nil,
      host: nil,
      http: http,
      timeout: @default_timeout,
      on_error: on_error,
      enabled: false
    }

    # No key, or the kill switch: off, and nothing is reported.
    if key in [nil, ""] or enabled == false do
      {off, []}
    else
      problems =
        for {false, problem} <- [
              {enabled in [nil, true], "Appcues agent SDK is off: enabled must be true or false"},
              {key_ok?,
               "Appcues agent SDK is off: app_key must be <app_id>:<secret>, with no whitespace"},
              # Never quoted, and a URL with a password is refused, so no report can carry it.
              {endpoint_ok?,
               "Appcues agent SDK is off: endpoint must be an http:// or https:// URL with a " <>
                 "host, and no user:pass@, query or fragment"},
              {timeout_ok?,
               "Appcues agent SDK: timeout must be an integer of milliseconds from 1 to 60000; " <>
                 "#{@default_timeout} is used"}
            ],
            do: problem

      if enabled in [nil, true] and key_ok? and endpoint_ok? do
        {%{
           off
           | enabled: true,
             app_key: key,
             app_id: key |> String.split(":", parts: 2) |> hd(),
             host: host,
             timeout: timeout
         }, problems}
      else
        {off, problems}
      end
    end
  end

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value

  # Blank is checked before any normalization, so `"/"` is a bad endpoint, not a blank one.
  defp host(endpoint) when endpoint in [nil, ""], do: {@default_host, true}

  # A base URL: http(s), a host, an optional path; no `user:pass@`, query or fragment.
  defp host(endpoint) when is_binary(endpoint) do
    if endpoint =~ ~r/\Ahttps?:\/\/[^\/?#@\s]+(\/[^?#\s]*)?\z/i do
      [scheme, rest] = String.split(endpoint, "://", parts: 2)
      {String.downcase(scheme) <> "://" <> String.trim_trailing(rest, "/"), true}
    else
      {nil, false}
    end
  end

  defp host(_endpoint), do: {nil, false}

  defp timeout(nil), do: {@default_timeout, true}
  defp timeout(timeout) when timeout in 1..60_000//1, do: {timeout, true}
  defp timeout(_timeout), do: {@default_timeout, false}

  defp tell(on_error, problems) when is_list(problems),
    do: Enum.each(problems, &tell(on_error, &1))

  defp tell(nil, message), do: Logger.warning(message)
  defp tell(on_error, message), do: report(on_error, :init, {:init, message})

  # A client that sends nothing: no key is kept.
  defp disabled(%Client{} = client), do: %{client | enabled: false, app_key: nil, app_id: nil}

  # `client:` when given, else the session's bound client, else the one from config. A session
  # from bad ids sends nothing, whatever the client.
  defp client!(opts, %Session{disabled: true}), do: disabled(client!(opts))

  defp client!(opts, %Session{client: bound}) do
    if Keyword.get(opts, :client) == nil and bound != nil,
      do: client!(client: bound),
      else: client!(opts)
  end

  # The client of a block, `config :appcues_agent` or another app's `{app, key}`, read when it is
  # used, so a key put after boot (from a secrets store) is picked up. It is built, and checked,
  # once for each value of the block (its keys in any order), so its calls and its processors
  # share one client and one report.
  @doc false
  @spec block_client(:appcues_agent | {atom(), atom()}) :: Client.t()
  def block_client(source) do
    values = source |> block() |> Keyword.take(@options) |> Map.new()

    case :persistent_term.get({__MODULE__, :block, source}, nil) do
      {^values, client} ->
        client

      _ ->
        {client, problems} = check(Map.to_list(values))
        :persistent_term.put({__MODULE__, :block, source}, {values, client})
        tell(client.on_error, problems)
        client
    end
  end

  defp block(:appcues_agent), do: Application.get_all_env(:appcues_agent)
  defp block({app, key}), do: Application.get_env(app, key) || []

  # `client:` when given, a client or a block's `{app, key}`, else the client from config.
  defp client!(opts) do
    case Keyword.get(opts, :client) do
      %Client{} = client ->
        client

      nil ->
        block_client(:appcues_agent)

      {app, key} = source when is_atom(app) and is_atom(key) ->
        block_client(source)

      other ->
        # The type only: the value could be anything, a key included.
        raise ArgumentError,
              "client must be a client from Appcues.Agent.init/1 or a config block's " <>
                "{app, key}, got #{type_name(other)}"
    end
  end

  defp type_name(%module{}), do: "%#{inspect(module)}{}"
  defp type_name(value) when is_map(value), do: "a map"
  defp type_name(value) when is_list(value), do: "a list"
  defp type_name(value) when is_binary(value), do: "a string"
  defp type_name(value) when is_atom(value), do: "an atom"
  defp type_name(_value), do: "another term"

  @doc """
  The `appcues_agent_context` tool definition, `%{name, description, inputSchema}`: wrap it in
  your provider's shape (see the README).
  """
  @spec tool() :: Tool.definition()
  def tool, do: Tool.definition()

  @doc """
  Wait until every write (`identify/3`, `group/4`, `track/4`, `score/3`) started so far has
  been tried, then flush the tracer
  provider's processors and wait until the Appcues processor (`Appcues.Agent.Tracing`) has tried
  to send every span ended so far: at most `timeout` milliseconds in all. Call it before a
  short-lived process (a script, a release task) exits.

  `:ok` doesn't confirm delivery: a failed write or export counts as done (`:on_error` hears
  it), and at the deadline it returns with whatever is still pending. A span that ends while
  flush runs may be left for the next export. Rarely, a span ending just as an export finishes
  is dropped by OpenTelemetry's batch processor; flush then waits until its deadline, so
  `:infinity` can wait forever. Prefer a finite timeout.

  With no write waiting and no Appcues processor that can send (a disabled SDK), it returns at
  once, without flushing the provider.
  """
  @spec flush(timeout()) :: :ok
  def flush(timeout \\ @write_timeout) do
    _unsent = flush_until(deadline(timeout))
    :ok
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: now() + timeout

  # Nothing to wait for when no write is waiting and no Appcues processor can send: a disabled
  # SDK returns at once, without flushing the provider. The writes and spans still unsent at the
  # deadline.
  defp flush_until(deadline) do
    writes = Writes.await(deadline)

    spans =
      if Tracing.sending?() do
        provider_flush(deadline)
        Tracing.await(deadline)
      else
        []
      end

    {if(writes == :timeout, do: Writes.unsent(), else: []), spans}
  end

  # The writes and spans the deadline left unsent, reported as one count per hook and endpoint.
  defp report_unsent({writes, spans}) do
    for {{endpoint, on_error}, tags} <- Enum.group_by(writes, & &1),
        do: report(on_error, endpoint, {:unsent, length(tags)})

    for {on_error, count} <- spans, do: report(on_error, :traces, {:unsent, count})
    :ok
  end

  # The tracer provider waits for its processors before it answers, so the call gets only the
  # time left, from a process of its own that is killed when that runs out.
  # `:otel_tracer_provider` is in `opentelemetry_api`, which answers `:ok` without the SDK; the
  # check is for a release that leaves even that out.
  defp provider_flush(deadline) do
    if Code.ensure_loaded?(:otel_tracer_provider),
      do: run_provider_flush(deadline),
      else: :ok
  end

  defp run_provider_flush(deadline) do
    {pid, ref} = spawn_monitor(fn -> :otel_tracer_provider.force_flush() end)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      remaining(deadline) ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        :ok
    end
  end

  @doc """
  For a script or a release about to stop: it waits for `with_turn/3` calls still running in
  other processes, so their turns are sent, then `flush/1`, then a last flush of the tracer
  provider's processors, all within `timeout`, with `flush/1`'s caveats. It doesn't stop the
  `opentelemetry` application.

  What the deadline leaves unsent is reported: `{:unsent, count}` under each write's endpoint to
  its client's `:on_error`, and under `:traces` to each Appcues processor's.
  """
  @spec shutdown(timeout()) :: :ok
  def shutdown(timeout \\ @write_timeout) do
    deadline = deadline(timeout)
    # A `with_turn/3` still running in another process (its model call in flight) ends its turn
    # when it returns: wait for it, so the turn is sent too.
    wait_for_turns(deadline)
    unsent = flush_until(deadline)
    if Tracing.sending?(), do: provider_flush(deadline)
    report_unsent(unsent)
  end

  defp wait_for_turns(deadline) do
    if Tracing.Kept.running(self()) > 0 and remaining(deadline) != 0 do
      Process.sleep(min(10, remaining(deadline)))
      wait_for_turns(deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - now(), 0)

  @doc """
  A session for one user's conversation. It does no I/O: make one on every request, from the ids
  you store with the conversation.

  Options: `:session_id`, your conversation's id (required: a new one each request would split
  the conversation), `:group_id`, the user's group (account), if any, and `:client`, a client
  from `init/1` or a config block's `{app, key}` (`config :my_app, :appcues, app_key: ...`) that
  every call with this session uses unless it is given its own `client:` (without one, they use
  `config :appcues_agent`). A block is read, and checked, as `config :appcues_agent` is: when it
  is used, once for each value. A `:client` of another type raises `ArgumentError`.

  A user id or session id that is missing, empty or not a string doesn't raise: it is reported to
  `:on_error` (or logged) as `%{endpoint: :session, error: {:session, message}}`, and the
  session it returns is disabled: its calls send nothing, as with a disabled client (`init/1`).
  A `:group_id` that isn't a string is dropped and reported the same way; the
  session still works, with no group.
  """
  @spec session(String.t() | nil, keyword()) :: Session.t()
  def session(user_id, opts) when is_list(opts) do
    session_id = Keyword.get(opts, :session_id)

    # A block is kept as its `{app, key}` and read at each call, so a session held open sees a
    # changed key or `enabled: false` at its next call.
    client =
      case Keyword.get(opts, :client) do
        nil -> nil
        %Client{} = client -> client
        {app, key} = block when is_atom(app) and is_atom(key) -> block
        other -> client!(client: other)
      end

    session = %Session{
      user_id: user_id,
      session_id: session_id,
      group_id: present(opts[:group_id]),
      client: client
    }

    # Runtime data, not a code bug: an anonymous visitor's missing id mustn't fail the request.
    cond do
      not (is_binary(user_id) and user_id != "") ->
        bad_session(session, "user_id must be a non-empty string")

      not (is_binary(session_id) and session_id != "") ->
        bad_session(session, "session_id must be a non-empty string")

      true ->
        bad_group(session, opts[:group_id])
    end
  end

  # A group id that isn't a string is dropped, and reported: the session still
  # works. A disabled client reports nothing.
  defp bad_group(session, group_id) when is_nil(group_id) or is_binary(group_id), do: session

  defp bad_group(%Session{client: client} = session, group_id) do
    with %Client{enabled: true} = client <- client!(client: client) do
      message = "group_id must be a string, got #{type_name(group_id)}: the session has no group"
      report(client.on_error, :session, {:session, message})
    end

    session
  end

  # Neither id is reported: only what is wrong with it. A disabled client reports nothing.
  defp bad_session(%Session{client: client} = session, message) do
    case client!(client: client) do
      %Client{enabled: false} -> :ok
      %Client{on_error: on_error} -> report(on_error, :session, {:session, message})
    end

    %{session | user_id: nil, session_id: nil, disabled: true}
  end

  @doc """
  Write the user's profile properties, when your app decides (a login, a new chat). Properties
  for targeting this turn go on `context/2` instead, which writes them before it qualifies.

  It sends in the background and returns `:ok`; `flush/1` waits for it. Options: `:client`.
  A missing, empty or non-string user id sends nothing: it is reported to `:on_error` (or logged)
  as `{:identify, message}`, and the call returns `:ok`.
  """
  @spec identify(String.t() | nil, map() | keyword(), keyword()) :: :ok
  def identify(user_id, properties \\ %{}, opts \\ []) when is_list(opts) do
    client = client!(opts)

    if client.enabled and valid_ids?(client, :identify, user_id: user_id),
      do:
        write(client, :identify, %{"user_id" => user_id, "properties" => properties(properties)}),
      else: :ok
  end

  @doc """
  Write a group's (account's) properties and put the user in it. Pass the group on `session/2`
  too, so turns and events carry it.

  It sends in the background and returns `:ok`; `flush/1` waits for it. Options: `:client`.
  A missing, empty or non-string user id or group id sends nothing: it is reported to
  `:on_error` (or logged) as `{:group, message}`, and the call returns `:ok`.
  """
  @spec group(String.t() | nil, String.t() | nil, map() | keyword(), keyword()) :: :ok
  def group(user_id, group_id, properties \\ %{}, opts \\ []) when is_list(opts) do
    client = client!(opts)

    if client.enabled and valid_ids?(client, :group, user_id: user_id, group_id: group_id) do
      write(client, :group, %{
        "user_id" => user_id,
        "group_id" => group_id,
        "properties" => properties(properties)
      })
    else
      :ok
    end
  end

  # Ids are runtime data (an anonymous visitor's missing id), so a bad one is reported, by
  # name only, and the write is skipped; it never raises.
  defp valid_ids?(client, endpoint, ids) do
    case Enum.find(ids, fn {_name, id} -> not (is_binary(id) and id != "") end) do
      nil ->
        true

      {name, _id} ->
        report(client.on_error, endpoint, {endpoint, "#{name} must be a non-empty string"})
        false
    end
  end

  @doc """
  Track a custom event, at the time of the call. It sends in the background and returns `:ok`;
  `flush/1` waits for it.

  Given a session, the event is in that conversation: it carries the session id and group, and,
  inside this session's turn (`with_turn/3`) for the same client's app, the turn's trace id.
  Options: `:turn`, a turn whose trace id it carries instead, such as one from `start_turn/2`,
  sent as it is. `:client`.

  Given a user id, the event is outside any conversation (a billing webhook, a background job): it
  carries no session or trace id. Options: `:group_id`, the user's group, and `:client`. A
  missing, empty or non-string user id or group id sends nothing: it is reported to `:on_error`
  (or logged) as `{:track, message}`, and the call returns `:ok`.
  """
  @spec track(Session.t() | String.t() | nil, String.t(), map() | keyword(), keyword()) :: :ok
  def track(session_or_user_id, name, properties \\ %{}, opts \\ [])

  def track(%Session{} = session, name, properties, opts) when is_list(opts) do
    case client!(opts, session) do
      %Client{enabled: false} -> :ok
      client -> send_track(client, session, event_name!(name), properties, opts)
    end
  end

  # An event outside a conversation: no session, turn or trace id.
  def track(user_id, name, properties, opts) when is_list(opts) do
    client = client!(opts)
    if client.enabled, do: event_name!(name)
    group_id = Keyword.get(opts, :group_id)
    ids = if group_id == nil, do: [user_id: user_id], else: [user_id: user_id, group_id: group_id]

    if client.enabled and valid_ids?(client, :track, ids) do
      write(client, :track, %{
        "user_id" => user_id,
        "name" => name,
        "group_id" => group_id,
        "attributes" => properties(properties),
        "timestamp" => System.system_time(:millisecond)
      })
    else
      :ok
    end
  end

  defp send_track(client, session, name, properties, opts) do
    case opts[:turn] do
      nil ->
        :ok

      %Turn{} ->
        :ok

      other ->
        # The type only, as for `client:`: the value could be anything, a key included.
        raise ArgumentError,
              "turn: must be a turn from with_turn/3 or start_turn/2, got #{type_name(other)}"
    end

    write(
      client,
      :track,
      session
      |> session_body(name)
      |> Map.merge(%{
        "attributes" => properties(properties),
        "trace_id" => turn_trace_id(client, session, opts[:turn])
      })
    )
  end

  # The trace id of the turn given, as given: passing it is explicit. Else the active turn's, when
  # it is this app's and this session's, else nil: another app's turn with the same user and
  # session ids is not this one.
  defp turn_trace_id(_client, _session, %Turn{trace_id: trace_id}), do: trace_id

  defp turn_trace_id(
         %Client{app_id: app_id},
         %Session{user_id: user_id, session_id: session_id},
         nil
       ) do
    case :otel_ctx.get_value(@turn, nil) do
      {^app_id, ^user_id, ^session_id, trace_id} -> trace_id
      _ -> nil
    end
  end

  @doc """
  Appcues' context for this turn: the items this call gave, and `text` to add to the
  conversation as a message on this turn. Call it at the start of each turn, inside
  `with_turn/3` when you trace.

  Options: `:url`, the page the user is on. `:properties`, written to the user's profile
  before targeting. `:traceparent`, a W3C traceparent (default: the active span's, the turn's
  inside `with_turn/3`). `:client`.

  It raises only for `:properties` that aren't a map. When Appcues can't be reached, after one
  retry of a connection error or a 5xx, or answers badly, it returns no items and `text: ""`,
  and tells `:on_error`. It waits at most the client's `:timeout` in all.
  """
  @spec context(Session.t(), keyword()) :: Context.t()
  def context(%Session{} = session, opts \\ []) when is_list(opts) do
    client = client!(opts, session)

    if client.enabled,
      do: fetch_context(client, session, opts),
      else: %Context{}
  end

  defp fetch_context(client, session, opts) do
    # A programmer error, so it raises, as for `identify/3`.
    opts =
      case opts[:properties] do
        nil ->
          opts

        properties ->
          Keyword.put(opts, :properties, properties!(properties, "context properties"))
      end

    traceparent = present(opts[:traceparent]) || active_traceparent()
    trace_id = traceparent_trace_id(traceparent)
    body = context_body(session, opts, traceparent)

    call = fn ->
      with {:ok, response} <- post_context(client, body),
           do: Context.read(response, trace_id)
    end

    case with({:ok, called} <- within(client.timeout, call), do: called) do
      {:ok, context} ->
        context

      {:error, reason} ->
        report(client.on_error, :context, without_body(reason))
        %Context{trace_id: trace_id}
    end
  end

  # The context request, sent once more, at once, after a connection error or a 5xx: the same
  # body, so the same `request_id`, and Appcues gives what the first try was given and counts it
  # once. The timeout is for both tries: the retry has what is left of it, and a timeout isn't
  # retried.
  defp post_context(client, body) do
    deadline = deadline(client.timeout)

    with {:error, reason} = error <- post(client, @context_path, body) do
      left = deadline - now()

      if left > 0 and lost?(reason),
        do: post(%{client | timeout: left}, @context_path, body),
        else: error
    end
  end

  defp lost?({:http, status}), do: status >= 500

  defp lost?({:transport, reason}),
    do: not match?(:timeout, reason) and not match?(%{reason: :timeout}, reason)

  defp lost?(_reason), do: false

  defp context_body(session, opts, traceparent) do
    %{"user_id" => session.user_id, "session_id" => session.session_id, "request_id" => uuid()}
    |> maybe_put("url", present(opts[:url]))
    |> maybe_put("group_id", session.group_id)
    |> maybe_put("properties", opts[:properties])
    |> maybe_put("traceparent", traceparent)
  end

  # A random (version 4) UUID.
  defp uuid do
    <<a::48, _version::4, b::12, _variant::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4), e::binary>> =
      Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)

    Enum.join([a, b, c, d, e], "-")
  end

  @doc """
  Run the model's call to the `appcues_agent_context` tool. Pass `arguments` as the model gave
  them, a map or a JSON string. Returns `{:ok, text}` or `{:error, text}`: give the model the
  text either way.

  Options: `:attributes`, set on a tracked event over the model's. `:traceparent`, as for
  `context/2`. `:client`.

  It never raises. When Appcues can't be reached it returns `{:error, "#{Tool.unavailable()}"}`.
  """
  @spec handle_tool_call(Session.t(), map() | String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def handle_tool_call(%Session{} = session, arguments, opts \\ []) when is_list(opts) do
    case client!(opts, session) do
      %Client{enabled: false} -> {:error, Tool.unavailable()}
      client -> call_tool(client, session, arguments, opts)
    end
  end

  defp call_tool(client, session, arguments, opts) do
    body =
      %{"user_id" => session.user_id, "session_id" => session.session_id}
      |> Map.put("arguments", arguments)
      |> maybe_put("attributes", opts[:attributes])
      |> maybe_put("traceparent", present(opts[:traceparent]) || active_traceparent())

    case within(client.timeout, fn -> post(client, @tool_path, body) end) do
      {:ok, {:ok, %{"text" => text} = result}} when is_binary(text) ->
        if result["is_error"] == true, do: {:error, text}, else: {:ok, text}

      {:ok, {:ok, response}} ->
        report(client.on_error, :tool, without_body({:unreadable, response}))
        {:error, Tool.unavailable()}

      {:ok, {:error, reason}} ->
        report(client.on_error, :tool, reason)
        {:error, Tool.unavailable()}

      {:error, reason} ->
        report(client.on_error, :tool, reason)
        {:error, Tool.unavailable()}
    end
  end

  # One request to an agent endpoint: the 200's body, or the error. Tracing is suppressed for
  # it, as for every request the SDK makes.
  defp post(%Client{} = client, path, body) do
    request = fn ->
      client.http.post(client.host <> path, headers(client), body, timeout: client.timeout)
    end

    case Span.suppressed(request) do
      {:ok, %{status: 200, body: response}} -> {:ok, response}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, reason} -> {:error, {:transport, reason}}
      other -> {:error, other}
    end
  end

  # A context or tool failure is reported by its status only: the answer's body can hold anything.
  defp without_body({:unreadable, _body}), do: :unreadable
  defp without_body(reason), do: reason

  # Every request's headers: the app key, JSON and the SDK's name and version.
  defp headers(%Client{} = client) do
    [
      {"authorization", "Bearer " <> client.app_key},
      {"content-type", "application/json"},
      {"user-agent", @user_agent}
    ]
  end

  # `fun`'s result, run in the SDK's own process with a hard deadline that holds even when the
  # `http` module ignores its own: `{:ok, result}`, or `{:error, reason}` when it
  # raised (the exception, never its stack or arguments) or ran out of time (`:timeout`).
  defp within(timeout, fun) do
    guarded = fn ->
      try do
        {:ok, fun.()}
      rescue
        exception -> {:error, exception}
      catch
        # An exit's reason can carry the call that exited, such as a `GenServer.call`'s request.
        :exit, reason -> {:error, {:exit, exit_reason(reason)}}
        kind, reason -> {:error, {kind, reason}}
      end
    end

    with {:ok, task} <- start_task(&Task.Supervisor.async_nolink(&1, guarded)) do
      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, reason} -> {:error, {:exit, exit_reason(reason)}}
        nil -> {:error, :timeout}
      end
    end
  end

  # `start` run with the SDK's task supervisor, or `{:error, :not_started}` when the SDK's
  # application isn't running.
  defp start_task(start) do
    {:ok, start.(Appcues.Agent.TaskSupervisor)}
  catch
    :exit, _ -> {:error, :not_started}
  end

  defp exit_reason({reason, _call}), do: reason
  defp exit_reason(reason), do: reason

  # What a failed turn sends: a raise's exception; an exit or a throw by name only, since its
  # value can hold the call that exited (a `GenServer.call`'s request) or the app's own data.
  defp failure(:error, reason, stacktrace), do: Exception.normalize(:error, reason, stacktrace)
  defp failure(:throw, _value, _stacktrace), do: :throw

  defp failure(:exit, reason, _stacktrace) do
    case exit_reason(reason) do
      name when is_atom(name) -> name
      {name, _detail} when is_atom(name) -> name
      _ -> :exit
    end
  end

  @doc """
  Run one chat turn in an `invoke_agent` span (kind `SERVER`), active for `fun`, so framework
  spans and `context/2` nest under it. Returns what `fun` returns. Its context names the client's
  app: the spans started in it, here or in a process it is passed to, go to that app's
  `Appcues.Agent.Tracing` processor.

  The span carries `user.id`, `session.id`, `gen_ai.conversation.id`, `gen_ai.agent.id` and
  `appcues.group_id`. If `fun` raises, the span is marked `ERROR` with `error.type` and the error
  is raised again.

  Options: `:input`, the user's message. `:metadata`, a map of your own values (see
  `Appcues.Agent.Span`). `:client`.

  For a turn that starts in one callback and ends in another, use `start_turn/2`.
  """
  @spec with_turn(Session.t(), keyword(), (Turn.t() -> result)) :: result when result: term()
  def with_turn(%Session{} = session, opts \\ [], fun)
      when is_list(opts) and is_function(fun, 1) do
    case start_turn(session, opts) do
      %Turn{app_id: nil} = turn -> fun.(turn)
      turn -> run_turn(turn, fun)
    end
  end

  defp run_turn(turn, fun) do
    # The turn's context names its app, so every span started in it goes to that app's
    # processor, and its session, so `track/4` in it carries its trace id.
    ctx =
      :otel_ctx.get_current()
      |> Span.with_app(turn.app_id)
      |> :otel_ctx.set_value(@turn, turn_key(turn))

    token = :otel_ctx.attach(:otel_tracer.set_current_span(ctx, turn.span_ctx))
    # A process killed mid-turn skips `after`, so the SDK ends the span for it.
    watched = :otel_span.is_recording(turn.span_ctx)
    if watched, do: Tracing.Kept.watch(turn.span_ctx)

    try do
      result = fun.(turn)
      end_turn(turn)
      result
    catch
      kind, reason ->
        fail_turn(turn, failure(kind, reason, __STACKTRACE__))
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      # After the end, so a kill between the two still leaves the turn ended; the SDK ending an
      # ended span does nothing.
      if watched, do: Tracing.Kept.unwatch(turn.span_ctx)
      :otel_ctx.detach(token)
    end
  end

  @doc """
  Start a turn without running it in a function, for one that starts in one callback and ends in
  another, such as a GenServer's `handle_continue/2` and the `handle_info/2` its task's answer
  arrives in. It is the `invoke_agent` span `with_turn/3` starts, with the same attributes and
  options, a child of the active span when there is one.

  It is not made the active span, here or anywhere: spans your code or a framework starts later
  don't nest under it. Pass the turn instead: as `start_model_call/2`'s and `start_tool_call/3`'s
  first argument or `:parent`, `turn.traceparent` as `context/2`'s and `handle_tool_call/3`'s
  `:traceparent`, `turn: turn` to `track/4`, and `turn.trace_id` to `score/3`.

  End it with `end_turn/2` or `fail_turn/2`, from any process; it is sent once it ends. A turn
  that is never ended is never sent, so end it on every path, a crash's included.
  """
  @spec start_turn(Session.t(), keyword()) :: Turn.t()
  def start_turn(%Session{} = session, opts \\ []) when is_list(opts) do
    case client!(opts, session) do
      %Client{enabled: false} -> disabled_turn(session)
      client -> start_recorded_turn(client, session, opts)
    end
  end

  # A disabled client's turn: no span, so its end and fail do nothing, and nothing nests under it.
  defp disabled_turn(session) do
    %Turn{span_ctx: disabled_span_ctx(), trace_id: nil, span_id: nil, session: session}
  end

  defp disabled_span_ctx, do: :otel_tracer.non_recording_span(0, 0, 0)

  defp disabled_span, do: %Span{span_ctx: disabled_span_ctx(), trace_id: nil, span_id: nil}

  defp start_recorded_turn(client, session, opts) do
    span_ctx =
      Span.start(
        "invoke_agent",
        :server,
        %{
          "user.id" => session.user_id,
          "session.id" => session.session_id,
          "gen_ai.conversation.id" => session.session_id,
          "gen_ai.agent.id" => client.app_id,
          "gen_ai.operation.name" => "invoke_agent",
          "appcues.group_id" => session.group_id
        },
        nil,
        client.app_id
      )

    %Span{trace_id: trace_id, span_id: span_id, traceparent: traceparent} = Span.wrap(span_ctx)

    turn = %Turn{
      span_ctx: span_ctx,
      trace_id: trace_id,
      span_id: span_id,
      traceparent: traceparent,
      session: session,
      app_id: client.app_id,
      on_error: client.on_error
    }

    # Bad metadata or tools are reported and dropped; anything else that raises here ends the
    # span as failed first, so it isn't left open.
    try do
      record(turn, input: opts[:input], metadata: opts[:metadata])
    catch
      kind, reason ->
        fail_turn(turn, failure(kind, reason, __STACKTRACE__))
        :erlang.raise(kind, reason, __STACKTRACE__)
    end

    turn
  end

  @doc """
  End a turn `start_turn/2` started, from any process. Options: those of `record/2`, set first,
  such as the `:output`, `:model`, `:provider` and `:usage` known only now. A turn already ended
  or failed stays as it was.
  """
  @spec end_turn(Turn.t(), keyword()) :: :ok
  def end_turn(%Turn{span_ctx: span_ctx} = turn, opts \\ []) when is_list(opts) do
    if open?(span_ctx), do: finish_turn(turn, span_ctx, opts), else: :ok
  end

  defp finish_turn(turn, span_ctx, opts) do
    # Anything that raises here ends the turn as failed first, so it is still sent, as
    # `start_turn/2` does.
    try do
      record(turn, opts)
    catch
      kind, reason ->
        fail_turn(turn, failure(kind, reason, __STACKTRACE__))
        :erlang.raise(kind, reason, __STACKTRACE__)
    end

    Span.ok(span_ctx)
    _ = :otel_span.end_span(span_ctx)
    :ok
  end

  @doc """
  End a turn `start_turn/2` started as failed, from any process: status `ERROR` with `error`'s
  message, and `error.type`. `error` is an exception, an atom, or a message string. A turn
  already ended or failed stays as it was.
  """
  @spec fail_turn(Turn.t(), term()) :: :ok
  def fail_turn(%Turn{span_ctx: span_ctx}, error) do
    if open?(span_ctx), do: fail_open_turn(span_ctx, error), else: :ok
  end

  # Whether a turn's span is still open: setting no attributes is true only for a span the SDK
  # still holds, so an ended or failed turn (or one not recorded) does nothing more, not even
  # check its options.
  defp open?(span_ctx), do: :otel_span.set_attributes(span_ctx, %{}) == true

  defp fail_open_turn(span_ctx, error) do
    Span.fail(span_ctx, error)
    _ = :otel_span.end_span(span_ctx)
    :ok
  end

  # What `track/4` matches a turn on: its app, user and session, and the trace id it carries.
  defp turn_key(%Turn{session: session} = turn),
    do: {turn.app_id, session.user_id, session.session_id, turn.trace_id}

  @doc """
  Set the turn's messages and totals. Any part may be left out; a later call overrides the keys
  it sets. Skip it when your framework traces the model itself.

  Options: `:input` and `:output` (the user's message and the reply), `:model`, `:provider`
  (`gen_ai.provider.name`), `:usage` (summed over the turn: the usage object your model's SDK
  returned, OpenAI's or Anthropic's, with atom or string keys, or `[input: n, output: n]` plus
  optionally `cache_read:`, `cache_write:` and `reasoning:`; another shape sends none and is
  reported), `:cost` (USD for the turn), `:tools` (names of the tools the turn used),
  `:metadata`.
  """
  @spec record(Turn.t(), keyword()) :: :ok
  def record(%Turn{app_id: nil}, opts) when is_list(opts), do: :ok

  def record(%Turn{span_ctx: span_ctx} = turn, opts) when is_list(opts) do
    tools = tool_names(opts[:tools], turn)

    %{}
    |> put_message("user", opts[:input])
    |> put_message("assistant", opts[:output])
    |> maybe_put("gen_ai.request.model", present(opts[:model]))
    |> maybe_put("gen_ai.provider.name", present(opts[:provider]))
    |> put_usage(opts, turn)
    |> maybe_put("toolsUsed", if(tools != [], do: tools))
    |> put_metadata(opts[:metadata], turn)
    |> then(&Span.set(span_ctx, &1))
  end

  # The tools' names, once each. Items that aren't strings are dropped, and anything but a list
  # is; either is reported, by its type only.
  defp tool_names(nil, _origin), do: []

  defp tool_names(tools, origin) when is_list(tools) do
    case Enum.split_with(tools, &is_binary/1) do
      {names, []} ->
        Enum.uniq(names)

      {names, [bad | _]} ->
        report(origin.on_error, :traces, {:invalid_tools, type_name(bad)})
        Enum.uniq(names)
    end
  end

  defp tool_names(tools, origin) do
    report(origin.on_error, :traces, {:invalid_tools, type_name(tools)})
    []
  end

  # Metadata as attributes. A value that isn't a map or keyword list of keys and values is
  # reported, by its type only, and dropped, so a span still starts and ends.
  defp put_metadata(attrs, metadata, origin) do
    Span.put_metadata(attrs, metadata)
  rescue
    _exception ->
      report(origin.on_error, :traces, {:invalid_metadata, type_name(metadata)})
      attrs
  end

  defp put_message(attrs, _role, nil), do: attrs
  defp put_message(attrs, role, text), do: Span.put_message(attrs, role, text)

  @doc """
  Start a model call span (`chat`, kind `CLIENT`). End it with `end_span/2` or `fail_span/2`.

  Options: `:model`, `:provider`, `:input` (what the model was sent), `:metadata`, `:parent`
  (another span, or a turn; default the turn).
  """
  @spec start_model_call(Turn.t(), keyword()) :: Span.t()
  def start_model_call(turn, opts \\ [])

  def start_model_call(%Turn{app_id: nil}, opts) when is_list(opts), do: disabled_span()

  def start_model_call(%Turn{} = turn, opts) when is_list(opts) do
    model = present(opts[:model])

    %{
      "gen_ai.operation.name" => "chat",
      "gen_ai.request.model" => model,
      "gen_ai.provider.name" => opts[:provider]
    }
    |> Span.put_payload("gen_ai.input.messages", opts[:input])
    |> put_metadata(opts[:metadata], turn)
    |> Map.merge(identity(turn.session))
    |> start_span(
      if(model, do: "chat #{model}", else: "chat"),
      :client,
      parent(turn, opts),
      turn
    )
  end

  @doc """
  Start a tool call span (`execute_tool`). End it with `end_span/2` or `fail_span/2`.

  Options: `:call_id`, `:arguments`, `:metadata`, `:parent` (another span, or a turn; default the
  turn).
  """
  @spec start_tool_call(Turn.t(), String.t(), keyword()) :: Span.t()
  def start_tool_call(turn, name, opts \\ [])

  def start_tool_call(%Turn{app_id: nil}, _name, opts) when is_list(opts), do: disabled_span()

  def start_tool_call(%Turn{} = turn, name, opts) when is_list(opts) do
    name = tool_name(name, turn)

    name
    |> tool_call_attrs(opts, turn)
    |> Map.put("gen_ai.tool.call.id", opts[:call_id])
    |> Map.merge(identity(turn.session))
    |> start_span(tool_span_name(name), :internal, parent(turn, opts), turn)
  end

  # A tool name that isn't a non-empty string is reported, and the span is named
  # `execute_tool` with no tool name.
  defp tool_name(name, _origin) when is_binary(name) and name != "", do: name

  defp tool_name(name, origin) do
    report(origin.on_error, :traces, {:invalid_tool_name, type_name(name)})
    nil
  end

  defp tool_span_name(nil), do: "execute_tool"
  defp tool_span_name(name), do: "execute_tool #{name}"

  defp parent(%Turn{span_ctx: span_ctx}, opts) do
    case opts[:parent] do
      %Span{span_ctx: parent} -> parent
      %Turn{span_ctx: parent} -> parent
      nil -> span_ctx
    end
  end

  # `origin` is the turn or client the span belongs to: its app and its `:on_error`.
  defp start_span(attrs, name, kind, parent, %{app_id: app_id, on_error: on_error}) do
    span = name |> Span.start(kind, attrs, parent, app_id) |> Span.wrap()
    %{span | app_id: app_id, on_error: on_error}
  end

  # The usage attributes, from whatever shape `:usage` came in (`Appcues.Agent.Usage`). One the
  # SDK doesn't read sends none, and is reported.
  defp put_usage(attrs, opts, %{on_error: on_error}) do
    case Usage.read(opts[:usage]) do
      {:ok, usage} ->
        Span.put_usage(attrs, usage, opts[:cost])

      :none ->
        Span.put_usage(attrs, %{}, opts[:cost])

      :error ->
        report(on_error, :traces, {:invalid_usage, usage_keys(opts[:usage])})

        Span.put_usage(attrs, %{}, opts[:cost])
    end
  end

  # Only the keys, never the values.
  defp usage_keys(%_{} = usage), do: usage |> Map.from_struct() |> usage_keys()
  defp usage_keys(usage) when is_map(usage), do: Map.keys(usage)
  defp usage_keys(usage) when is_list(usage), do: for({key, _} <- usage, do: key)
  defp usage_keys(_usage), do: []

  # The user and session, on model, tool and MCP spans. The group goes on the turn and MCP spans
  # only, as in the other SDKs.
  defp identity(%Session{} = session),
    do: %{"user.id" => session.user_id, "session.id" => session.session_id}

  defp tool_call_attrs(name, opts, on_error) do
    %{"gen_ai.operation.name" => "execute_tool", "gen_ai.tool.name" => name}
    |> Span.put_payload("gen_ai.tool.call.arguments", opts[:arguments])
    |> put_metadata(opts[:metadata], on_error)
  end

  @doc """
  End a span. Options: `:result` (tool calls) and `:output` (model calls), `:usage` and `:cost`
  (model calls, as for `record/2`), `:metadata`. A span ended twice is ended once.
  """
  @spec end_span(Span.t(), keyword()) :: :ok
  def end_span(span, opts \\ [])

  # A disabled client's span: nothing to end.
  def end_span(%Span{app_id: nil}, opts) when is_list(opts), do: :ok

  def end_span(%Span{span_ctx: span_ctx} = span, opts) when is_list(opts) do
    %{}
    |> put_usage(opts, span)
    |> Span.put_payload("gen_ai.tool.call.result", opts[:result])
    |> Span.put_payload("gen_ai.output.messages", opts[:output])
    |> put_metadata(opts[:metadata], span)
    |> then(&Span.set(span_ctx, &1))

    :ok
  after
    # Whatever the options hold, the span ends.
    Span.ok(span_ctx)
    _ = :otel_span.end_span(span_ctx)
  end

  @doc "End a span as failed. `error` is an exception, an atom, or a message string."
  @spec fail_span(Span.t(), term()) :: :ok
  def fail_span(%Span{span_ctx: span_ctx}, error) do
    Span.fail(span_ctx, error)
    _ = :otel_span.end_span(span_ctx)
    :ok
  end

  @doc """
  Start the span of one tool call your MCP server serves, for Appcues' MCP analytics:
  `tools/call <tool>`, kind `SERVER`, an `execute_tool` span marked as MCP, with the session's
  user, session (your MCP session's id) and group. It is a child of the active span when there
  is one, else its own trace. End it with `end_span/2` (`:result`) or `fail_span/2`. It writes
  no event.

  Options: `:client_name` and `:client_version` (the MCP client's `clientInfo.name` and
  `clientInfo.version`), `:protocol_version` (the MCP protocol version the session negotiated),
  `:arguments`, `:metadata`, `:client`.
  """
  @spec start_mcp_tool_call(Session.t(), String.t(), keyword()) :: Span.t()
  def start_mcp_tool_call(%Session{} = session, tool, opts \\ []) when is_list(opts) do
    case client!(opts, session) do
      %Client{enabled: false} -> disabled_span()
      client -> start_recorded_mcp_tool_call(client, session, tool, opts)
    end
  end

  defp start_recorded_mcp_tool_call(client, session, tool, opts) do
    tool = tool_name(tool, client)

    tool
    |> tool_call_attrs(opts, client)
    |> Map.merge(identity(session))
    |> Map.merge(%{
      "appcues.group_id" => session.group_id,
      "channel" => "mcp",
      "clientName" => present(opts[:client_name]),
      "mcp.client.version" => present(opts[:client_version]),
      "mcp.protocol.version" => present(opts[:protocol_version])
    })
    |> start_span(if(tool, do: "tools/call #{tool}", else: "tools/call"), :server, nil, client)
  end

  @doc """
  Pass along a rating your app collected, of a turn, one of its spans, or the whole session.
  Appcues records it as one `appcues:agent_score` event on the session's id. A score arrives after the turn and can
  change, so it is attached by id: keep `turn.trace_id` (or your own tracing's trace id) with the
  assistant message, and pass it when the user rates that message.

  Without a `:trace_id` key the score is about the whole session. A `:trace_id` given as `nil`
  (`turn.trace_id` when tracing is off) or malformed, a malformed `:span_id`, or a `:span_id`
  without a `:trace_id` sends nothing: `:on_error` hears it once with `endpoint: :score` and
  `error: {:invalid_score_target, message}`, and it still returns `:ok`. It never raises
  for the ids; a missing name or a bad value raises.

  `name` is the metric, for example `"user_feedback"`. Give `value`, `label`, or both.

  Opts:
    * `trace_id` - the turn: 32 lowercase hex characters, not all zeros. Omit for a score of the
      whole session.
    * `span_id` - a span inside the turn: 16 lowercase hex characters, not all zeros.
    * `value` - a number, or a boolean (sent as the JSON boolean; Appcues stores it as 1 or 0).
    * `label` - a string, such as the category of a categorical score.
    * `data_type` - `:boolean`, `:numeric` or `:categorical`. Default: `:boolean` for a boolean
      `value`, `:numeric` for any other `value`, `:categorical` for a `label` alone. One given
      must fit the score, or it raises `ArgumentError`: `:boolean` needs a boolean `value`,
      `:numeric` a number that isn't a boolean, and `:categorical` a `label` and no `value`. A
      retraction takes any of them.
    * `source` - `:user`, `:api` (default), `:llm_judge` or `:human_review`, or the same as a
      string.
    * `scorer` - who or what gave the score. Default: the session's user for source `"user"`.
    * `comment` - free text. It is end-user text and follows the retention of prompts.
    * `retract` - `true` to withdraw an earlier score, for example a user clearing their rating.
      Pass the same target, `name`, `source` and `scorer` as that score, and no `value` or
      `label` (with either, it raises `ArgumentError`).
    * `client`.

  A later score with the same target, `name`, `source` and `scorer` replaces the earlier one, so a
  user changing their vote counts once. A retraction replaces it too, and readers skip it.
  It is sent in the background; `flush/1` waits for it.
  """
  @spec score(Session.t(), String.t(), keyword()) :: :ok
  def score(%Session{} = session, name, opts \\ []) when is_list(opts) do
    # A disabled client returns before it checks anything: it raises and reports nothing.
    case client!(opts, session) do
      %Client{enabled: false} -> :ok
      client -> send_score(client, session, event_name!(name, "score name"), opts)
    end
  end

  # A name is code, not data: a bad one raises, on an enabled client.
  defp event_name!(name, what \\ "event name") do
    unless is_binary(name) and name != "",
      do: raise(ArgumentError, "#{what} must be a non-empty string, got #{type_name(name)}")

    name
  end

  defp send_score(client, session, name, opts) do
    value = score_value(Keyword.get(opts, :value))
    label = present(Keyword.get(opts, :label))
    retract = Keyword.get(opts, :retract) == true

    if retract and (Keyword.get(opts, :value) != nil or Keyword.get(opts, :label) != nil),
      do: raise(ArgumentError, "a retraction has no value or label")

    if is_nil(value) and is_nil(label) and not retract,
      do: raise(ArgumentError, "a score needs a value or a label")

    source =
      case Keyword.get(opts, :source) || "api" do
        source when is_atom(source) -> Atom.to_string(source)
        source -> source
      end

    unless source in @score_sources,
      do: raise(ArgumentError, "score source must be one of #{inspect(@score_sources)}")

    data_type = score_data_type(opts[:data_type], retract, value, label)

    case score_target(opts) do
      {:ok, target} ->
        body =
          session
          |> session_body(name)
          |> Map.merge(target)
          |> Map.merge(%{
            "data_type" => data_type,
            "source" => source,
            "value" => value,
            "label" => label,
            "scorer" => score_scorer(opts[:scorer], source, session),
            "comment" => present(opts[:comment]),
            "retract" => if(retract, do: true)
          })

        write(client, :score, body)

      {:error, message} ->
        report(client.on_error, :score, {:invalid_score_target, message})
    end
  end

  # The ids a score is attached to. A key that is absent means no id; one given must be valid,
  # so a rating of one message never silently becomes a rating of the session.
  defp score_target(opts) do
    trace = Keyword.fetch(opts, :trace_id)
    span = Keyword.fetch(opts, :span_id)

    cond do
      trace == :error and span == :error ->
        {:ok, %{}}

      trace == :error ->
        {:error, "span_id needs a trace_id"}

      not valid_id?(trace, 32) ->
        {:error,
         "trace_id must be 32 lowercase hex characters, not all zeros, got: #{inspect(elem(trace, 1))}"}

      span == :error ->
        {:ok, %{"trace_id" => elem(trace, 1)}}

      not valid_id?(span, 16) ->
        {:error,
         "span_id must be 16 lowercase hex characters, not all zeros, got: #{inspect(elem(span, 1))}"}

      true ->
        {:ok, %{"trace_id" => elem(trace, 1), "span_id" => elem(span, 1)}}
    end
  end

  defp valid_id?({:ok, id}, length) when is_binary(id) do
    byte_size(id) == length and id =~ ~r/\A[0-9a-f]+\z/ and id =~ ~r/[1-9a-f]/
  end

  defp valid_id?(_id, _length), do: false

  # A boolean goes as the JSON boolean, which a boolean score needs; Appcues stores it as 1 or 0.
  defp score_value(value) when is_nil(value) or is_boolean(value) or is_number(value), do: value

  defp score_value(_value),
    do: raise(ArgumentError, "score value must be a number or a boolean")

  # The rules Appcues applies, so a score it would refuse raises here instead of failing later:
  # a data type given must fit the value and label, except on a retraction.
  @score_data_types [:boolean, :numeric, :categorical]

  defp score_data_type(data_type, _retract, _value, _label)
       when not is_nil(data_type) and data_type not in @score_data_types,
       do: raise(ArgumentError, "score data_type must be one of #{inspect(@score_data_types)}")

  defp score_data_type(nil, true, _value, _label), do: "categorical"
  defp score_data_type(data_type, true, _value, _label), do: Atom.to_string(data_type)
  defp score_data_type(nil, false, nil, _label), do: "categorical"
  defp score_data_type(nil, false, value, _label) when is_boolean(value), do: "boolean"
  defp score_data_type(nil, false, _value, _label), do: "numeric"
  defp score_data_type(:boolean, false, value, _label) when is_boolean(value), do: "boolean"

  defp score_data_type(:boolean, false, _value, _label),
    do: raise(ArgumentError, "a boolean score needs a boolean value")

  # `is_number/1` is false for a boolean, so `true` is no numeric value.
  defp score_data_type(:numeric, false, value, _label) when is_number(value), do: "numeric"

  defp score_data_type(:numeric, false, _value, _label),
    do: raise(ArgumentError, "a numeric score needs a numeric value, not a boolean")

  defp score_data_type(:categorical, false, nil, label) when is_binary(label), do: "categorical"

  defp score_data_type(:categorical, false, _value, _label),
    do: raise(ArgumentError, "a categorical score needs a label and no value")

  defp score_scorer(scorer, "user", session) when scorer in [nil, ""], do: session.user_id
  defp score_scorer(scorer, _source, _session), do: present(scorer)

  # The active span's context, when it is a real one, else nil.
  defp active_span_ctx do
    span_ctx = :otel_tracer.current_span_ctx()
    if :otel_span.is_valid(span_ctx), do: span_ctx
  end

  # The trace id of the traceparent the request sends, so a context's fallback trace id names the
  # trace Appcues was told about. nil when there is none or it is malformed.
  defp traceparent_trace_id(traceparent) when is_binary(traceparent) do
    case String.split(traceparent, "-") do
      [_version, trace_id, _span_id, _flags] ->
        if trace_id =~ ~r/\A[0-9a-f]{32}\z/ and trace_id != String.duplicate("0", 32),
          do: trace_id

      _other ->
        nil
    end
  end

  defp traceparent_trace_id(_traceparent), do: nil

  # The active span as a W3C traceparent, or nil when there is none.
  defp active_traceparent do
    if span_ctx = active_span_ctx(), do: Span.traceparent(span_ctx)
  end

  # A `track/4` or `score/3` body's common fields: the user, the name, the session, its group,
  # and the time of the call in Unix milliseconds.
  defp session_body(%Session{} = session, name) do
    %{
      "user_id" => session.user_id,
      "name" => name,
      "session_id" => session.session_id,
      "group_id" => session.group_id,
      "timestamp" => System.system_time(:millisecond)
    }
  end

  # Properties or attributes as given, with string keys: `{}` when there are none, as every SDK
  # sends.
  defp properties(properties), do: properties |> properties!("properties") |> stringify_keys()

  # A map, or a keyword list as a map; anything else is a programmer error.
  defp properties!(properties, _what) when is_map(properties), do: properties

  defp properties!(properties, what) do
    if is_list(properties) and Keyword.keyword?(properties),
      do: Map.new(properties),
      else: raise(ArgumentError, "#{what} must be a map or a keyword list")
  end

  # One write to `/v1/agent/<endpoint>`, built now and sent in the background: nothing reads it
  # back during the chat, so a slow or down Appcues never holds up a turn. `flush/1` waits for
  # it. Fields with no value are left out.
  defp write(%Client{} = client, endpoint, body) do
    body = for {key, value} <- body, value != nil, into: %{}, do: {key, value}
    request = {"#{client.host}/v1/agent/#{endpoint}", headers(client), body}

    case Writes.submit(fn -> deliver(client, endpoint, request) end, {endpoint, client.on_error}) do
      :ok -> :ok
      {:error, reason} -> report(client.on_error, endpoint, reason)
    end

    :ok
  end

  defp deliver(%Client{} = client, endpoint, {url, headers, body}) do
    request = fn ->
      Span.suppressed(fn -> client.http.post(url, headers, body, timeout: @write_timeout) end)
    end

    case within(@write_timeout, request) do
      {:ok, {:ok, %{status: status}}} when status in 200..299 ->
        :ok

      {:ok, {:ok, %{status: status, body: body}}} ->
        report(client.on_error, endpoint, {:http, status, server_message(client, status, body)})

      {:ok, {:error, reason}} ->
        report(client.on_error, endpoint, {:transport, reason})

      {:ok, other} ->
        report(client.on_error, endpoint, other)

      {:error, reason} ->
        report(client.on_error, endpoint, reason)
    end
  end

  @max_message_length 300

  # A write's 4xx reason, from its `{"message": "..."}` body: the key and its secret replaced,
  # then every control character (C0, DEL, C1), line and paragraph separator (U+2028, U+2029)
  # and bidi control (U+202A-U+202E, U+2066-U+2069) made a space, so it can't forge log lines,
  # then cut to 300 code points; replacing before the cut leaves no part of the key. nil for any
  # other answer.
  defp server_message(%Client{app_key: key}, status, %{"message" => message})
       when status in 400..499 and is_binary(message) and message != "" do
    [_app_id, secret] = String.split(key, ":", parts: 2)

    message
    |> String.replace_invalid()
    |> String.replace(key, "[app key]")
    |> String.replace(secret, "[app key]")
    |> String.replace(~r/[\x{00}-\x{1F}\x{7F}-\x{9F}\x{2028}-\x{202E}\x{2066}-\x{2069}]/u, " ")
    |> take_code_points(@max_message_length)
  end

  defp server_message(_client, _status, _body), do: nil

  # The first `count` code points of a valid UTF-8 string, walking only those: a grapheme can hold
  # any number of combining marks, so cutting by graphemes doesn't bound the size.
  defp take_code_points(string, count), do: take_code_points(string, string, count, 0)

  defp take_code_points(string, _rest, 0, bytes), do: binary_part(string, 0, bytes)

  defp take_code_points(string, rest, count, bytes) do
    case String.next_codepoint(rest) do
      {code_point, rest} ->
        take_code_points(string, rest, count - 1, bytes + byte_size(code_point))

      nil ->
        string
    end
  end

  # Tell `on_error` about one failure, as `%{endpoint, status, error}`, and never let it break
  # the caller; without one, log a warning. `error` never holds the key: no request, no header.
  @doc false
  @spec report((failure() -> any()) | nil, atom(), term()) :: :ok
  def report(on_error, endpoint, error) do
    failure = %{endpoint: endpoint, status: status(error), error: error}

    if on_error do
      try do
        on_error.(failure)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    else
      Logger.warning(
        "Appcues agent SDK: #{endpoint} request failed: " <>
          inspect(error, limit: 10, printable_limit: 200)
      )
    end

    :ok
  end

  defp status({:http, status, _body}), do: status
  defp status({:http, status}), do: status
  defp status(:unreadable), do: 200
  defp status(_error), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_), do: nil

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end
end
