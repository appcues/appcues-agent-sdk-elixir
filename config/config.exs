import Config

# Tests read the spans the SDK ends from `:otel_exporter_pid`, which sends each one to the
# process registered as `:appcues_test_spans` (see test/test_helper.exs). `Appcues.TestTee`
# passes every span to the Appcues processors a test registers (test/support/test_tee.ex).
if config_env() == :test do
  config :opentelemetry,
    # The tee first: the tracer stops calling processors after one whose `on_end` doesn't return
    # `true`, and the simple processor's returns `ok`.
    processors: [
      {Appcues.TestTee, %{}},
      {:otel_simple_processor, %{exporter: {:otel_exporter_pid, :appcues_test_spans}}}
    ]
end
