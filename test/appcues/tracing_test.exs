defmodule Appcues.TracingTest do
  # Export to /v1/traces through a running Appcues processor, against an
  # in-process HTTP server. Not async: some tests set OS environment variables.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Appcues.Agent
  alias Appcues.Agent.Tracing
  alias Appcues.Agent.Tracing.Kept
  alias Appcues.{TestHTTP, TestSpans, TestTee}

  require OpenTelemetry.Tracer, as: Tracer
  require Record

  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  @key "agent-app-1:test-secret"

  # No write outlives its test: see `Appcues.TestWrites`.
  setup :drain_writes
  defp drain_writes(context), do: Appcues.TestWrites.drain_on_exit(context)

  @ok "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n"

  # A server that answers `reply` to every request and sends the test each one as
  # `{:request, url, path, headers, body}`, the body inflated.
  defp server(reply \\ @ok) do
    test = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    url = "http://127.0.0.1:#{port}"
    pid = spawn_link(fn -> accept(listen, {test, url, reply}) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    url
  end

  defp accept(listen, server) do
    {:ok, socket} = :gen_tcp.accept(listen)
    serve(socket, server, "")
    accept(listen, server)
  end

  defp serve(socket, {test, url, reply} = server, buffer) do
    with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000) do
      buffer = buffer <> data

      case String.split(buffer, "\r\n\r\n", parts: 2) do
        [head, body] ->
          [request_line | lines] = String.split(head, "\r\n")
          [_method, path, _version] = String.split(request_line, " ")

          headers =
            Map.new(lines, fn line ->
              [name, value] = String.split(line, ":", parts: 2)
              {String.downcase(name), String.trim(value)}
            end)

          length = String.to_integer(headers["content-length"] || "0")
          body = read_body(socket, body, length)
          body = if headers["content-encoding"] == "gzip", do: :zlib.gunzip(body), else: body
          send(test, {:request, url, path, headers, body})
          # `:silent` never answers; `{:after, ms, reply}` answers late; `{:gate, reply}` sends
          # the test `{:gated, url, pid}` and answers once the test sends `pid` `:open`;
          # `{:sequence, replies}` answers each request with the next, then the last again;
          # `{:dribble, ms, reply}` sends the reply a byte every `ms`.
          case reply do
            {:sequence, replies} ->
              [reply | rest] = Process.get(:sequence, replies)
              Process.put(:sequence, if(rest == [], do: [reply], else: rest))
              :gen_tcp.send(socket, reply)

            :silent ->
              Process.sleep(:infinity)

            {:dribble, ms, reply} ->
              for <<byte <- reply>> do
                Process.sleep(ms)
                :gen_tcp.send(socket, <<byte>>)
              end

            {:gate, reply} ->
              send(test, {:gated, url, self()})

              receive do
                :open -> :gen_tcp.send(socket, reply)
              end

            {:after, ms, reply} ->
              Process.sleep(ms)
              :gen_tcp.send(socket, reply)

            reply ->
              :gen_tcp.send(socket, reply)
          end

          serve(socket, server, "")

        [_partial] ->
          serve(socket, server, buffer)
      end
    end
  end

  defp read_body(_socket, body, length) when byte_size(body) >= length, do: body

  defp read_body(socket, body, length) do
    {:ok, more} = :gen_tcp.recv(socket, 0, 5_000)
    read_body(socket, body <> more, length)
  end

  # `count` ended span records: a turn and a tool call, repeated.
  defp records(count) do
    TestSpans.reset()
    TestHTTP.start()
    client = Agent.init(app_key: @key, http: TestHTTP)
    session = Agent.session("user-1", session_id: "sid-1")

    Agent.with_turn(session, [client: client], fn turn ->
      turn |> Agent.start_tool_call("lookup") |> Agent.end_span()
    end)

    TestSpans.records() |> Stream.cycle() |> Enum.take(count)
  end

  # A running Appcues processor for `url`, as the tracer provider starts it, that exports only
  # when flushed.
  defp processor(url, opts \\ %{}) do
    {Tracing, config} = processor_config(url, opts)

    {:ok, pid, config} = Tracing.start_link(config)
    # Past its start, so it takes spans.
    :sys.get_state(pid)
    config
  end

  # End `count` spans through the processor, as the tracer provider does, then flush.
  defp processor_config(url, opts) do
    test = self()
    on_error = &send(test, {:failure, &1})
    {Tracing, config} = Tracing.processor(app_key: @key, endpoint: url, on_error: on_error)

    {Tracing,
     config
     |> Map.merge(%{
       name: ~c"appcues-test-#{System.unique_integer([:positive])}",
       scheduled_delay_ms: 3_600_000
     })
     |> Map.merge(opts)}
  end

  # What the tracer does with an agent span of the processor's app: `on_start` in a context naming
  # the app, then `on_end`.
  defp take(record, config) do
    # A block's processor routes by the app id its exporter read: this module's key's.
    app_id = with {:config, _source} <- config.app_id, do: "agent-app-1"
    ctx = Appcues.Agent.Span.with_app(:otel_ctx.new(), app_id)
    Tracing.on_start(ctx, record, config)
    Tracing.on_end(record, config)
  end

  # The processor's counts: spans taken, spans the exporter handled.
  defp counts(config) do
    %{counters: counters, settle: settle} =
      Tracing.registered(config.name)

    {:counters.get(counters, 1), :counters.get(settle, 1)}
  end

  defp export(url, count) do
    config = processor(url)
    for record <- records(count), do: assert(take(record, config))
    assert Agent.flush() == :ok
  end

  test "the processor exports protobuf to /v1/traces with the key and gzip, at most 128 spans a request, and flush waits until they are sent" do
    url = server()

    assert {Tracing, %{exporter: {Tracing, opts}}} =
             Tracing.processor(app_key: @key, endpoint: "https://otlp.eu.appcues.net")

    assert opts.url == "https://otlp.eu.appcues.net/v1/traces"
    assert opts.authorization.() == "Bearer #{@key}"

    export(url, 130)

    # Received before flush returned.
    assert_received {:request, ^url, "/v1/traces", headers, first}
    assert_received {:request, ^url, "/v1/traces", _headers, second}
    refute_received {:request, _, _, _, _}

    assert headers["authorization"] == "Bearer #{@key}"
    assert headers["content-type"] == "application/x-protobuf"
    assert headers["content-encoding"] == "gzip"
    assert headers["user-agent"] =~ "appcues-agent-elixir/"

    for body <- [first, second] do
      assert body =~ "invoke_agent"
      assert body =~ "appcues_agent"
    end

    # 128 spans, then 2.
    assert count(first, "execute_tool lookup") + count(second, "execute_tool lookup") == 65
    assert count(first, "execute_tool lookup") == 64
  end

  test "processor/0 reads config :appcues_agent as spans start and at export, not when the term is built, and exports with those values" do
    url = server()
    test = self()
    on_error = &send(test, {:failure, &1})
    # The term carries no value: runtime.exs builds it before the block is applied.
    assert {Tracing, %{exporter: {Tracing, exporter}}} =
             Tracing.processor()

    assert exporter == %{config: :appcues_agent}

    Application.put_all_env(appcues_agent: [app_key: @key, endpoint: url, on_error: on_error])

    on_exit(fn ->
      for key <- [:app_key, :endpoint, :on_error],
          do: Application.delete_env(:appcues_agent, key)
    end)

    {Tracing, config} = Tracing.processor()

    config =
      Map.merge(config, %{
        name: ~c"appcues-test-config-#{System.unique_integer([:positive])}",
        scheduled_delay_ms: 3_600_000
      })

    {:ok, pid, config} = Tracing.start_link(config)
    :sys.get_state(pid)

    for record <- records(2), do: assert(take(record, config))
    assert Agent.flush() == :ok

    assert_received {:request, ^url, "/v1/traces", headers, _body}
    assert headers["authorization"] == "Bearer #{@key}"
    assert counts(config) == {2, 2}
  end

  test "a batch over Appcues' 4,000,000-byte limit is split, and a span over it alone is dropped and reported" do
    url = server()
    config = processor(url)
    TestSpans.reset()
    TestHTTP.start()
    client = Agent.init(app_key: @key, http: TestHTTP)
    session = Agent.session("user-1", session_id: "sid-1")
    inputs = [{"a", 1_500_000}, {"b", 1_500_000}, {"c", 1_500_000}, {"d", 4_100_000}]

    for {char, size} <- inputs do
      input = String.duplicate(char, size)
      Agent.with_turn(session, [input: input, client: client], fn _turn -> :ok end)
    end

    for record <- TestSpans.records(), do: assert(take(record, config))
    assert Agent.flush() == :ok

    bodies =
      Stream.repeatedly(fn ->
        receive(do: ({:request, ^url, _, _, body} -> body), after: (0 -> nil))
      end)
      |> Enum.take_while(& &1)

    assert length(bodies) >= 2
    for body <- bodies, do: assert(byte_size(body) <= 4_000_000)

    sent =
      for {char, _} <- inputs, Enum.any?(bodies, &(&1 =~ String.duplicate(char, 1_000))), do: char

    assert sent == ["a", "b", "c"]

    assert_received {:failure, %{endpoint: :traces, status: nil, error: {:too_large, bytes}}}
    assert bytes > 4_000_000
    refute_received {:failure, _}
    assert counts(config) == {4, 4}
  end

  test "a processor that can't start returns an error and says why, so OpenTelemetry drops it and the app starts" do
    {Tracing, config} = Tracing.processor(app_key: @key)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # No name: what an opentelemetry this module doesn't fit could hand it.
        assert {:error, _reason} = Tracing.start_link(config)
      end)

    assert log =~ "Appcues.Agent.Tracing didn't start, so no spans go to Appcues"
    refute log =~ "test-secret"
  end

  test "shutdown sends a pending write and a pending span before it returns" do
    # The span waits for a flush; the write answers late.
    url = server()
    config = processor(url)
    [record] = records(1)
    test = self()

    TestHTTP.start(fn call ->
      Process.sleep(300)
      send(test, {:written, call.url, call.body["name"]})
      {:ok, %{status: 200, body: %{}}}
    end)

    client = Agent.init(app_key: @key, http: TestHTTP)
    session = Agent.session("user-1", session_id: "sid-1")
    assert Agent.score(session, "user_feedback", value: true, client: client) == :ok
    assert take(record, config)

    assert Agent.shutdown() == :ok
    assert_received {:request, ^url, "/v1/traces", _headers, _body}
    assert counts(config) == {1, 1}

    assert_received {:written, "https://otlp.appcues.net/v1/agent/score", "user_feedback"}
  end

  test "OTEL_TRACES_EXPORTER and traces_exporter don't replace the Appcues exporter" do
    appcues = Tracing.processor(app_key: @key)
    stock = {:otel_batch_processor, %{exporter: {:otel_exporter_pid, :stock}}}
    System.put_env("OTEL_TRACES_EXPORTER", "otlp")
    on_exit(fn -> System.delete_env("OTEL_TRACES_EXPORTER") end)

    for env <- [[], [traces_exporter: {:otel_exporter_pid, :other}]] do
      merged = :otel_configuration.merge_with_os([processors: [appcues, stock]] ++ env)
      # The stock processor's exporter is replaced; the Appcues processor is kept as it is.
      assert [^appcues, {:otel_batch_processor, %{exporter: replaced}}] = merged.processors
      refute replaced == {:otel_exporter_pid, :stock}
    end
  end

  test "the export reaches the Appcues URL with only the SDK's Authorization, whatever OTEL_EXPORTER_OTLP_* says" do
    url = server()
    elsewhere = server()

    settings = %{
      "ENDPOINT" => elsewhere,
      "HEADERS" => "authorization=Bearer langfuse-key,x-other=1",
      "PROTOCOL" => "grpc",
      "COMPRESSION" => "none",
      "TIMEOUT" => "1",
      "INSECURE" => "true",
      "CERTIFICATE" => "/nonexistent/ca.pem",
      "CLIENT_KEY" => "/nonexistent/key.pem",
      "CLIENT_CERTIFICATE" => "/nonexistent/cert.pem"
    }

    env =
      for {name, value} <- settings,
          prefix <- ["OTEL_EXPORTER_OTLP_", "OTEL_EXPORTER_OTLP_TRACES_"],
          into: %{},
          do: {prefix <> name, if(name == "ENDPOINT", do: value <> "/v1/traces", else: value)}

    assert map_size(env) == 18
    System.put_env(env)
    Application.put_env(:opentelemetry_exporter, :otlp_endpoint, elsewhere)
    Application.put_env(:opentelemetry_exporter, :otlp_headers, [{"x-other", "1"}])

    on_exit(fn ->
      Enum.each(env, fn {name, _} -> System.delete_env(name) end)
      Application.delete_env(:opentelemetry_exporter, :otlp_endpoint)
      Application.delete_env(:opentelemetry_exporter, :otlp_headers)
    end)

    # The stock exporter would replace the configured headers, endpoint and protocol with them.
    # (Its merge raises a KeyError on the floor's opentelemetry 1.5, so there it isn't shown.)
    try do
      :otel_exporter_traces_otlp.merge_with_environment(%{headers: [{"authorization", "x"}]})
    rescue
      KeyError -> nil
    else
      stock ->
        assert {~c"authorization", ~c"Bearer langfuse-key"} in stock.headers
        assert stock.protocol == :grpc
    end

    export(url, 1)

    assert_received {:request, ^url, "/v1/traces", headers, _body}
    refute_received {:request, _, _, _, _}
    assert headers["authorization"] == "Bearer #{@key}"
    assert headers["content-encoding"] == "gzip"
    refute Map.has_key?(headers, "x-other")
  end

  test "the exporter follows no redirect, so the key never goes to another host, and reports it" do
    elsewhere = server()

    url =
      server(
        "HTTP/1.1 307 Temporary Redirect\r\nlocation: #{elsewhere}/stolen\r\ncontent-length: 0\r\n\r\n"
      )

    export(url, 1)

    assert_received {:request, ^url, "/v1/traces", _headers, _body}
    refute_received {:request, ^elsewhere, _, _, _}
    # Not followed, so a failed export.
    assert_received {:failure, %{endpoint: :traces, status: 307, error: {:http, 307}}}
  end

  @unavailable "HTTP/1.1 503 Service Unavailable\r\nretry-after: 0\r\ncontent-length: 0\r\n\r\n"

  # The requests `url` got so far.
  defp requests(url, count \\ 0) do
    receive do
      {:request, ^url, "/v1/traces", _headers, _body} -> requests(url, count + 1)
    after
      0 -> count
    end
  end

  test "an export answered 503 is sent again after its Retry-After, and a sent retry reports nothing" do
    url = server({:sequence, [@unavailable, @ok]})
    export(url, 1)

    assert requests(url) == 2
    refute_received {:failure, _}
  end

  # The span count of each request to `url`, in the order they came.
  defp span_counts(url, counts \\ []) do
    receive do
      {:request, ^url, "/v1/traces", _headers, body} ->
        request =
          :opentelemetry_exporter_trace_service_pb.decode_msg(body, :export_trace_service_request)

        count =
          for resource <- request.resource_spans, scope <- resource.scope_spans, reduce: 0 do
            acc -> acc + length(scope.spans)
          end

        span_counts(url, [count | counts])
    after
      0 -> Enum.reverse(counts)
    end
  end

  test "every request gets its first attempt before any is retried, so a retry never takes a later one's time" do
    retry_after =
      "HTTP/1.1 503 Service Unavailable\r\nretry-after: 1\r\ncontent-length: 0\r\n\r\n"

    url = server({:sequence, [retry_after, @ok]})
    # 130 spans: a request of 128, answered 503, then one of 2, before the 128 are sent again.
    export(url, 130)

    assert span_counts(url) == [128, 2, 128]
    refute_received {:failure, _}
  end

  test "an attempt ends at its deadline, connecting and every wait included, even when data keeps coming" do
    # The answer comes a byte every 100 ms, about 4 s in all: each wait for data is short, but the
    # whole request isn't.
    url = server({:dribble, 100, @ok})
    test = self()
    authorization = fn -> "Bearer #{@key}" end
    on_error = &send(test, {:failure, &1})
    opts = %{url: url <> "/v1/traces", authorization: authorization, on_error: on_error}
    # A send deadline of 800 ms, 4/5 of the timeout.
    {:ok, state} = Tracing.init(Map.put(opts, :timeout, 1_000))
    table = span_table(1)

    {elapsed, :error} =
      :timer.tc(fn -> Tracing.export(table, :otel_resource.create([]), state) end, :millisecond)

    assert elapsed < 1_500
    assert_received {:failure, %{endpoint: :traces, status: nil, error: :timeout}}
    refute_received {:failure, _}
  end

  test "without Retry-After the retry waits a jittered backoff, under a second" do
    url = server({:sequence, ["HTTP/1.1 502 Bad Gateway\r\ncontent-length: 0\r\n\r\n", @ok]})
    {elapsed, _flushed} = :timer.tc(fn -> export(url, 1) end, :millisecond)

    assert requests(url) == 2
    assert elapsed >= 250 and elapsed < 2_000
    refute_received {:failure, _}
  end

  test "an export answered 503 three times is reported once, after three attempts within the cap" do
    url = server(@unavailable)
    {elapsed, _flushed} = :timer.tc(fn -> export(url, 1) end, :millisecond)

    assert requests(url) == 3
    assert elapsed < 8_000
    assert_received {:failure, %{endpoint: :traces, status: 503, error: {:http, 503}}}
    refute_received {:failure, _}
  end

  test "a Retry-After past the cap isn't waited for: the export gives up and reports once" do
    url = server("HTTP/1.1 429 Too Many Requests\r\nretry-after: 60\r\ncontent-length: 0\r\n\r\n")
    {elapsed, _flushed} = :timer.tc(fn -> export(url, 1) end, :millisecond)

    assert requests(url) == 1
    assert elapsed < 2_000
    assert_received {:failure, %{endpoint: :traces, status: 429}}
    refute_received {:failure, _}
  end

  test "a 401, a 500 and a redirect are failures, never tried again" do
    for reply <- [
          "HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\n\r\n",
          "HTTP/1.1 500 Oops\r\ncontent-length: 0\r\n\r\n",
          "HTTP/1.1 307 Temporary Redirect\r\nlocation: http://127.0.0.1:1/\r\ncontent-length: 0\r\n\r\n"
        ] do
      url = server(reply)
      export(url, 1)

      assert requests(url) == 1
      assert_received {:failure, %{endpoint: :traces, error: {:http, _status}}}
      refute_received {:failure, _}
    end
  end

  test "an export that fails reports once to on_error with its status, never the key; a sent one reports nothing" do
    unauthorized = "HTTP/1.1 401 Unauthorized\r\ncontent-length: 12\r\n\r\nno such key."
    # 300 spans: three requests, one report.
    export(server(unauthorized), 300)

    assert_received {:failure,
                     %{endpoint: :traces, status: 401, error: {:http, 401}} =
                       failure}

    refute_received {:failure, _}
    refute inspect(failure) =~ "test-secret"
    refute inspect(failure) =~ "no such key"

    export(server(), 300)
    refute_received {:failure, _}

    export("http://127.0.0.1:1", 1)
    assert_received {:failure, %{endpoint: :traces, status: nil, error: {:transport, reason}}}
    refute inspect(reason) =~ "test-secret"
  end

  test "a failed export reports the status only, never the body, as :context does" do
    json = ~s({"error":"invalid key"})

    reply =
      "HTTP/1.1 401 Unauthorized\r\ncontent-type: application/json\r\n" <>
        "content-length: #{byte_size(json)}\r\n\r\n" <> json

    export(server(reply), 1)
    assert_received {:failure, %{endpoint: :traces, status: 401, error: {:http, 401}}}

    export(server("HTTP/1.1 502 Bad Gateway\r\ncontent-length: 8\r\n\r\nupstream"), 1)
    assert_received {:failure, %{endpoint: :traces, status: 502, error: {:http, 502}}}
  end

  test "the default transport reads a gzip-encoded context or tool answer like a plain one" do
    test = self()

    gzip = fn json ->
      body = :zlib.gzip(json)

      "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-encoding: gzip\r\n" <>
        "content-length: #{byte_size(body)}\r\n\r\n" <> body
    end

    session = Agent.session("user-1", session_id: "sid-1")

    context =
      Agent.init(
        app_key: @key,
        endpoint: server(gzip.(~s({"items":[{"id":"A","type":"immediate","body":"zipped"}]}))),
        on_error: &send(test, {:failure, &1})
      )

    assert Agent.context(session, client: context).text =~ "zipped"

    tool =
      Agent.init(
        app_key: @key,
        endpoint: server(gzip.(~s({"text":"from gzip"}))),
        on_error: &send(test, {:failure, &1})
      )

    assert Agent.handle_tool_call(session, %{}, client: tool) == {:ok, "from gzip"}
    refute_received {:failure, _}
  end

  test "an on_error that raises breaks nothing" do
    {Tracing, config} =
      processor_config(server("HTTP/1.1 500 Oops\r\ncontent-length: 0\r\n\r\n"), %{})

    {exporter, opts} = config.exporter
    config = %{config | exporter: {exporter, %{opts | on_error: fn _ -> raise "boom" end}}}
    {:ok, pid, config} = Tracing.start_link(config)
    :sys.get_state(pid)
    assert take(hd(records(1)), config)
    assert Agent.flush() == :ok
    assert counts(config) == {1, 1}
  end

  test "export returns :error and never raises with its state, which holds the key" do
    {:ok, state} =
      Tracing.init(%{url: "http://127.0.0.1:1/v1/traces", authorization: fn -> "x" end})

    assert Tracing.export(:no_such_table, :otel_resource.create([]), state) == :error

    table = :ets.new(:spans, [:duplicate_bag, keypos: TestSpans.scope_keypos()])
    :ets.insert(table, records(1))
    assert Tracing.export(table, :otel_resource.create([]), state) == :error
  end

  test "a host that never answers ends the export within the processor's timeout, so flush doesn't lag" do
    url = server(:silent)
    config = processor(url, %{exporting_timeout_ms: 1_000})
    assert take(hd(records(1)), config)

    # Without the request's own timeout, the processor kills the export and flush waits it out.
    assert Agent.flush(20_000) == :ok
    assert_received {:request, ^url, "/v1/traces", _headers, _body}
    assert counts(config) == {1, 1}
  end

  # An exporter state for `url` that counts into `settle`, as a processor start gives it.
  defp exporter_state(url, settle) do
    authorization = fn -> "Bearer #{@key}" end
    opts = %{url: url <> "/v1/traces", authorization: authorization, settle: settle}
    {:ok, state} = Tracing.init(Map.put(opts, :timeout, 10_000))
    state
  end

  defp span_table(count) do
    table = :ets.new(:spans, [:duplicate_bag, :public, keypos: TestSpans.scope_keypos()])
    :ets.insert(table, records(count))
    table
  end

  test "an export killed mid-request is still counted, so flush doesn't lag" do
    url = server({:gate, @ok})
    settle = :counters.new(3, [:atomics])
    state = exporter_state(url, settle)
    table = span_table(2)

    exporting = spawn(fn -> Tracing.export(table, :otel_resource.create([]), state) end)
    assert_receive {:gated, ^url, gate}, 5_000
    # As the batch processor kills an export past its timeout, with the request unanswered.
    Process.exit(exporting, :kill)
    refute Process.alive?(exporting)
    send(gate, :open)

    assert eventually(fn -> :counters.get(settle, 1) == 2 end)
  end

  test "an export killed at its timeout counts its own late rows, never the table remade under its name" do
    url = server({:gate, @ok})
    settle = :counters.new(3, [:atomics])
    state = exporter_state(url, settle)
    name = :"appcues_export_test_#{System.unique_integer([:positive])}"
    test = self()

    # As the batch processor hands a runner its table: the runner owns it, so it goes with it.
    exporting =
      spawn(fn ->
        table =
          :ets.new(name, [:named_table, :duplicate_bag, :public, keypos: TestSpans.scope_keypos()])

        :ets.insert(table, records(2))
        send(test, :exporting)
        Tracing.export(name, :otel_resource.create([]), state)
      end)

    assert_receive :exporting
    assert_receive {:gated, ^url, gate}, 5_000
    # A span the tracer adds after the copy, noted by the export before it is killed.
    :ets.insert(name, hd(records(1)))
    {:dictionary, dictionary} = Process.info(exporting, :dictionary)
    {_key, late} = List.keyfind(dictionary, {Tracing, :late}, 0)
    assert eventually(fn -> :atomics.get(late, 1) == 1 end)

    # The processor kills it, which deletes its table, and makes a new one under the name.
    Process.exit(exporting, :kill)
    refute Process.alive?(exporting)

    remade =
      :ets.new(name, [:named_table, :duplicate_bag, :public, keypos: TestSpans.scope_keypos()])

    :ets.insert(remade, records(5))
    send(gate, :open)

    assert eventually(fn -> not sending?() end)
    assert :counters.get(settle, 1) == 3
  end

  test "flush doesn't wait on a processor that dies before it flushes, and reports the spans it held" do
    url = server()
    {Tracing, config} = processor_config(url, %{})
    start = %{id: :appcues, start: {Tracing, :start_link, [config]}}
    {:ok, sup} = Supervisor.start_link([start], strategy: :one_for_one)
    first = Tracing.registered(config.name)
    old = Process.whereis(first.reg_name)

    assert take(hd(records(1)), first)
    # It can't handle the flush before it dies, so the span goes with it.
    :sys.suspend(old)
    flushing = Task.async(fn -> Agent.flush(:infinity) end)
    assert eventually(fn -> waiting?(flushing.pid) end)
    Process.exit(old, :kill)

    assert Task.yield(flushing, 5_000) == {:ok, :ok}

    assert_received {:failure,
                     %{endpoint: :traces, status: nil, error: {:processor_restarted, 1}}}

    # The test ends only once its supervisor has restarted the processor, then stops it.
    assert eventually(fn ->
             match?(
               [{:appcues, pid, _, _}] when is_pid(pid) and pid != old,
               Supervisor.which_children(sup)
             )
           end)

    :ok = Supervisor.stop(sup)
  end

  # Whether `pid` is waiting in flush for a processor to settle.
  defp waiting?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} -> Enum.any?(frames, &match?({Tracing, :wait, _, _}, &1))
      nil -> false
    end
  end

  test "a later export never settles ahead of an earlier one still in flight" do
    slow = server({:gate, @ok})
    fast = server()
    settle = :counters.new(3, [:atomics])

    spawn(fn ->
      Tracing.export(span_table(1), :otel_resource.create([]), exporter_state(slow, settle))
    end)

    assert_receive {:gated, ^slow, gate}, 5_000

    spawn(fn ->
      Tracing.export(span_table(2), :otel_resource.create([]), exporter_state(fast, settle))
    end)

    assert_receive {:request, ^fast, "/v1/traces", _headers, _body}, 5_000

    # The second send is answered and waits its turn: its two spans don't stand in for the first's.
    assert eventually(&settling?/0)
    assert :counters.get(settle, 1) == 0

    send(gate, :open)
    assert eventually(fn -> :counters.get(settle, 1) == 3 end)
  end

  test "a span the tracer adds to the table after the copy is counted, so flush doesn't wait for it" do
    url = server({:gate, @ok})
    settle = :counters.new(3, [:atomics])
    table = span_table(2)
    [late] = records(1)

    spawn(fn -> Tracing.export(table, :otel_resource.create([]), exporter_state(url, settle)) end)
    assert_receive {:gated, ^url, gate}, 5_000
    :ets.insert(table, late)
    send(gate, :open)

    assert eventually(fn -> :counters.get(settle, 1) == 3 end)
  end

  # Whether a send is waiting for an earlier one to settle.
  defp settling? do
    Enum.any?(Process.list(), fn pid ->
      case Process.info(pid, :current_stacktrace) do
        {:current_stacktrace, frames} ->
          Enum.any?(frames, &match?({Tracing, :wait_turn, _, _}, &1))

        nil ->
          false
      end
    end)
  end

  test "the host's Req defaults never reach the SDK's requests: a global auth doesn't replace the key" do
    url = server()
    previous = Application.fetch_env(:req, :default_options)
    Req.default_options(auth: {:bearer, "host-wide"}, headers: [x_host_wide: "1"])

    on_exit(fn ->
      case previous do
        {:ok, options} -> Application.put_env(:req, :default_options, options)
        :error -> Application.delete_env(:req, :default_options)
      end
    end)

    client = Agent.init(app_key: @key, endpoint: url, on_error: fn _failure -> :ok end)
    Agent.context(Agent.session("user-1", session_id: "sid-1"), client: client)

    assert_receive {:request, ^url, _path, headers, _body}, 5_000
    assert headers["authorization"] == "Bearer #{@key}"
    refute Map.has_key?(headers, "x-host-wide")
  end

  test "after the processor restarts, flush still waits for the spans the tracer ends" do
    url = server({:after, 300, @ok})
    {Tracing, config} = processor_config(url, %{})
    start = %{id: :appcues, start: {Tracing, :start_link, [config]}}
    {:ok, _sup} = Supervisor.start_link([start], strategy: :one_for_one)
    # The config the tracer keeps calling the processor with.
    first = Tracing.registered(config.name)
    old = Process.whereis(first.reg_name)

    Process.exit(old, :kill)
    # The restart registers a start of its own.
    assert eventually(fn -> Tracing.registered(first.name).settle != first.settle end)
    :sys.get_state(Tracing.registered(first.name).reg_name)

    assert take(hd(records(1)), first)
    assert Agent.flush(10_000) == :ok
    assert_received {:request, ^url, "/v1/traces", _headers, _body}
  end

  test "the processor's options and state never show the key, so no crash report or state dump prints it" do
    url = server()
    {Tracing, config} = processor_config(url, %{})
    {:ok, pid, _config} = Tracing.start_link(config)
    :sys.get_state(pid)

    for shown <- [config, :sys.get_state(pid), Tracing.init(elem(config.exporter, 1))],
        do: refute(inspect(shown, limit: :infinity, printable_limit: :infinity) =~ "test-secret")
  end

  test "processors started at once from different processes are each registered, so flush waits for each" do
    url = server()
    test = self()

    starters =
      for _ <- 1..20 do
        {Tracing, config} = processor_config(url, %{})

        spawn(fn ->
          {:ok, _pid, config} = Tracing.start_link(config)
          send(test, {:started, config.name})
          receive do: (:stop -> :ok)
        end)
      end

    on_exit(fn -> for pid <- starters, do: send(pid, :stop) end)

    names =
      for _ <- starters do
        assert_receive {:started, name}, 5_000
        name
      end

    assert Enum.reject(names, &Tracing.registered/1) == []
  end

  test "a send still in flight when the processor restarts doesn't count, so flush waits for later spans" do
    url = server({:gate, @ok})
    {Tracing, config} = processor_config(url, %{})
    start = %{id: :appcues, start: {Tracing, :start_link, [config]}}
    {:ok, _sup} = Supervisor.start_link([start], strategy: :one_for_one)
    first = Tracing.registered(config.name)
    old = Process.whereis(first.reg_name)

    [span] = records(1)
    assert take(span, first)
    Tracing.force_flush(first)
    assert_receive {:gated, ^url, gate}, 5_000

    # Killed with the send in flight, unanswered; the send outlives it.
    Process.exit(old, :kill)
    # The restart registers a start of its own.
    assert eventually(fn -> Tracing.registered(first.name).settle != first.settle end)
    :sys.get_state(Tracing.registered(first.name).reg_name)
    send(gate, :open)
    assert eventually(fn -> not sending?() end)
    assert counts(first) == {1, 1}

    # The old send's credit went nowhere, so flush waits for the new span's send.
    assert take(span, first)
    flushing = Task.async(fn -> Agent.flush(10_000) end)
    assert_receive {:gated, ^url, gate}, 5_000
    assert Task.yield(flushing, 0) == nil
    send(gate, :open)
    assert Task.await(flushing) == :ok
  end

  # Whether a send process is running.
  defp sending? do
    Enum.any?(Process.list(), fn pid ->
      case Process.info(pid, :current_stacktrace) do
        {:current_stacktrace, frames} -> Enum.any?(frames, &match?({Tracing, _, _, _}, &1))
        nil -> false
      end
    end)
  end

  test "the processor's callbacks are compiled without the OpenTelemetry packages, so adding them later works" do
    # A VM with no OpenTelemetry on its code path compiles the module alone.
    script = """
    Mix.start()
    [{module, _}] = Code.compile_file("lib/appcues/agent/tracing.ex")
    result = {Code.ensure_loaded?(:otel_batch_processor), module.module_info(:exports)}
    IO.puts(Base.encode64(:erlang.term_to_binary(result)))
    """

    {output, 0} = System.cmd("elixir", ["-e", script], stderr_to_stdout: true)
    last = output |> String.split("\n", trim: true) |> List.last()
    {loaded, exports} = last |> Base.decode64!() |> :erlang.binary_to_term()

    refute loaded

    for export <- [start_link: 1, on_start: 3, on_end: 2, force_flush: 1, init: 1, export: 3],
        do: assert(export in exports)

    # The only warning is the SDK's own module, compiled apart here.
    refute output =~ ~r/otel|opentelemetry|tls_certificate|behaviour/
  end

  # Whether `check` holds within 5 seconds.
  defp eventually(check, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      check.() -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> wait_then(check, deadline)
    end
  end

  defp wait_then(check, deadline) do
    Process.sleep(10)
    eventually(check, deadline)
  end

  defp count(body, text), do: length(String.split(body, text)) - 1

  # --- Only agent spans, each to its own app ---

  # A running Appcues processor for the app of `key`, registered with the test tracer provider.
  defp app_processor(url, key, opts \\ []) do
    {Tracing, config} = Tracing.processor([app_key: key, endpoint: url] ++ opts)

    config =
      Map.merge(config, %{
        name: ~c"appcues-test-#{System.unique_integer([:positive])}",
        scheduled_delay_ms: 3_600_000
      })

    {:ok, pid, config} = Tracing.start_link(config)
    :sys.get_state(pid)
    config
  end

  # A `should_export_span:` that sends every span, where a test isn't about the default rule.
  defp all(_span), do: true

  # The names of the spans exported to `url` so far, sorted.
  defp exported(url, names \\ []) do
    receive do
      {:request, ^url, "/v1/traces", _headers, body} ->
        exported(url, names ++ span_names(body))
    after
      0 -> Enum.sort(names)
    end
  end

  defp span_names(body) do
    request =
      :opentelemetry_exporter_trace_service_pb.decode_msg(body, :export_trace_service_request)

    for rs <- request.resource_spans, ss <- rs.scope_spans, s <- ss.spans, do: s.name
  end

  defp clients(keys) do
    TestSpans.reset()
    TestHTTP.start()
    for key <- keys, do: Agent.init(app_key: key, http: TestHTTP)
  end

  test "a started turn and the spans started with it in other processes go to its app's processor only" do
    [chat_url, mcp_url] = [server(), server()]
    chat_processor = app_processor(chat_url, "chat-app:secret")
    mcp_processor = app_processor(mcp_url, "mcp-app:secret")
    TestTee.register([{Tracing, chat_processor}, {Tracing, mcp_processor}])
    [chat, _mcp] = clients(["chat-app:secret", "mcp-app:secret"])
    session = Agent.session("user-1", session_id: "sid-1")

    turn = Task.await(Task.async(fn -> Agent.start_turn(session, client: chat) end))

    Task.await(
      Task.async(fn -> turn |> Agent.start_model_call(model: "m") |> Agent.end_span() end)
    )

    Task.await(Task.async(fn -> Agent.end_turn(turn) end))
    assert Agent.flush(10_000) == :ok

    assert exported(chat_url) == ["chat m", "invoke_agent"]
    assert exported(mcp_url) == []
  end

  test "a predicate that sends everything: a span outside a turn goes to each app's processor, one in a turn to its app's only" do
    [chat_url, mcp_url] = [server(), server()]
    chat_processor = app_processor(chat_url, "chat-app:secret", should_export_span: &all/1)
    mcp_processor = app_processor(mcp_url, "mcp-app:secret", should_export_span: &all/1)
    TestTee.register([{Tracing, chat_processor}, {Tracing, mcp_processor}])
    [chat, mcp] = clients(["chat-app:secret", "mcp-app:secret"])
    session = Agent.session("user-1", session_id: "sid-1")

    Tracer.with_span "web request" do
      Agent.with_turn(session, [client: chat], fn turn ->
        Tracer.with_span("customer span in the turn", do: :ok)
        turn |> Agent.start_model_call(model: "m") |> Agent.end_span()
      end)
    end

    session |> Agent.start_mcp_tool_call("search", client: mcp) |> Agent.end_span()
    Task.await(Task.async(fn -> Tracer.with_span("job in a task", do: :ok) end))
    assert Agent.flush(10_000) == :ok

    assert exported(chat_url) ==
             [
               "chat m",
               "customer span in the turn",
               "invoke_agent",
               "job in a task",
               "web request"
             ]

    assert exported(mcp_url) == ["job in a task", "tools/call search", "web request"]
  end

  test "the SDK's own requests (export, context, writes) are never sent, though HTTP instrumentation traces them" do
    url = server()
    TestTee.register([{Tracing, app_processor(url, @key, should_export_span: &all/1)}])
    TestSpans.reset()
    TestHTTP.start()
    handler = "appcues-test-finch-#{System.unique_integer([:positive])}"
    tracer = :opentelemetry.get_tracer(:http_instrumentation)

    # As an HTTP instrumentation does: a span for each request, in the caller's context.
    :telemetry.attach(
      handler,
      [:finch, :request, :stop],
      fn _event, _measurements, _metadata, _config ->
        tracer |> :otel_tracer.start_span("HTTP POST", %{}) |> :otel_span.end_span()
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    api =
      server(~s(HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\n\r\n{}))

    client = Agent.init(app_key: @key, endpoint: api)
    session = Agent.session("user-1", session_id: "sid-1")

    Agent.with_turn(session, [client: client], fn _turn ->
      Agent.context(session, client: client)
      Agent.track(session, "In the turn", %{}, client: client)
    end)

    # From inside an app span, outside a turn: sent, but not the requests made under it.
    Tracer.with_span "app span" do
      Agent.context(session, client: client)
      Agent.identify("user-1", %{}, client: client)
    end

    assert Agent.flush(10_000) == :ok
    # The export's own request is traced too: export again, so its span would be sent if kept.
    Tracer.with_span("after", do: :ok)
    assert Agent.flush(10_000) == :ok

    names = Enum.map(TestSpans.take(), & &1["name"])
    # Context twice, a track, an identify and the exports: each traced by the instrumentation.
    assert Enum.count(names, &(&1 == "HTTP POST")) >= 5

    sent = exported(url)

    assert "invoke_agent" in sent and "app span" in sent and "after" in sent
    refute "HTTP POST" in sent
  end

  test "shutdown waits for a with_turn still running in another process, within its timeout, and sends its turn" do
    url = server()
    TestTee.register([{Tracing, app_processor(url, @key)}])
    [client] = clients([@key])
    session = Agent.session("user-1", session_id: "sid-1")
    test = self()

    # A model call in flight when shutdown starts.
    Task.start(fn ->
      Agent.with_turn(session, [client: client], fn _turn ->
        send(test, :started)
        Process.sleep(300)
      end)
    end)

    assert_receive :started
    started = System.monotonic_time(:millisecond)
    assert Agent.shutdown(5_000) == :ok
    assert System.monotonic_time(:millisecond) - started >= 250
    assert exported(url) == ["invoke_agent"]

    # One that outlasts the timeout doesn't hold shutdown past it.
    {:ok, slow} =
      Task.start(fn ->
        Agent.with_turn(session, [client: client], fn _turn ->
          send(test, :started)
          Process.sleep(5_000)
        end)
      end)

    assert_receive :started
    started = System.monotonic_time(:millisecond)
    assert Agent.shutdown(200) == :ok
    assert System.monotonic_time(:millisecond) - started < 1_000

    # Its turn must not end inside a later test: stop it, and wait until the SDK has ended the
    # killed process's turn.
    monitor = Process.monitor(slow)
    Process.exit(slow, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^slow, :killed}
    assert eventually(fn -> Appcues.Agent.Tracing.Kept.running(self()) == 0 end)
  end

  test "two apps' processors on different endpoints never send each other's exports, though HTTP instrumentation traces them" do
    [a_url, b_url] = [server(), server()]

    TestTee.register([
      {Tracing, app_processor(a_url, "app-a:secret", should_export_span: &all/1)},
      {Tracing, app_processor(b_url, "app-b:secret", should_export_span: &all/1)}
    ])

    [a, b] = clients(["app-a:secret", "app-b:secret"])
    handler = "appcues-test-finch-#{System.unique_integer([:positive])}"
    tracer = :opentelemetry.get_tracer(:http_instrumentation)

    :telemetry.attach(
      handler,
      [:finch, :request, :stop],
      fn _event, _measurements, _metadata, _config ->
        tracer |> :otel_tracer.start_span("HTTP POST", %{}) |> :otel_span.end_span()
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    session = Agent.session("user-1", session_id: "sid-1")

    Agent.with_turn(session, [client: a], fn _turn -> :ok end)
    Agent.with_turn(session, [client: b], fn _turn -> :ok end)
    # Each processor's export is traced; export again, so a kept one would be sent.
    assert Agent.flush(10_000) == :ok
    Tracer.with_span("after", do: :ok)
    assert Agent.flush(10_000) == :ok

    assert Enum.count(TestSpans.take(), &(&1["name"] == "HTTP POST")) >= 2
    assert exported(a_url) == ["after", "invoke_agent"]
    assert exported(b_url) == ["after", "invoke_agent"]
  end

  test "a processor for another app's block reads it when it is put, after OpenTelemetry starts" do
    url = server()
    block = {:appcues_agent, :test_second_app}
    Application.delete_env(:appcues_agent, :test_second_app)
    on_exit(fn -> Application.delete_env(:appcues_agent, :test_second_app) end)

    {Tracing, config} = Tracing.processor(config: block, should_export_span: &all/1)

    {:ok, pid, config} =
      Tracing.start_link(
        Map.merge(config, %{
          name: ~c"appcues-test-#{System.unique_integer([:positive])}",
          scheduled_delay_ms: 50
        })
      )

    TestTee.register([{Tracing, config}])
    [client] = clients(["second-app:secret"])
    session = Agent.session("user-1", session_id: "sid-1")

    # Not there yet: nothing is kept, and the exporter waits for it.
    Agent.with_turn(session, [client: client], fn _turn -> :ok end)
    :sys.get_state(pid)

    Application.put_env(:appcues_agent, :test_second_app,
      app_key: "second-app:secret",
      endpoint: url
    )

    # The next span reads it.
    Agent.with_turn(session, [client: client], fn _turn ->
      Tracer.with_span("in the turn", do: :ok)
    end)

    assert Agent.flush(10_000) == :ok

    assert exported(url) == ["in the turn", "invoke_agent"]
  end

  test "two block processors under OpenTelemetry's own supervisor, keys put after boot, only turns: each sends its own app's turns; enabled: false sends and warns nothing" do
    [chat_url, mcp_url, off_url] = [server(), server(), server()]
    blocks = [:test_late_chat, :test_late_mcp, :test_late_off]
    on_exit(fn -> for block <- blocks, do: Application.delete_env(:appcues_agent, block) end)

    # At boot the secrets haven't resolved: the blocks have no key yet. Dev and test are off.
    Application.put_env(:appcues_agent, :test_late_chat, endpoint: chat_url)
    Application.put_env(:appcues_agent, :test_late_mcp, endpoint: mcp_url)

    Application.put_env(:appcues_agent, :test_late_off,
      app_key: "off-app:secret",
      endpoint: off_url,
      enabled: false
    )

    processors =
      for block <- blocks do
        {Tracing, config} =
          Tracing.processor(config: {:appcues_agent, block}, should_export_span: &only_turns/1)

        Map.merge(config, %{
          name: ~c"appcues-test-#{System.unique_integer([:positive])}",
          scheduled_delay_ms: 3_600_000
        })
      end

    provider = :"appcues_test_#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        {:ok, provider_pid} =
          :otel_tracer_provider_sup.start(provider, :otel_resource.create([]), %{
            id_generator: :otel_id_generator,
            sampler: :always_on,
            processors: Enum.map(processors, &{Tracing, &1}),
            deny_list: []
          })

        on_exit(fn -> Supervisor.terminate_child(:otel_tracer_provider_sup, provider_pid) end)

        # The SDK's spans start in the global provider: the tee hands them to these processors,
        # as their own provider's tracer would.
        live = for config <- processors, do: Tracing.registered(config.name)
        for config <- live, do: :sys.get_state(config.reg_name)
        TestTee.register(Enum.map(live, &{Tracing, &1}))

        [chat, mcp] = clients(["chat-app:secret", "mcp-app:secret"])
        session = Agent.session("user-1", session_id: "sid-1")

        turns = fn ->
          Agent.with_turn(session, [client: chat], fn turn ->
            turn |> Agent.start_model_call(model: "m") |> Agent.end_span(output: "hi")
            Tracer.with_span("framework step", do: :ok)
          end)

          session |> Agent.start_mcp_tool_call("search", client: mcp) |> Agent.end_span()
          Tracer.with_span("GET /health", do: :ok)
        end

        # Before the keys: nothing kept, nothing sent, no warning.
        turns.()
        assert Agent.flush(10_000) == :ok
        assert exported(chat_url) == []
        assert exported(mcp_url) == []

        # The secrets resolve; each processor reads its key at the next span.
        Application.put_env(:appcues_agent, :test_late_chat,
          app_key: "chat-app:secret",
          endpoint: chat_url
        )

        Application.put_env(:appcues_agent, :test_late_mcp,
          app_key: "mcp-app:secret",
          endpoint: mcp_url
        )

        turns.()
        assert Agent.flush(10_000) == :ok
      end)

    assert exported(chat_url) == ["chat m", "invoke_agent"]
    assert exported(mcp_url) == ["tools/call search"]
    assert exported(off_url) == []
    refute log =~ "disabled"
    refute log =~ "sends no spans"
  end

  test "the span record's fields are where the processor reads them, in this opentelemetry's layout" do
    require Record
    fields = Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
    # The record's tag is at 0.
    position = fn field -> Enum.find_index(Keyword.keys(fields), &(&1 == field)) + 1 end
    assert position.(:span_id) == 2
    # What `should_export_span:` gets: `name` and the fields after it move with the record's size.
    shift = length(fields) + 1 - 16
    assert position.(:name) == 5 + shift
    assert position.(:kind) == 6 + shift
    assert position.(:attributes) == 9 + shift
    assert position.(:instrumentation_scope) == length(fields)

    TestSpans.reset()
    span_ctx = Tracer.with_span("record", do: Tracer.current_span_ctx())
    [record] = TestSpans.records()
    assert elem(record, 2) == :otel_span.span_id(span_ctx)
  end

  defmodule FlushProbe do
    @moduledoc false
    # A processor that tells the test when the provider flushes it.
    def on_start(_ctx, span, _config), do: span
    def on_end(_span, _config), do: true
    def force_flush(%{test: test}), do: send(test, :provider_flushed)
  end

  test "flush with only disabled Appcues processors returns at once, without flushing the provider" do
    probe = {FlushProbe, %{test: self()}}
    assert {Tracing.Off, off} = Tracing.processor(app_key: @key, enabled: false)
    TestTee.register([{Tracing.Off, off}, probe])
    # A keyed processor an earlier test started stops with that test's process, which may still
    # be exiting: wait for it.
    assert eventually(fn -> not Tracing.sending?() end)
    assert Agent.flush() == :ok
    refute_received :provider_flushed

    TestTee.register([{Tracing, app_processor(server(), @key)}, probe])
    assert Agent.flush() == :ok
    assert_received :provider_flushed
  end

  test "shutdown reports the spans its deadline leaves unsent to the processor's on_error" do
    # A host that takes the export and never answers.
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()

    config =
      app_processor("http://127.0.0.1:#{port}", @key,
        on_error: &send(test, {:failure, &1}),
        should_export_span: &all/1
      )

    TestTee.register([{Tracing, config}])
    Tracer.with_span("left behind", do: :ok)

    assert Agent.shutdown(200) == :ok
    assert_received {:failure, %{endpoint: :traces, status: nil, error: {:unsent, 1}}}
    refute_received {:failure, _}
  end

  test "a block processor reads its block at each export: enabled: false or no key drops the queued spans, a bad value is reported once in any key order, a change is used from the next export" do
    test = self()
    on_error = &send(test, {:f, &1})
    url = server()
    source = {:appcues_agent, :test_processor_block}
    put = &Application.put_env(:appcues_agent, :test_processor_block, &1)
    on_exit(fn -> Application.delete_env(:appcues_agent, :test_processor_block) end)

    put.(app_key: @key, endpoint: url, on_error: on_error)
    {Tracing, config} = Tracing.processor(config: source, should_export_span: &all/1)

    {:ok, pid, config} =
      Tracing.start_link(
        Map.merge(config, %{
          name: ~c"appcues-test-block-#{System.unique_integer([:positive])}",
          scheduled_delay_ms: 3_600_000
        })
      )

    # The exporter starts, and routes, once the processor has.
    :sys.get_state(pid)

    send_two = fn ->
      for record <- records(2), do: take(record, config)
      Tracing.force_flush(config)
      assert eventually(fn -> elem(counts(config), 0) == elem(counts(config), 1) end)
    end

    send_two.()
    assert_receive {:request, ^url, "/v1/traces", _headers, _body}, 5_000

    # Turned off, or the key removed, while spans are queued: they are dropped, silently.
    for values <- [[app_key: @key, endpoint: url, enabled: false], [endpoint: url]] do
      for record <- records(2), do: take(record, config)
      put.([on_error: on_error] ++ values)
      Tracing.force_flush(config)
      assert eventually(fn -> elem(counts(config), 0) == elem(counts(config), 1) end)
      refute_received {:request, ^url, _, _, _}
    end

    # A bad value, in any key order: reported once, when a span reads the block.
    values = [endpoint: "ftp://x.test", on_error: on_error, app_key: @key]

    for order <- [values, Enum.reverse(values), Enum.shuffle(values)] do
      put.(order)
      for record <- records(1), do: take(record, config)
    end

    assert_received {:f,
                     %{endpoint: :init, error: {:init, "Appcues agent SDK is off: endpoint" <> _}}}

    refute_received {:f, _}

    # Back on: the next spans are sent.
    put.(app_key: @key, endpoint: url, on_error: on_error)
    send_two.()
    assert_receive {:request, ^url, "/v1/traces", _headers, _body}, 5_000
    refute_received {:f, _}
  end

  test "a disabled client's processor is a no-op that starts nothing: no key, a bad one, or enabled: false" do
    test = self()

    for opts <- [[app_key: nil], [app_key: "no-secret"], [app_key: @key, enabled: false]] do
      assert {Tracing.Off, config} =
               Tracing.processor([on_error: &send(test, {:f, &1})] ++ opts)

      # OpenTelemetry starts a process only for a processor with `start_link/1`.
      refute function_exported?(Tracing.Off, :start_link, 1)
      span = Tracer.with_span("a span", do: Tracer.current_span_ctx())
      assert Tracing.Off.on_start(:ctx, span, config) == span
      assert Tracing.Off.on_end(span, config) == true
    end

    assert_received {:f, %{endpoint: :init, error: {:init, _}}}
    refute_received {:f, _}
  end

  test "processor options: should_export_span and config alone read a block; bad ones raise" do
    {Tracing, config} = Tracing.processor()
    assert config.should_export_span == (&Tracing.default_export_span?/1)
    assert config.exporter == {Tracing, %{config: :appcues_agent}}

    {Tracing, config} =
      Tracing.processor(config: {:my_app, :appcues_mcp}, should_export_span: &all/1)

    assert config.should_export_span == (&all/1)
    assert config.exporter == {Tracing, %{config: {:my_app, :appcues_mcp}}}

    for bad <- [true, "yes", fn -> true end] do
      assert_raise ArgumentError, ~r/should_export_span/, fn ->
        Tracing.processor(should_export_span: bad)
      end
    end

    assert_raise ArgumentError, ~r/config/, fn -> Tracing.processor(config: :nope) end

    assert_raise ArgumentError, ~r/config/, fn ->
      Tracing.processor(config: {:my_app, :appcues_mcp}, app_key: @key)
    end
  end

  test "by default, gen_ai spans and the identity span are sent; a plain HTTP or database span isn't" do
    url = server()
    TestTee.register([{Tracing, app_processor(url, @key)}])
    [client] = clients([@key])
    session = Agent.session("user-1", session_id: "sid-1")

    Tracer.with_span "POST /chat", %{attributes: %{"http.request.method" => "POST"}} do
      Tracer.with_span "identity", %{attributes: %{"user.id" => "user-1"}} do
        Tracer.with_span("SELECT chats", %{attributes: %{"db.system.name" => "postgresql"}},
          do: :ok
        )
      end

      Tracer.with_span("session only", %{attributes: %{"session.id" => "sid-1"}}, do: :ok)

      Agent.with_turn(session, [client: client], fn turn ->
        attributes = %{"gen_ai.operation.name" => "chat", "gen_ai.request.model" => "m"}
        Tracer.with_span("framework chat", %{attributes: attributes}, do: :ok)
        Tracer.with_span("framework step", do: :ok)
        turn |> Agent.start_model_call(model: "m") |> Agent.end_span()
      end)
    end

    assert Agent.flush(10_000) == :ok

    assert exported(url) ==
             ["chat m", "framework chat", "identity", "invoke_agent", "session only"]

    span = %{name: "x", kind: :internal, instrumentation_scope: nil}
    assert Tracing.default_export_span?(Map.put(span, :attributes, %{"gen_ai.system" => "x"}))
    assert Tracing.default_export_span?(Map.put(span, :attributes, %{"user.id" => "u"}))
    refute Tracing.default_export_span?(Map.put(span, :attributes, %{"http.route" => "/"}))
    refute Tracing.default_export_span?(Map.put(span, :attributes, %{"gen_ai" => "no dot"}))
  end

  test "the turns-only recipe: each app's processor sends only its own turn, model and MCP spans; other processors see every span" do
    [chat_url, mcp_url] = [server(), server()]
    chat_processor = app_processor(chat_url, "chat-app:secret", should_export_span: &only_turns/1)
    mcp_processor = app_processor(mcp_url, "mcp-app:secret", should_export_span: &only_turns/1)
    TestTee.register([{Tracing, chat_processor}, {Tracing, mcp_processor}])
    [chat, mcp] = clients(["chat-app:secret", "mcp-app:secret"])
    session = Agent.session("user-1", session_id: "sid-1")

    Agent.with_turn(session, [client: chat], fn turn ->
      Tracer.with_span("customer span in the turn", do: :ok)

      Tracer.with_span("framework chat", %{attributes: %{"gen_ai.operation.name" => "chat"}},
        do: :ok
      )

      turn |> Agent.start_model_call(model: "m") |> Agent.end_span()
      turn |> Agent.start_tool_call("lookup") |> Agent.end_span()
    end)

    session |> Agent.start_mcp_tool_call("search", client: mcp) |> Agent.end_span()
    Tracer.with_span("identity", %{attributes: %{"user.id" => "user-1"}}, do: :ok)
    assert Agent.flush(10_000) == :ok

    assert exported(chat_url) == ["chat m", "execute_tool lookup", "invoke_agent"]
    assert exported(mcp_url) == ["tools/call search"]

    # A processor for another destination (here the test's own) still gets every span.
    assert TestSpans.take() |> Enum.map(& &1["name"]) |> Enum.sort() ==
             [
               "chat m",
               "customer span in the turn",
               "execute_tool lookup",
               "framework chat",
               "identity",
               "invoke_agent",
               "tools/call search"
             ]
  end

  # The README's "only turns" recipe: the attributes the SDK puts on its own turn, model, tool
  # and MCP spans, which a framework's spans don't have together.
  defp only_turns(%{attributes: attributes}),
    do:
      Map.has_key?(attributes, "session.id") and Map.has_key?(attributes, "gen_ai.operation.name")

  test "a predicate that raises, throws, exits or answers a non-boolean sends nothing and is reported each time, never crashing" do
    test = self()

    for {bad, reason} <- [
          {fn _ -> raise ArgumentError end, ArgumentError},
          {fn _ -> throw(:nope) end, :throw},
          {fn _ -> exit(:nope) end, :exit},
          {fn _ -> "yes" end, :not_boolean}
        ] do
      url = server()

      config =
        app_processor(url, @key,
          should_export_span: bad,
          on_error: &send(test, {:failure, &1})
        )

      TestTee.register([{Tracing, config}])
      [client] = clients([@key])

      for _ <- 1..2 do
        assert Agent.with_turn(
                 Agent.session("user-1", session_id: "sid-1"),
                 [client: client],
                 fn _ ->
                   :ran
                 end
               ) == :ran
      end

      assert Agent.flush(10_000) == :ok
      assert exported(url) == []

      # Each span it fails on, each time: two turns.
      for _ <- 1..2,
          do:
            assert_received(
              {:failure, %{endpoint: :traces, status: nil, error: {:traces, ^reason}}}
            )

      refute_received {:failure, _}
      assert counts(config) == {0, 0}
    end
  end

  test "a Task given the turn's context sends to the turn's app only; one without it is a span outside any turn" do
    [a_url, b_url] = [server(), server()]

    TestTee.register([
      {Tracing, app_processor(a_url, "app-a:secret", should_export_span: &all/1)},
      {Tracing, app_processor(b_url, "app-b:secret", should_export_span: &all/1)}
    ])

    [a, _b] = clients(["app-a:secret", "app-b:secret"])

    Agent.with_turn(Agent.session("user-1", session_id: "sid-1"), [client: a], fn _turn ->
      ctx = OpenTelemetry.Ctx.get_current()

      Task.await(
        Task.async(fn ->
          OpenTelemetry.Ctx.attach(ctx)
          Tracer.with_span("task with the context", do: :ok)
        end)
      )

      Task.await(Task.async(fn -> Tracer.with_span("task without it", do: :ok) end))
    end)

    assert Agent.flush(10_000) == :ok
    assert exported(a_url) == ["invoke_agent", "task with the context", "task without it"]
    assert exported(b_url) == ["task without it"]
  end

  test "a kept span that never ends is forgotten after OpenTelemetry's span TTL, and a dropped one is never held" do
    url = server()
    config = app_processor(url, @key)
    TestTee.register([{Tracing, config}])
    [client] = clients([@key])
    before = Kept.size()

    span =
      Agent.with_turn(Agent.session("user-1", session_id: "sid-1"), [client: client], fn turn ->
        Agent.start_model_call(turn, model: "never ended")
      end)

    Tracer.with_span("outside any turn", do: :ok)
    kept = {config.name, :otel_span.span_id(span.span_ctx)}
    # The turn ended and was taken; the model call is held, the outside span never was.
    assert :ets.member(Kept, kept)
    assert Kept.size() == before + 1

    now = System.monotonic_time(:millisecond)
    Kept.sweep(now)
    assert :ets.member(Kept, kept)
    Kept.sweep(now + Kept.span_ttl() + 1)
    refute :ets.member(Kept, kept)
  end

  test "a span it doesn't send still ends with true, so the tracer passes it to the processors after it" do
    config = app_processor(server(), @key, should_export_span: fn _span -> false end)
    [record | _] = records(1)
    Tracing.on_start(:otel_ctx.new(), record, config)
    assert Tracing.on_end(record, config) == true
    assert counts(config) == {0, 0}
  end

  test "a kept span the batch table doesn't take still ends with true and isn't counted, so later processors get it" do
    config = app_processor(server(), @key)
    [record | _] = records(1)
    # Unsampled: the batch processor answers `dropped`.
    unsampled = span(record, trace_flags: 0)
    test = self()
    later = fn ended -> send(test, {:later, span(ended, :name)}) && true end

    # As otel_tracer_server ends a span: each processor in turn while every one returns true.
    ended =
      Enum.reduce([&take(&1, config), later], true, fn on_end, ok ->
        ok and on_end.(unsampled) == true
      end)

    assert ended
    assert_received {:later, _name}
    assert counts(config) == {0, 0}
  end

  test "the kept spans' TTL is OpenTelemetry's: the variable over the setting, its default otherwise" do
    sweeper = Application.get_env(:opentelemetry, :sweeper)

    on_exit(fn ->
      System.delete_env("OTEL_SPAN_SWEEPER_SPAN_TTL")

      if sweeper,
        do: Application.put_env(:opentelemetry, :sweeper, sweeper),
        else: Application.delete_env(:opentelemetry, :sweeper)
    end)

    Application.delete_env(:opentelemetry, :sweeper)
    assert Kept.span_ttl() == :timer.minutes(30)
    Application.put_env(:opentelemetry, :sweeper, %{span_ttl: :infinity})
    assert Kept.span_ttl() == :infinity
    System.put_env("OTEL_SPAN_SWEEPER_SPAN_TTL", "60000")
    assert Kept.span_ttl() == 60_000
    System.put_env("OTEL_SPAN_SWEEPER_SPAN_TTL", "infinity")
    assert Kept.span_ttl() == :infinity
    System.put_env("OTEL_SPAN_SWEEPER_SPAN_TTL", "soon")
    assert Kept.span_ttl() == :timer.minutes(30)

    # Sweeps at least a second apart, so a TTL of 0 or less doesn't spin, and at most a minute.
    assert Kept.sweep_interval(0) == 1_000
    assert Kept.sweep_interval(-5) == 1_000
    assert Kept.sweep_interval(5_000) == 5_000
    assert Kept.sweep_interval(:timer.minutes(30)) == :timer.minutes(1)
  end
end
