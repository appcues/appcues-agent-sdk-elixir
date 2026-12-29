defmodule Appcues.AgentTest do
  # Unit tests, named by rule id. The conformance cases cover the request and span shapes; these
  # cover the rest. Tests that read spans are in `SpansTest`, and those that set config in
  # `ConfigTest`: these pass `client:`.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Appcues.Agent
  alias Appcues.Agent.Context
  alias Appcues.TestHTTP

  # No write outlives its test: see `Appcues.TestWrites`.
  setup :drain_writes
  defp drain_writes(context), do: Appcues.TestWrites.drain_on_exit(context)

  @key "agent-app-1:test-secret"
  @sid "3f2a6c1e-5b7d-4e8f-9a0b-1c2d3e4f5a6b"
  @unavailable {:error, "Appcues context is unavailable right now. Continue without it."}
  @version Mix.Project.config()[:version]

  defp ok(body), do: {:ok, %{status: 200, body: body}}

  @writes ["identify", "group", "track", "score"]

  # A client on a recording http: the writes answer `200 {"ok": true}`, the agent calls `handler`.
  defp client(opts \\ [], handler \\ fn _call -> ok(%{"items" => []}) end) do
    TestHTTP.start(fn call ->
      if write?(call), do: ok(%{"ok" => true}), else: handler.(call)
    end)

    Agent.init(opts ++ [app_key: @key, endpoint: "http://api.test", http: TestHTTP])
  end

  defp write?(call), do: Enum.any?(@writes, &String.ends_with?(call.url, "/v1/agent/" <> &1))

  defp session(opts \\ []), do: Agent.session("user-1", Keyword.merge([session_id: @sid], opts))

  defp failures(opts \\ []) do
    test = self()
    Keyword.put(opts, :on_error, &send(test, {:failure, &1}))
  end

  # The writes sent so far.
  defp writes do
    Agent.flush()
    Enum.filter(TestHTTP.calls(), &write?/1)
  end

  defp context_calls, do: TestHTTP.calls("/v1/agent/context")
  defp tool_calls, do: TestHTTP.calls("/v1/agent/tools/appcues_agent_context")

  defp fixture(name),
    do: Path.expand("../fixtures/#{name}", __DIR__) |> File.read!() |> JSON.decode!()

  defp conformance do
    for path <- Path.wildcard(Path.expand("../../conformance/cases/*.json", __DIR__)),
        do: path |> File.read!() |> JSON.decode!()
  end

  # --- A: configuration ---

  # `init/1` with `on_error:` sending to the test: the client and the reports it heard.
  defp init_reports(opts) do
    test = self()
    client = Agent.init([on_error: &send(test, {:failure, &1})] ++ opts)
    {client, for({:failure, failure} <- flush_mailbox(), do: failure)}
  end

  defp flush_mailbox do
    receive do
      message -> [message | flush_mailbox()]
    after
      0 -> []
    end
  end

  defp init_report(message), do: [%{endpoint: :init, status: nil, error: {:init, message}}]

  test "the key: trimmed, the app id before the first colon; unset or blank is off and silent; malformed is off, reported once" do
    assert %{enabled: true, app_id: "app-1", app_key: "app-1:se:cret"} =
             Agent.init(app_key: " app-1:se:cret\n")

    for key <- [nil, "", "  "] do
      assert {%{enabled: false, app_id: nil}, []} = init_reports(app_key: key)
    end

    for key <- ["nocolon", ":secret", "app:", "app:sec ret", "app:sécret", 42] do
      assert {%{enabled: false, app_key: nil, app_id: nil}, reports} = init_reports(app_key: key)

      assert reports ==
               init_report(
                 "Appcues agent SDK is off: app_key must be <app_id>:<secret>, with no whitespace"
               )
    end

    # Without `on_error:`, one logged warning, never quoting the key.
    log = capture_log(fn -> Agent.init(app_key: "app:no secret") end)
    assert length(String.split(log, "app_key must be")) == 2
    refute log =~ "no secret"
  end

  test "the endpoint: unset, nil or blank is the US host; a base URL is used trimmed, scheme in any case, without a trailing slash; anything else is off with no host, reported once" do
    for {endpoint, host} <- [
          {nil, "https://otlp.appcues.net"},
          {"", "https://otlp.appcues.net"},
          {" \t\n", "https://otlp.appcues.net"},
          {"https://otlp.eu.appcues.net", "https://otlp.eu.appcues.net"},
          {" http://localhost:4000/\n", "http://localhost:4000"},
          {"HTTPS://otlp.eu.appcues.net/base/", "https://otlp.eu.appcues.net/base"}
        ] do
      assert {%{enabled: true, host: ^host}, []} = init_reports(app_key: @key, endpoint: endpoint)
    end

    for endpoint <- [
          "otlp.eu.appcues.net",
          "/",
          "https:///v1",
          "ftp://x.test",
          :eu,
          "https://u:s3cr3t@x.test",
          "https://x.test?region=eu",
          "https://x.test/#eu",
          "localhost:4318",
          "https:host",
          "mailto:a@b",
          "https://ho st"
        ] do
      assert {%{enabled: false, host: nil}, reports} =
               init_reports(app_key: @key, endpoint: endpoint)

      assert reports ==
               init_report(
                 "Appcues agent SDK is off: endpoint must be an http:// or https:// URL with a " <>
                   "host, and no user:pass@, query or fragment"
               )
    end

    # Requests go to the host.
    TestHTTP.start(fn _call -> ok(%{"items" => [], "text" => ""}) end)
    c = Agent.init(app_key: @key, endpoint: "https://otlp.eu.appcues.net/", http: TestHTTP)
    Agent.context(session(), client: c)
    assert [%{url: "https://otlp.eu.appcues.net/v1/agent/context"}] = TestHTTP.calls()
  end

  test "enabled: false is off and silent with the key in place; nil is on; anything else is off, reported once" do
    assert {%{enabled: false, app_key: nil}, []} = init_reports(app_key: @key, enabled: false)
    assert {%{enabled: true}, []} = init_reports(app_key: @key, enabled: nil)

    for enabled <- ["false", "true", 1] do
      assert {%{enabled: false}, reports} = init_reports(app_key: @key, enabled: enabled)

      assert reports ==
               init_report("Appcues agent SDK is off: enabled must be true or false")
    end
  end

  test "with a key and enabled not false, every bad option is reported, each once" do
    assert {%{enabled: false}, reports} =
             init_reports(app_key: "no-secret", endpoint: "ftp://x", enabled: "no", timeout: 0)

    assert for(
             %{error: {:init, message}} <- reports,
             do: message |> String.split(":") |> Enum.at(1)
           ) ==
             [
               " enabled must be true or false",
               " app_key must be <app_id>",
               " endpoint must be an http",
               " timeout must be an integer of milliseconds from 1 to 60000; 3000 is used"
             ]

    # `enabled: false` is silent, whatever else is wrong.
    assert {%{enabled: false}, []} =
             init_reports(app_key: "no-secret", endpoint: "ftp://x", enabled: false, timeout: 0)
  end

  test "without a key nothing is reported, whatever else is wrong; no value raises, only a hook or http of the wrong type" do
    assert {%{enabled: false}, []} =
             init_reports(app_key: nil, endpoint: "ftp://x", enabled: "no", timeout: 0)

    assert_raise ArgumentError, "on_error must be a function of one argument", fn ->
      Agent.init(app_key: @key, on_error: :log)
    end

    assert_raise ArgumentError, "http must be a module", fn ->
      Agent.init(app_key: @key, http: "Req")
    end
  end

  test "each write goes to its own /v1/agent path, with the user in the body, never in the URL" do
    c = client()
    s = Agent.session("user 1/a", session_id: @sid)
    Agent.identify("user 1/a", %{}, client: c)
    Agent.group("user 1/a", "acme", %{}, client: c)
    Agent.track(s, "Viewed", %{}, client: c)
    Agent.score(s, "user_feedback", value: true, client: c)

    calls = writes()

    assert Enum.sort(Enum.map(calls, & &1.url)) ==
             Enum.sort(for w <- @writes, do: "http://api.test/v1/agent/#{w}")

    for call <- calls, do: assert(call.body["user_id"] == "user 1/a")
  end

  test "the agent calls get the timeout given, 1 to 60000 ms, 3 seconds by default; outside it, the default, reported once; writes keep 15" do
    for {timeout, expected} <- [{nil, 3000}, {1, 1}, {5000, 5000}, {60_000, 60_000}] do
      c = client(timeout: timeout)
      Agent.identify("user-1", %{}, client: c)
      Agent.context(session(), client: c)
      Agent.handle_tool_call(session(), %{}, client: c)

      assert hd(context_calls()).opts == [timeout: expected]
      assert hd(tool_calls()).opts == [timeout: expected]
      assert hd(writes()).opts == [timeout: 15_000]
    end

    for timeout <- [0, 60_001, 4_294_967_296, 1.5, "3000"] do
      assert {%{enabled: true, timeout: 3000}, reports} =
               init_reports(app_key: @key, timeout: timeout)

      assert reports ==
               init_report(
                 "Appcues agent SDK: timeout must be an integer of milliseconds from 1 to " <>
                   "60000; 3000 is used"
               )
    end
  end

  test "a session bound to a client sends every call with it, unless the call gives its own; no config is read" do
    bound = client()
    other = Agent.init(app_key: "other-app:secret", endpoint: "http://api.test", http: TestHTTP)
    session = session(client: bound)

    Agent.track(session, "Viewed", %{})
    Agent.score(session, "user_feedback", value: true)
    Agent.context(session)
    Agent.handle_tool_call(session, %{})
    Agent.context(session, client: other)
    Agent.flush()

    assert Enum.map(TestHTTP.calls(), & &1.headers["authorization"]) |> Enum.frequencies() ==
             %{"Bearer #{@key}" => 4, "Bearer other-app:secret" => 1}

    assert %{app_id: "agent-app-1"} = Agent.start_turn(session)
    assert %{app_id: "agent-app-1"} = Agent.with_turn(session, fn turn -> turn end)
    assert %{app_id: "other-app"} = Agent.start_turn(session, client: other)
    Agent.start_mcp_tool_call(session, "lookup")

    assert_raise ArgumentError, ~r/client must be a client from Appcues.Agent.init/, fn ->
      session(client: "agent-app-1:test-secret")
    end
  end

  test "Turn and Span are public types, so callers read trace_id and span_id without an opaque warning" do
    for module <- [Appcues.Agent.Turn, Appcues.Agent.Span] do
      {:ok, types} = Code.Typespec.fetch_types(module)
      assert [{:type, {:t, _, []}}] = Enum.filter(types, &match?({_, {:t, _, _}}, &1))
    end
  end

  test "every request carries the app key and JSON headers, writes as the agent calls do" do
    c = client()
    Agent.identify("user-1", %{}, client: c)
    Agent.group("user-1", "acme", %{}, client: c)
    Agent.track(session(), "Viewed", %{}, client: c)
    Agent.score(session(), "user_feedback", value: true, client: c)
    Agent.context(session(), client: c)
    Agent.handle_tool_call(session(), %{}, client: c)
    Agent.flush()

    assert length(TestHTTP.calls()) == 6

    for call <- TestHTTP.calls() do
      assert call.headers["authorization"] == "Bearer #{@key}"
      assert call.headers["content-type"] == "application/json"
    end
  end

  test "on_error hears each endpoint's failure once as %{endpoint, status, error}, and a raising on_error breaks nothing" do
    invalid = %{"message" => "invalid"}

    TestHTTP.start(fn call ->
      cond do
        write?(call) -> {:ok, %{status: 400, body: invalid}}
        String.ends_with?(call.url, "/context") -> {:ok, %{status: 503, body: %{}}}
        true -> {:error, :econnrefused}
      end
    end)

    opts = [app_key: @key, endpoint: "http://api.test", http: TestHTTP]
    c = Agent.init(failures(opts))
    Agent.identify("user-1", %{}, client: c)
    Agent.group("user-1", "acme", %{}, client: c)
    Agent.track(session(), "Viewed", %{}, client: c)
    Agent.score(session(), "user_feedback", value: true, client: c)
    Agent.flush()
    Agent.context(session(), client: c)
    Agent.handle_tool_call(session(), %{}, client: c)

    for endpoint <- [:identify, :group, :track, :score],
        do:
          assert_received(
            {:failure, %{endpoint: ^endpoint, status: 400, error: {:http, 400, "invalid"}}}
          )

    # The status only: a context or tool answer's body is never reported.
    assert_received {:failure, %{endpoint: :context, status: 503, error: {:http, 503}}}

    assert_received {:failure,
                     %{endpoint: :tool, status: nil, error: {:transport, :econnrefused}}}

    refute_received {:failure, _}

    raising = Agent.init([on_error: fn _ -> raise "hook failed" end] ++ opts)
    assert Agent.context(session(), client: raising).text == ""
    assert Agent.handle_tool_call(session(), %{}, client: raising) == @unavailable
    assert Agent.identify("user-1", %{}, client: raising) == :ok
    Agent.flush()
  end

  test "without on_error, each failure is logged once as a warning, without the key" do
    c = client([], fn _ -> {:ok, %{status: 401, body: %{"error" => "bad key"}}} end)

    log =
      capture_log(fn ->
        Agent.context(session(), client: c)
        Agent.handle_tool_call(session(), %{}, client: c)
      end)

    assert log =~ "[warning]"
    assert log =~ "context request failed: {:http, 401"
    assert log =~ "tool request failed: {:http, 401"
    assert length(String.split(log, "request failed")) == 3
    refute log =~ "test-secret"
  end

  test "every request carries User-Agent appcues-agent-elixir/<version>" do
    c = client()
    Agent.identify("user-1", %{}, client: c)
    Agent.track(session(), "Viewed", %{}, client: c)
    Agent.context(session(), client: c)
    Agent.handle_tool_call(session(), %{}, client: c)
    Agent.flush()

    assert length(TestHTTP.calls()) == 4

    for call <- TestHTTP.calls(),
        do: assert(call.headers["user-agent"] == "appcues-agent-elixir/#{@version}")
  end

  test "the key never goes into a request body or a span, in any conformance case" do
    # A case with no key (a disabled client) has no secret to leak.
    for testcase <- conformance(), testcase["client"]["app_key"] do
      [_app_id, secret] = String.split(testcase["client"]["app_key"], ":")
      bodies = Enum.map(testcase["expected"]["requests"], & &1["body"])
      refute JSON.encode!(bodies) =~ secret, testcase["name"]
      refute JSON.encode!(testcase["expected"]["spans"]) =~ secret, testcase["name"]
    end
  end

  test "a failed call's on_error, the client's inspect and the session hold no key" do
    c = client(failures(), fn _call -> raise "refused" end)
    Agent.context(session(), client: c)
    Agent.handle_tool_call(session(), %{}, client: c)

    assert_received {:failure, context}
    assert_received {:failure, tool}
    refute inspect([context, tool]) =~ "test-secret"
    refute inspect(c) =~ "test-secret"
    refute :erlang.term_to_binary(session()) =~ "test-secret"
  end

  defmodule CallingHTTP do
    @moduledoc false
    # An http whose `GenServer.call` exits: the exit's reason carries the call, headers included.
    def post(url, headers, body, _opts), do: GenServer.call(:no_such_server, {url, headers, body})
  end

  test "on_error holds no key over the default transport, nor from an http whose call exits" do
    # Nothing listens on port 1.
    opts = failures(app_key: @key, endpoint: "http://127.0.0.1:1")
    c = Agent.init(opts)
    Agent.context(session(), client: c)
    Agent.handle_tool_call(session(), %{}, client: c)

    Agent.context(session(), client: Agent.init([http: CallingHTTP] ++ opts))

    failures = for _ <- 1..3, do: assert_received({:failure, _})
    assert {:failure, %{endpoint: :context, error: {:exit, :noproc}}} = List.last(failures)
    refute inspect(failures) =~ "test-secret"
  end

  test "the default transport sends the key to no host whose certificate the OS doesn't trust" do
    key = {:rsa, 2048, 65_537}
    chain = %{root: [key: key], intermediates: [], peer: [key: key]}

    %{server_config: server_config} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, listen} = :ssl.listen(0, [:binary, active: false, reuseaddr: true] ++ server_config)
    {:ok, {_, port}} = :ssl.sockname(listen)
    test = self()

    spawn_link(fn ->
      {:ok, socket} = :ssl.transport_accept(listen)

      case :ssl.handshake(socket, 2_000) do
        {:ok, socket} ->
          send(test, {:handshake, :ok, :ssl.recv(socket, 0, 2_000)})

        error ->
          send(test, {:handshake, error})
      end
    end)

    headers = [{"authorization", "Bearer " <> @key}]

    try do
      assert {:error, reason} =
               Appcues.Agent.HTTP.post("https://localhost:#{port}/x", headers, %{},
                 timeout: 2_000
               )

      refute inspect(reason) =~ "test-secret"
    after
      :ssl.close(listen)
    end

    # The client refused the test CA's certificate, so no request (and no key) went out.
    assert_receive {:handshake, {:error, _}}, 2_000
  end

  # A server that answers every request `503` with `Retry-After: 0`, and sends the test
  # `{:request, path}` for each. It closes each connection after its answer and says so with
  # `connection: close`, as an HTTP/1.1 server must. Without it the pool keeps the connection,
  # and a request sent on it before the close arrives fails with `:closed`.
  defp unavailable_server do
    test = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    reply =
      "HTTP/1.1 503 Service Unavailable\r\nretry-after: 0\r\nconnection: close\r\ncontent-length: 4\r\n\r\nbusy"

    pid =
      spawn_link(fn ->
        Stream.repeatedly(fn ->
          {:ok, socket} = :gen_tcp.accept(listen)
          {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)
          [_method, path | _] = String.split(request, " ", parts: 3)
          send(test, {:request, path})
          :gen_tcp.send(socket, reply)
          :gen_tcp.close(socket)
        end)
        |> Stream.run()
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    "http://127.0.0.1:#{port}"
  end

  # A server with a process per connection, keeping connections open. It holds every write
  # request until `open/2`, sending the test `{:held, handler}` for each, and answers anything
  # else at once.
  defp gated_server do
    test = self()
    gate = :atomics.new(1, [])
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    acceptor =
      spawn_link(fn ->
        Stream.repeatedly(fn ->
          {:ok, socket} = :gen_tcp.accept(listen)
          handler = spawn(fn -> receive(do: (:go -> serve_gated(socket, "", test, gate))) end)
          :ok = :gen_tcp.controlling_process(socket, handler)
          send(handler, :go)
        end)
        |> Stream.run()
      end)

    on_exit(fn -> Process.exit(acceptor, :kill) end)
    {"http://127.0.0.1:#{port}", gate}
  end

  defp open(gate, held) do
    :atomics.put(gate, 1, 1)
    for handler <- held, do: send(handler, {:gate_open, gate})
  end

  defp serve_gated(socket, buffer, test, gate) do
    with {:ok, data} <- :gen_tcp.recv(socket, 0, 30_000) do
      buffer = buffer <> data

      case String.split(buffer, "\r\n\r\n", parts: 2) do
        [head, rest] ->
          [_method, path | _] = String.split(head, " ", parts: 3)
          length = gated_length(head)
          {_body, rest} = gated_body(socket, rest, length)

          write? = path in Enum.map(@writes, &("/v1/agent/" <> &1))

          if write? and :atomics.get(gate, 1) == 0 do
            send(test, {:held, self()})
            receive(do: ({:gate_open, ^gate} -> :ok))
          end

          body =
            if write?,
              do: ~s({"ok":true}),
              else: ~s({"items":[{"id":"A","type":"immediate","body":"Hi"}]})

          :gen_tcp.send(
            socket,
            "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <> body
          )

          serve_gated(socket, rest, test, gate)

        [_partial] ->
          serve_gated(socket, buffer, test, gate)
      end
    end
  end

  defp gated_length(head) do
    case Regex.run(~r/content-length:\s*(\d+)/i, head) do
      [_, length] -> String.to_integer(length)
      nil -> 0
    end
  end

  defp gated_body(_socket, data, length) when byte_size(data) >= length,
    do: {binary_part(data, 0, length), binary_part(data, length, byte_size(data) - length)}

  defp gated_body(socket, data, length) do
    {:ok, more} = :gen_tcp.recv(socket, 0, 30_000)
    gated_body(socket, data <> more, length)
  end

  test "writes queue behind 4 workers, so a slow Appcues leaves context its connections, and a full queue drops and reports" do
    {url, gate} = gated_server()
    c = Agent.init(failures(app_key: @key, endpoint: url))
    dropped = 10
    writes = 4 + Appcues.Agent.Writes.max_queued() + dropped

    for i <- 1..writes, do: assert(Agent.identify("user-#{i}", %{}, client: c) == :ok)

    # 4 writes are held at the server; the rest wait in the queue, or were dropped.
    held = for _ <- 1..4, do: assert_receive({:held, handler}, 5_000) && handler

    for _ <- 1..dropped,
        do: assert_received({:failure, %{endpoint: :identify, status: nil, error: :queue_full}})

    refute_received {:failure, _}

    # Context gets a connection of its own and answers within its deadline.
    assert Agent.context(session(), client: c).text =~ "Hi"
    refute_received {:failure, _}
    refute_received {:held, _}

    open(gate, held)
    assert Agent.flush(60_000) == :ok
    refute_received {:failure, _}
  end

  test "every request uses Req's one default pool, whatever its timeout: no pool is started per request" do
    url = unavailable_server()
    pools = fn -> DynamicSupervisor.count_children(Req.FinchSupervisor).active end
    before = pools.()

    for timeout <- [1_000, 2_000, 3_456] do
      assert {:ok, 503, "busy", _headers} =
               Appcues.Agent.HTTP.request(url <> "/x", [], "{}", timeout)

      assert_received {:request, "/x"}
    end

    assert pools.() == before
  end

  test "a 503 with Retry-After is reported once and sent once, on a write and the tool; context retries once, at once" do
    url = unavailable_server()
    c = Agent.init(failures(app_key: @key, endpoint: url))

    assert Agent.context(session(), client: c).immediate == []
    for _ <- 1..2, do: assert_received({:request, "/v1/agent/context"})
    assert_received {:failure, %{endpoint: :context, status: 503}}

    assert {:error, _} = Agent.handle_tool_call(session(), %{}, client: c)
    assert_received {:request, "/v1/agent/tools/appcues_agent_context"}
    assert_received {:failure, %{endpoint: :tool, status: 503}}

    assert Agent.identify("user-1", %{}, client: c) == :ok
    Agent.flush()
    assert_received {:request, "/v1/agent/identify"}
    assert_received {:failure, %{endpoint: :identify, status: 503}}

    # The transport didn't keep any request to send again.
    refute_received {:request, _}
  end

  # --- B: identity and writes ---

  test "session does no I/O and keeps the group; bad ids report once per call and give a session that sends nothing" do
    c = client(failures())
    s = Agent.session("user-1", session_id: @sid, group_id: "acme")
    assert {s.user_id, s.session_id, s.group_id} == {"user-1", @sid, "acme"}
    assert Agent.session("user-1", session_id: @sid, group_id: "").group_id == nil
    Agent.flush()
    assert TestHTTP.calls() == []
    assert c.app_id == "agent-app-1"

    for {user_id, opts, message} <- [
          {"", [session_id: @sid], "user_id must be a non-empty string"},
          {nil, [session_id: @sid], "user_id must be a non-empty string"},
          {:user, [session_id: @sid], "user_id must be a non-empty string"},
          {"user-1", [], "session_id must be a non-empty string"},
          {"user-1", [session_id: ""], "session_id must be a non-empty string"}
        ] do
      session = Agent.session(user_id, [client: c] ++ opts)

      assert_received {:failure, %{endpoint: :session, status: nil, error: {:session, ^message}}}

      refute_received {:failure, _}

      # Every call works and sends nothing, even given a working client.
      assert Agent.context(session, client: c) == %Context{}
      assert Agent.handle_tool_call(session, %{"action" => "load"}) == @unavailable
      assert Agent.track(session, "Viewed") == :ok
      assert Agent.score(session, "user_feedback", value: true, client: c) == :ok
      assert Agent.with_turn(session, fn turn -> turn.trace_id end) == nil
    end

    Agent.flush()
    assert TestHTTP.calls() == []
    refute_received {:failure, _}
  end

  test "identify and group send only the user, the group and the properties given; Appcues stamps the rest" do
    c = client()
    assert Agent.identify("user-1", %{plan: "pro"}, client: c) == :ok
    assert Agent.group("user-1", "acme", %{tier: "gold"}, client: c) == :ok
    [identify, group] = Enum.sort_by(writes(), & &1.url, :desc)

    assert identify.url =~ ~r{/v1/agent/identify$}
    assert identify.body == %{"user_id" => "user-1", "properties" => %{"plan" => "pro"}}
    assert group.url =~ ~r{/v1/agent/group$}

    assert group.body == %{
             "user_id" => "user-1",
             "group_id" => "acme",
             "properties" => %{"tier" => "gold"}
           }

    # No properties: `{}`, as every SDK sends.
    Agent.identify("user-2", %{}, client: c)
    Agent.group("user-2", "acme", %{}, client: c)
    later = writes() -- [identify, group]

    assert Enum.sort_by(Enum.map(later, & &1.body), &map_size/1) ==
             [
               %{"user_id" => "user-2", "properties" => %{}},
               %{"user_id" => "user-2", "group_id" => "acme", "properties" => %{}}
             ]

    assert_raise ArgumentError, "properties must be a map or a keyword list", fn ->
      Agent.identify("user-1", nil, client: c)
    end
  end

  test "track by user id sends an event outside any conversation: no session or trace id, even in a turn" do
    c = client(failures())

    assert Agent.track("user-1", "Invoice Paid", %{amount: 10}, group_id: "acme", client: c) ==
             :ok

    Agent.with_turn(Agent.session("user-1", session_id: @sid, client: c), fn _turn ->
      assert Agent.track("user-2", "Job Done", [kind: "export"], client: c) == :ok
    end)

    [first, second] = Enum.sort_by(writes(), & &1.body["user_id"])
    assert first.url =~ ~r{/v1/agent/track$}

    assert %{
             "user_id" => "user-1",
             "name" => "Invoice Paid",
             "group_id" => "acme",
             "attributes" => %{"amount" => 10},
             "timestamp" => timestamp
           } = first.body

    assert is_integer(timestamp)
    refute Map.has_key?(first.body, "session_id")
    assert Map.keys(second.body) |> Enum.sort() == ~w(attributes name timestamp user_id)
    assert second.body["attributes"] == %{"kind" => "export"}

    for {user_id, opts, name} <- [
          {nil, [], "user_id"},
          {"", [], "user_id"},
          {42, [], "user_id"},
          {"user-1", [group_id: ""], "group_id"},
          {"user-1", [group_id: :acme], "group_id"}
        ] do
      assert Agent.track(user_id, "Viewed", %{}, [client: c] ++ opts) == :ok
      expected = {:track, "#{name} must be a non-empty string"}
      assert_received {:failure, %{endpoint: :track, status: nil, error: ^expected}}
      refute_received {:failure, _}
    end

    disabled = Agent.init(app_key: @key, enabled: false, http: TestHTTP, on_error: c.on_error)
    assert Agent.track(nil, "Viewed", %{}, client: disabled) == :ok
    assert Agent.track("user-1", "Viewed", %{}, client: disabled) == :ok
    # A disabled client reports nothing, a bad session id included.
    assert %{disabled: true} = Agent.session(nil, session_id: "s", client: disabled)
    assert %{disabled: true} = Agent.session("user-1", session_id: "", client: disabled)
    Agent.flush()
    assert length(TestHTTP.calls()) == 2
    refute_received {:failure, _}
  end

  test "shutdown reports the writes its deadline leaves unsent, per endpoint, to each client's on_error" do
    TestHTTP.start(fn _call ->
      Process.sleep(500)
      {:ok, %{status: 200, body: %{}}}
    end)

    c = Agent.init(failures(app_key: @key, endpoint: "http://api.test", http: TestHTTP))
    assert Agent.identify("user-1", %{}, client: c) == :ok
    assert Agent.identify("user-2", %{}, client: c) == :ok
    assert Agent.group("user-1", "acme", %{}, client: c) == :ok

    assert Agent.shutdown(50) == :ok
    assert_received {:failure, %{endpoint: :identify, status: nil, error: {:unsent, 2}}}
    assert_received {:failure, %{endpoint: :group, status: nil, error: {:unsent, 1}}}
    refute_received {:failure, _}
  end

  test "a session group_id that isn't a string is dropped and reported each time; the session still works" do
    test = self()
    on_error = &send(test, {:failure, &1})
    key = "group-#{System.unique_integer([:positive])}:secret"
    c = Agent.init(app_key: key, http: TestHTTP, on_error: on_error)

    session = Agent.session("user-1", session_id: "sid-1", group_id: :acme, client: c)
    assert %{group_id: nil, disabled: false, user_id: "user-1"} = session

    assert_received {:failure, %{endpoint: :session, status: nil, error: {:session, message}}}
    assert message =~ "group_id must be a string, got an atom"

    assert %{group_id: nil} =
             Agent.session("user-1", session_id: "sid-1", group_id: 42, client: c)

    assert_received {:failure, %{endpoint: :session, error: {:session, message}}}
    assert message =~ "got another term"

    assert %{group_id: "acme"} =
             Agent.session("user-1", session_id: "sid-1", group_id: "acme", client: c)

    refute_received {:failure, _}

    disabled = Agent.init(app_key: key, enabled: false, on_error: on_error)
    other = "group-#{System.unique_integer([:positive])}:secret"
    off = Agent.init(app_key: other, enabled: false, on_error: on_error)
    Agent.session("user-1", session_id: "sid-1", group_id: :acme, client: disabled)
    Agent.session("user-1", session_id: "sid-1", group_id: :acme, client: off)
    refute_received {:failure, _}
  end

  test "identify and group with a bad user or group id report once per call, return :ok and send nothing" do
    c = client(failures())

    for {call, endpoint, message} <- [
          {fn -> Agent.identify("", %{plan: "pro"}, client: c) end, :identify, "user_id"},
          {fn -> Agent.identify(nil, %{}, client: c) end, :identify, "user_id"},
          {fn -> Agent.identify(42, %{}, client: c) end, :identify, "user_id"},
          {fn -> Agent.group(nil, "acme", %{}, client: c) end, :group, "user_id"},
          {fn -> Agent.group("user-1", "", %{}, client: c) end, :group, "group_id"},
          {fn -> Agent.group("user-1", nil, %{}, client: c) end, :group, "group_id"},
          {fn -> Agent.group("user-1", :acme, %{}, client: c) end, :group, "group_id"}
        ] do
      assert call.() == :ok
      expected = {endpoint, "#{message} must be a non-empty string"}
      assert_received {:failure, %{endpoint: ^endpoint, status: nil, error: ^expected}}
      refute_received {:failure, _}
    end

    # track and score take the session, which reports its bad ids once and then sends nothing.
    session = Agent.session(nil, session_id: @sid, client: c)
    assert_received {:failure, %{endpoint: :session}}
    assert Agent.track(session, "Viewed") == :ok
    assert Agent.score(session, "user_feedback", value: true) == :ok
    refute_received {:failure, _}

    Agent.flush()
    assert TestHTTP.calls() == []
  end

  test "identify, group, track and score send in the background, return :ok at once, and flush waits for them" do
    test = self()

    TestHTTP.start(fn call ->
      send(test, {:sending, call.body})
      Process.sleep(200)
      {:ok, %{status: 500, body: %{}}}
    end)

    c = Agent.init(failures(app_key: @key, http: TestHTTP))

    {micros, results} =
      :timer.tc(fn ->
        [
          Agent.identify("user-1", %{}, client: c),
          Agent.group("user-1", "acme", %{}, client: c),
          Agent.track(session(), "Viewed", %{}, client: c),
          Agent.score(session(), "user_feedback", value: true, client: c)
        ]
      end)

    assert results == [:ok, :ok, :ok, :ok]
    assert micros < 150_000
    assert Agent.flush() == :ok
    assert length(TestHTTP.calls()) == 4

    for endpoint <- [:identify, :group, :track, :score],
        do: assert_received({:failure, %{endpoint: ^endpoint, status: 500}})
  end

  test "track sends the user, the session, its group, the attributes as given and the call's time in Unix ms" do
    c = client()
    before = System.system_time(:millisecond)
    Agent.track(session(group_id: "acme"), "Viewed", %{a: 1}, client: c)
    later = System.system_time(:millisecond)

    [%{url: url, body: body}] = writes()
    assert url == "http://api.test/v1/agent/track"
    assert is_integer(body["timestamp"]) and body["timestamp"] in before..later

    assert Map.delete(body, "timestamp") == %{
             "user_id" => "user-1",
             "name" => "Viewed",
             "session_id" => @sid,
             "group_id" => "acme",
             "attributes" => %{"a" => 1}
           }

    # No group: no group_id; no attributes: `{}`; outside a turn, no trace id.
    Agent.track(session(), "Opened", %{}, client: c)
    [%{body: body}] = writes() -- [hd(writes())]

    assert Map.keys(body) |> Enum.sort() ==
             ["attributes", "name", "session_id", "timestamp", "user_id"]

    assert body["attributes"] == %{}
  end

  test "score raises for a retraction with a value or label, and for a bad data_type, naming the allowed values" do
    c = client()

    for opts <- [[value: true], [label: "good"], [value: 0]] do
      assert_raise ArgumentError, "a retraction has no value or label", fn ->
        Agent.score(session(), "user_feedback", [retract: true, client: c] ++ opts)
      end
    end

    for data_type <- [:bool, "boolean", 1] do
      assert_raise ArgumentError,
                   "score data_type must be one of [:boolean, :numeric, :categorical]",
                   fn ->
                     Agent.score(session(), "user_feedback",
                       value: 1,
                       data_type: data_type,
                       client: c
                     )
                   end
    end

    # A bad target is reported, not raised, but a bad data_type still raises.
    assert_raise ArgumentError, ~r/data_type/, fn ->
      Agent.score(session(), "user_feedback", value: 1, data_type: :x, trace_id: "abc", client: c)
    end

    assert Agent.score(session(), "user_feedback", retract: true, client: c) == :ok
    Agent.flush()
  end

  test "a data_type given must fit the score, as Appcues checks it; a retraction takes any" do
    c = client()

    misfits = [
      {[data_type: :boolean, value: 1], "a boolean score needs a boolean value"},
      {[data_type: :boolean, value: 0.5], "a boolean score needs a boolean value"},
      {[data_type: :boolean, label: "up"], "a boolean score needs a boolean value"},
      {[data_type: :numeric, value: true],
       "a numeric score needs a numeric value, not a boolean"},
      {[data_type: :numeric, label: "high"],
       "a numeric score needs a numeric value, not a boolean"},
      {[data_type: :categorical, value: 1, label: "warm"],
       "a categorical score needs a label and no value"},
      {[data_type: :categorical, value: true], "a categorical score needs a label and no value"},
      # An empty label is no label: alone it is no score at all, so give it a value here.
      {[data_type: :categorical, value: 1, label: ""],
       "a categorical score needs a label and no value"}
    ]

    for {opts, message} <- misfits do
      assert_raise ArgumentError, message, fn ->
        Agent.score(session(), "s", opts ++ [client: c])
      end
    end

    fits = [
      {[data_type: :boolean, value: true, label: "up"], "boolean", true},
      {[data_type: :numeric, value: 0.25], "numeric", 0.25},
      {[data_type: :numeric, value: 3, label: "three"], "numeric", 3},
      {[data_type: :categorical, label: "warm"], "categorical", nil},
      {[value: false], "boolean", false},
      {[value: 1], "numeric", 1},
      {[data_type: :numeric, retract: true], "numeric", nil},
      {[data_type: :boolean, retract: true], "boolean", nil}
    ]

    # Each score gets its own name, since the workers deliver in any order.
    for {{opts, _, _}, i} <- Enum.with_index(fits),
        do: Agent.score(session(), "s#{i}", opts ++ [client: c])

    # Nothing that raised was sent.
    assert length(writes()) == length(fits)

    assert Map.new(writes(), &{&1.body["name"], {&1.body["data_type"], &1.body["value"]}}) ==
             Map.new(Enum.with_index(fits), fn {{_, data_type, value}, i} ->
               {"s#{i}", {data_type, value}}
             end)
  end

  test "a write's 4xx reason is Appcues' message, the key and its secret replaced, then cut to 300 characters" do
    test = self()
    secret = "test-secret"
    # The key straddles the cut: replaced before cutting, so no part of it is left.
    straddling = String.duplicate("x", 295) <> @key <> " trailing"

    bodies = %{
      "identify" => {400, %{"message" => "bad key #{@key} and secret #{secret}"}},
      "group" => {422, %{"message" => straddling}},
      "track" => {400, "<html>not json #{secret}</html>"},
      "score" => {403, %{"message" => %{"nested" => secret}}}
    }

    TestHTTP.start(fn call ->
      {status, body} = bodies[call.url |> String.split("/") |> List.last()]
      {:ok, %{status: status, body: body}}
    end)

    c =
      Agent.init(
        app_key: @key,
        endpoint: "http://api.test",
        http: TestHTTP,
        on_error: &send(test, {:failure, &1})
      )

    Agent.identify("user-1", %{}, client: c)
    Agent.group("user-1", "acme", %{}, client: c)
    Agent.track(session(), "Viewed", %{}, client: c)
    Agent.score(session(), "user_feedback", value: true, client: c)
    Agent.flush()

    assert_received {:failure,
                     %{
                       endpoint: :identify,
                       error: {:http, 400, "bad key [app key] and secret [app key]"}
                     }}

    assert_received {:failure, %{endpoint: :group, error: {:http, 422, cut}}}
    assert cut == String.duplicate("x", 295) <> "[app "
    assert String.length(cut) == 300

    # A body that isn't JSON, or a message that isn't a string, has no reason, and never raises.
    assert_received {:failure, %{endpoint: :track, status: 400, error: {:http, 400, nil}}}
    assert_received {:failure, %{endpoint: :score, status: 403, error: {:http, 403, nil}}}

    # A 5xx has no reason either, whatever its body.
    TestHTTP.start(fn _ -> {:ok, %{status: 500, body: %{"message" => "boom #{secret}"}}} end)
    Agent.identify("user-1", %{}, client: c)
    Agent.flush()
    assert_received {:failure, %{endpoint: :identify, error: {:http, 500, nil}}}
  end

  test "a write message's control characters, line separators and bidi controls become spaces, so it can't forge a log line" do
    test = self()

    message =
      "a\r\nfake line\e[31m\t\u007f\u0085end\u2028\u2029\u202A\u202E\u2066\u2069! #{@key}"

    TestHTTP.start(fn _ -> {:ok, %{status: 400, body: %{"message" => message}}} end)

    c =
      Agent.init(
        app_key: @key,
        endpoint: "http://api.test",
        http: TestHTTP,
        on_error: &send(test, {:failure, &1})
      )

    Agent.identify("user-1", %{}, client: c)
    Agent.flush()

    assert_received {:failure, %{error: {:http, 400, reason}}}
    assert reason == "a  fake line [31m   end      ! [app key]"

    # The default warning, without a hook, holds the same one-line reason. Colors off, so the only
    # escape a colored console would add can't be mistaken for one left in the message.
    log =
      ExUnit.CaptureLog.capture_log([colors: [enabled: false]], fn ->
        c = Agent.init(app_key: @key, endpoint: "http://api.test", http: TestHTTP)
        Agent.identify("user-1", %{}, client: c)
        Agent.flush()
      end)

    assert log =~ "fake line [31m"
    refute log =~ "\nfake line"
    refute log =~ "\e"
  end

  test "a write message is cut to 300 code points, not graphemes: combining marks can't make it huge" do
    test = self()
    # One base letter and 2,000,000 combining marks: a single grapheme of 4 MB.
    message = "a" <> String.duplicate("\u0301", 2_000_000)
    TestHTTP.start(fn _ -> {:ok, %{status: 400, body: %{"message" => message}}} end)

    c =
      Agent.init(
        app_key: @key,
        endpoint: "http://api.test",
        http: TestHTTP,
        on_error: &send(test, {:failure, &1})
      )

    Agent.identify("user-1", %{}, client: c)
    Agent.flush()

    assert_received {:failure, %{error: {:http, 400, reason}}}
    assert String.valid?(reason)
    assert length(String.codepoints(reason)) == 300
    assert reason == "a" <> String.duplicate("\u0301", 299)
    assert byte_size(reason) == 1 + 299 * 2
  end

  test "a hostile write message, invalid UTF-8 or huge, never raises and keeps no key" do
    test = self()
    message = <<0xFF, 0xFE>> <> String.duplicate("é", 1000) <> @key

    TestHTTP.start(fn _ -> {:ok, %{status: 400, body: %{"message" => message}}} end)

    c =
      Agent.init(
        app_key: @key,
        endpoint: "http://api.test",
        http: TestHTTP,
        on_error: &send(test, {:failure, &1})
      )

    Agent.identify("user-1", %{}, client: c)
    Agent.flush()
    assert_received {:failure, %{endpoint: :identify, error: {:http, 400, reason}}}
    assert String.valid?(reason) and length(String.codepoints(reason)) == 300
    refute reason =~ "test-secret"
  end

  test "properties may be keyword lists, sent as maps, and source: takes atoms as well as strings" do
    c = client()
    Agent.identify("user-1", [plan: "pro"], client: c)
    Agent.group("user-1", "acme", [seats: 5], client: c)
    Agent.track(session(), "Viewed", [page: "home"], client: c)
    Agent.score(session(), "a", value: true, source: :llm_judge, client: c)
    Agent.context(session(), properties: [plan: "pro"], client: c)

    bodies = Map.new(writes(), &{&1.url |> String.split("/") |> List.last(), &1.body})
    assert bodies["identify"]["properties"] == %{"plan" => "pro"}
    assert bodies["group"]["properties"] == %{"seats" => 5}
    assert bodies["track"]["attributes"] == %{"page" => "home"}
    assert bodies["score"]["source"] == "llm_judge"
    assert [%{body: %{"properties" => %{plan: "pro"}}}] = context_calls()

    for bad <- [:robot, true] do
      assert_raise ArgumentError, ~r/score source must be one of/, fn ->
        Agent.score(session(), "a", value: true, source: bad, client: c)
      end
    end

    for bad <- [["pro"], "pro"] do
      assert_raise ArgumentError, "properties must be a map or a keyword list", fn ->
        Agent.track(session(), "Viewed", bad, client: c)
      end
    end
  end

  test "with source \"user\", an empty scorer defaults to the session's user, as a missing one does" do
    c = client()
    Agent.score(session(), "a", value: true, source: "user", scorer: "", client: c)
    Agent.score(session(), "b", value: true, source: "user", client: c)
    Agent.score(session(), "c", value: true, source: "api", scorer: "", client: c)

    scorers = Map.new(writes(), &{&1.body["name"], &1.body["scorer"]})
    assert scorers == %{"a" => "user-1", "b" => "user-1", "c" => nil}
  end

  test "context raises for properties that aren't a map or a keyword list, as identify does" do
    c = client()

    for properties <- [["pro"], "pro", 1] do
      assert_raise ArgumentError, "context properties must be a map or a keyword list", fn ->
        Agent.context(session(), properties: properties, client: c)
      end
    end

    assert %Appcues.Agent.Context{} =
             Agent.context(session(), properties: %{plan: "pro"}, client: c)

    assert %Appcues.Agent.Context{} = Agent.context(session(), properties: nil, client: c)
  end

  test "a score given a nil or malformed id sends nothing and reports once; with no id it scores the session" do
    c = client(failures())
    trace = "4bf92f3577b34da6a3ce929d0e0e4736"
    span = "00f067aa0ba902b7"

    bad = [
      {[trace_id: nil], "trace_id must be"},
      {[trace_id: "4BF92F3577B34DA6A3CE929D0E0E4736"], "trace_id must be"},
      {[trace_id: "abc"], "trace_id must be"},
      {[trace_id: String.duplicate("0", 32)], "trace_id must be"},
      {[trace_id: 123], "trace_id must be"},
      {[trace_id: trace, span_id: nil], "span_id must be"},
      {[trace_id: trace, span_id: String.duplicate("0", 16)], "span_id must be"},
      {[trace_id: trace, span_id: "f067aa0ba902b7"], "span_id must be"},
      {[span_id: span], "span_id needs a trace_id"}
    ]

    for {ids, message} <- bad do
      assert Agent.score(session(), "user_feedback", [value: true, client: c] ++ ids) == :ok

      assert_received {:failure,
                       %{endpoint: :score, status: nil, error: {:invalid_score_target, text}}}

      assert text =~ message
      refute_received {:failure, _}
    end

    assert writes() == []

    # A missing name or a bad value still raises, before the ids are looked at.
    assert_raise ArgumentError, ~r/score name/, fn ->
      Agent.score(session(), "", value: 1, trace_id: nil, client: c)
    end

    assert_raise ArgumentError, fn ->
      Agent.score(session(), "user_feedback", value: "high", trace_id: nil, client: c)
    end

    assert Agent.score(session(), "user_feedback", value: true, client: c) == :ok
    [session_score] = writes()

    assert Agent.score(session(), "user_feedback",
             value: true,
             trace_id: trace,
             span_id: span,
             client: c
           ) == :ok

    [span_score] = writes() -- [session_score]
    refute Map.has_key?(session_score.body, "trace_id")
    assert {span_score.body["trace_id"], span_score.body["span_id"]} == {trace, span}
    refute_received {:failure, _}
  end

  test "score sends its fields as plain body fields, at the call's time in Unix ms" do
    c = client()
    trace = "4bf92f3577b34da6a3ce929d0e0e4736"
    before = System.system_time(:millisecond)

    Agent.score(session(group_id: "acme"), "user_feedback",
      value: false,
      trace_id: trace,
      source: "user",
      comment: "too long",
      client: c
    )

    Agent.score(session(), "tone",
      label: "warm",
      scorer: "judge-1",
      source: "llm_judge",
      client: c
    )

    Agent.score(session(), "user_feedback", retract: true, source: "user", client: c)
    later = System.system_time(:millisecond)

    # The workers deliver in any order: tell the scores apart by their fields.
    calls = writes()
    first = Enum.find(calls, &(&1.body["comment"] == "too long"))
    second = Enum.find(calls, &(&1.body["name"] == "tone"))
    third = Enum.find(calls, &(&1.body["retract"] == true))
    for call <- [first, second, third], do: assert(call.url == "http://api.test/v1/agent/score")
    for call <- [first, second, third], do: assert(call.body["timestamp"] in before..later)

    assert Map.delete(first.body, "timestamp") == %{
             "user_id" => "user-1",
             "name" => "user_feedback",
             "session_id" => @sid,
             "group_id" => "acme",
             "trace_id" => trace,
             "value" => false,
             "data_type" => "boolean",
             "source" => "user",
             "scorer" => "user-1",
             "comment" => "too long"
           }

    assert Map.delete(second.body, "timestamp") == %{
             "user_id" => "user-1",
             "name" => "tone",
             "session_id" => @sid,
             "label" => "warm",
             "data_type" => "categorical",
             "source" => "llm_judge",
             "scorer" => "judge-1"
           }

    assert Map.delete(third.body, "timestamp") == %{
             "user_id" => "user-1",
             "name" => "user_feedback",
             "session_id" => @sid,
             "data_type" => "categorical",
             "source" => "user",
             "scorer" => "user-1",
             "retract" => true
           }
  end

  test "track with the score's event name is an ordinary track; only score goes to /v1/agent/score" do
    c = client()
    Agent.track(session(), "appcues:agent_score", %{a: 1}, client: c)
    [tracked] = writes()
    assert tracked.url == "http://api.test/v1/agent/track"
    assert tracked.body["name"] == "appcues:agent_score"
    assert tracked.body["attributes"] == %{"a" => 1}
  end

  # --- C: context ---

  test "context posts the session with the key and JSON headers, and no message field" do
    c = client()

    Agent.context(session(group_id: "acme"),
      url: "https://app.example.com",
      properties: %{plan: "pro"},
      client: c
    )

    [call] = context_calls()
    request_id = call.body["request_id"]
    assert request_id =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/

    assert call.body == %{
             "user_id" => "user-1",
             "session_id" => @sid,
             "request_id" => request_id,
             "url" => "https://app.example.com",
             "group_id" => "acme",
             "properties" => %{plan: "pro"}
           }

    assert call.headers["authorization"] == "Bearer #{@key}"
    assert call.headers["content-type"] == "application/json"
  end

  test "traceparent is the one given, else left out when no span is active" do
    c = client()
    Agent.context(session(), client: c)
    given = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
    Agent.context(session(), traceparent: given, client: c)
    Agent.handle_tool_call(session(), %{}, traceparent: given, client: c)

    [none, with_given] = context_calls()
    refute Map.has_key?(none.body, "traceparent")
    assert with_given.body["traceparent"] == given
    assert hd(tool_calls()).body["traceparent"] == given
  end

  test "a context's fallback trace id is the one in the traceparent sent, not the active span's" do
    given = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

    c = client()

    assert Agent.context(session(), traceparent: given, client: c).trace_id ==
             "4bf92f3577b34da6a3ce929d0e0e4736"

    assert Agent.context(session(), traceparent: "not-a-traceparent", client: c).trace_id == nil
    assert Agent.context(session(), client: c).trace_id == nil
  end

  test "each context call returns the items, text and trace id of its own answer" do
    answers = [
      fn ->
        ok(%{
          "items" => [
            %{"id" => "A", "type" => "immediate", "body" => "Body A"},
            %{"id" => "L", "type" => "conditional", "condition" => "asks"}
          ],
          "trace_id" => "0af7651916cd43dd8448eb211c80319c"
        })
      end,
      fn -> ok(%{"items" => [%{"id" => "B", "type" => "immediate", "body" => "Body B"}]}) end
    ]

    c = answering(answers)
    first = Agent.context(session(), client: c)
    assert first.immediate == [%{id: "A", body: "Body A"}]
    assert first.conditional == [%{id: "L", condition: "asks"}]
    assert first.trace_id == "0af7651916cd43dd8448eb211c80319c"

    assert Map.from_struct(Agent.context(session(), client: c)) == %{
             immediate: [%{id: "B", body: "Body B"}],
             conditional: [],
             text: "<instruction>\nBody B\n</instruction>",
             trace_id: nil
           }
  end

  test "with nothing published, context gives no text and the tool's answer is passed on, with no other request" do
    c =
      client(failures(), fn call ->
        if String.ends_with?(call.url, "/context"),
          do: ok(%{"items" => []}),
          else: ok(%{"text" => "No context with that id.", "is_error" => true})
      end)

    context = Agent.context(session(), client: c)
    assert {context.immediate, context.conditional, context.text} == {[], [], ""}

    assert Agent.handle_tool_call(session(), %{"action" => "load", "experience_id" => "x"},
             client: c
           ) ==
             {:error, "No context with that id."}

    Agent.flush()
    assert {length(context_calls()), length(tool_calls()), length(TestHTTP.calls())} == {1, 1, 2}
    refute_received {:failure, _}
  end

  test "text matches every case of the shared fixture byte for byte" do
    %{"cases" => cases} = fixture("context-text.json")
    assert cases != []

    for %{"name" => name, "immediate" => immediate, "conditional" => conditional, "text" => text} <-
          cases do
      items =
        Enum.map(immediate, &Map.put(&1, "type", "immediate")) ++
          Enum.map(conditional, &Map.put(&1, "type", "conditional"))

      c = client([], fn _ -> ok(%{"items" => items}) end)
      assert Agent.context(session(), client: c).text == text, name
    end
  end

  test "items of an unknown type and unknown fields are skipped" do
    body = %{
      "items" => [
        %{"id" => "X", "type" => "carousel", "slides" => []},
        %{"id" => "A", "type" => "immediate", "body" => "Hi", "extra" => 1}
      ],
      "future" => true
    }

    context = Agent.context(session(), client: client([], fn _ -> ok(body) end))
    assert context.immediate == [%{id: "A", body: "Hi"}]
    assert context.conditional == []
  end

  test "every failure returns no items, tells on_error once and never raises" do
    failures = [
      {"500", 500, fn -> {:ok, %{status: 500, body: %{"message" => "boom"}}} end},
      {"429", 429, fn -> {:ok, %{status: 429, body: %{}}} end},
      {"connection", nil, fn -> {:error, :econnrefused} end},
      {"timeout", nil, fn -> {:error, :timeout} end},
      {"raises", nil, fn -> raise "socket closed" end},
      {"unreadable", 200, fn -> ok("<html>") end},
      {"no items", 200, fn -> ok(%{}) end}
    ]

    for {name, status, fail} <- failures do
      c = client(failures(), fn _ -> fail.() end)

      assert Agent.context(session(), client: c) ==
               %Context{immediate: [], conditional: [], text: "", trace_id: nil},
             name

      assert_received {:failure, %{endpoint: :context, status: ^status}}
      refute_received {:failure, _}, name
    end
  end

  # A client whose context calls get `answers` in turn, each a function.
  defp answering(answers) do
    {:ok, script} = Elixir.Agent.start_link(fn -> answers end)

    client(failures(), fn _ ->
      Elixir.Agent.get_and_update(script, fn [next | rest] -> {next, rest} end).()
    end)
  end

  defp status(status), do: fn -> {:ok, %{status: status, body: %{}}} end

  test "context retries once with the same request_id after a connection error or a 5xx" do
    given = %{"items" => [%{"id" => "A", "type" => "immediate", "body" => "Body A"}]}

    for fail <- [
          status(500),
          status(503),
          fn -> {:error, :econnrefused} end,
          fn -> {:error, :closed} end
        ] do
      c = answering([fail, fn -> ok(given) end, fn -> ok(%{"items" => []}) end])
      assert Agent.context(session(), client: c).immediate == [%{id: "A", body: "Body A"}]
      Agent.context(session(), client: c)

      [lost, retry, following] = context_calls()
      assert retry.body == lost.body
      assert following.body["request_id"] != lost.body["request_id"]
      refute_received {:failure, _}
    end
  end

  test "a context retry that fails too is told once, and the next call has a new request_id" do
    c = answering([status(500), status(401), status(502), status(503)])

    for expected <- [401, 503] do
      assert Agent.context(session(), client: c) == %Context{}
      assert_received {:failure, %{endpoint: :context, status: ^expected}}
      refute_received {:failure, _}
    end

    assert [a, a, b, b] = Enum.map(context_calls(), & &1.body["request_id"])
    assert a != b
  end

  test "context isn't retried after a timeout, a 4xx or a 200 it can't read" do
    for answer <- [
          fn -> {:error, :timeout} end,
          status(400),
          status(401),
          status(429),
          fn -> ok("<html>") end,
          fn -> ok(%{}) end
        ] do
      Agent.context(session(), client: answering([answer]))
      assert length(context_calls()) == 1
    end
  end

  test "a slow failure and the retry after it share the timeout" do
    {:ok, tries} = Elixir.Agent.start_link(fn -> 0 end)

    c =
      client(failures(timeout: 400), fn _ ->
        case Elixir.Agent.get_and_update(tries, &{&1, &1 + 1}) do
          0 -> Process.sleep(250) && {:ok, %{status: 500, body: %{}}}
          _ -> Process.sleep(:infinity)
        end
      end)

    {micros, context} = :timer.tc(fn -> Agent.context(session(), client: c) end)
    assert context == %Context{}
    assert micros >= 400_000 and micros < 600_000

    assert [%{opts: [timeout: 400]}, %{opts: [timeout: left]}] = context_calls()
    assert left in 1..150
    assert_received {:failure, %{endpoint: :context, status: nil, error: :timeout}}
    refute_received {:failure, _}
  end

  test "a tool call is never retried" do
    for answer <- [
          status(500),
          status(503),
          status(429),
          fn -> {:error, :econnrefused} end,
          fn -> {:error, :timeout} end
        ] do
      c = client(failures(), fn _ -> answer.() end)
      assert Agent.handle_tool_call(session(), %{"action" => "track"}, client: c) == @unavailable
      assert length(tool_calls()) == 1
    end
  end

  test "a transport that never answers gives the fail-open result at the timeout" do
    c = client(failures(timeout: 300), fn _ -> Process.sleep(:infinity) end)

    calls = [
      Task.async(fn -> :timer.tc(fn -> Agent.context(session(), client: c) end) end),
      Task.async(fn -> :timer.tc(fn -> Agent.handle_tool_call(session(), %{}, client: c) end) end)
    ]

    [{t1, context}, {t2, tool}] = Task.await_many(calls, 10_000)

    for micros <- [t1, t2], do: assert(micros >= 300_000 and micros < 1_300_000)
    assert %Context{text: ""} = context
    assert length(context_calls()) == 1
    assert tool == @unavailable

    for _ <- 1..2, do: assert_received({:failure, %{error: :timeout, status: nil}})
  end

  # --- T: the tool ---

  test "the bundled definition is the Appcues API's GET, with no format argument" do
    json = &(&1 |> JSON.encode!() |> JSON.decode!())
    assert json.(Agent.tool()) == fixture("tool-definition.json")
    refute function_exported?(Agent, :tool, 1)
  end

  test "the arguments go as the model gave them, and the result comes back" do
    answers = [
      ok(%{"text" => "Loaded.", "is_error" => false, "extra" => 1}),
      ok(%{"text" => "Unknown id.", "is_error" => true})
    ]

    {:ok, agent} = Elixir.Agent.start_link(fn -> answers end)
    c = client([], fn _ -> Elixir.Agent.get_and_update(agent, fn [a | rest] -> {a, rest} end) end)
    text = ~s({"action":"load","experience_id":"e1"})

    assert Agent.handle_tool_call(session(), text,
             attributes: %{"assistantSessionId" => "as-1"},
             client: c
           ) == {:ok, "Loaded."}

    assert Agent.handle_tool_call(session(), %{"action" => "load"}, client: c) ==
             {:error, "Unknown id."}

    assert hd(tool_calls()).body == %{
             "user_id" => "user-1",
             "session_id" => @sid,
             "arguments" => text,
             "attributes" => %{"assistantSessionId" => "as-1"}
           }
  end

  test "an unreadable 200 is the unavailable result" do
    for body <- ["<html>", %{"is_error" => false}, nil] do
      c = client(failures(), fn _ -> ok(body) end)
      assert Agent.handle_tool_call(session(), %{}, client: c) == @unavailable

      assert_received {:failure, %{endpoint: :tool, status: 200, error: :unreadable}}
    end
  end

  # --- No all-signal OTLP variables ---

  test "the SDK never reads or sets OTLP variables, and the README names only the trace ones" do
    # The exporter's variables; the span sweeper's TTL is read, to match OpenTelemetry's.
    for path <- Path.wildcard(Path.expand("../../lib/**/*.ex", __DIR__)),
        do: refute(File.read!(path) =~ ~r/"OTEL_(EXPORTER|TRACES|BSP)_/, path)

    readme = File.read!(Path.expand("../../README.md", __DIR__))
    refute readme =~ ~r/OTEL_EXPORTER_OTLP_(HEADERS|ENDPOINT|PROTOCOL)=/
  end

  @tag :published_ranges
  test "the README installs the OpenTelemetry packages with mix.exs's version ranges, and states req's" do
    readme = File.read!("README.md")
    req = Mix.Project.config()[:deps] |> List.keyfind(:req, 0) |> elem(1)
    assert req == "~> 0.5"
    assert readme =~ "(`~> 0.5`: any 0.x from 0.5, not 1.0)"

    for {name, range, _opts} <- Mix.Project.config()[:deps],
        name in [:opentelemetry, :opentelemetry_exporter],
        do: assert(readme =~ "{#{inspect(name)}, #{inspect(range)}}")
  end

  test "the README shows flush for serverless, and that the key is for servers only" do
    readme = File.read!(Path.expand("../../README.md", __DIR__))
    assert readme =~ "Appcues.Agent.flush()"
    assert readme =~ "server"
  end
end
