defmodule Appcues.Agent.Context do
  @moduledoc """
  Appcues' context for a turn, from `Appcues.Agent.context/2`: only what this call gave.

    * `immediate` - the immediate items, `%{id, body}`, in the response's order.
    * `conditional` - the library items offered, `%{id, condition}`.
    * `text` - ready to add to the conversation as a message on this turn: each immediate body
      in `<instruction>` tags, then the library table in `<loadable_context>`. `""` when there
      are no items.
    * `state` - the token to store with the conversation and pass to the next turn's
      `context/2`. On a failed call, the `state` that was passed in.
    * `trace_id` - the trace Appcues recorded the call on: the response's, else the active
      span's, else `nil`.
  """

  alias Appcues.Agent.Tool

  defstruct immediate: [], conditional: [], text: "", state: nil, trace_id: nil

  @type immediate_item :: %{id: String.t(), body: String.t()}
  @type conditional_item :: %{id: String.t(), condition: String.t() | nil}

  @type t :: %__MODULE__{
          immediate: [immediate_item()],
          conditional: [conditional_item()],
          text: String.t(),
          state: String.t() | nil,
          trace_id: String.t() | nil
        }

  # A 200's context, or the error when it can't be read. Items of a type this SDK doesn't know,
  # or of the wrong shape, are skipped. `trace_id` is used when the response gives none.
  @doc false
  @spec read(term(), String.t() | nil) :: {:ok, t()} | {:error, {:unreadable, term()}}
  def read(%{"items" => items} = body, trace_id) when is_list(items) do
    immediate = for %{"type" => "immediate"} = item <- items, i <- immediate_item(item), do: i

    conditional =
      for %{"type" => "conditional"} = item <- items, i <- conditional_item(item), do: i

    {:ok,
     %__MODULE__{
       immediate: immediate,
       conditional: conditional,
       text: text(immediate, conditional),
       state: if(present?(body["state"]), do: body["state"]),
       trace_id: if(present?(body["trace_id"]), do: body["trace_id"], else: trace_id)
     }}
  end

  def read(body, _trace_id), do: {:error, {:unreadable, body}}

  defp immediate_item(%{"id" => id, "body" => body}) when is_binary(body),
    do: if(present?(id), do: [%{id: id, body: body}], else: [])

  defp immediate_item(_item), do: []

  defp conditional_item(%{"id" => id} = item) do
    condition = item["condition"]

    if present?(id),
      do: [%{id: id, condition: if(is_binary(condition), do: condition)}],
      else: []
  end

  defp conditional_item(_item), do: []

  # Each body in `<instruction>` tags, then the library in `<loadable_context>`.
  defp text(immediate, conditional) do
    instructions = Enum.map(immediate, &"<instruction>\n#{unclose(&1.body)}\n</instruction>")
    library = if conditional == [], do: [], else: [library(conditional)]
    Enum.join(instructions ++ library, "\n\n")
  end

  defp library(conditional) do
    rows = Enum.map_join(conditional, "\n", &"| #{&1.id} | #{cell(&1.condition)} |")

    """
    <loadable_context>
    More instructions for this chat, loaded when their criteria match: call `#{Tool.name()}` with action `load` and the id as `experience_id`. Do not invent ids.

    | id | criteria |
    | --- | --- |
    #{rows}
    </loadable_context>\
    """
  end

  defp cell(nil), do: ""

  defp cell(text),
    do: text |> unclose() |> String.replace(~r/\r\n|\r|\n/, " ") |> String.replace("|", "\\|")

  # A closing tag inside a body or criteria gets a space after `</`, so it can't close ours.
  # Case is ignored over ASCII only (no `u` flag), so a look-alike such as `</inſtruction` stays.
  defp unclose(text), do: String.replace(text, ~r{</(?=(instruction|loadable_context))}i, "</ ")

  defp present?(value), do: is_binary(value) and value != ""
end
