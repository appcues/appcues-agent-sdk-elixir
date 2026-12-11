defmodule Appcues.Agent.Writes do
  @moduledoc false
  # The writes (identify, group, track, score): a queue of at most 1000 drained by 4 workers,
  # so writes hold at most 4 connections and a slow Appcues never takes the pool from context or
  # tool calls, or grows processes without bound. A write past a full queue is dropped, and the caller reports it.

  use GenServer

  @max_queued 1000
  @workers 4

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc false
  def max_queued, do: @max_queued

  # Queue `job`, a function run by a worker: `:ok`, or `{:error, :queue_full}` when 1000
  # writes already wait, or `{:error, :not_started}`. `tag` names the write, for `unsent/0`.
  @spec submit((-> term()), term()) :: :ok | {:error, :queue_full | :not_started}
  def submit(job, tag \\ nil) do
    # The worker runs for the caller, as a Task it started would: `$callers` leads back to it.
    callers = [self() | Process.get(:"$callers", [])]

    job = fn ->
      Process.put(:"$callers", callers)
      job.()
    end

    GenServer.call(__MODULE__, {:submit, {job, tag}})
  catch
    :exit, _ -> {:error, :not_started}
  end

  # Wait until no write is queued or running: `:ok`, or `:timeout` at `deadline` (monotonic
  # milliseconds, or `:infinity`).
  @spec await(integer() | :infinity) :: :ok | :timeout
  def await(deadline) do
    timeout =
      if deadline == :infinity,
        do: :infinity,
        else: max(deadline - System.monotonic_time(:millisecond), 0)

    GenServer.call(__MODULE__, :idle, timeout)
  catch
    :exit, {:timeout, _} -> :timeout
    :exit, _ -> :ok
  end

  # The tags of the writes still queued or running.
  @spec unsent() :: [term()]
  def unsent do
    GenServer.call(__MODULE__, :unsent)
  catch
    :exit, _ -> []
  end

  @impl true
  def init(:ok), do: {:ok, %{queue: :queue.new(), queued: 0, running: %{}, idle: []}}

  @impl true
  def handle_call({:submit, job}, _from, state) do
    cond do
      map_size(state.running) < @workers ->
        {:reply, :ok, run(job, state)}

      state.queued >= @max_queued ->
        {:reply, {:error, :queue_full}, state}

      true ->
        {:reply, :ok, %{state | queue: :queue.in(job, state.queue), queued: state.queued + 1}}
    end
  end

  def handle_call(:unsent, _from, state) do
    queued = for {_job, tag} <- :queue.to_list(state.queue), do: tag
    {:reply, Map.values(state.running) ++ queued, state}
  end

  def handle_call(:idle, from, state) do
    if idle?(state),
      do: {:reply, :ok, state},
      else: {:noreply, %{state | idle: [from | state.idle]}}
  end

  @impl true
  # A worker's result, or its exit.
  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(ref, state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state), do: {:noreply, done(ref, state)}

  defp run({job, tag}, state) do
    %Task{ref: ref} = Task.Supervisor.async_nolink(Appcues.Agent.TaskSupervisor, job)
    %{state | running: Map.put(state.running, ref, tag)}
  end

  defp done(ref, state) do
    state = %{state | running: Map.delete(state.running, ref)}

    state =
      case :queue.out(state.queue) do
        {{:value, job}, queue} -> run(job, %{state | queue: queue, queued: state.queued - 1})
        {:empty, _queue} -> state
      end

    if idle?(state) do
      Enum.each(state.idle, &GenServer.reply(&1, :ok))
      %{state | idle: []}
    else
      state
    end
  end

  defp idle?(state), do: state.queued == 0 and map_size(state.running) == 0
end
