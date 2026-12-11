defmodule Appcues.Agent.Tool do
  @moduledoc """
  The `appcues_agent_context` tool the model calls to load context, track events and update
  profile properties. `Appcues.Agent.tool/0` gives its definition and
  `Appcues.Agent.handle_tool_call/3` runs a call to it.

  The definition is a copy of the Appcues API's `GET /v1/agent/tools/appcues_agent_context`,
  bundled so getting it needs no network call. A test keeps the two equal.
  """

  @name "appcues_agent_context"

  @unavailable "Appcues context is unavailable right now. Continue without it."

  @description """
  Read and update Appcues' context for this chat's user. Events and properties you record shape what context is available later.

  - load: fetch context by experience_id. Only ids from the library. Do not invent ids.
  - track: event name exactly as given. Only a name the user or loaded context explicitly requested. Do not invent names.
  - update_profile: property keys exactly as given. Only keys the user or loaded context explicitly requested. Do not invent keys.
  """

  @type definition :: %{name: String.t(), description: String.t(), inputSchema: map()}

  @doc "The tool name."
  @spec name() :: String.t()
  def name, do: @name

  @doc false
  @spec unavailable() :: String.t()
  def unavailable, do: @unavailable

  @doc false
  @spec definition() :: definition()
  def definition, do: %{name: @name, description: @description, inputSchema: schema()}

  defp schema do
    %{
      type: "object",
      additionalProperties: false,
      required: ["action", "experience_id", "name", "attributes", "properties"],
      properties: %{
        action: %{
          type: ["string", "null"],
          enum: ["load", "track", "update_profile", nil],
          description: "load extra context, track an event, or update properties"
        },
        experience_id: %{type: ["string", "null"], description: "Context id for action load"},
        name: %{
          type: ["string", "null"],
          description: "Event name for action track, exactly as requested. Do not invent names."
        },
        attributes: pairs("Optional scalar attributes for action track"),
        properties:
          pairs(
            "User properties for action update_profile. Keys exactly as requested. Do not invent keys."
          )
      }
    }
  end

  defp pairs(description) do
    %{
      type: ["array", "null"],
      description: description,
      items: %{
        type: "object",
        additionalProperties: false,
        required: ["key", "value"],
        properties: %{
          key: %{type: "string"},
          value: %{type: ["string", "number", "boolean", "null"]}
        }
      }
    }
  end
end
