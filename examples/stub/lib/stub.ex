defmodule Stub do
  @moduledoc """
  A local stand-in for Appcues and for the model, so the examples run with no keys.

  Each example's `config/runtime.exs` takes its Appcues settings from `appcues/0`, which points at
  the stub when `APPCUES_APP_KEY` isn't set, and `model/1` when its model's key isn't set. The server starts only when one of them is in use.
  Appcues is served under `/appcues`, beside `/openai` and `/anthropic`, as separate hosts would
  be, so a traced request shows which service it went to.
  """

  @port 4010

  @doc "The stub's base URL."
  def url, do: "http://127.0.0.1:#{@port}"

  @doc false
  def port, do: @port

  @doc "The app key the stub takes."
  def app_key, do: "stub:stub"

  @doc """
  Appcues settings beyond the example's key. With no `APPCUES_APP_KEY`, the stub's key and
  endpoint; with `STUB_APPCUES=off` as well, none: no key, so the SDK's client is disabled, as in
  an app that hasn't set one, for checking that the example still runs. With a key, none, unless
  `APPCUES_ENDPOINT` names another host to check the example against.
  """
  def appcues do
    cond do
      System.get_env("APPCUES_APP_KEY") not in [nil, ""] ->
        endpoint(System.get_env("APPCUES_ENDPOINT"))

      off?() ->
        []

      true ->
        [app_key: app_key(), endpoint: url() <> "/appcues"]
    end
  end

  defp endpoint(endpoint) when endpoint in [nil, ""], do: []
  defp endpoint(endpoint), do: [endpoint: endpoint]

  @doc false
  def off?, do: System.get_env("STUB_APPCUES") == "off"

  @doc "Model settings that point at the stub: the provider's base URL and a placeholder key."
  def model(provider) when provider in [:openai, :anthropic],
    do: [url: "#{url()}/#{provider}/v1", api_key: "stub"]
end

defmodule Stub.Application do
  @moduledoc false
  use Application

  # Prints what the example uses, and serves the stub if anything uses it.
  @impl true
  def start(_type, _args) do
    {model_name, model_key} = Application.fetch_env!(:stub, :model)
    # The conversations the stub Appcues has given items to.
    :ets.new(:stub_conversations, [:named_table, :public])
    stub_appcues? = System.get_env("APPCUES_APP_KEY") in [nil, ""]
    stub_model? = System.get_env(model_key) in [nil, ""]

    IO.puts(
      if(stub_model?,
        do: "model: stub (set #{model_key} to use #{model_name})",
        else: "model: #{model_name}"
      ) <>
        " · " <>
        cond do
          not stub_appcues? ->
            "Appcues: #{Application.get_env(:appcues_agent, :endpoint) || "Appcues"}"

          Stub.off?() ->
            "Appcues: off (no key)"

          true ->
            "Appcues: stub (set APPCUES_APP_KEY to use Appcues)"
        end
    )

    children =
      if stub_appcues? or stub_model?,
        do: [{Bandit, plug: Stub.Router, ip: :loopback, port: Stub.port(), startup_log: false}],
        else: []

    Supervisor.start_link(children, strategy: :one_for_one, name: Stub.Supervisor)
  end
end
