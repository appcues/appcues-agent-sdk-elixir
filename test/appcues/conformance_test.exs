defmodule TurnError do
  # The error `fail_turn` raises, so a failed turn's `error.type` is `TurnError` in every SDK.
  defexception [:message]
end

defmodule Appcues.ConformanceTest do
  @moduledoc """
  Shared conformance cases (`conformance/cases/*.json`): the same calls must send the same
  requests, return the same results and end the same spans in every Appcues agent SDK. See
  `conformance/README.md` for the format.
  """
  # Reads the spans every test ends.
  use ExUnit.Case, async: false

  alias Appcues.{TestHTTP, TestSpans, TestTee}
  alias Appcues.Agent
  alias Appcues.Agent.Tracing

  @host "http://api.test"
  @cases Path.expand("../../conformance/cases", __DIR__)

  @volatile %{"user-agent" => "<sdk>"}
  @id_keys ~w(trace_id span_id parent_span_id traceId spanId sessionId session.id gen_ai.conversation.id mcp.session.id)
  # A context call's id: a version 4 UUID, in lowercase.
  @request_id ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
  @long_bytes 1024
  @default_responses %{
    "context" => %{"status" => 200, "body" => %{"items" => []}},
    "tool" => %{"status" => 200, "body" => %{"text" => "ok", "is_error" => false}},
    "identify" => %{"status" => 200, "body" => %{"ok" => true}},
    "group" => %{"status" => 200, "body" => %{"ok" => true}},
    "track" => %{"status" => 200, "body" => %{"ok" => true}},
    "score" => %{"status" => 200, "body" => %{"ok" => true}}
  }
  @paths %{
    "/v1/agent/context" => "context",
    "/v1/agent/tools/appcues_agent_context" => "tool",
    "/v1/agent/identify" => "identify",
    "/v1/agent/group" => "group",
    "/v1/agent/track" => "track",
    "/v1/agent/score" => "score"
  }

  for path <- @cases |> Path.join("*.json") |> Path.wildcard() |> Enum.sort() do
    @path path
    test "conformance: #{Path.basename(path)}" do
      testcase = @path |> File.read!() |> JSON.decode!()
      actual = run(testcase)

      case first_difference(actual, testcase["expected"], []) do
        nil ->
          :ok

        path ->
          flunk("""
          #{Path.basename(@path)}: first difference at #{inspect(path)}
            actual:   #{actual |> at(path) |> inspect(limit: 20, printable_limit: 600)}
            expected: #{testcase["expected"] |> at(path) |> inspect(limit: 20, printable_limit: 600)}
          """)
      end
    end
  end

  defp run(testcase) do
    TestSpans.reset()
    steps = expand(testcase["steps"])

    scripts =
      Map.new(@default_responses, fn {name, _} ->
        {name, expand(get_in(testcase, ["responses", name]) || [])}
      end)

    {:ok, script} = Elixir.Agent.start_link(fn -> scripts end)
    TestHTTP.start(&answer(script, &1))

    test = self()
    on_error = &send(test, {:on_error, Atom.to_string(&1.endpoint), &1.status})

    # `app_key` absent gives no key, `enabled` is passed only when present.
    client =
      Agent.init(
        [
          app_key: testcase["client"]["app_key"],
          endpoint: @host,
          http: TestHTTP,
          on_error: on_error
        ] ++
          if(Map.has_key?(testcase["client"], "enabled"),
            do: [enabled: testcase["client"]["enabled"]],
            else: []
          )
      )

    sink =
      if testcase["export"],
        do: export_to_sink(testcase["client"]["app_key"], testcase["export_filter"], on_error)

    Process.put(:runner, %{client: client, session: nil, named: %{}, results: []})
    run_steps(steps)
    Agent.flush()

    requests = Enum.map(TestHTTP.calls(), &request/1)
    unknown = for %{"endpoint" => nil, "path" => path} <- requests, do: path
    assert unknown == [], "requests to paths no endpoint answers: #{inspect(unknown)}"
    results = Enum.reverse(Process.get(:runner).results)
    spans = Enum.map(TestSpans.take(), &Map.update!(&1, "scope", fn scope -> scope(scope) end))

    actual = %{
      "errors" => errors(),
      "requests" => requests,
      "results" => results,
      "spans" => spans
    }

    actual = if sink, do: Map.put(actual, "exported", exported(sink, spans)), else: actual
    normalize(actual, known_ids(steps, scripts))
  end

  # `export: true`: the client's Appcues processor, given every span the tracer ends, exporting
  # to a local sink that records the ids of the spans it gets. `export_filter` names its
  # predicate; without one, the SDK's default rule decides.
  defp export_to_sink(app_key, filter, on_error) do
    {:ok, sink} = Elixir.Agent.start_link(fn -> %{} end)
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    server = spawn_link(fn -> accept(listen, sink) end)
    on_exit(fn -> Process.exit(server, :kill) end)

    {Tracing, config} =
      Tracing.processor(
        [app_key: app_key, endpoint: "http://127.0.0.1:#{port}", on_error: on_error] ++
          export_filter(filter)
      )

    name = ~c"appcues-conformance-#{System.unique_integer([:positive])}"
    {:ok, _pid, config} = Tracing.start_link(Map.merge(config, %{name: name}))
    TestTee.register([{Tracing, config}])
    sink
  end

  defp export_filter(nil), do: []

  defp export_filter("only_turns") do
    [
      should_export_span: fn %{attributes: attributes} ->
        Map.has_key?(attributes, "session.id") and
          Map.has_key?(attributes, "gen_ai.operation.name")
      end
    ]
  end

  defp export_filter("throws"), do: [should_export_span: fn _span -> raise "export filter" end]
  defp export_filter(other), do: flunk("unknown export_filter: #{inspect(other)}")

  defp accept(listen, sink) do
    {:ok, socket} = :gen_tcp.accept(listen)
    receive_exports(socket, sink, "")
    accept(listen, sink)
  end

  defp receive_exports(socket, sink, buffer) do
    with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000) do
      buffer = buffer <> data

      with [head, body] <- String.split(buffer, "\r\n\r\n", parts: 2),
           [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
           length = String.to_integer(length),
           true <- byte_size(body) >= length do
        request =
          body
          |> binary_part(0, length)
          |> :zlib.gunzip()
          |> :opentelemetry_exporter_trace_service_pb.decode_msg(:export_trace_service_request)

        ids = for rs <- request.resource_spans, ss <- rs.scope_spans, s <- ss.spans, do: s.span_id
        # Counted, so a span exported twice is listed twice.
        Elixir.Agent.update(sink, fn counts ->
          Enum.reduce(ids, counts, &Map.update(&2, &1, 1, fn n -> n + 1 end))
        end)

        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")
        receive_exports(socket, sink, "")
      else
        _partial -> receive_exports(socket, sink, buffer)
      end
    end
  end

  # The names of the spans the processor exported, in the order they ended.
  defp exported(sink, spans) do
    counts = Elixir.Agent.get(sink, & &1)

    for span <- spans,
        _occurrence <- 1..Map.get(counts, Base.decode16!(span["span_id"], case: :lower), 0)//1,
        do: span["name"]
  end

  # The `on_error` calls so far, in order, as `{endpoint, status}`.
  defp errors do
    receive do
      {:on_error, endpoint, status} -> [%{"endpoint" => endpoint, "status" => status} | errors()]
    after
      0 -> []
    end
  end

  # The SDK's own scope is written `<sdk>`; any other is kept, and fails the comparison.
  defp scope("appcues_agent"), do: "<sdk>"
  defp scope(scope), do: scope

  defp answer(script, call) do
    endpoint = endpoint(call.url)

    response =
      Elixir.Agent.get_and_update(script, fn scripts ->
        case scripts[endpoint] do
          [next | rest] -> {next, Map.put(scripts, endpoint, rest)}
          [] -> {@default_responses[endpoint], scripts}
          nil -> {%{"status" => 404, "body" => %{"message" => "unknown path"}}, scripts}
        end
      end)

    case response do
      %{"timeout" => true} -> {:error, :timeout}
      %{"connection_error" => true} -> {:error, :econnrefused}
      %{"status" => status, "raw" => raw} -> {:ok, %{status: status, body: raw}}
      %{"status" => status, "body" => body} -> {:ok, %{status: status, body: body}}
    end
  end

  # nil for a path no endpoint answers, which fails the case.
  defp endpoint(url), do: @paths[String.replace_prefix(url, @host, "")]

  defp request(call) do
    %{
      "endpoint" => endpoint(call.url),
      "path" => String.replace_prefix(call.url, @host, ""),
      "headers" =>
        Map.new(call.header_list, fn {name, value} -> {String.downcase(name), value} end),
      "body" => call.body |> JSON.encode!() |> JSON.decode!()
    }
  end

  defp run_steps([]), do: :ok

  # The steps after a `with_turn` whose `turn` is its name run inside the turn's function.
  defp run_steps([%{"call" => "with_turn", "as" => name} = step | rest]) do
    {inner, rest} = Enum.split_while(rest, &(&1["turn"] == name))
    push(nil)
    opts = [input: step["input"], metadata: step["metadata"]]

    try do
      Agent.with_turn(runner().session, [client: runner().client] ++ opts, fn turn ->
        put_named(name, turn)
        Enum.each(inner, &push(step(&1["call"], &1)))
      end)
    rescue
      TurnError -> push(nil)
    end

    run_steps(rest)
  end

  defp run_steps([step | rest]) do
    push(step(step["call"], step))
    run_steps(rest)
  end

  defp runner, do: Process.get(:runner)
  defp update(fun), do: Process.put(:runner, fun.(runner()))
  defp push(result), do: update(&%{&1 | results: [result | &1.results]})
  defp put_named(name, value), do: update(&%{&1 | named: Map.put(&1.named, name, value)})
  defp named(name), do: runner().named[name]
  defp put_session(session), do: update(&%{&1 | session: session})

  defp client_opt, do: [client: runner().client]

  # Writes go in the background; waiting after each keeps the requests in call
  # order, as the JS runner records them.
  defp written(:ok), do: Agent.flush()

  defp step("session", step) do
    # Bound to the case's client, so a bad id is reported through its `on_error`.
    put_session(
      Agent.session(step["user_id"],
        session_id: step["session_id"],
        group_id: step["group_id"],
        client: runner().client
      )
    )

    nil
  end

  defp step("identify", step) do
    written(Agent.identify(step["user_id"], step["properties"] || %{}, client_opt()))
    nil
  end

  defp step("group", step) do
    written(
      Agent.group(step["user_id"], step["group_id"], step["properties"] || %{}, client_opt())
    )

    nil
  end

  defp step("track", step) do
    written(Agent.track(runner().session, step["name"], step["properties"] || %{}, client_opt()))
    nil
  end

  defp step("client_track", step) do
    written(
      Agent.track(
        step["user_id"],
        step["name"],
        step["properties"] || %{},
        [group_id: step["group_id"]] ++ client_opt()
      )
    )

    nil
  end

  defp step("score", step) do
    # An id key only when the step has it: an absent id scores the session, a null one is bad.
    ids =
      for key <- ["trace_id", "span_id"],
          Map.has_key?(step, key),
          do: {String.to_atom(key), step[key]}

    written(
      Agent.score(
        runner().session,
        step["name"],
        ids ++
          [
            value: step["value"],
            label: step["label"],
            data_type: step["data_type"] && String.to_existing_atom(step["data_type"]),
            source: step["source"],
            scorer: step["scorer"],
            comment: step["comment"],
            retract: step["retract"]
          ] ++ client_opt()
      )
    )

    nil
  end

  defp step("context", step) do
    context =
      Agent.context(runner().session,
        url: step["url"],
        properties: step["properties"],
        traceparent: step["traceparent"],
        client: runner().client
      )

    %{
      "immediate" => Enum.map(context.immediate, &%{"id" => &1.id, "body" => &1.body}),
      "conditional" =>
        Enum.map(context.conditional, &%{"id" => &1.id, "condition" => &1.condition}),
      "text" => context.text,
      "trace_id" => context.trace_id
    }
  end

  defp step("handle_tool_call", step) do
    {status, text} =
      Agent.handle_tool_call(runner().session, step["arguments"],
        attributes: step["attributes"],
        traceparent: step["traceparent"],
        client: runner().client
      )

    %{"text" => text, "is_error" => status == :error}
  end

  defp step("record", step) do
    Agent.record(named(step["turn"]),
      input: step["input"],
      output: step["output"],
      model: step["model"],
      provider: step["provider"],
      usage: usage(step),
      cost: step["cost"],
      tools: step["tools"],
      metadata: step["metadata"]
    )

    nil
  end

  defp step("start_model_call", step) do
    span =
      Agent.start_model_call(named(step["turn"]),
        model: step["model"],
        provider: step["provider"],
        input: step["input"],
        metadata: step["metadata"],
        parent: named(step["parent"])
      )

    put_named(step["as"], span)
    nil
  end

  defp step("start_tool_call", step) do
    span =
      Agent.start_tool_call(named(step["turn"]), step["name"],
        call_id: step["call_id"],
        arguments: step["arguments"],
        metadata: step["metadata"],
        parent: named(step["parent"])
      )

    put_named(step["as"], span)
    nil
  end

  defp step("start_app_span", step) do
    tracer = :opentelemetry.get_tracer(:app, "", :undefined)
    attributes = %{attributes: step["attributes"] || %{}}
    put_named(step["as"], {:app, :otel_tracer.start_span(tracer, step["name"], attributes)})
    nil
  end

  defp step("end_span", step) do
    end_span(named(step["span"]), step)
    nil
  end

  defp step("fail_span", step) do
    Agent.fail_span(named(step["span"]), step["error"])
    nil
  end

  defp step("start_mcp_tool_call", step) do
    span =
      Agent.start_mcp_tool_call(runner().session, step["tool"],
        client_name: step["client_name"],
        client_version: step["client_version"],
        protocol_version: step["protocol_version"],
        arguments: step["arguments"],
        metadata: step["metadata"],
        client: runner().client
      )

    put_named(step["as"], span)
    nil
  end

  defp step("fail_turn", step), do: raise(TurnError, step["error"])

  # `provider_usage` is a provider's usage object, passed as given; `usage` is the SDK's own shape.
  defp usage(%{"provider_usage" => usage}), do: usage
  defp usage(%{"usage" => nil}), do: nil

  defp usage(%{"usage" => usage}),
    do: Enum.map(usage, fn {key, value} -> {String.to_existing_atom(key), value} end)

  defp usage(_step), do: nil

  # Expand the input macros: `$repeat`, `$keys`, `$messages`.
  defp expand(%{"$repeat" => [text, count]}), do: String.duplicate(text, count)

  defp expand(%{"$keys" => n}) do
    Map.new(0..(n - 1)//1, fn i ->
      value = n - 1 - i
      {"k" <> String.pad_leading(Integer.to_string(value), 2, "0"), value}
    end)
  end

  defp expand(%{"$messages" => [n, content]}) do
    text = expand(content)

    Enum.map(0..(n - 1)//1, fn i ->
      %{"role" => if(rem(i, 2) == 1, do: "assistant", else: "user"), "content" => "#{i}: #{text}"}
    end)
  end

  defp expand(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, expand(value)} end)
  defp expand(list) when is_list(list), do: Enum.map(list, &expand/1)
  defp expand(value), do: value

  # The ids the case gives, which stay as they are: a step's ids and traceparent, and a scripted
  # response's trace id.
  defp known_ids(steps, scripts) do
    given =
      for step <- steps,
          key <- ~w(trace_id session_id span_id call_id traceparent),
          do: step[key]

    responses =
      for {_, script} <- scripts, %{"body" => %{} = body} <- script, do: body["trace_id"]

    for id <- given ++ responses, is_binary(id), into: MapSet.new(), do: id
  end

  # Keys are walked in sorted order so generated ids get the same `<id:N>` in every language.
  # An app span ends as it is, with no attributes.
  defp end_span({:app, span_ctx}, _step), do: :otel_span.end_span(span_ctx)

  defp end_span(span, step) do
    Agent.end_span(span,
      result: step["result"],
      output: step["output"],
      usage: usage(step),
      cost: step["cost"],
      metadata: step["metadata"]
    )
  end

  defp normalize(value, known) do
    Process.put(:symbols, %{})
    Process.put(:request_ids, %{})
    walk(value, nil, known)
  end

  defp walk(value, key, _known) when is_map_key(@volatile, key) and not is_nil(value),
    do: @volatile[key]

  # A write's `timestamp` is integer Unix milliseconds; any other value is kept, and fails.
  defp walk(value, "timestamp", _known)
       when is_integer(value) and value > 1.0e12 and value < 1.0e14,
       do: "<time>"

  defp walk(value, key, known) when key in @id_keys and is_binary(value), do: symbol(value, known)

  # Any other value is kept, and fails.
  defp walk(value, "request_id", _known) when is_binary(value) do
    if value =~ @request_id do
      ids = Process.get(:request_ids)
      ids = Map.put_new(ids, value, "<request_id:#{map_size(ids) + 1}>")
      Process.put(:request_ids, ids)
      ids[value]
    else
      value
    end
  end

  # The trace and span ids inside a traceparent the SDK makes are ids; its flags come from each
  # language's OpenTelemetry SDK.
  defp walk(value, "traceparent", known) when is_binary(value) do
    if MapSet.member?(known, value), do: value, else: sdk_traceparent(value, known)
  end

  defp walk(list, _key, known) when is_list(list), do: Enum.map(list, &walk(&1, nil, known))

  defp walk(map, _key, known) when is_map(map) do
    map |> Map.keys() |> Enum.sort() |> Map.new(&{&1, walk(map[&1], &1, known)})
  end

  # A tool request's string arguments are sent as the model gave them.
  defp walk(text, "arguments", _known) when is_binary(text), do: text

  defp walk(text, _key, known) when is_binary(text) do
    decoded =
      if String.starts_with?(text, ["{", "["]) do
        case JSON.decode(text) do
          {:ok, json} -> %{"$json" => walk(json, nil, known)}
          {:error, _} -> nil
        end
      end

    cond do
      decoded ->
        decoded

      byte_size(text) > @long_bytes ->
        %{
          "$bytes" => byte_size(text),
          "$sha256" => :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)
        }

      true ->
        text
    end
  end

  defp walk(value, _key, _known), do: value

  defp sdk_traceparent(value, known) do
    [version, trace_id, span_id, _flags] = String.split(value, "-")
    Enum.join([version, symbol(trace_id, known), symbol(span_id, known), "<flags>"], "-")
  end

  defp symbol(value, known) do
    if MapSet.member?(known, value) do
      value
    else
      symbols = Process.get(:symbols)

      case symbols do
        %{^value => symbol} ->
          symbol

        _ ->
          symbol = "<id:#{map_size(symbols) + 1}>"
          Process.put(:symbols, Map.put(symbols, value, symbol))
          symbol
      end
    end
  end

  # The path of the first difference, telling booleans from numbers. nil when equal.
  defp first_difference(actual, expected, path) when is_boolean(actual) or is_boolean(expected),
    do: if(actual === expected, do: nil, else: Enum.reverse(path))

  defp first_difference(actual, expected, path) when is_number(actual) and is_number(expected),
    do: if(actual == expected, do: nil, else: Enum.reverse(path))

  defp first_difference(actual, expected, path) when is_map(actual) and is_map(expected) do
    (Map.keys(actual) ++ Map.keys(expected))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.find_value(fn key ->
      if Map.has_key?(actual, key) and Map.has_key?(expected, key),
        do: first_difference(actual[key], expected[key], [key | path]),
        else: Enum.reverse([key | path])
    end)
  end

  defp first_difference(actual, expected, path) when is_list(actual) and is_list(expected) do
    found =
      actual
      |> Enum.zip(expected)
      |> Enum.with_index()
      |> Enum.find_value(fn {{a, e}, index} -> first_difference(a, e, [index | path]) end)

    cond do
      found -> found
      length(actual) == length(expected) -> nil
      true -> Enum.reverse(["length #{length(actual)} != #{length(expected)}" | path])
    end
  end

  defp first_difference(actual, expected, path),
    do: if(actual == expected, do: nil, else: Enum.reverse(path))

  defp at(value, []), do: value

  defp at(list, [index | rest]) when is_list(list) and is_integer(index),
    do: list |> Enum.at(index) |> at(rest)

  defp at(map, [key | rest]) when is_map(map), do: map |> Map.get(key, "<missing>") |> at(rest)
  defp at(_value, _path), do: "<missing>"
end
