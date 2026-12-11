# OpenTelemetry's `otel_batch_processor` specs `start_link/1` with a closed Erlang map type
# (`#{name := ...}`), which no real processor config, with its other keys, satisfies. OpenTelemetry passes the same full maps itself.
# Matched by message, not line, so an edit to tracing.ex doesn't unpin it.
[
  ~r/tracing\.ex:\d+:\d+:call The function call start_link will not succeed/
]
