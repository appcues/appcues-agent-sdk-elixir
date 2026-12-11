defmodule Appcues.TestTee do
  @moduledoc """
  A span processor in the test tracer provider (config/config.exs) that passes the tracer's calls
  on to the processors a test registers, as the provider calls each processor it holds: every
  span's `on_start` with its context, then its `on_end`. `on_end` results are sent to the test.
  """

  @key {__MODULE__, :processors}

  # Pass every span to `processors` (`{module, config}`) until the test exits.
  def register(processors) do
    :persistent_term.put(@key, {self(), processors})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(@key) end)
  end

  def on_start(ctx, span, _config) do
    Enum.reduce(processors(), span, fn {module, config}, span ->
      module.on_start(ctx, span, config)
    end)
  end

  def on_end(span, _config) do
    for {module, config} <- processors(), do: module.on_end(span, config)
    true
  end

  def force_flush(_config) do
    for {module, config} <- processors(), do: module.force_flush(config)
    :ok
  end

  defp processors do
    case :persistent_term.get(@key, nil) do
      {_test, processors} -> processors
      nil -> []
    end
  end
end
