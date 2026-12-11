defmodule Chat.UntilFinished do
  @moduledoc """
  LangChain's `:while_needs_response` mode, stopping at a response whose stream ended before its
  terminal event (`response.completed`). LangChain marks a streamed message complete as soon as
  its text or tool call item finishes, so without this check a stream cut off after that point
  would count as an answer, and its tool calls would run. Only the terminal event carries the
  response's id.
  """

  @behaviour LangChain.Chains.LLMChain.Mode

  import LangChain.Chains.LLMChain.Mode.Steps

  alias LangChain.Chains.LLMChain
  alias LangChain.LangChainError
  alias LangChain.Message

  @impl true
  def run(%LLMChain{} = chain, opts) do
    chain
    |> reset_run_count()
    |> step(Keyword.put_new(opts, :max_runs, 25))
  end

  defp step(%LLMChain{needs_response: false} = chain, _opts), do: {:ok, chain}

  defp step(%LLMChain{} = chain, opts) do
    {:continue, chain}
    |> check_max_runs(opts)
    |> execute_tools()
    |> check_tool_interrupts(opts)
    |> expand_tool_results(opts)
    |> call_llm()
    |> check_finished()
    |> continue_or_done(&step/2, opts)
  end

  defp check_finished(
         {:continue,
          %LLMChain{last_message: %Message{status: :complete, metadata: %{response_id: _}}}} =
           finished
       ),
       do: finished

  defp check_finished({:continue, chain}) do
    {:error, chain,
     LangChainError.exception(type: "unfinished", message: "the response's stream ended early")}
  end

  defp check_finished(stopped), do: stopped
end
