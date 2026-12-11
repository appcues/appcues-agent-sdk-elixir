import Config

# Listen: Appcues, read by every Agent call and by the span processor.
config :appcues_agent, app_key: System.get_env("APPCUES_APP_KEY")

# Listen: traces to Appcues. OpenTelemetry reads its processors once, when it starts with the
# app, so the processor has to be config, not code.
config :opentelemetry, processors: [Appcues.Agent.Tracing.processor()]

config :chat,
  anthropic: [url: "https://api.anthropic.com/v1", api_key: System.get_env("ANTHROPIC_API_KEY")]

# A service with no key is replaced by the local stub (../stub), so the example runs as-is.
config :appcues_agent, Stub.appcues()

if System.get_env("ANTHROPIC_API_KEY") in [nil, ""],
  do: config(:chat, anthropic: Stub.model(:anthropic))

config :stub, model: {"Anthropic", "ANTHROPIC_API_KEY"}
config :logger, level: :warning
