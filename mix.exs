defmodule Appcues.Agent.MixProject do
  use Mix.Project

  @source_url "https://github.com/appcues/appcues-agent-sdk-elixir"

  def project do
    [
      app: :appcues_agent,
      version: "0.0.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      deps: deps(),
      description: "Appcues agent SDK for customer chat agents",
      source_url: @source_url,
      homepage_url: @source_url,
      docs: [main: "readme", extras: ["README.md", "CHANGELOG.md"]],
      dialyzer: dialyzer(),
      package: [
        name: "appcues_agent",
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url, "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"},
        files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
      ]
    ]
  end

  # `opentelemetry` and `opentelemetry_exporter` are for `Appcues.Agent.Tracing`: an app that
  # exports its traces to Appcues adds them itself. Req is the transport, with no retry and no
  # redirect. Req takes any 0.x from 0.5, not 1.0; the OpenTelemetry packages any 1.x from theirs.
  # Each floor is the oldest version CI runs: CI also runs the newest.
  # `DEPS_FLOOR=1` pins the floors, for that CI job.
  defp deps do
    [
      {:req, floor("~> 0.5", "== 0.5.0")},
      # Mint verifies TLS against the OS's CA store by default from 1.6.1; before, CAStore's.
      {:mint, floor(">= 1.6.1", "== 1.6.1")},
      {:opentelemetry_api, floor("~> 1.4", "== 1.4.0")},
      {:opentelemetry, floor("~> 1.5", "== 1.5.0"), optional: true},
      {:opentelemetry_exporter, floor("~> 1.8", "== 1.8.0"), optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:junit_formatter, "~> 3.4", only: :test}
    ]
  end

  defp floor(range, floor), do: if(System.get_env("DEPS_FLOOR") == "1", do: floor, else: range)

  defp dialyzer do
    [
      plt_add_apps: [:mix, :eex, :ex_unit],
      plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
      ignore_warnings: ".dialyzer_ignore.exs",
      flags: [
        :error_handling,
        :no_opaque,
        :unknown,
        :no_return
      ]
    ]
  end

  def application do
    [
      mod: {Appcues.Agent.Application, []},
      extra_applications: [:logger, :ssl, :crypto]
    ]
  end
end
