defmodule Appcues.Agent.Span do
  @moduledoc """
  A model call, tool call or MCP tool call: an OpenTelemetry span the SDK started.

  `Appcues.Agent.start_model_call/2`, `start_tool_call/3` and `start_mcp_tool_call/3` return
  one; `Appcues.Agent.end_span/2` or `fail_span/2` ends it. `trace_id` and `span_id` are the
  span's own hex ids, for `Appcues.Agent.score/3`, and `traceparent` the span as a W3C
  traceparent with its real flags, for `:traceparent` options; each is `nil` when the span isn't
  recording (no tracer provider). Those three are the public fields, to read; the other fields
  are private and may change.

  Text and structured values (model input and output, tool arguments and results) are sent as
  given, structured ones as JSON; Appcues handles oversized values.

  `metadata` (on a turn or a span) is a map of your own values, sent as `metadata.<key>`
  attributes so it never replaces a GenAI or status attribute. A key is cut to #{64} bytes with
  anything outside `[a-zA-Z0-9_]` replaced by `_`. A value is a string, a number or a boolean,
  sent as given; anything else is sent as its JSON text. Every key is kept; two keys that clean
  to the same one keep the value of the later one in sorted order, as in every Appcues SDK.
  """

  @max_metadata_key_bytes 64
  @scope :appcues_agent
  # The OpenTelemetry context value naming the agent app a span belongs to, so a turn's spans go
  # only to its app's processor. Never an attribute: only the Appcues processors read it.
  @app {__MODULE__, :app_id}
  # The context value marking the SDK's own requests, whose spans are never sent to Appcues.
  @suppressed {__MODULE__, :suppressed}

  require Record

  Record.defrecordp(
    :span_ctx,
    Record.extract(:span_ctx, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
  )

  @version Mix.Project.config()[:version]

  @enforce_keys [:span_ctx, :trace_id, :span_id]
  # `app_id` and `on_error` are internal: the app and hook of the client that started it.
  defstruct [:span_ctx, :trace_id, :span_id, :traceparent, :app_id, :on_error]

  @type t :: %__MODULE__{
          span_ctx: :opentelemetry.span_ctx(),
          trace_id: String.t() | nil,
          span_id: String.t() | nil,
          traceparent: String.t() | nil,
          app_id: String.t() | nil,
          on_error: (map() -> term()) | nil
        }

  # Start a span with these attributes (nil and empty values left out) in the SDK's scope, as a
  # child of `parent`, or of the active span when there is none, in a context naming `app_id`.
  @doc false
  @spec start(String.t(), :opentelemetry.span_kind(), map(), :opentelemetry.span_ctx() | nil) ::
          :opentelemetry.span_ctx()
  def start(name, kind, attrs, parent \\ nil, app_id \\ nil) do
    ctx = with_app(:otel_ctx.get_current(), app_id)
    ctx = if parent, do: :otel_tracer.set_current_span(ctx, parent), else: ctx
    tracer = :opentelemetry.get_tracer(@scope, @version, :undefined)
    :otel_tracer.start_span(ctx, tracer, name, %{kind: kind, attributes: attributes(attrs)})
  end

  # The context with `app_id` as its agent app: every span started in it belongs to that app.
  @doc false
  @spec with_app(:otel_ctx.t(), String.t() | nil) :: :otel_ctx.t()
  def with_app(ctx, nil), do: ctx
  def with_app(ctx, app_id), do: :otel_ctx.set_value(ctx, @app, app_id)

  # Run `fun` with Appcues' tracing suppressed: a span your HTTP instrumentation starts for the
  # SDK's own request (an export, a context call, a write) is never sent to Appcues, so exporting
  # can't make spans to export. Other processors still get them.
  @doc false
  @spec suppressed((-> result)) :: result when result: term()
  def suppressed(fun) do
    token = :otel_ctx.attach(:otel_ctx.set_value(:otel_ctx.get_current(), @suppressed, true))

    try do
      fun.()
    after
      :otel_ctx.detach(token)
    end
  end

  # Whether a span started in `ctx` is one of the SDK's own requests'.
  @doc false
  @spec suppressed?(:otel_ctx.t()) :: boolean()
  def suppressed?(ctx), do: :otel_ctx.get_value(ctx, @suppressed, false) == true

  # The agent app a context names, or nil.
  @doc false
  @spec app(:otel_ctx.t()) :: String.t() | nil
  def app(ctx), do: :otel_ctx.get_value(ctx, @app, nil)

  # The span, with its hex ids: nil when it isn't recording (no tracer provider), so a score
  # never names a span that wasn't sent.
  @doc false
  @spec wrap(:opentelemetry.span_ctx()) :: t()
  def wrap(span_ctx) do
    recording? = :otel_span.is_recording(span_ctx)

    %__MODULE__{
      span_ctx: span_ctx,
      trace_id: if(recording?, do: :otel_span.hex_trace_id(span_ctx)),
      span_id: if(recording?, do: :otel_span.hex_span_id(span_ctx)),
      traceparent: if(recording?, do: traceparent(span_ctx))
    }
  end

  # The span as a W3C traceparent, with its real flags.
  @doc false
  @spec traceparent(:opentelemetry.span_ctx()) :: String.t()
  def traceparent(span_ctx) do
    flags = span_ctx |> span_ctx(:trace_flags) |> Integer.to_string(16) |> String.downcase()

    "00-#{:otel_span.hex_trace_id(span_ctx)}-#{:otel_span.hex_span_id(span_ctx)}-" <>
      String.pad_leading(flags, 2, "0")
  end

  @doc false
  @spec set(:opentelemetry.span_ctx(), map()) :: :ok
  def set(span_ctx, attrs) do
    _ = :otel_span.set_attributes(span_ctx, attributes(attrs))
    :ok
  end

  # Mark the span failed with `error`: status `ERROR` with its message, and `error.type`.
  @doc false
  @spec fail(:opentelemetry.span_ctx(), term()) :: :ok
  def fail(span_ctx, error) do
    message = to_text(error_message(error) || "")
    set(span_ctx, %{"error.type" => error_type(error)})
    status = :opentelemetry.status(:error, message)
    _ = :otel_span.set_status(span_ctx, status)
    :ok
  end

  @doc false
  @spec ok(:opentelemetry.span_ctx()) :: :ok
  def ok(span_ctx) do
    _ = :otel_span.set_status(span_ctx, :opentelemetry.status(:ok))
    :ok
  end

  # Attributes as OpenTelemetry takes them, without nil and empty values.
  defp attributes(attrs), do: Map.reject(attrs, fn {_key, value} -> value in [nil, ""] end)

  # Token counts (`Appcues.Agent.Usage`'s fields) and cost, as the OpenTelemetry GenAI usage
  # attributes. Only what is given is sent.
  @doc false
  @spec put_usage(map(), map(), number() | nil) :: map()
  def put_usage(attrs, usage, cost) do
    Map.merge(attrs, %{
      "gen_ai.usage.input_tokens" => usage[:input],
      "gen_ai.usage.output_tokens" => usage[:output],
      "gen_ai.usage.cache_read.input_tokens" => usage[:cache_read],
      "gen_ai.usage.cache_creation.input_tokens" => usage[:cache_write],
      "gen_ai.usage.reasoning.output_tokens" => usage[:reasoning],
      "appcues.usage.cost_usd" => cost
    })
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The turn's prompt or reply, as one GenAI message.
  @doc false
  @spec put_message(map(), String.t(), String.t()) :: map()
  def put_message(attrs, role, text) do
    key = if role == "user", do: "gen_ai.input.messages", else: "gen_ai.output.messages"
    parts = [%{"type" => "text", "content" => to_text(text)}]
    Map.put(attrs, key, JSON.encode!([%{"role" => role, "parts" => parts}]))
  end

  # Metadata as the moduledoc says.
  @doc false
  @spec put_metadata(map(), map() | keyword() | nil) :: map()
  def put_metadata(attrs, metadata) do
    for {key, value} <- metadata_entries(metadata),
        into: attrs,
        do: {"metadata." <> key, value}
  end

  defp metadata_entries(nil), do: []

  # In the keys' sorted order, so two keys that clean to the same one keep the later one's value,
  # as in every SDK.
  defp metadata_entries(metadata) do
    metadata
    |> Enum.map(fn {key, value} -> {to_text(key), value} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {key, value} ->
      case {metadata_key(key), metadata_value(value)} do
        {"", _value} -> []
        {_key, nil} -> []
        {key, value} -> [{key, value}]
      end
    end)
  end

  defp metadata_key(key) do
    key
    |> to_text()
    |> String.replace(~r/[^a-zA-Z0-9_]/, "_")
    |> String.byte_slice(0, @max_metadata_key_bytes)
  end

  defp metadata_value(nil), do: nil
  defp metadata_value(value) when is_boolean(value) or is_number(value), do: value

  defp metadata_value(value), do: to_text(value)

  # A value as an attribute: text as given, anything else as its JSON text.
  @doc false
  @spec put_payload(map(), String.t(), term()) :: map()
  def put_payload(attrs, _key, nil), do: attrs
  def put_payload(attrs, key, value), do: Map.put(attrs, key, to_text(value))

  defp error_type(%module{}), do: inspect(module)
  defp error_type(error) when is_atom(error), do: Atom.to_string(error)
  defp error_type(_error), do: "_OTHER"

  defp error_message(error) when is_exception(error), do: Exception.message(error)
  defp error_message(error), do: error

  # A binary that is not valid UTF-8 would break encoding the event, so it is inspected.
  defp to_text(value) when is_binary(value),
    do: if(String.valid?(value), do: value, else: inspect(value))

  defp to_text(value) when is_atom(value), do: Atom.to_string(value)

  defp to_text(value) do
    JSON.encode!(value)
  rescue
    _ -> inspect(value)
  end
end
