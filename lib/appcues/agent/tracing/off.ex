defmodule Appcues.Agent.Tracing.Off do
  @moduledoc false
  # The span processor of a client without a usable key: it starts nothing and keeps nothing.
  # `on_end` answers `true`, as the tracer stops calling the processors after one that doesn't.

  def on_start(_ctx, span, _config), do: span
  def on_end(_span, _config), do: true
  def force_flush(_config), do: :ok
end
