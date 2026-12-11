defmodule Chat.MixProject do
  use Mix.Project

  def project do
    [
      app: :chat,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: deps(),
      aliases: [chat: "run -e Chat.main()"]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:appcues_agent, path: "../.."},
      # The SDK's span processor needs these two.
      {:opentelemetry, "~> 1.7.0"},
      {:opentelemetry_exporter, "~> 1.10.0 or ~> 1.11.0"},
      {:req, "~> 0.5"},
      # Stands in for Appcues and Anthropic when their keys aren't set. Not needed in your app.
      {:stub, path: "../stub"}
    ]
  end
end
