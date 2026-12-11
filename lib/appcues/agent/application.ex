defmodule Appcues.Agent.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # Idle until the app uses the SDK: nothing is read or checked here, and no timer starts.
    # Bounds the agent calls and runs the writes, which `Writes` queues. `Kept` holds the spans
    # each Appcues processor keeps between their start and end.
    children = [
      {Task.Supervisor, name: Appcues.Agent.TaskSupervisor},
      Appcues.Agent.Writes,
      Appcues.Agent.Tracing.Kept
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Appcues.Agent.Supervisor)
  end
end
