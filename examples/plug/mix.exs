defmodule Web.MixProject do
  use Mix.Project

  def project do
    [
      app: :web,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger], mod: {Web.Application, []}]

  defp deps do
    [
      {:appcues_agent, path: "../.."},
      # The SDK's span processor needs these two.
      {:opentelemetry, "~> 1.7.0"},
      {:opentelemetry_exporter, "~> 1.10.0 or ~> 1.11.0"},
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:req, "~> 0.5"},
      # Stands in for Appcues and OpenAI when their keys aren't set. Not needed in your app.
      {:stub, path: "../stub"}
    ]
  end
end
