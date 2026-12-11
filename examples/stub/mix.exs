defmodule Stub.MixProject do
  use Mix.Project

  def project do
    [
      app: :stub,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [
        {:bandit, "~> 1.6"},
        {:plug, "~> 1.16"},
        # For its OTLP decoder, to read the spans it receives.
        {:opentelemetry_exporter, "~> 1.8", runtime: false}
      ]
    ]
  end

  def application, do: [mod: {Stub.Application, []}, extra_applications: [:logger]]
end
