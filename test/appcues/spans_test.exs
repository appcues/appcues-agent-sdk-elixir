defmodule Appcues.SpansTest do
  # Turns and spans, read from the test exporter, and what runs in the background.
  # Not async: every test reads the spans the whole suite ends.
  use ExUnit.Case, async: false

  alias Appcues.Agent
  alias Appcues.{TestHTTP, TestSpans}

  # No write outlives its test: see `Appcues.TestWrites`.
  setup :drain_writes
  defp drain_writes(context), do: Appcues.TestWrites.drain_on_exit(context)

  @key "agent-app-1:test-secret"
  @version Mix.Project.config()[:version]

  defp ok(body), do: {:ok, %{status: 200, body: body}}

  defp client(opts \\ [], handler \\ fn _ -> ok(%{"items" => [], "state" => nil}) end) do
    TestHTTP.start(handler)

    Agent.init(opts ++ [app_key: @key, endpoint: "http://api.test", http: TestHTTP])
  end

  defp session(opts \\ []), do: Agent.session("user-1", [session_id: "sid-1"] ++ opts)

  # The errors `on_error` heard so far, in order.
  defp reported do
    receive do
      {:failure, %{endpoint: :traces, status: nil, error: error}} -> [error | reported()]
    after
      0 -> []
    end
  end

  setup do
    TestSpans.reset()
    :ok
  end

  # The first `count` spans ended, waiting up to 5 seconds for spans another process ends.
  defp spans(count, tries \\ 500) do
    case TestSpans.take() do
      spans when length(spans) >= count or tries == 0 -> spans
      _ -> Process.sleep(10) && spans(count, tries - 1)
    end
  end

  defmodule TurnFailed do
    defexception [:message]
  end

  test "the turn span is active in fun, so other spans nest under it; a raise marks it ERROR and is raised again" do
    c = client()

    result =
      Agent.with_turn(session(), [client: c], fn _turn ->
        tracer = :opentelemetry.get_tracer(:some_framework)
        :otel_tracer.with_span(tracer, "framework.call", %{}, fn _ -> :ok end)
        42
      end)

    assert result == 42
    assert :otel_tracer.current_span_ctx() == :undefined
    [child, turn] = TestSpans.take()
    assert child["parent_span_id"] == turn["span_id"]
    assert turn["kind"] == "SERVER"
    assert turn["status"] == %{"code" => "OK"}

    TestSpans.reset()

    assert_raise TurnFailed, "model failed", fn ->
      Agent.with_turn(session(), [client: c], fn _turn -> raise TurnFailed, "model failed" end)
    end

    [failed] = TestSpans.take()
    assert failed["status"] == %{"code" => "ERROR", "message" => "model failed"}
    assert failed["attributes"]["error.type"] == "Appcues.SpansTest.TurnFailed"
  end

  test "track inside this session's turn carries the turn's trace id; outside it, or in another session's turn, none" do
    c = client()
    other = Agent.session("user-1", session_id: "sid-2")

    trace_id =
      Agent.with_turn(session(), [client: c], fn turn ->
        Agent.track(session(), "In turn", %{}, client: c)
        # A span inside the turn keeps the turn's context, so the trace id still goes.
        span = Agent.start_tool_call(turn, "lookup")
        Agent.track(session(), "In a tool call", %{}, client: c)
        Agent.end_span(span)
        Agent.track(other, "Other session", %{}, client: c)
        turn.trace_id
      end)

    Agent.track(session(), "After the turn", %{}, client: c)
    Agent.flush()

    sent = Map.new(TestHTTP.calls("/v1/agent/track"), &{&1.body["name"], &1.body["trace_id"]})
    assert trace_id =~ ~r/\A[0-9a-f]{32}\z/

    assert sent == %{
             "In turn" => trace_id,
             "In a tool call" => trace_id,
             "Other session" => nil,
             "After the turn" => nil
           }

    refute Enum.any?(
             TestHTTP.calls("/v1/agent/track"),
             &(&1.body["name"] == "After the turn" and Map.has_key?(&1.body, "trace_id"))
           )
  end

  test "track with another app's client inside a turn, with the same user and session ids, carries no trace id" do
    a = client()
    b = Agent.init(app_key: "agent-app-2:other", endpoint: "http://api.test", http: TestHTTP)

    trace_id =
      Agent.with_turn(session(), [client: a], fn turn ->
        Agent.track(session(), "From app A", %{}, client: a)
        Agent.track(session(), "From app B", %{}, client: b)
        turn.trace_id
      end)

    Agent.flush()
    sent = Map.new(TestHTTP.calls("/v1/agent/track"), &{&1.body["name"], &1.body["trace_id"]})
    assert sent == %{"From app A" => trace_id, "From app B" => nil}
  end

  test "a disabled client (no key, or enabled: false) runs turns and returns their value, with zero spans and zero requests" do
    TestHTTP.start()
    test = self()

    for opts <- [[app_key: nil], [app_key: ""], [app_key: @key, enabled: false]] do
      c = Agent.init(opts ++ [http: TestHTTP, on_error: &send(test, {:failure, &1})])
      session = session(client: c)

      assert Agent.with_turn(session, [input: "hi", metadata: %{a: 1}], fn turn ->
               turn |> Agent.start_model_call(model: "m") |> Agent.end_span(output: "x")
               turn |> Agent.start_tool_call("lookup") |> Agent.fail_span("no")
               Agent.record(turn, output: "done", usage: %{bad: 1}, tools: "x")
               {:value, turn.trace_id, turn.traceparent}
             end) == {:value, nil, nil}

      turn = Agent.start_turn(session, input: "hi")
      assert Agent.end_turn(turn, output: "done") == :ok
      assert Agent.fail_turn(turn, "late") == :ok
      assert Agent.fail_turn(Agent.start_turn(session), "failed") == :ok
      mcp = Agent.start_mcp_tool_call(session, "search")
      assert Agent.end_span(mcp, result: "found") == :ok

      assert Agent.context(session, state: "prev") == %Appcues.Agent.Context{state: "prev"}
      assert Agent.context(session) == %Appcues.Agent.Context{}

      assert Agent.handle_tool_call(session, %{"action" => "load"}) ==
               {:error, "Appcues context is unavailable right now. Continue without it."}

      assert Agent.identify("user-1", %{plan: "pro"}, client: c) == :ok
      assert Agent.group("user-1", "acme", %{}, client: c) == :ok
      assert Agent.track(session, "Viewed", %{}) == :ok
      assert Agent.score(session, "user_feedback", value: true) == :ok

      started = System.monotonic_time(:millisecond)
      assert Agent.flush() == :ok
      assert Agent.shutdown() == :ok
      assert System.monotonic_time(:millisecond) - started < 1_000
    end

    assert TestHTTP.calls() == []
    assert TestSpans.take() == []
    # Only the one-time no-key warning, if this VM hasn't given it yet.
    receive do: ({:failure, %{endpoint: :init}} -> :ok), after: (0 -> :ok)
    refute_received {:failure, _}
  end

  test "a disabled client, and a session from bad ids, report nothing for bad runtime values" do
    TestHTTP.start()
    test = self()
    on_error = &send(test, {:failure, &1})
    disabled = Agent.init(app_key: @key, enabled: false, http: TestHTTP, on_error: on_error)
    working = Agent.init(app_key: @key, http: TestHTTP, on_error: on_error)

    sessions = [
      session(client: disabled),
      Agent.session(nil, session_id: "sid-1", client: working)
    ]

    assert_received {:failure, %{endpoint: :session}}

    for session <- sessions do
      assert Agent.score(session, "user_feedback", value: true, trace_id: nil) == :ok
      assert Agent.score(session, "user_feedback", value: true, trace_id: "not-hex") == :ok
      assert Agent.track(session, "Viewed", %{}, turn: :not_a_turn) == :ok
      assert Agent.context(session, properties: 42) == %Appcues.Agent.Context{}
      assert Agent.handle_tool_call(session, "not json") |> elem(0) == :error

      Agent.with_turn(session, [metadata: 5], fn turn ->
        Agent.record(turn, usage: %{bad: 1}, tools: "x", metadata: 5)
        turn |> Agent.start_model_call(metadata: 5) |> Agent.end_span(metadata: 5, tools: "x")
      end)

      turn = Agent.start_turn(session, metadata: 5)
      assert Agent.end_turn(turn, metadata: 5, usage: :bad) == :ok
      mcp = Agent.start_mcp_tool_call(session, "search", metadata: 5)
      assert Agent.end_span(mcp, metadata: 5) == :ok
    end

    assert Agent.identify(nil, %{}, client: disabled) == :ok
    assert Agent.group("user-1", nil, %{}, client: disabled) == :ok

    Agent.flush()
    assert TestHTTP.calls() == []
    assert TestSpans.take() == []
    refute_received {:failure, _}
  end

  test "a turn with bad metadata runs and ends; the metadata is dropped and reported once" do
    test = self()
    c = client(on_error: &send(test, {:failure, &1}))

    assert Agent.with_turn(session(), [metadata: :not_a_map, client: c], fn _turn -> :ran end) ==
             :ran

    assert [%{"name" => "invoke_agent", "status" => %{"code" => "OK"}}] = TestSpans.take()
    assert :otel_tracer.current_span_ctx() == :undefined

    assert_received {:failure,
                     %{endpoint: :traces, status: nil, error: {:invalid_metadata, "an atom"}}}

    refute_received {:failure, _}
  end

  test "inside a turn, context and the tool carry the turn's traceparent, and context its trace id" do
    c = client()

    {expected, context} =
      Agent.with_turn(session(), [client: c], fn turn ->
        context = Agent.context(session(), client: c)
        Agent.handle_tool_call(session(), %{}, client: c)
        {"00-#{turn.trace_id}-#{turn.span_id}-01", {context, turn.trace_id}}
      end)

    [context_call, tool_call] = TestHTTP.calls()
    assert context_call.body["traceparent"] == expected
    assert tool_call.body["traceparent"] == expected
    {context, trace_id} = context
    assert context.trace_id == trace_id
  end

  test "turn and span ids are the exported ids; spans carry the SDK's scope and version" do
    c = client()

    ids =
      Agent.with_turn(session(), [client: c], fn turn ->
        model = Agent.start_model_call(turn, model: "m")
        tool = Agent.start_tool_call(turn, "t", parent: model)
        Agent.end_span(tool)
        Agent.end_span(model)
        [tool.span_id, model.span_id, turn.span_id, turn.trace_id]
      end)

    spans = TestSpans.take()
    assert Enum.map(spans, & &1["span_id"]) == Enum.take(ids, 3)
    assert Enum.all?(spans, &(&1["trace_id"] == List.last(ids)))

    for record <- TestSpans.records(),
        do: assert(TestSpans.scope_of(record) == {"appcues_agent", @version})
  end

  test "traceparent is the span's W3C header with its real flags, and parent takes the turn" do
    c = client()

    {turn, model, tool, sent} =
      Agent.with_turn(session(), [client: c], fn turn ->
        model = Agent.start_model_call(turn, model: "m")
        tool = Agent.start_tool_call(turn, "t", parent: turn)
        Agent.end_span(tool)
        Agent.end_span(model)
        # From another process, where the turn isn't the active span.
        task =
          Task.async(fn ->
            Agent.context(session(), traceparent: turn.traceparent, client: c)
          end)

        Task.await(task)
        {turn, model, tool, List.last(TestHTTP.calls()).body["traceparent"]}
      end)

    for span <- [turn, model, tool],
        do: assert(span.traceparent == "00-#{span.trace_id}-#{span.span_id}-01")

    assert sent == turn.traceparent
    spans = Map.new(TestSpans.take(), &{&1["span_id"], &1})
    assert spans[tool.span_id]["parent_span_id"] == turn.span_id
    assert spans[model.span_id]["parent_span_id"] == turn.span_id
  end

  test "ids are nil when the span isn't recording, and a score with them sends nothing and reports it" do
    test = self()
    c = client([on_error: &send(test, {:failure, &1})], fn _ -> ok(%{}) end)

    # A remote parent that wasn't sampled: the turn and its spans aren't recorded.
    unsampled =
      :otel_tracer.from_remote_span(0x4BF92F3577B34DA6A3CE929D0E0E4736, 0xF067AA0BA902B7, 0)

    token = :otel_ctx.attach(:otel_tracer.set_current_span(:otel_ctx.get_current(), unsampled))

    ids =
      Agent.with_turn(session(), [client: c], fn turn ->
        span = Agent.start_tool_call(turn, "t")
        Agent.end_span(span)

        [turn.trace_id, turn.span_id, turn.traceparent, span.trace_id, span.span_id] ++
          [span.traceparent]
      end)

    :otel_ctx.detach(token)
    assert ids == [nil, nil, nil, nil, nil, nil]
    assert TestSpans.take() == []

    calls = length(TestHTTP.calls())

    for trace_id <- [nil, String.duplicate("0", 32)] do
      assert Agent.score(session(), "user_feedback", value: true, trace_id: trace_id, client: c) ==
               :ok

      assert_received {:failure, %{endpoint: :score, error: {:invalid_score_target, _}}}
    end

    Agent.flush()
    assert length(TestHTTP.calls()) == calls
  end

  test "every metadata key is kept over the turn's calls, with whole values and filterable keys" do
    c = client()
    first = Map.new(1..40, &{"a#{String.pad_leading("#{&1}", 2, "0")}", &1})
    second = Map.new(1..40, &{"b#{String.pad_leading("#{&1}", 2, "0")}", &1})
    long = String.duplicate("v", 2_000)

    Agent.with_turn(session(), [metadata: first, client: c], fn turn ->
      Agent.record(turn, metadata: Map.merge(second, %{"a01" => "changed", "plan tier!" => long}))
    end)

    # Nothing left in the process once the turn ends.
    refute Enum.any?(Process.get_keys(), &match?({Appcues.Agent.Turn, _}, &1))

    [turn] = TestSpans.take()
    metadata = for {"metadata." <> key, value} <- turn["attributes"], into: %{}, do: {key, value}
    assert map_size(metadata) == 81
    assert metadata["a01"] == "changed"
    assert metadata["b40"] == 40
    assert metadata["plan_tier_"] == long
  end

  test "the group goes on the turn and MCP spans only; model and tool spans carry the user and session" do
    c = client()
    s = session(group_id: "acme")

    Agent.with_turn(s, [client: c], fn turn ->
      turn |> Agent.start_model_call(model: "m") |> Agent.end_span()
      turn |> Agent.start_tool_call("lookup") |> Agent.end_span()
      s |> Agent.start_mcp_tool_call("list", client: c) |> Agent.end_span()
    end)

    [model, tool, mcp, turn] = TestSpans.take()

    for span <- [model, tool] do
      refute Map.has_key?(span["attributes"], "appcues.group_id")
      assert span["attributes"]["user.id"] == "user-1"
      assert span["attributes"]["session.id"] == "sid-1"
    end

    assert mcp["attributes"]["appcues.group_id"] == "acme"
    assert turn["attributes"]["appcues.group_id"] == "acme"
  end

  test "keys that clean to the same one keep the later one's value in sorted order, as in every SDK" do
    c = client()
    # Both clean to "a_b". The map holds the atom first (atoms sort before binaries), but as text
    # "a-b" sorts before "a_b", so the atom's value wins.
    metadata = %{:a_b => "atom", "a-b" => "hyphen"}

    Agent.with_turn(session(), [metadata: metadata, client: c], fn _turn -> :ok end)

    [turn] = TestSpans.take()
    assert turn["attributes"]["metadata.a_b"] == "atom"
  end

  test "messages, model input, tool arguments and results, and error messages go as given" do
    c = client()
    long = String.duplicate("q", 70_000)
    history = for i <- 1..2_000, do: %{"role" => "user", "content" => "#{i}: " <> long}
    arguments = %{"text" => String.duplicate("a", 3_000)}

    Agent.with_turn(session(), [input: long, client: c], fn turn ->
      Agent.record(turn, output: long)
      turn |> Agent.start_model_call(input: history) |> Agent.end_span(output: long)
      tool = Agent.start_tool_call(turn, "t", arguments: arguments)
      Agent.end_span(tool, result: String.duplicate("r", 3_000))
      turn |> Agent.start_tool_call("f") |> Agent.fail_span(String.duplicate("e", 3_000))
    end)

    [model, tool, failed, turn] = TestSpans.take()

    assert JSON.decode!(turn["attributes"]["gen_ai.input.messages"]) == [
             %{"role" => "user", "parts" => [%{"type" => "text", "content" => long}]}
           ]

    assert JSON.decode!(turn["attributes"]["gen_ai.output.messages"])
           |> hd()
           |> get_in(["parts", Access.at(0), "content"]) == long

    assert JSON.decode!(model["attributes"]["gen_ai.input.messages"]) == history
    assert model["attributes"]["gen_ai.output.messages"] == long
    assert JSON.decode!(tool["attributes"]["gen_ai.tool.call.arguments"]) == arguments
    assert byte_size(tool["attributes"]["gen_ai.tool.call.result"]) == 3_000
    assert failed["status"]["message"] == String.duplicate("e", 3_000)

    for span <- [model, tool, failed, turn],
        do: refute(Map.has_key?(span["attributes"], "truncated"))
  end

  test "an MCP tool call is an execute_tool span marked mcp, a child of the active span, else its own trace" do
    c = client()
    mcp = session(group_id: "acme")

    root =
      Agent.start_mcp_tool_call(mcp, "list",
        client_name: "Claude Desktop",
        arguments: %{"q" => 1},
        client: c
      )

    Agent.end_span(root, result: "done")

    turn_id =
      Agent.with_turn(session(), [client: c], fn turn ->
        mcp |> Agent.start_mcp_tool_call("list", client: c) |> Agent.end_span()
        turn.span_id
      end)

    [alone, nested, _turn] = TestSpans.take()
    assert alone["parent_span_id"] == nil
    assert nested["parent_span_id"] == turn_id
    assert alone["name"] == "tools/call list"
    assert alone["kind"] == "SERVER"

    assert alone["attributes"] == %{
             "channel" => "mcp",
             "clientName" => "Claude Desktop",
             "gen_ai.operation.name" => "execute_tool",
             "gen_ai.tool.name" => "list",
             "gen_ai.tool.call.arguments" => ~s({"q":1}),
             "gen_ai.tool.call.result" => "done",
             "user.id" => "user-1",
             "session.id" => "sid-1",
             "appcues.group_id" => "acme"
           }
  end

  test "an MCP tool call carries the client's version and the protocol version, and leaves out empty ones" do
    c = client()

    Agent.start_mcp_tool_call(session(), "list",
      client_name: "Claude Desktop",
      client_version: "1.2.0",
      protocol_version: "2026-07-28",
      client: c
    )
    |> Agent.end_span()

    Agent.start_mcp_tool_call(session(), "list",
      client_version: "",
      protocol_version: nil,
      client: c
    )
    |> Agent.end_span()

    [given, empty] = TestSpans.take()
    assert given["attributes"]["mcp.client.version"] == "1.2.0"
    assert given["attributes"]["mcp.protocol.version"] == "2026-07-28"
    assert given["attributes"]["clientName"] == "Claude Desktop"
    refute Map.has_key?(empty["attributes"], "mcp.client.version")
    refute Map.has_key?(empty["attributes"], "mcp.protocol.version")
  end

  test "a turn started in one process is ended in another, with what only that one knows" do
    c = client()
    s = session(group_id: "acme")

    turn = Task.await(Task.async(fn -> Agent.start_turn(s, input: "hi", client: c) end))

    # Never the active span: nothing the caller starts later nests under it.
    assert :otel_tracer.current_span_ctx() == :undefined
    tracer = :opentelemetry.get_tracer(:some_framework)
    :otel_tracer.with_span(tracer, "unrelated", %{}, fn _ -> :ok end)

    # The process that started it has exited, and the turn is still open.
    assert [%{"name" => "unrelated", "parent_span_id" => nil}] = spans(1)
    Process.sleep(50)
    assert [%{"name" => "unrelated"}] = TestSpans.take()
    TestSpans.reset()

    Task.await(
      Task.async(fn ->
        Agent.end_turn(turn,
          output: "hello",
          model: "gpt-x",
          provider: "openai",
          usage: [input: 7, output: 3]
        )
      end)
    )

    [ended] = spans(1)
    assert ended["name"] == "invoke_agent"
    assert ended["kind"] == "SERVER"
    assert ended["status"] == %{"code" => "OK"}
    assert ended["span_id"] == turn.span_id
    assert ended["trace_id"] == turn.trace_id
    attributes = ended["attributes"]

    assert Map.take(attributes, ~w(user.id session.id gen_ai.conversation.id gen_ai.agent.id
             gen_ai.operation.name appcues.group_id gen_ai.request.model gen_ai.provider.name
             gen_ai.usage.input_tokens gen_ai.usage.output_tokens)) == %{
             "user.id" => "user-1",
             "session.id" => "sid-1",
             "gen_ai.conversation.id" => "sid-1",
             "gen_ai.agent.id" => "agent-app-1",
             "gen_ai.operation.name" => "invoke_agent",
             "appcues.group_id" => "acme",
             "gen_ai.request.model" => "gpt-x",
             "gen_ai.provider.name" => "openai",
             "gen_ai.usage.input_tokens" => 7,
             "gen_ai.usage.output_tokens" => 3
           }

    assert attributes["gen_ai.input.messages"] =~ "hi"
    assert attributes["gen_ai.output.messages"] =~ "hello"
  end

  test "a turn started outside with_turn has with_turn's attributes, and nests under the active span" do
    c = client()

    Agent.with_turn(session(), [input: "q", metadata: %{"a" => 1}, client: c], fn _ ->
      :ok
    end)

    [with] = TestSpans.take()
    TestSpans.reset()

    tracer = :opentelemetry.get_tracer(:some_framework)

    parent_id =
      :otel_tracer.with_span(tracer, "request", %{}, fn span_ctx ->
        session()
        |> Agent.start_turn(input: "q", metadata: %{"a" => 1}, client: c)
        |> Agent.end_turn()

        :otel_span.hex_span_id(span_ctx)
      end)

    [started, _request] = TestSpans.take()
    assert started["attributes"] == with["attributes"]
    assert started["parent_span_id"] == parent_id
  end

  test "a turn ended or failed twice, from any process, keeps its first end and never raises" do
    c = client()
    turn = Agent.start_turn(session(), client: c)

    assert Agent.end_turn(turn, output: "first") == :ok

    assert Task.await(Task.async(fn -> Agent.fail_turn(turn, %TurnFailed{message: "late"}) end)) ==
             :ok

    assert Agent.end_turn(turn, output: "second") == :ok

    [ended] = spans(1)
    assert ended["status"] == %{"code" => "OK"}
    assert ended["attributes"]["gen_ai.output.messages"] =~ "first"
    refute Map.has_key?(ended["attributes"], "error.type")

    TestSpans.reset()
    failed = Agent.start_turn(session(), client: c)
    assert Agent.fail_turn(failed, %TurnFailed{message: "model failed"}) == :ok
    assert Agent.end_turn(failed, output: "after") == :ok
    assert Agent.fail_turn(failed, :other) == :ok

    [failed_span] = spans(1)
    assert failed_span["status"] == %{"code" => "ERROR", "message" => "model failed"}
    assert failed_span["attributes"]["error.type"] == "Appcues.SpansTest.TurnFailed"
    refute Map.has_key?(failed_span["attributes"], "gen_ai.output.messages")
  end

  test "a turn failed from another process is ERROR with the error's type and message" do
    turn = Agent.start_turn(session(), client: client())
    Task.await(Task.async(fn -> Agent.fail_turn(turn, "the task crashed") end))

    [failed] = spans(1)
    assert failed["status"] == %{"code" => "ERROR", "message" => "the task crashed"}
    assert failed["attributes"]["error.type"] == "_OTHER"
  end

  test "model and tool spans started anywhere with a started turn are its children" do
    c = client()
    turn = Agent.start_turn(session(), client: c)

    Task.await(
      Task.async(fn ->
        model = Agent.start_model_call(turn, model: "m")
        model |> then(&Agent.start_tool_call(turn, "nested", parent: &1)) |> Agent.end_span()
        Agent.end_span(model)
        turn |> Agent.start_tool_call("lookup") |> Agent.end_span()
      end)
    )

    Agent.end_turn(turn)

    [nested, model, tool, ended] = spans(4)
    assert model["parent_span_id"] == turn.span_id
    assert tool["parent_span_id"] == turn.span_id
    assert nested["parent_span_id"] == model["span_id"]
    assert Enum.all?([nested, model, tool, ended], &(&1["trace_id"] == turn.trace_id))
  end

  test "a started turn's traceparent goes on context and the tool, its trace id on track and score" do
    c = client()
    turn = Agent.start_turn(session(), client: c)
    other = Agent.session("user-1", session_id: "sid-2")
    b = Agent.init(app_key: "agent-app-2:other", endpoint: "http://api.test", http: TestHTTP)

    Task.await(
      Task.async(fn ->
        Agent.context(session(), traceparent: turn.traceparent, client: c)
        Agent.handle_tool_call(session(), %{}, traceparent: turn.traceparent, client: c)
        Agent.track(session(), "With the turn", %{}, turn: turn, client: c)
        Agent.track(session(), "Without it", %{}, client: c)
        Agent.track(other, "Another session", %{}, turn: turn, client: c)
        Agent.track(session(), "Another app", %{}, turn: turn, client: b)
        Agent.score(session(), "user_feedback", trace_id: turn.trace_id, value: true, client: c)
      end)
    )

    Agent.end_turn(turn)
    Agent.flush()

    expected = "00-#{turn.trace_id}-#{turn.span_id}-01"
    assert [context_call] = TestHTTP.calls("/v1/agent/context")
    assert [tool_call] = TestHTTP.calls("/v1/agent/tools/appcues_agent_context")
    assert context_call.body["traceparent"] == expected
    assert tool_call.body["traceparent"] == expected

    sent = Map.new(TestHTTP.calls("/v1/agent/track"), &{&1.body["name"], &1.body["trace_id"]})

    assert sent == %{
             "With the turn" => turn.trace_id,
             "Without it" => nil,
             # Passing the turn is explicit: its trace id goes as it is.
             "Another session" => turn.trace_id,
             "Another app" => turn.trace_id
           }

    assert [score] = TestHTTP.calls("/v1/agent/score")
    assert score.body["trace_id"] == turn.trace_id
  end

  test "bad metadata: or tools: never raise from start_turn, record, end_turn, start or end_span; each span ends; each is reported" do
    test = self()
    c = client(on_error: &send(test, {:failure, &1}))

    turn = Agent.start_turn(session(), metadata: :not_a_map, client: c)
    assert Agent.record(turn, tools: "search", metadata: [1, 2]) == :ok

    model = Agent.start_model_call(turn, metadata: 5)
    assert Agent.end_span(model, metadata: "not a map", output: "hi") == :ok
    tool = Agent.start_tool_call(turn, "lookup", metadata: {:a, :b})
    assert Agent.end_span(tool, result: "found", metadata: %{ok: 1}) == :ok
    mcp = Agent.start_mcp_tool_call(session(), "lookup", metadata: "x", client: c)
    assert Agent.end_span(mcp, metadata: self()) == :ok
    assert Agent.end_turn(turn, tools: :search, metadata: "not a map", output: "done") == :ok

    spans = Map.new(TestSpans.take(), &{&1["name"], &1})
    assert Map.keys(spans) == ["chat", "execute_tool lookup", "invoke_agent", "tools/call lookup"]
    for {_name, span} <- spans, do: assert(span["status"] == %{"code" => "OK"})
    assert spans["invoke_agent"]["attributes"]["gen_ai.output.messages"] =~ "done"
    assert spans["execute_tool lookup"]["attributes"]["metadata.ok"] == 1

    # Each bad value, each time.
    assert Enum.frequencies(reported()) == %{
             {:invalid_metadata, "an atom"} => 1,
             {:invalid_metadata, "a list"} => 1,
             {:invalid_metadata, "another term"} => 3,
             {:invalid_metadata, "a string"} => 3,
             {:invalid_tools, "a string"} => 1,
             {:invalid_tools, "an atom"} => 1
           }
  end

  test "a tools: list keeps its string items and drops the rest, each reported, as is a tools: that isn't a list" do
    test = self()
    c = client(on_error: &send(test, {:failure, &1}))

    Agent.with_turn(session(client: c), fn turn ->
      assert Agent.record(turn, tools: ["search", :lookup, "search", 5, "fetch"]) == :ok
      assert Agent.record(turn, tools: "not a list") == :ok
    end)

    turn = Enum.find(TestSpans.take(), &(&1["name"] == "invoke_agent"))
    assert turn["attributes"]["toolsUsed"] == ["search", "fetch"]

    assert reported() == [invalid_tools: "an atom", invalid_tools: "a string"]
  end

  test "a bad tool name never raises: each is reported and the span is named without it" do
    test = self()
    c = client(on_error: &send(test, {:failure, &1}))

    Agent.with_turn(session(client: c), fn turn ->
      for name <- [nil, "", :lookup],
          do: turn |> Agent.start_tool_call(name) |> Agent.end_span(result: "x")
    end)

    for name <- [nil, ""],
        do: session() |> Agent.start_mcp_tool_call(name, client: c) |> Agent.end_span()

    names = Enum.map(TestSpans.take(), & &1["name"])

    assert Enum.frequencies(names) == %{
             "execute_tool" => 3,
             "tools/call" => 2,
             "invoke_agent" => 1
           }

    assert reported() == [
             invalid_tool_name: "an atom",
             invalid_tool_name: "a string",
             invalid_tool_name: "an atom",
             invalid_tool_name: "an atom",
             invalid_tool_name: "a string"
           ]

    # A disabled client checks nothing.
    disabled = Agent.init(app_key: @key, enabled: false, on_error: c.on_error)
    Agent.start_mcp_tool_call(session(), 42, client: disabled)
    assert Agent.track(session(client: disabled), nil) == :ok
    assert Agent.score(session(client: disabled), 42, value: 1) == :ok
    assert Agent.track(nil, :bad, :bad, client: disabled) == :ok
    refute_received {:failure, _}
  end

  test "ending or failing a turn already ended does nothing at once: no raise and no report for bad options" do
    test = self()
    c = client(on_error: &send(test, {:failure, &1}))
    turn = Agent.start_turn(session(), client: c)
    assert Agent.end_turn(turn, output: "done") == :ok

    assert Agent.end_turn(turn, metadata: "not a map", usage: %{bad: 1}) == :ok
    assert Agent.fail_turn(turn, "late") == :ok

    assert [%{"status" => %{"code" => "OK"}}] = TestSpans.take()
    refute_received {:failure, _}
  end

  test "track with a turn: that isn't a turn raises ArgumentError" do
    assert_raise ArgumentError, ~r/turn: must be a turn/, fn ->
      Agent.track(session(), "Event", %{}, turn: "junk", client: client())
    end
  end

  test "track with a turn whose trace id is nil (tracing off) leaves the trace id out" do
    c = client()
    turn = %{Agent.start_turn(session(), client: c) | trace_id: nil}
    Agent.track(session(), "Untraced", %{}, turn: turn, client: c)
    Agent.end_turn(turn)
    Agent.flush()

    assert [call] = TestHTTP.calls("/v1/agent/track")
    refute Map.has_key?(call.body, "trace_id")
  end

  test "a span ended twice is ended once, and ending never raises" do
    span = Agent.start_mcp_tool_call(session(), "t", client: client())
    assert Agent.end_span(span, result: "first") == :ok
    assert Agent.fail_span(span, %RuntimeError{message: "late"}) == :ok
    assert Agent.end_span(span, result: "second") == :ok

    [ended] = TestSpans.take()
    assert ended["attributes"]["gen_ai.tool.call.result"] == "first"
    assert ended["status"] == %{"code" => "OK"}
  end

  test "flush takes :infinity" do
    assert Agent.flush(:infinity) == :ok
  end

  test "without the SDK's application, calls fail open with :not_started" do
    test = self()
    c = client([on_error: &send(test, {:failure, &1})], fn _ -> ok(%{}) end)

    Application.stop(:appcues_agent)
    on_exit(fn -> {:ok, _} = Application.ensure_all_started(:appcues_agent) end)

    assert Agent.handle_tool_call(session(), %{}, client: c) ==
             {:error, Appcues.Agent.Tool.unavailable()}

    assert Agent.track(session(), "Viewed", %{}, client: c) == :ok
    assert Agent.score(session(), "user_feedback", value: true, client: c) == :ok
    assert Agent.flush() == :ok

    assert Agent.with_turn(session(), [input: "hi", client: c], fn turn ->
             Agent.record(turn, output: "ok")
           end) == :ok

    for endpoint <- [:tool, :track, :score],
        do: assert_received({:failure, %{endpoint: ^endpoint, error: :not_started}})
  end

  test "a turn whose process is shut down mid-turn, as Cowboy does on a disconnect, still ends and is sent, its status unset" do
    c = client()
    test = self()

    owner =
      spawn(fn ->
        Agent.with_turn(session(), [input: "hi", client: c], fn turn ->
          turn |> Agent.start_tool_call("lookup") |> Agent.end_span()
          send(test, :streaming)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :streaming
    Process.exit(owner, :shutdown)

    # The SDK's process ends the turn when it hears of the exit; the test exporter gets it after.
    [tool, turn] = spans(2)
    assert tool["name"] == "execute_tool lookup"
    assert turn["name"] == "invoke_agent"
    assert turn["status"] == %{"code" => "UNSET"}
    assert turn["attributes"]["gen_ai.input.messages"] =~ "hi"
  end

  test "a turn that ends leaves nothing watched, in a process that runs many" do
    c = client()
    for _ <- 1..3, do: Agent.with_turn(session(), [client: c], fn _turn -> :ok end)
    assert :sys.get_state(Appcues.Agent.Tracing.Kept) == %{spans: %{}, refs: %{}}
    {:monitors, monitors} = Process.info(Process.whereis(Appcues.Agent.Tracing.Kept), :monitors)
    assert monitors == []
  end

  test "a turn that exits or throws is marked ERROR by name only, never the exit's call or the thrown value" do
    c = client()
    reason = {:timeout, {GenServer, :call, [:server, {:lookup, "secret-arg"}, 5000]}}

    catch_exit(Agent.with_turn(session(), [client: c], fn _turn -> exit(reason) end))

    catch_throw(
      Agent.with_turn(session(), [client: c], fn _turn -> throw({:found, "secret"}) end)
    )

    catch_exit(Agent.with_turn(session(), [client: c], fn _turn -> exit({%{"k" => 1}, 2}) end))

    [exited, thrown, other] = TestSpans.take()
    assert exited["status"] == %{"code" => "ERROR", "message" => "timeout"}
    assert exited["attributes"]["error.type"] == "timeout"
    assert thrown["status"] == %{"code" => "ERROR", "message" => "throw"}
    assert thrown["attributes"]["error.type"] == "throw"
    assert other["status"] == %{"code" => "ERROR", "message" => "exit"}
    refute inspect([exited, thrown, other]) =~ "secret"
  end

  test "a reply streamed inside the turn ends it after the last chunk, with the output; a closed connection stops the loop without an error" do
    c = client()
    test = self()

    # The README's chunk loop, with a connection that closes after two chunks.
    chunk = fn sent, text ->
      if length(sent) < 2, do: {:ok, [text | sent]}, else: {:error, :closed}
    end

    Agent.with_turn(session(), [input: "hi", client: c], fn turn ->
      {sent, reply} =
        Enum.reduce_while(["Hel", "lo", " there"], {[], ""}, fn text, {sent, reply} ->
          turn |> Agent.start_tool_call("lookup") |> Agent.end_span()

          case chunk.(sent, text) do
            {:ok, sent} -> {:cont, {sent, reply <> text}}
            {:error, :closed} -> {:halt, {sent, reply}}
          end
        end)

      send(test, {:sent, Enum.reverse(sent)})
      Agent.record(turn, output: reply, model: "m", provider: "openai")
    end)

    assert_received {:sent, ["Hel", "lo"]}
    [_tool1, _tool2, _tool3, turn] = TestSpans.take()
    assert turn["name"] == "invoke_agent"
    assert turn["status"] == %{"code" => "OK"}
    assert turn["attributes"]["gen_ai.output.messages"] =~ "Hello"
  end

  test "record and end_span take the provider's usage object; an unknown one sends no usage and is reported each time" do
    test = self()
    on_error = &send(test, {:failure, &1})
    c = client(on_error: on_error)

    anthropic = %{
      "input_tokens" => 10,
      "output_tokens" => 20,
      "cache_read_input_tokens" => 40,
      "cache_creation_input_tokens" => 50
    }

    Agent.with_turn(session(), [client: c], fn turn ->
      model = Agent.start_model_call(turn, model: "m")
      Agent.end_span(model, usage: %{"prompt_tokens" => 7, "completion_tokens" => 3})
      Agent.record(turn, usage: %{"tokens" => 5}, cost: 0.01)
      Agent.record(turn, output: "hi", usage: anthropic)
    end)

    Agent.with_turn(session(), [client: c], fn turn ->
      Agent.record(turn, usage: %{"tokens" => 5})
    end)

    [model, turn, other] = TestSpans.take()
    assert model["attributes"]["gen_ai.usage.input_tokens"] == 7
    assert model["attributes"]["gen_ai.usage.output_tokens"] == 3

    assert Map.take(turn["attributes"], [
             "gen_ai.usage.input_tokens",
             "gen_ai.usage.output_tokens",
             "gen_ai.usage.cache_read.input_tokens",
             "gen_ai.usage.cache_creation.input_tokens",
             "appcues.usage.cost_usd"
           ]) == %{
             "gen_ai.usage.input_tokens" => 100,
             "gen_ai.usage.output_tokens" => 20,
             "gen_ai.usage.cache_read.input_tokens" => 40,
             "gen_ai.usage.cache_creation.input_tokens" => 50,
             "appcues.usage.cost_usd" => 0.01
           }

    refute Enum.any?(Map.keys(other["attributes"]), &String.starts_with?(&1, "gen_ai.usage"))

    assert reported() == [invalid_usage: ["tokens"], invalid_usage: ["tokens"]]
  end
end
