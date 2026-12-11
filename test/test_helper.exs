defmodule Appcues.TestSpans do
  @moduledoc """
  Every span the SDK ends, from `:otel_exporter_pid` (config/config.exs), as a plain map. Tests
  that read spans run with `async: false`, after the async ones, and `reset/0` first.
  """

  require Record

  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  Record.defrecordp(
    :scope,
    :instrumentation_scope,
    Record.extract(:instrumentation_scope,
      from_lib: "opentelemetry_api/include/opentelemetry.hrl"
    )
  )

  Record.defrecordp(
    :status,
    Record.extract(:status, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
  )

  # A process registered as `:appcues_test_spans`, the name `:otel_exporter_pid` sends
  # `{:span, record}` to, holding the records.
  def start do
    pid = spawn(fn -> collect([]) end)
    Process.register(pid, :appcues_test_spans)
  end

  defp collect(records) do
    receive do
      {:span, record} -> collect([record | records])
      :reset -> collect([])
      {:records, from} -> send(from, {:records, Enum.reverse(records)}) && collect(records)
    end
  end

  def reset, do: send(:appcues_test_spans, :reset)

  # The raw records, in the order they ended.
  def records do
    send(:appcues_test_spans, {:records, self()})
    receive do: ({:records, records} -> records)
  end

  # The spans in the order they ended, as the conformance cases record them.
  def take, do: Enum.map(records(), &to_map/1)

  def to_map(record) do
    {:status, code, message} =
      case span(record, :status) do
        :undefined -> {:status, :unset, ""}
        status -> status
      end

    %{
      "name" => span(record, :name),
      "kind" => record |> span(:kind) |> Atom.to_string() |> String.upcase(),
      "scope" =>
        case span(record, :instrumentation_scope) do
          :undefined -> ""
          scope -> scope |> scope(:name) |> to_string()
        end,
      "trace_id" => hex(span(record, :trace_id), 32),
      "span_id" => hex(span(record, :span_id), 16),
      "parent_span_id" =>
        case span(record, :parent_span_id) do
          :undefined -> nil
          id -> hex(id, 16)
        end,
      "status" =>
        if(message in ["", :undefined],
          do: %{"code" => code |> Atom.to_string() |> String.upcase()},
          else: %{"code" => code |> Atom.to_string() |> String.upcase(), "message" => message}
        ),
      "attributes" => record |> span(:attributes) |> :otel_attributes.map()
    }
  end

  # The position of a span record's instrumentation scope, the key of a processor's table.
  def scope_keypos do
    fields = Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
    Enum.find_index(fields, &(elem(&1, 0) == :instrumentation_scope)) + 2
  end

  # The record's instrumentation scope name and version.
  def scope_of(record) do
    scope = span(record, :instrumentation_scope)
    {scope(scope, :name) |> to_string(), scope(scope, :version)}
  end

  defp hex(id, size),
    do: id |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(size, "0")
end

defmodule Appcues.TestWrites do
  @moduledoc """
  Writes go in the background, so one a test doesn't flush can outlive it: its stub http dies
  with the test, and the failure is logged in whatever test runs next, inside its `capture_log`.
  `drain_on_exit/1`, as a `setup`, waits after every test until no write is queued or running.
  """

  def drain_on_exit(_context \\ %{}) do
    ExUnit.Callbacks.on_exit(fn ->
      Appcues.Agent.Writes.await(System.monotonic_time(:millisecond) + 20_000)
    end)
  end
end

defmodule Appcues.TestHTTP do
  @moduledoc """
  An `http` module for the SDK that records each request and answers with the test's handler.
  The SDK may call it from its own processes, so the test is found through `$callers`.
  """

  def start(handler \\ fn _call -> {:ok, %{status: 200, body: %{}}} end) do
    {:ok, agent} = Elixir.Agent.start_link(fn -> %{calls: [], handler: handler} end)
    :ets.insert(__MODULE__, {self(), agent})
    :ok
  end

  def calls, do: Elixir.Agent.get(agent(), &Enum.reverse(&1.calls))

  def calls(suffix), do: Enum.filter(calls(), &String.ends_with?(&1.url, suffix))

  def post(url, headers, body, opts) do
    agent = agent()
    call = %{url: url, headers: Map.new(headers), header_list: headers, body: body, opts: opts}
    handler = Elixir.Agent.get_and_update(agent, &{&1.handler, %{&1 | calls: [call | &1.calls]}})
    handler.(call)
  end

  defp agent, do: :ets.lookup_element(__MODULE__, owner(), 2)

  # The test process: this one, or the one that started the SDK process this runs in.
  def owner, do: List.last([self() | Process.get(:"$callers", [])])
end

:ets.new(Appcues.TestHTTP, [:named_table, :public, :set])
Appcues.TestSpans.start()

# With `DEPS_FLOOR=1`, mix.exs pins the floors rather than the published ranges, so the check
# that the README shows those ranges only runs without it.
ExUnit.start(exclude: if(System.get_env("DEPS_FLOOR") == "1", do: [:published_ranges], else: []))
