defmodule Appcues.Agent.Session do
  @moduledoc """
  One user's conversation, from `Appcues.Agent.session/2`: `user_id`, `session_id` and
  `group_id`, and the `client` it was bound to, if any. Without a client it holds only those
  ids, so it is safe to store or cache; a bound client holds its app key, so don't store that one.

  A session made from a bad user or session id is disabled: its calls send nothing, as with a
  disabled client (see `Appcues.Agent.session/2`).
  """

  @enforce_keys [:user_id, :session_id]
  defstruct [:user_id, :session_id, :group_id, :client, disabled: false]

  @type t :: %__MODULE__{
          user_id: String.t() | nil,
          session_id: String.t() | nil,
          group_id: String.t() | nil,
          client: Appcues.Agent.Client.t() | {atom(), atom()} | nil,
          disabled: boolean()
        }
end
