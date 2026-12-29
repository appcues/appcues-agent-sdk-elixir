defmodule Appcues.ConfigTest do
  # Every function reads its client from `config :appcues_agent` unless given `client:`.
  # Not async: it sets the application env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Appcues.Agent
  alias Appcues.TestHTTP

  @key "agent-app-1:test-secret"

  # No write outlives its test: see `Appcues.TestWrites`.
  setup :drain_writes
  defp drain_writes(context), do: Appcues.TestWrites.drain_on_exit(context)

  setup do
    initial = Application.get_all_env(:appcues_agent)

    on_exit(fn ->
      for {key, _} <- Application.get_all_env(:appcues_agent),
          do: Application.delete_env(:appcues_agent, key)

      Application.put_all_env(appcues_agent: initial)
    end)

    TestHTTP.start(fn _call ->
      {:ok,
       %{status: 200, body: %{"items" => [%{"id" => "A", "type" => "immediate", "body" => "Hi"}]}}}
    end)

    :ok
  end

  defp configure(values), do: Application.put_all_env(appcues_agent: values)

  defp session, do: Agent.session("user-1", session_id: "sid-1")

  test "every function reads the client from config: the key, the host and the options" do
    test = self()
    on_error = &send(test, {:failure, &1})

    configure(
      app_key: @key,
      endpoint: "http://config.test/",
      timeout: 5_000,
      on_error: on_error,
      http: TestHTTP
    )

    assert Agent.context(session()).text =~ "Hi"

    assert Agent.handle_tool_call(session(), %{}) ==
             {:error, "Appcues context is unavailable right now. Continue without it."}

    assert Agent.identify("user-1", %{plan: "pro"}) == :ok
    Agent.flush()

    [context, tool, identify] = TestHTTP.calls()
    assert context.url == "http://config.test/v1/agent/context"
    assert context.headers["authorization"] == "Bearer #{@key}"
    assert context.opts == [timeout: 5_000]
    assert tool.url == "http://config.test/v1/agent/tools/appcues_agent_context"
    assert identify.url == "http://config.test/v1/agent/identify"
    assert identify.headers["authorization"] == "Bearer #{@key}"
    assert identify.body == %{"user_id" => "user-1", "properties" => %{"plan" => "pro"}}
    assert_received {:failure, %{endpoint: :tool, status: 200}}
  end

  test "client: overrides config, and a changed config is read again" do
    configure(app_key: @key, endpoint: "http://config.test", http: TestHTTP)
    Agent.context(session())

    other =
      Agent.init(
        app_key: "app-2:s",
        endpoint: "http://other.test",
        http: TestHTTP
      )

    Agent.context(session(), client: other)
    configure(endpoint: "http://changed.test")
    Agent.context(session())

    assert Enum.map(TestHTTP.calls(), & &1.url) == [
             "http://config.test/v1/agent/context",
             "http://other.test/v1/agent/context",
             "http://changed.test/v1/agent/context"
           ]

    error =
      assert_raise ArgumentError, ~r/client must be a client from Appcues.Agent.init/, fn ->
        Agent.context(session(), client: [app_key: @key])
      end

    # The type only, never the value: here it holds the key.
    assert error.message =~ "got a list"
    refute error.message =~ "test-secret"
  end

  test "client: {app, key} uses that block, read as the default block is: two blocks stay apart, no key is silent, a bad value is reported once, a late key is used" do
    test = self()
    on_error = &send(test, {:failure, &1})
    sales = {:appcues_agent, :test_sales}
    support = {:appcues_agent, :test_support}

    on_exit(fn ->
      for {app, key} = block <- [sales, support] do
        Application.delete_env(app, key)
        :persistent_term.erase({Agent, :block, block})
      end
    end)

    put = fn {app, key}, values -> Application.put_env(app, key, values) end
    session = fn block -> Agent.session("user-1", session_id: "sid-1", client: block) end

    # No key: off and silent, like a disabled client.
    put.(support, on_error: on_error, http: TestHTTP)
    assert capture_log(fn -> Agent.track(session.(support), "Viewed", %{}) end) == ""

    # A bad value: off, reported once across many sessions and calls.
    put.(support, app_key: "no-secret", on_error: on_error, http: TestHTTP)

    for _ <- 1..3 do
      assert Agent.context(session.(support)) == %Agent.Context{}
      assert Agent.identify("user-1", %{}, client: support) == :ok
    end

    assert_received {:failure, %{endpoint: :init, error: {:init, message}}}
    assert message =~ "app_key must be <app_id>:<secret>"
    refute_received {:failure, _}
    Agent.flush()
    assert TestHTTP.calls() == []

    # Two blocks, each its own key and host; the late support key is used at its next session.
    put.(sales, app_key: "sales-app:s1", endpoint: "http://sales.test", http: TestHTTP)
    put.(support, app_key: "support-app:s2", endpoint: "http://support.test", http: TestHTTP)
    configure(app_key: @key, endpoint: "http://default.test", http: TestHTTP)

    Agent.context(session.(sales))
    Agent.context(session.(support))
    Agent.context(session.(sales), client: support)
    Agent.context(session())

    assert for(c <- TestHTTP.calls(), do: {c.url, c.headers["authorization"]}) == [
             {"http://sales.test/v1/agent/context", "Bearer sales-app:s1"},
             {"http://support.test/v1/agent/context", "Bearer support-app:s2"},
             {"http://support.test/v1/agent/context", "Bearer support-app:s2"},
             {"http://default.test/v1/agent/context", "Bearer #{@key}"}
           ]

    refute_received {:failure, _}

    # Any other tuple is a code mistake.
    assert_raise ArgumentError,
                 ~r/client must be a client from Appcues.Agent.init\/1 or a config block's \{app, key\}, got another term/,
                 fn ->
                   Agent.session("user-1", session_id: "sid-1", client: {"my_app", :appcues})
                 end
  end

  test "a session held open with client: {app, key} reads the block at each call: a kill switch or a rotated key takes effect at its next call" do
    block = {:appcues_agent, :test_held}

    on_exit(fn ->
      Application.delete_env(:appcues_agent, :test_held)
      :persistent_term.erase({Agent, :block, block})
    end)

    put = &Application.put_env(:appcues_agent, :test_held, [http: TestHTTP] ++ &1)
    put.(app_key: "held-app:s1", endpoint: "http://held.test")
    held = Agent.session("user-1", session_id: "sid-1", client: block)

    Agent.context(held)
    put.(app_key: "held-app:s1", endpoint: "http://held.test", enabled: false)
    assert Agent.context(held) == %Agent.Context{}
    put.(app_key: "held-app:s2", endpoint: "http://held.test")
    Agent.context(held)

    assert for(c <- TestHTTP.calls(), do: c.headers["authorization"]) ==
             ["Bearer held-app:s1", "Bearer held-app:s2"]
  end

  test "starting the application with nothing set does nothing: no log, no task, no timer, no block read" do
    on_exit(fn -> {:ok, _} = Application.ensure_all_started(:appcues_agent) end)

    for key <- [:app_key, :endpoint, :timeout, :on_error, :http, :enabled],
        do: Application.delete_env(:appcues_agent, key)

    :ok = Application.stop(:appcues_agent)
    :persistent_term.erase({Agent, :block, :appcues_agent})

    assert capture_log(fn -> :ok = Application.start(:appcues_agent) end) == ""

    # Only the idle supervision tree.
    children = for {id, _, _, _} <- Supervisor.which_children(Appcues.Agent.Supervisor), do: id

    assert Enum.sort(children) ==
             [Appcues.Agent.TaskSupervisor, Appcues.Agent.Tracing.Kept, Appcues.Agent.Writes]

    # No sweep is armed until a span is kept, so no timer and no OpenTelemetry setting is read.
    kept = Process.whereis(Appcues.Agent.Tracing.Kept)
    :sys.get_state(kept)
    assert Process.info(kept, :messages) == {:messages, []}
    refute :ets.member(Appcues.Agent.Tracing.Kept, :armed)

    # The block isn't read until a call uses it.
    assert :persistent_term.get({Agent, :block, :appcues_agent}, nil) == nil
  end
end
