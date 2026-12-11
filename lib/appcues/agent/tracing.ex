defmodule Appcues.Agent.Tracing do
  require Logger

  alias Appcues.Agent.{HTTP, Span}
  alias Appcues.Agent.Tracing.Kept

  @moduledoc """
  Send your app's OpenTelemetry traces to Appcues.

  `processor/0` returns a span processor for `config :opentelemetry, processors: [...]`, beside
  any others, in `config/runtime.exs`. It reads the `config :appcues_agent` block that
  `Appcues.Agent` reads:

      config :appcues_agent, app_key: System.fetch_env!("APPCUES_APP_KEY")

      config :opentelemetry, processors: [Appcues.Agent.Tracing.processor()]

  By default it sends a span that has any `gen_ai.*` attribute, or `user.id` or `session.id`
  (`default_export_span?/1`): the SDK's turns, model and tool calls, a framework's spans that
  follow the OpenTelemetry GenAI conventions, and a span you name the user on. A web request or
  database query without them stays in your service. `processor(should_export_span: fun)`
  replaces that rule. Whatever the rule, a span in another app's turn goes only to that app's
  processor, and the SDK's own requests to Appcues are never sent. Other processors still get
  every span.

  It batches spans as `:otel_batch_processor` does and exports them as OTLP/HTTP protobuf to
  `<host>/v1/traces`, gzipped, with `Authorization: Bearer <app_key>`, at most #{128} spans per
  request, and fewer when that request would be over Appcues' 4,000,000-byte limit; a span over
  it alone is dropped and reported. It needs the `opentelemetry` and `opentelemetry_exporter` packages.

  A request answered 429, 502, 503 or 504, or lost to a connection error, is tried again, up to 3
  attempts, after a jittered backoff or the answer's `Retry-After`, while that fits within about
  8 seconds of the batch's start; only the last failure is reported.

  It sends exactly that URL and that header, and follows no redirect. Unlike the stock exporter,
  it reads no `OTEL_EXPORTER_OTLP_*` variable and no `:opentelemetry_exporter` setting, and
  `OTEL_TRACES_EXPORTER` or `config :opentelemetry, traces_exporter: ...` don't replace it, so
  settings meant for another destination (say Langfuse's) never take the Appcues spans or key
  elsewhere.

  `Appcues.Agent.flush/1` waits until this processor has tried to send every span ended
  before it, or until its timeout. `:ok` doesn't confirm delivery: a rejected export counts as
  handled (`:on_error` hears it), and the wait ends at the deadline with spans still pending.

  It takes `:otel_batch_processor`'s options (`scheduled_delay_ms`, `exporting_timeout_ms`,
  `max_queue_size`) merged into the map `processor/0` or `processor/1` returns, but not from
  `OTEL_BSP_*` or `bsp_*` settings, which OpenTelemetry applies to its own processors only.
  """

  @doc """
  A span processor for `config :opentelemetry, processors: [...]`, reading
  `config :appcues_agent` (see `Appcues.Agent.init/1`): its key, endpoint, `:enabled` and
  `:on_error`. It is a plain span processor: add it as it is, not inside a batch processor.

  The block is read as each span starts and at each export, since `config/runtime.exs` applies
  it only after it has been evaluated: a key put after boot (from a secrets store) is used from
  the next span, and a rotated secret or a changed endpoint from the next export. With
  `enabled: false`, no key or a bad value, the spans already queued are dropped. Changing which
  app the block's key belongs to needs a restart. It shares the block's client with the SDK's
  calls, which reports a bad value as `Appcues.Agent.init/1` does.
  """
  @spec processor() :: {module(), map()}
  def processor, do: processor([])

  @doc """
  The span processor term with options.

  `should_export_span: fun` decides which spans are sent, in place of `default_export_span?/1`:
  `fun` gets each span as it ends, as a map (see `t:span/0`), and returns a boolean. A span it
  raises, throws or exits on, or returns anything else for, isn't sent, and each such
  failure is reported to `:on_error` as `{:traces, reason}` (the exception's module,
  `:throw`, `:exit` or `:not_boolean`). It decides whether a span goes at all; which app it goes
  to is decided as before. `config: {app, key}` reads another app's block, a keyword list of
  the same keys, from `Application.get_env(app, key)`, read as `processor/0` reads
  `config :appcues_agent`: for a second agent app, whose key may be put in the application
  environment after `config/runtime.exs` runs. Until the block has a key, its spans aren't sent;
  once it has, it is used from the next span. With only those options, or none, it
  reads `config :appcues_agent`.

  Or explicit values, for tests or a second agent app: `:app_key`, `:endpoint`, `:enabled` and
  `:on_error`, checked as `Appcues.Agent.init/1` checks them (other keys are ignored). Without a
  usable key it is a no-op that starts nothing. `:on_error` hears each export that fails, with
  `endpoint: :traces`; the error
  is `{:http, status}`, `{:transport, reason}`, `:timeout` or `{:too_large, bytes}`, and
  `{:processor_restarted, count}` when a flush stops waiting on a processor that died.
  Without it, each failure is logged as a warning.
  """
  @spec processor(keyword()) :: {module(), map()}
  def processor(opts) when is_list(opts) do
    {should_export, opts} =
      Keyword.pop(opts, :should_export_span, &__MODULE__.default_export_span?/1)

    unless is_function(should_export, 1),
      do: raise(ArgumentError, "should_export_span must be a function of one argument")

    {module, config} =
      case Keyword.pop(opts, :config) do
        {nil, []} -> lazy_processor(:appcues_agent)
        {{app, key} = source, []} when is_atom(app) and is_atom(key) -> lazy_processor(source)
        {nil, opts} -> connected_processor(opts)
        _other -> raise ArgumentError, "config must be {app, key}, without other options"
      end

    {module, Map.put(config, :should_export_span, should_export)}
  end

  @typedoc """
  A span as `should_export_span:` gets it, once it has ended: its `name`, `kind` (`:internal`,
  `:server`, `:client`, `:producer` or `:consumer`), `attributes` (string keys) and
  `instrumentation_scope`, the name of the library that started it (`nil` when none).
  """
  @type span :: %{
          name: String.t(),
          kind: atom(),
          attributes: %{optional(String.t()) => term()},
          instrumentation_scope: String.t() | nil
        }

  @doc """
  The default rule for which spans are sent: one with any `gen_ai.*` attribute, or `user.id` or
  `session.id`. Only standard attribute names; no framework or library is named. Call it from
  your own `should_export_span:` to send more:

      should_export_span: fn span ->
        Appcues.Agent.Tracing.default_export_span?(span) or
          Map.has_key?(span.attributes, "openinference.span.kind")
      end
  """
  @spec default_export_span?(span()) :: boolean()
  def default_export_span?(%{attributes: attributes}) when is_map(attributes) do
    Enum.any?(attributes, fn {key, _value} ->
      key = to_string(key)
      String.starts_with?(key, "gen_ai.") or key in ["user.id", "session.id"]
    end)
  end

  def default_export_span?(_span), do: false

  # A processor that reads its block, `config :appcues_agent` or `{app, key}`, when it starts.
  defp lazy_processor(source),
    do: {__MODULE__, %{app_id: {:config, source}, exporter: {__MODULE__, %{config: source}}}}

  # Explicit options: a disabled client's processor is `Off`, which starts nothing.
  defp connected_processor(opts) do
    client = Appcues.Agent.init(Keyword.delete(opts, :timeout))

    if client.enabled,
      do: {__MODULE__, %{app_id: client.app_id, exporter: {__MODULE__, exporter_opts(client)}}},
      else: {__MODULE__.Off, %{}}
  end

  # In a function, so no crash report or state dump of the processor prints the key.
  defp exporter_opts(client) do
    authorization = "Bearer " <> client.app_key

    %{
      url: client.host <> "/v1/traces",
      authorization: fn -> authorization end,
      on_error: client.on_error
    }
  end

  # The packages are optional, and may be added after this module was compiled: the callbacks
  # are always defined, and only called once a processor runs.
  @compile {:no_warn_undefined,
            [
              :otel_attributes,
              :otel_batch_processor,
              :otel_otlp_traces,
              :opentelemetry_exporter_trace_service_pb
            ]}

  @batch_size 128
  # Appcues takes a request of at most 4,000,000 bytes, as sent and once inflated.
  @max_request_bytes 4_000_000
  @user_agent "appcues-agent-elixir/#{Mix.Project.config()[:version]}"
  # `:otel_batch_processor`'s default.
  @exporting_timeout 30_000
  # Export retries: the statuses, attempts per request, backoff base and the cap on a batch.
  @retry_statuses [429, 502, 503, 504]
  @attempts 3
  @retry_base 500
  @retry_cap 8_000
  # The flush state of each processor is under `{__MODULE__, :processor, name}`, one key per name,
  # which a restart keeps: never one shared map, which two processors starting at once in
  # different processes would each write back without the other's entry.

  # The span processor (`:otel_span_processor`): `:otel_batch_processor`, under a name the
  # OpenTelemetry configuration leaves alone. `counters` counts the spans it takes, over every
  # start: the tracer keeps calling it with the first start's config. `settle` is each start's
  # own: the spans its exports handled (1), the last export number given (2) and the last one
  # settled (3). Exports settle in number order, so a flush never counts a later batch for an
  # earlier one still in flight, and a send left over from an earlier start adds to a count no
  # flush reads.

  @doc false
  def start_link(config) do
    counters =
      case registered(config.name) do
        %{counters: counters} -> counters
        _ -> :counters.new(1, [:atomics])
      end

    # Spans an earlier start took are settled: sent, or gone with it.
    settle = :counters.new(3, [:atomics])
    :counters.put(settle, 1, :counters.get(counters, 1))

    config =
      Map.merge(%{should_export_span: &__MODULE__.default_export_span?/1}, config)

    {exporter, exporter_opts} = config.exporter
    timeout = Map.get(config, :exporting_timeout_ms, @exporting_timeout)
    exporter_opts = Map.merge(exporter_opts, %{settle: settle, timeout: timeout})

    case :otel_batch_processor.start_link(%{config | exporter: {exporter, exporter_opts}}) do
      {:ok, pid, config} ->
        # The block's `:on_error` is read when it is needed, as the exporter reads the block.
        on_error =
          if source = exporter_opts[:config],
            do: {:config, source},
            else: exporter_opts[:on_error]

        config =
          Map.merge(config, %{counters: counters, settle: settle, on_error: on_error})

        :persistent_term.put({__MODULE__, :processor, config.name}, config)
        {:ok, pid, config}

      other ->
        not_started(other)
    end
  rescue
    # An `opentelemetry` this module doesn't fit: OpenTelemetry drops the processor and the app
    # starts. Say why, since its own note is at info level.
    exception -> not_started({:exception, exception.__struct__})
  end

  # The processor as it runs now. OpenTelemetry calls `on_start` and `on_end` with the config its
  # first start returned, even after its supervisor restarts it; the registry has the current
  # start's.
  defp live(config), do: registered(config.name) || config

  # The current start of the processor named `name`, or nil.
  @doc false
  def registered(name), do: :persistent_term.get({__MODULE__, :processor, name}, nil)

  # Every processor started in this VM, current start each. Read at flush only: it scans the
  # persistent terms.
  @doc false
  def registered do
    for {{__MODULE__, :processor, _name}, config} <- :persistent_term.get(), do: config
  end

  # The app id a block's processor keeps spans for: the block's, read as each span starts, so a
  # late key is used from the next span. None while the block is off or has no usable key.
  defp current_app_id(%{app_id: {:config, source}}) do
    client = Appcues.Agent.block_client(source)
    if client.enabled, do: client.app_id
  end

  defp current_app_id(config), do: config[:app_id]

  defp not_started(reason) do
    Logger.warning(
      "Appcues.Agent.Tracing didn't start, so no spans go to Appcues: #{inspect(reason)}. " <>
        "This version of opentelemetry may not be supported."
    )

    {:error, reason}
  end

  # Every span is kept, but one in another app's turn (that app's processor keeps it) and the
  # SDK's own requests'. `should_export_span` decides at the end. Other processors still get every
  # span.
  @doc false
  def on_start(ctx, span, config) do
    live = live(config)
    if kept?(ctx, live), do: Kept.put(kept_key(live), span_id(span))
    :otel_batch_processor.on_start(ctx, span, config)
  end

  defp kept?(ctx, config) do
    app_id = current_app_id(config)

    cond do
      app_id == nil or Span.suppressed?(ctx) -> false
      app = Span.app(ctx) -> app == app_id
      true -> true
    end
  end

  # Always `true`, whether the span was kept, taken or dropped (an unsampled span, a disabled or
  # missing table): the tracer stops calling the processors after one that returns anything else,
  # so they would lose the span too. Only a span the table took is counted, so flush waits for it.
  @doc false
  def on_end(span, config) do
    # One read of the current start: the span is checked against it and put in its table only.
    live = live(config)

    if Kept.take(kept_key(live), span_id(span)) and export?(span, config) and
         :otel_batch_processor.on_end(span, live) == true,
       do: :counters.add(config.counters, 1, 1)

    true
  end

  # The span record's id: `#span{}`'s second field.
  defp span_id(span), do: elem(span, 2)

  # The `should_export_span` rule's answer; a failure is `false`, and reported.
  defp export?(span, config) do
    case config.should_export_span.(span_view(span)) do
      answer when is_boolean(answer) -> answer
      _other -> export_failed(config, :not_boolean)
    end
  rescue
    exception -> export_failed(config, exception.__struct__)
  catch
    kind, _reason -> export_failed(config, kind)
  end

  defp export_failed(config, reason) do
    Appcues.Agent.report(on_error(config.on_error), :traces, {:traces, reason})

    false
  end

  # The span as `t:span/0`. `#span{}` gained `parent_span_is_remote` before `name` in a later
  # opentelemetry, so the fields after it move by one; the scope is always last.
  defp span_view(span) do
    shift = tuple_size(span) - 16

    %{
      name: to_string(elem(span, 5 + shift)),
      kind: elem(span, 6 + shift),
      attributes: span |> elem(9 + shift) |> attribute_map(),
      instrumentation_scope: span |> elem(tuple_size(span) - 1) |> scope_name()
    }
  end

  defp attribute_map(attributes) do
    for {key, value} <- :otel_attributes.map(attributes),
        into: %{},
        do: {to_string(key), value}
  rescue
    _ -> %{}
  end

  # `#instrumentation_scope{name, version, schema_url}`.
  defp scope_name({:instrumentation_scope, name, _version, _schema_url}) when name != :undefined,
    do: to_string(name)

  defp scope_name(_scope), do: nil

  # What the processor keeps spans under.
  defp kept_key(config), do: config.name

  @doc false
  def force_flush(config), do: :otel_batch_processor.force_flush(live(config))

  # The exporter (`:otel_exporter_traces`).

  @doc false
  # A block's exporter reads the block at each export (see `export/3`).
  def init(%{config: _source} = opts),
    do: exporter(Map.merge(opts, %{url: nil, authorization: nil}))

  def init(opts), do: exporter(opts)

  defp exporter(opts) do
    # Req's pool serves the exports; OpenTelemetry may start before it.
    _ = Application.ensure_all_started(:req)

    {:ok,
     %{
       config: opts[:config],
       url: opts.url,
       headers: [
         {"content-type", "application/x-protobuf"},
         {"content-encoding", "gzip"},
         {"user-agent", @user_agent}
       ],
       authorization: opts.authorization,
       on_error: opts[:on_error],
       settle: opts[:settle],
       # One deadline for a send's requests, at 4/5 of the processor's export timeout. Each
       # attempt, connecting included, is cut off at the time left.
       timeout: div(Map.get(opts, :timeout, @exporting_timeout) * 4, 5)
     }}
  end

  # Never raises: its state holds the key, and a processor logs a raising export's arguments.
  # The spans are sent from a process of their own, which counts them once sent or failed even
  # when the processor kills the export.
  @doc false
  def export(tab, resource, %{config: source} = state) when source != nil do
    # The block's client at this export: off, or no usable key, drops the batch; a rotated key
    # or a changed endpoint is used from now on.
    client = Appcues.Agent.block_client(source)

    if client.enabled,
      do: export(tab, resource, Map.merge(%{state | config: nil}, exporter_opts(client))),
      else: drop(tab, state)
  end

  def export(tab, resource, state) do
    number = number(state)
    # The table itself, not its name: when the processor kills a slow export it deletes this
    # table and makes a new one under the name, whose rows aren't this export's.
    tid = if is_atom(tab), do: :ets.whereis(tab), else: tab
    spans = :ets.tab2list(tid)
    copied = length(spans)
    keypos = :ets.info(tid, :keypos)
    # The late rows as last seen here, for the send to count if the table is gone by then.
    late = :atomics.new(1, [])
    Process.put({__MODULE__, :late}, late)
    caller = self()
    ref = make_ref()

    count_late = fn ->
      case late_rows(tid, copied) do
        :gone -> :atomics.get(late, 1)
        rows -> rows
      end
    end

    {_pid, monitor} =
      spawn_monitor(fn ->
        send(caller, {ref, send_spans(spans, {keypos, number, count_late}, resource, state)})
      end)

    await_send(ref, monitor, {tid, copied, late})
  rescue
    _ -> :error
  end

  # The send's result. Until then, the late rows are noted every 10 ms: this process owns the
  # table, so it is deleted if the processor kills it, and the send can't count them after.
  defp await_send(ref, monitor, {tid, copied, late} = table) do
    case late_rows(tid, copied) do
      :gone -> :ok
      rows -> :atomics.put(late, 1, rows)
    end

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        :error
    after
      10 -> await_send(ref, monitor, table)
    end
  end

  # The rows the tracer added to the table after `copied` were copied, or `:gone`.
  defp late_rows(tab, copied) do
    case :ets.info(tab, :size) do
      size when is_integer(size) -> max(size - copied, 0)
      :undefined -> :gone
    end
  end

  # Every request gets its first attempt before any is retried, so a retry never takes a later
  # request's time. The export's first failure is reported, once.
  defp send_spans(spans, {keypos, number, count_late}, resource, state) do
    now = System.monotonic_time(:millisecond)
    # Retries end within `@retry_cap` of the batch's start, so the processor's one batch at a time
    # doesn't back up; the first attempt at each request keeps the whole send deadline.
    deadlines = {now + state.timeout, now + min(@retry_cap, state.timeout)}

    spans
    |> Enum.chunk_every(@batch_size)
    |> Enum.flat_map(&bodies(&1, keypos, resource))
    |> Enum.map(fn
      {:body, body} -> {body, attempt(body, state, deadlines, 1)}
      error -> {nil, error}
    end)
    |> Enum.map(fn
      {body, {:retry, error, retry_after}} ->
        retry(body, state, deadlines, {1, error, retry_after})

      {_body, result} ->
        result
    end)
    |> Enum.find(:ok, &(&1 != :ok))
    |> report(state)
  rescue
    exception -> report({:error, {:exception, exception.__struct__}}, state)
  catch
    kind, _ -> report({:error, kind}, state)
  after
    settle(state, number, length(spans), count_late)
  end

  # The export's number, in this start's order. Exports run one at a time, so the add and the
  # read aren't interleaved.
  defp number(%{settle: settle}) when settle != nil do
    :counters.add(settle, 2, 1)
    :counters.get(settle, 2)
  end

  defp number(_state), do: nil

  # Count an export's spans as handled once every earlier export has been: the ones it copied,
  # and any the tracer added to its table after the copy, which the processor drops with the
  # table. An earlier send ends by its deadline, 4/5 of the export timeout, so the wait is bounded.
  defp settle(%{settle: settle} = state, number, copied, count_late) when settle != nil do
    wait_turn(settle, number, System.monotonic_time(:millisecond) + 2 * state.timeout)
    :counters.add(settle, 1, copied + count_late.())
    :counters.put(settle, 3, max(number, :counters.get(settle, 3)))
  end

  defp settle(_state, _number, _copied, _count_late), do: :ok

  # The batch's spans are counted as handled, and not sent.
  defp drop(tab, state) do
    tid = if is_atom(tab), do: :ets.whereis(tab), else: tab
    settle(state, number(state), 0, fn -> with :gone <- late_rows(tid, 0), do: 0 end)
    :ok
  end

  defp wait_turn(settle, number, deadline) do
    unless :counters.get(settle, 3) >= number - 1 or
             System.monotonic_time(:millisecond) >= deadline do
      Process.sleep(1)
      wait_turn(settle, number, deadline)
    end
  end

  # A chunk's request bodies: one, or, when it would be over Appcues' limit, its halves'. A span
  # over the limit alone is the only one dropped.
  defp bodies(spans, keypos, resource) do
    case encode(spans, keypos, resource) do
      :empty ->
        []

      body when byte_size(body) <= @max_request_bytes ->
        [{:body, body}]

      body when length(spans) == 1 ->
        [{:error, {:too_large, byte_size(body)}}]

      _body ->
        {first, second} = Enum.split(spans, div(length(spans), 2))
        bodies(first, keypos, resource) ++ bodies(second, keypos, resource)
    end
  end

  # The spans as an OTLP export request, protobuf, or `:empty`.
  defp encode(spans, keypos, resource) do
    # A chunk keeps the table's shape, so the stock encoding reads it.
    chunk = :ets.new(__MODULE__, [:duplicate_bag, keypos: keypos])
    :ets.insert(chunk, spans)

    try do
      case :otel_otlp_traces.to_proto(chunk, resource) do
        :empty ->
          :empty

        proto ->
          proto
          |> :opentelemetry_exporter_trace_service_pb.encode_msg(:export_trace_service_request)
          |> IO.iodata_to_binary()
      end
    after
      :ets.delete(chunk)
    end
  end

  # One attempt at a request: `:ok`, an error, or `{:retry, error, retry_after}`. The first
  # attempt has until the send deadline, a retry until the retry deadline too. With no time
  # left the request isn't sent, and it fails as a timeout.
  defp attempt(body, state, {deadline, retry_deadline}, attempt) do
    timeout =
      if attempt == 1,
        do: remaining(deadline),
        else: min(remaining(deadline), remaining(retry_deadline))

    if timeout == 0, do: {:error, :timeout}, else: post(body, state, timeout)
  end

  # A request answered 429, 502, 503, 504 or lost to a transport error is tried again, up to
  # `@attempts` in all, as the stock OTLP exporters retry, after a jittered backoff or the
  # answer's `Retry-After`, while that fits before the retry deadline. A timeout isn't tried
  # again: it spent the time already. A redirect is a failure, never followed. Only the last
  # attempt's failure is reported.
  defp retry(body, state, {_deadline, retry_deadline} = deadlines, {attempt, error, retry_after}) do
    delay = retry_after || backoff(attempt)

    if attempt < @attempts and delay < remaining(retry_deadline) do
      Process.sleep(delay)

      case attempt(body, state, deadlines, attempt + 1) do
        {:retry, error, retry_after} ->
          retry(body, state, deadlines, {attempt + 1, error, retry_after})

        result ->
          result
      end
    else
      error
    end
  end

  # 500 ms, then 1 s, each cut by up to half at random, so many processors don't retry together.
  defp backoff(attempt) do
    delay = @retry_base * Integer.pow(2, attempt - 1)
    delay - :rand.uniform(div(delay, 2))
  end

  # The request runs in a process of its own, killed at `timeout`, so connecting and every wait
  # for the answer fit in it: Req's own timeout bounds each wait for data, not the whole request.
  # Monitored, not linked, so a crash there is a failed attempt and the send still counts.
  defp post(body, state, timeout) do
    headers = [{"authorization", state.authorization.()} | state.headers]

    caller = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          Span.suppressed(fn -> HTTP.request(state.url, headers, :zlib.gzip(body), timeout) end)

        send(caller, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        answer(result)

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        {:retry, {:error, {:transport, :exit}}, nil}
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        # An answer sent just before the kill is dropped with the attempt.
        receive do
          {^ref, _result} -> :ok
        after
          0 -> :ok
        end

        {:error, :timeout}
    end
  end

  defp answer(result) do
    case result do
      {:ok, status, _body, _headers} when status in 200..202 ->
        :ok

      # The status only, never the body, as for every other endpoint.
      {:ok, status, _body, headers} when status in @retry_statuses ->
        {:retry, {:error, {:http, status}}, retry_after(headers)}

      {:ok, status, _body, _headers} ->
        {:error, {:http, status}}

      {:error, :timeout} ->
        {:error, :timeout}

      {:error, reason} ->
        {:retry, {:error, {:transport, reason}}, nil}
    end
  end

  # `Retry-After` in seconds, as ms; nil for none, or for an HTTP date, which takes the backoff.
  defp retry_after(headers) do
    with [value | _] <- Map.get(headers, "retry-after"),
         {seconds, ""} when seconds >= 0 <- Integer.parse(String.trim(value)) do
      seconds * 1_000
    else
      _ -> nil
    end
  end

  # The error never holds the request, so never the key.
  defp report(:ok, _state), do: :ok

  defp report({:error, error}, state) do
    Appcues.Agent.report(state[:on_error], :traces, error)
    :error
  end

  @doc false
  def shutdown(_state), do: :ok

  @doc false
  # Whether an Appcues processor that may send is registered: one with a key, or one whose
  # exporter read a block with one.
  @spec sending?() :: boolean()
  def sending? do
    Enum.any?(registered(), fn config ->
      current_app_id(config) != nil and Process.whereis(config.reg_name) != nil
    end)
  end

  @doc false
  # Wait until each running processor has handled the spans it had taken before the call, or
  # until `deadline` (monotonic milliseconds, or `:infinity`). The target is read before the
  # flush is asked for, so it never includes a span the flush missed.
  # Returns the spans each processor hadn't handled at the deadline, as
  # `[{on_error, count}]`: `[]` when all are handled.
  @spec await(integer() | :infinity) :: [{term(), pos_integer()}]
  def await(deadline) do
    pending =
      for %{counters: counters, settle: settle, reg_name: reg_name} = config <- registered(),
          current_app_id(config) != nil,
          pid = Process.whereis(reg_name) do
        taken = :counters.get(counters, 1)
        force_flush(config)
        %{settle: settle, taken: taken, reg_name: reg_name, pid: pid, on_error: config[:on_error]}
      end

    wait(pending, deadline)
  end

  defp wait(pending, deadline) do
    case Enum.reject(pending, &settled?/1) do
      [] ->
        []

      pending ->
        if remaining(deadline) == 0 do
          for target <- pending,
              do: {on_error(target.on_error), target.taken - :counters.get(target.settle, 1)}
        else
          Process.sleep(min(remaining(deadline), 5))
          wait(pending, deadline)
        end
    end
  end

  # Its spans are handled, or its processor is gone: a flush never waits on a processor that
  # died or restarted, whose unsent spans went with it. That is reported.
  defp settled?(%{settle: settle, taken: taken} = target) do
    cond do
      :counters.get(settle, 1) >= taken ->
        true

      Process.whereis(target.reg_name) != target.pid ->
        unsettled = taken - :counters.get(settle, 1)

        Appcues.Agent.report(
          on_error(target.on_error),
          :traces,
          {:processor_restarted, unsettled}
        )

        true

      true ->
        false
    end
  end

  defp on_error({:config, source}), do: Appcues.Agent.block_client(source).on_error
  defp on_error(on_error), do: on_error

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
