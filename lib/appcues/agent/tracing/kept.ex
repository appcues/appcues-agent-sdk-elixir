defmodule Appcues.Agent.Tracing.Kept do
  @moduledoc false
  # The spans each Appcues processor kept at `on_start`, by `{processor name, span id}`, until its
  # `on_end` takes them. A span that never ends (the OpenTelemetry sweeper drops it, or its
  # process dies) would stay, so entries older than the sweeper's span TTL are deleted.
  #
  # It also watches each recording turn's process: a process killed mid-turn (Cowboy shuts the
  # request process down when the client disconnects) never runs the turn's `after`, so the turn
  # span is ended here instead, with its status left unset, and its spans still reach Appcues.

  use GenServer

  @table __MODULE__
  # `:opentelemetry`'s default `sweeper` `span_ttl`.
  @span_ttl :timer.minutes(30)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # Keep the span for the processor. The first one starts the sweeps: nothing runs until then.
  def put(processor, span_id) do
    :ets.insert(@table, {{processor, span_id}, System.monotonic_time(:millisecond)})
    arm()
  rescue
    # The SDK isn't started, so nothing is kept.
    ArgumentError -> false
  end

  # Whether the processor kept the span, forgetting it.
  def take(processor, span_id) do
    :ets.take(@table, {processor, span_id}) != []
  rescue
    ArgumentError -> false
  end

  # Delete the entries kept for longer than the span TTL, as of `now` (ms, monotonic).
  def sweep(now \\ System.monotonic_time(:millisecond)) do
    case span_ttl() do
      :infinity -> 0
      ttl -> :ets.select_delete(@table, [{{:_, :"$1"}, [{:<, :"$1", now - ttl}], [true]}])
    end
  end

  # The spans kept, not counting the mark that the sweeps started.
  def size, do: :ets.select_count(@table, [{{{:_, :_}, :_}, [], [true]}])

  # Start the sweeps, once: the mark's atom time is never older than a TTL, so no sweep takes it.
  defp arm do
    if :ets.insert_new(@table, {:armed, :armed}), do: send(__MODULE__, :sweep)
    true
  end

  # End the turn's span if the calling process exits before `unwatch/1`. Casts, so a turn never
  # waits on this process, and the order of one process's casts keeps watch before unwatch.
  def watch(span_ctx), do: GenServer.cast(__MODULE__, {:watch, self(), span_ctx})

  def unwatch(span_ctx), do: GenServer.cast(__MODULE__, {:unwatch, self(), span_ctx})

  # How many turns are running in processes other than `pid`: 0 when the SDK isn't started.
  def running(pid) do
    GenServer.call(__MODULE__, {:running, pid})
  catch
    :exit, _reason -> 0
  end

  # How long OpenTelemetry's sweeper lets a span run, read as it reads it: the
  # `OTEL_SPAN_SWEEPER_SPAN_TTL` variable (a number of ms or `infinity`) over the `sweeper`
  # setting, and its default for a value it can't read.
  def span_ttl do
    case System.get_env("OTEL_SPAN_SWEEPER_SPAN_TTL") do
      nil ->
        case Application.get_env(:opentelemetry, :sweeper, %{}) do
          %{span_ttl: ttl} when is_integer(ttl) or ttl == :infinity -> ttl
          _ -> @span_ttl
        end

      value ->
        case Integer.parse(value) do
          {ttl, ""} -> ttl
          _ when value == "infinity" -> :infinity
          _ -> @span_ttl
        end
    end
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    # Watched turns: monitor ref => span, and `{pid, span id}` => monitor ref.
    {:ok, %{spans: %{}, refs: %{}}}
  end

  @impl true
  def handle_cast({:watch, pid, span_ctx}, state) do
    ref = Process.monitor(pid)

    {:noreply,
     %{
       spans: Map.put(state.spans, ref, span_ctx),
       refs: Map.put(state.refs, {pid, :otel_span.span_id(span_ctx)}, ref)
     }}
  end

  def handle_cast({:unwatch, pid, span_ctx}, state) do
    case Map.pop(state.refs, {pid, :otel_span.span_id(span_ctx)}) do
      {nil, _refs} ->
        {:noreply, state}

      {ref, refs} ->
        Process.demonitor(ref, [:flush])
        {:noreply, %{spans: Map.delete(state.spans, ref), refs: refs}}
    end
  end

  @impl true
  def handle_call({:running, pid}, _from, state),
    do: {:reply, Enum.count(state.refs, fn {{owner, _span_id}, _ref} -> owner != pid end), state}

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.pop(state.spans, ref) do
      {nil, _spans} ->
        {:noreply, state}

      {span_ctx, spans} ->
        end_span(span_ctx)
        refs = Map.delete(state.refs, {pid, :otel_span.span_id(span_ctx)})
        {:noreply, %{spans: spans, refs: refs}}
    end
  end

  def handle_info(:sweep, state) do
    sweep()
    {:noreply, schedule(state)}
  end

  # The processors' `on_end` runs here; one that raises must not take the table down with it.
  defp end_span(span_ctx) do
    :otel_span.end_span(span_ctx)
  catch
    _kind, _reason -> :ok
  end

  defp schedule(state) do
    case span_ttl() do
      :infinity -> :ok
      ttl -> Process.send_after(self(), :sweep, sweep_interval(ttl))
    end

    state
  end

  # At least a second apart, so a TTL of 0 or less doesn't sweep without pause; at most a minute.
  def sweep_interval(ttl), do: ttl |> max(1_000) |> min(:timer.minutes(1))
end
