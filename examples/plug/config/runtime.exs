import Config

# Listen: Appcues, read by every Agent call and by the span processor.
config :appcues_agent, app_key: System.get_env("APPCUES_APP_KEY")

# Listen: traces to Appcues. OpenTelemetry reads its processors once, when it starts with the
# app, so the processor has to be config, not code.
config :opentelemetry, processors: [Appcues.Agent.Tracing.processor()]

# A blank PORT, as .env.example has it, means the default.
port =
  if System.get_env("PORT") in [nil, ""],
    do: 4000,
    else: String.to_integer(System.get_env("PORT"))

config :web,
  port: port,
  openai: [url: "https://api.openai.com/v1", api_key: System.get_env("OPENAI_API_KEY")]

# A service with no key is replaced by the local stub (../stub), so the example runs as-is.
config :appcues_agent, Stub.appcues()
if System.get_env("OPENAI_API_KEY") in [nil, ""], do: config(:web, openai: Stub.model(:openai))

config :stub, model: {"OpenAI", "OPENAI_API_KEY"}
config :logger, level: :warning
