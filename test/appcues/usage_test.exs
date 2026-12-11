defmodule Appcues.UsageTest do
  # `usage:` as the provider's SDK returned it.
  use ExUnit.Case, async: true

  alias Appcues.Agent.Usage

  defmodule TokenUsage do
    # The shape of LangChain's `LangChain.TokenUsage`.
    defstruct [:input, :output, :raw]
  end

  test "the SDK's own shape is read as given, as a keyword list, a map or a struct" do
    assert Usage.read(input: 10, output: 2, cache_read: 3, cache_write: 1, reasoning: 4) ==
             {:ok, %{input: 10, output: 2, cache_read: 3, cache_write: 1, reasoning: 4}}

    assert Usage.read(%{"input" => 10, "output" => 2}) == {:ok, %{input: 10, output: 2}}

    assert Usage.read(%TokenUsage{input: 10, output: 2, raw: %{}}) ==
             {:ok, %{input: 10, output: 2}}

    assert Usage.read(nil) == :none
    assert Usage.read([]) == :none
  end

  test "the SDK's own shape takes whole counts of 0 or more, as a provider's does, else none" do
    assert Usage.read(input: 1.5, output: 2) == :error
    assert Usage.read(%{"input" => -1, "output" => 2}) == :error
    assert Usage.read(input: 10, output: 2, cache_read: "3") == :error

    assert Usage.read(%TokenUsage{input: "7", output: 3, raw: %{"promptTokenCount" => 7}}) ==
             :error

    assert Usage.read(input: 0, output: 0, reasoning: nil) == {:ok, %{input: 0, output: 0}}
  end

  test "LangChain's TokenUsage is read from its raw provider usage, so ChatAnthropic's cached tokens count in input" do
    # As ChatAnthropic builds it: `input` is Anthropic's `input_tokens`, without the cache.
    anthropic = %TokenUsage{
      input: 55,
      output: 4,
      raw: %{
        "cache_creation_input_tokens" => 10,
        "cache_read_input_tokens" => 100,
        "input_tokens" => 55,
        "output_tokens" => 4
      }
    }

    assert Usage.read(anthropic) ==
             {:ok, %{input: 165, output: 4, cache_read: 100, cache_write: 10}}

    # A raw shape the SDK doesn't read (Google's), or a malformed one: the fields as given.
    google = %TokenUsage{input: 7, output: 3, raw: %{"promptTokenCount" => 7}}
    assert Usage.read(google) == {:ok, %{input: 7, output: 3}}
    bad = %TokenUsage{input: 7, output: 3, raw: %{"input_tokens" => "7", "output_tokens" => 3}}
    assert Usage.read(bad) == {:ok, %{input: 7, output: 3}}
  end

  test "OpenAI Chat Completions: prompt_tokens already counts the cached tokens" do
    usage = %{
      "prompt_tokens" => 100,
      "completion_tokens" => 20,
      "total_tokens" => 120,
      "prompt_tokens_details" => %{"cached_tokens" => 40, "audio_tokens" => 0},
      "completion_tokens_details" => %{"reasoning_tokens" => 5}
    }

    assert Usage.read(usage) == {:ok, %{input: 100, output: 20, cache_read: 40, reasoning: 5}}
    assert Usage.read(%{prompt_tokens: 7, completion_tokens: 3}) == {:ok, %{input: 7, output: 3}}
  end

  test "OpenAI Responses: input_tokens already counts the cached tokens" do
    usage = %{
      "input_tokens" => 100,
      "output_tokens" => 20,
      "total_tokens" => 120,
      "input_tokens_details" => %{"cached_tokens" => 40},
      "output_tokens_details" => %{"reasoning_tokens" => 5}
    }

    assert Usage.read(usage) == {:ok, %{input: 100, output: 20, cache_read: 40, reasoning: 5}}
  end

  test "a detail count of false is invalid, never read as absent and replaced by the other field" do
    for details <- [
          %{"input_tokens_details" => %{"cached_tokens" => false}},
          %{
            "input_tokens_details" => %{"cached_tokens" => false},
            "input_token_details" => %{"cache_read" => 3}
          },
          %{"output_tokens_details" => %{"reasoning_tokens" => false}},
          %{
            "output_tokens_details" => %{"reasoning_tokens" => false},
            "output_token_details" => %{"reasoning" => 3}
          }
        ] do
      usage = Map.merge(%{"input_tokens" => 100, "output_tokens" => 20}, details)
      assert Usage.read(usage) == :error, inspect(details)
    end

    # nil is absent, so the other field is read.
    usage = %{
      "input_tokens" => 100,
      "output_tokens" => 20,
      "input_tokens_details" => %{"cached_tokens" => nil},
      "input_token_details" => %{"cache_read" => 3}
    }

    assert Usage.read(usage) == {:ok, %{input: 100, output: 20, cache_read: 3}}
  end

  test "Anthropic Messages: the cache reads and writes are added, so input is the whole input" do
    usage = %{
      "input_tokens" => 10,
      "output_tokens" => 20,
      "cache_read_input_tokens" => 40,
      "cache_creation_input_tokens" => 50
    }

    assert Usage.read(usage) ==
             {:ok, %{input: 100, output: 20, cache_read: 40, cache_write: 50}}

    # Anthropic sends the cache fields as null when nothing was cached.
    assert Usage.read(%{
             input_tokens: 10,
             output_tokens: 5,
             cache_read_input_tokens: nil,
             cache_creation_input_tokens: nil
           }) == {:ok, %{input: 10, output: 5}}

    # Each count is checked before the sum: a positive cache count can't hide a negative input.
    assert Usage.read(%{input_tokens: -1, output_tokens: 2, cache_read_input_tokens: 100}) ==
             :error
  end

  test "LangChain's usage_metadata: input_tokens counts the cached tokens" do
    usage = %{
      input_tokens: 100,
      output_tokens: 20,
      total_tokens: 120,
      input_token_details: %{cache_read: 40, cache_creation: 10},
      output_token_details: %{reasoning: 5}
    }

    assert Usage.read(usage) ==
             {:ok, %{input: 100, output: 20, cache_read: 40, cache_write: 10, reasoning: 5}}
  end

  test "an unknown or malformed shape is an error, never a raise" do
    for usage <- [
          %{"tokens" => 5},
          %{"prompt_tokens" => "100", "completion_tokens" => 2},
          %{"input_tokens" => -1, "output_tokens" => 2},
          %{"input_tokens" => 1, "output_tokens" => 2, "cache_read_input_tokens" => "x"},
          "120 tokens",
          [1, 2],
          42
        ],
        do: assert(Usage.read(usage) == :error, inspect(usage))
  end
end
