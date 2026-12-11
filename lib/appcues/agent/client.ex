defmodule Appcues.Agent.Client do
  @moduledoc """
  A client for one agent app, from `Appcues.Agent.init/1`, to pass as `client:` where you don't
  use `config :appcues_agent`. Read `app_id` (`nil` when disabled) and `enabled`; the other
  fields are internal and may change.
  """

  # The key never goes into a log.
  @derive {Inspect, except: [:app_key]}
  @enforce_keys [:app_key, :app_id, :host, :http, :timeout]
  defstruct [:app_key, :app_id, :host, :http, :timeout, :on_error, enabled: true]

  @type t :: %__MODULE__{
          app_key: String.t() | nil,
          app_id: String.t() | nil,
          enabled: boolean(),
          host: String.t(),
          http: module(),
          timeout: pos_integer(),
          on_error: (Appcues.Agent.failure() -> any()) | nil
        }
end
