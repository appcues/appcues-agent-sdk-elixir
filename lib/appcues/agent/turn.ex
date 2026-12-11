defmodule Appcues.Agent.Turn do
  @moduledoc """
  One chat turn: the `invoke_agent` span `Appcues.Agent.with_turn/3` or
  `Appcues.Agent.start_turn/2` starts.

  `trace_id` (32 hex characters) and `span_id` (16) are the span's own ids, for
  `Appcues.Agent.score/3`, and `traceparent` the span as a W3C traceparent with its real flags,
  for `:traceparent` options where the turn isn't the active span, such as in another process;
  each is `nil` when the span isn't recording (no tracer provider). Model calls, tool calls and
  framework spans started inside the turn are its children.

  `trace_id`, `span_id` and `traceparent` are the public fields, to read. The other fields are
  private and may change.
  """

  alias Appcues.Agent.Session

  @enforce_keys [:span_ctx, :trace_id, :span_id, :session]
  defstruct [:span_ctx, :trace_id, :span_id, :session, :traceparent, :app_id, :on_error]

  @type t :: %__MODULE__{
          span_ctx: :opentelemetry.span_ctx(),
          trace_id: String.t() | nil,
          span_id: String.t() | nil,
          traceparent: String.t() | nil,
          session: Session.t(),
          app_id: String.t() | nil,
          on_error: (map() -> term()) | nil
        }
end
