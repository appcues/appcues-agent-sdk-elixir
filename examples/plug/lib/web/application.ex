defmodule Web.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The conversations, in memory for the example. Your app keeps them in its database, and
    # its lock in the database or a per-conversation process.
    :ets.new(:conversations, [:named_table, :public])
    # The conversations answering now, one turn at a time each.
    :ets.new(:turns, [:named_table, :public])

    port = Application.fetch_env!(:web, :port)
    IO.puts("Listening on http://localhost:#{port}")

    Supervisor.start_link([{Bandit, plug: Web.Router, port: port}],
      strategy: :one_for_one,
      name: Web.Supervisor
    )
  end

  # Listen: spans and scores are sent in the background: send what's left before the app stops.
  @impl true
  def prep_stop(state) do
    Appcues.Agent.shutdown()
    state
  end
end
