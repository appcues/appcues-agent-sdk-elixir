defmodule Appcues.Agent.Usage do
  @moduledoc false
  # `usage:` as `record/2` and `end_span/2` take it: the SDK's own shape, or the usage object a
  # provider's SDK returned, as it came. Keys may be atoms or strings, in a map, a keyword list or
  # a struct.
  #
  # `input` counts every input token, cached ones included, as the OpenTelemetry GenAI
  # conventions say, so input + output is the turn's total and the cache fields are parts of
  # `input`, never added to it again.

  @type fields :: %{optional(atom()) => non_neg_integer()}

  @doc "Our fields, `:none` when no usage was given, or `:error` for a shape the SDK doesn't read."
  @spec read(term()) :: {:ok, fields()} | :none | :error
  def read(nil), do: :none
  def read([]), do: :none

  def read(usage) when is_list(usage) do
    if Keyword.keyword?(usage), do: read(Map.new(usage)), else: :error
  end

  def read(%_{} = usage), do: read(Map.from_struct(usage))

  def read(usage) when is_map(usage) do
    cond do
      # The SDK's own shape, or LangChain's `TokenUsage`: whole counts, as a provider's are.
      has?(usage, [:input, :output]) ->
        own(usage)

      # OpenAI Chat Completions: `prompt_tokens` already includes the cached tokens.
      has?(usage, [:prompt_tokens, :completion_tokens]) ->
        counts(%{
          input: get(usage, :prompt_tokens),
          output: get(usage, :completion_tokens),
          cache_read: get_in_details(usage, :prompt_tokens_details, :cached_tokens),
          reasoning: get_in_details(usage, :completion_tokens_details, :reasoning_tokens)
        })

      # Anthropic Messages: `input_tokens` leaves out the tokens read from and written to the
      # cache, so they are added to make `input` the whole input.
      has?(usage, [:input_tokens, :output_tokens]) and
          has?(usage, [:cache_read_input_tokens, :cache_creation_input_tokens]) ->
        read = get(usage, :cache_read_input_tokens)
        written = get(usage, :cache_creation_input_tokens)

        counts(%{
          input: sum([get(usage, :input_tokens), read, written]),
          output: get(usage, :output_tokens),
          cache_read: read,
          cache_write: written
        })

      # OpenAI Responses, and LangChain's `usage_metadata`: `input_tokens` includes the cached
      # tokens.
      has?(usage, [:input_tokens, :output_tokens]) ->
        counts(%{
          input: get(usage, :input_tokens),
          output: get(usage, :output_tokens),
          cache_read:
            either(
              get_in_details(usage, :input_tokens_details, :cached_tokens),
              get_in_details(usage, :input_token_details, :cache_read)
            ),
          cache_write: get_in_details(usage, :input_token_details, :cache_creation),
          reasoning:
            either(
              get_in_details(usage, :output_tokens_details, :reasoning_tokens),
              get_in_details(usage, :output_token_details, :reasoning)
            )
        })

      true ->
        :error
    end
  end

  def read(_usage), do: :error

  # LangChain's `TokenUsage` keeps the provider's usage in `raw`, and its `input` is that
  # provider's input field as it came: Anthropic's `input_tokens` leaves out the cached tokens.
  # So `raw` is read when it is a provider shape the SDK reads, else the fields as given.
  defp own(usage) do
    with raw when is_map(raw) <- get(usage, :raw),
         false <- has?(raw, [:input, :output]),
         {:ok, fields} <- read(raw) do
      {:ok, fields}
    else
      _ ->
        counts(%{
          input: get(usage, :input),
          output: get(usage, :output),
          cache_read: get(usage, :cache_read),
          cache_write: get(usage, :cache_write),
          reasoning: get(usage, :reasoning)
        })
    end
  end

  # Whole numbers of 0 or more, or the usage is malformed.
  defp counts(fields) do
    fields = compact(fields)

    if Enum.all?(fields, fn {_key, value} -> is_integer(value) and value >= 0 end),
      do: {:ok, fields},
      else: :error
  end

  # Each count checked before the sum, so a positive one can't hide a negative one.
  defp sum(values) do
    if Enum.all?(values, &(is_nil(&1) or (is_integer(&1) and &1 >= 0))),
      do: values |> Enum.reject(&is_nil/1) |> Enum.sum(),
      else: :malformed
  end

  defp compact(fields), do: Map.reject(fields, fn {_key, value} -> is_nil(value) end)

  # The first field when present, else the second. Only nil counts as absent, so a value such as
  # `false` reaches validation.
  defp either(nil, second), do: second
  defp either(first, _second), do: first

  defp has?(map, keys), do: Enum.any?(keys, &key?(map, &1))

  defp key?(map, key), do: Map.has_key?(map, key) or Map.has_key?(map, Atom.to_string(key))

  defp get(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp get_in_details(map, details, key) do
    case get(map, details) do
      %_{} = struct -> get(Map.from_struct(struct), key)
      details when is_map(details) -> get(details, key)
      _ -> nil
    end
  end
end
