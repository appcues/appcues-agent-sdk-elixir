defmodule Stub.Router do
  @moduledoc """
  The stub's endpoints: Appcues' context, tool, traces and writes (identify, group, track,
  score) under `/appcues`, OpenAI's Responses API under `/openai` and Anthropic's Messages API
  under `/anthropic`. Each Appcues call prints a `[stub]` line, and each span it receives one
  more, so the flow shows.

  The model answers in text. On a message about skiing, snow or mountains it calls the Appcues
  tool to `load` the first library item in its instructions; on "that's wrong" it calls `track`;
  on "hours" it calls the app's `check_hours`. With `tool_choice` none it only answers. A
  Responses request with `stream: true` gets server-sent events, as OpenAI sends them.
  """

  use Plug.Router

  plug(:match)
  plug(Plug.Parsers, parsers: [:json], pass: ["*/*"], json_decoder: JSON)
  plug(:dispatch)

  @immediate %{
    "type" => "immediate",
    "id" => "4f0c2a8e-0000-4000-8000-000000000001",
    "body" => "The user plans trips in this app. When it helps, mention the trip planner."
  }

  @library_id "4f0c2a8e-0000-4000-8000-000000000002"

  @conditional %{
    "type" => "conditional",
    "id" => @library_id,
    "condition" => "Ski resorts, snow or mountain trips"
  }

  @ski_body "For ski or snow questions, say snow reports aren't available here and suggest the resort's own site."

  # Appcues

  # Like Appcues, it gives each item once per conversation, and records that it did before it
  # answers: the items come with a new state token, and a later call gets no items again, even
  # one that lost the state. That call is logged, so a check can catch an app that drops it.
  post "/appcues/v1/agent/context" do
    body = conn.body_params
    given? = not :ets.insert_new(:stub_conversations, {{body["user_id"], body["session_id"]}})
    properties = for {key, value} <- body["properties"] || %{}, do: " #{key}=#{value}"

    case body["state"] do
      nil when given? ->
        log("context: no new items; state was lost, the items were already given#{properties}")
        json(conn, %{"items" => [], "state" => new_state()})

      nil ->
        log("context: 1 immediate, 1 conditional, new state#{properties}")
        json(conn, %{"items" => [@immediate, @conditional], "state" => new_state()})

      state ->
        log("context: no new items for #{state}#{properties}")
        json(conn, %{"items" => [], "state" => state})
    end
  end

  defp new_state, do: "stub-#{System.unique_integer([:positive])}"

  post "/appcues/v1/agent/tools/appcues_agent_context" do
    args = conn.body_params["arguments"]
    args = if is_binary(args), do: JSON.decode!(args), else: args

    {text, error?} =
      case args do
        %{"action" => "load", "experience_id" => id} when id == @library_id ->
          {@ski_body, false}

        %{"action" => "load"} ->
          {"No context with that id.", true}

        %{"action" => "track", "name" => name} ->
          {"Tracked #{name}.", false}

        %{"action" => "update_profile"} ->
          {"Updated user properties.", false}

        _other ->
          {"Unknown action.", true}
      end

    log("tool #{args["action"]} #{args["experience_id"] || args["name"]}")
    json(conn, %{"text" => text, "is_error" => error?})
  end

  # Every span the example's processor sends, one line each: its name, trace id, and the user
  # and conversation it names, if any. A span of a request to Appcues itself is flagged: the SDK
  # never traces its own requests.
  post "/appcues/v1/traces" do
    {:ok, body, conn} = read_body(conn, length: 16_000_000)

    body =
      if get_req_header(conn, "content-encoding") == ["gzip"], do: :zlib.gunzip(body), else: body

    request =
      :opentelemetry_exporter_trace_service_pb.decode_msg(body, :export_trace_service_request)

    spans =
      for resource <- request.resource_spans,
          scope <- resource.scope_spans,
          span <- scope.spans,
          do: span

    log("traces received: #{length(spans)} spans")
    Enum.each(spans, &log(span_line(&1)))
    send_resp(conn, 200, "")
  end

  defp span_line(span) do
    attributes = Map.new(span.attributes, fn %{key: key, value: value} -> {key, value(value)} end)
    trace_id = Base.encode16(span.trace_id, case: :lower)

    names =
      for key <- ["user.id", "session.id"], value = attributes[key], do: " #{key}=#{value}"

    own =
      if Enum.any?(Map.values(attributes), &(is_binary(&1) and &1 =~ "/appcues/")),
        do: " (own request traced)",
        else: ""

    "span #{span.name} trace=#{trace_id}#{names}#{own}"
  end

  defp value(%{value: {:string_value, value}}), do: value
  defp value(%{value: {_type, value}}), do: value
  defp value(_value), do: nil

  # The writes. Like Appcues, each takes the app key as a bearer token and needs its required
  # fields; the rest are optional. A refused write answers `{"message": ...}`.
  @writes %{
    "identify" => ~w(user_id properties),
    "group" => ~w(user_id group_id properties),
    "track" => ~w(user_id name attributes session_id timestamp),
    "score" => ~w(user_id name data_type source timestamp)
  }

  post "/appcues/v1/agent/:write" when write in ~w(identify group track score) do
    body = conn.body_params
    missing = Enum.filter(@writes[write], &(body[&1] in [nil, ""]))

    cond do
      get_req_header(conn, "authorization") != ["Bearer " <> Stub.app_key()] ->
        json(conn, 401, %{"message" => "unauthorized"})

      missing != [] ->
        json(conn, 400, %{"message" => "missing #{Enum.join(missing, ", ")}"})

      # A boolean score's value is true or false, never 1 or 0.
      write == "score" and body["data_type"] == "boolean" and Map.has_key?(body, "value") and
          not is_boolean(body["value"]) ->
        json(conn, 400, %{"message" => "a boolean score's value must be true or false"})

      true ->
        log(write_line(write, body))
        json(conn, %{"ok" => true})
    end
  end

  defp write_line("score", body), do: "score #{body["label"]} on #{body["trace_id"]}"
  defp write_line("track", body), do: "track #{body["name"]}"
  defp write_line("group", body), do: "group #{body["group_id"]} for #{body["user_id"]}"
  defp write_line("identify", body), do: "identify #{body["user_id"]}"

  # OpenAI Responses API

  post "/openai/v1/responses" do
    params = conn.body_params
    input = List.wrap(params["input"])

    if orphan_reasoning?(input) do
      json(conn, 400, %{"error" => %{"message" => "reasoning item without its following item"}})
    else
      responses(conn, params, input)
    end
  end

  # A reasoning item must be followed by the item it led to (a message or a tool call).
  defp orphan_reasoning?(input) do
    input
    |> Enum.zip(tl(input ++ [nil]))
    |> Enum.any?(fn
      {%{"type" => "reasoning"}, next} ->
        not match?(%{"type" => type} when type in ["message", "function_call"], next)

      _other ->
        false
    end)
  end

  # "Take your time" answers after 2 seconds, so another message can arrive meanwhile. "Fail" gets
  # a 500, as a model outage would.
  defp responses(conn, params, input) do
    last = List.last(input)
    if user_text(last) =~ ~r/take your time/i, do: Process.sleep(2_000)

    cond do
      user_text(last) =~ ~r/^fail\b/i ->
        json(conn, 500, %{"error" => %{"message" => "the stub model failed"}})

      garbled?(last) ->
        garbled(conn)

      true ->
        reply_to(conn, params, last)
    end
  end

  # "Garble" gets a 200 whose JSON body is cut short, as a broken proxy sends it: the client
  # can't read the reply, and raises.
  defp garbled?(last), do: user_text(last) =~ ~r/garble/i

  defp garbled(conn) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"id": "cut))
  end

  defp reply_to(conn, params, last) do
    # "Say nothing" gets reasoning and no message, which the app must not keep. "Stop early" gets
    # an answer cut off by max_output_tokens, streamed with CRLF framing, as some proxies send it.
    reply =
      cond do
        user_text(last) =~ ~r/say nothing/i -> :empty
        user_text(last) =~ ~r/stop early/i -> :incomplete
        true -> reply(params, last)
      end

    output =
      case reply do
        :empty ->
          [%{"type" => "reasoning", "id" => "rs_stub", "summary" => []}]

        :incomplete ->
          [
            %{
              "type" => "message",
              "id" => "msg_stub",
              "role" => "assistant",
              "status" => "incomplete",
              "content" => [
                %{"type" => "output_text", "text" => "(stub model) Cut off", "annotations" => []}
              ]
            }
          ]

        {:text, text} ->
          [
            %{
              "type" => "message",
              "id" => "msg_stub",
              "role" => "assistant",
              "status" => "completed",
              "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
            }
          ]

        {:tool, name, args} ->
          [
            %{
              "type" => "function_call",
              "id" => "fc_stub",
              "call_id" => "call_#{System.unique_integer([:positive])}",
              "name" => name,
              "arguments" => JSON.encode!(args),
              "status" => "completed"
            }
          ]
      end

    response = %{
      "id" => "resp_#{System.unique_integer([:positive])}",
      "object" => "response",
      "status" => if(reply == :incomplete, do: "incomplete", else: "completed"),
      "incomplete_details" => if(reply == :incomplete, do: %{"reason" => "max_output_tokens"}),
      "model" => params["model"],
      "output" => output,
      "usage" => %{"input_tokens" => 120, "output_tokens" => 20, "total_tokens" => 140}
    }

    newline = if reply == :incomplete, do: "\r\n", else: "\n"
    # "Hang up" streams every item, finished, then ends before the response's terminal event.
    terminal? = not (user_text(last) =~ ~r/hang up/i)

    if params["stream"],
      do: stream_response(conn, response, newline, terminal?),
      else: json(conn, response)
  end

  # Anthropic Messages API

  post "/anthropic/v1/messages" do
    params = conn.body_params

    cond do
      misplaced_system?(params["messages"]) ->
        json(conn, 400, %{
          "type" => "error",
          "error" => %{"message" => "misplaced system message"}
        })

      Enum.any?(params["messages"], &(&1["content"] in [[], ""])) ->
        json(conn, 400, %{"type" => "error", "error" => %{"message" => "message with no content"}})

      garbled?(Enum.filter(params["messages"], &(&1["role"] == "user")) |> List.last()) ->
        garbled(conn)

      true ->
        messages(conn, params)
    end
  end

  match _ do
    send_resp(conn, 404, "")
  end

  # A system message in `messages` must follow a user message and be last or followed by an
  # assistant message.
  defp misplaced_system?(messages) do
    [nil | messages]
    |> Enum.zip(messages)
    |> Enum.zip(tl(messages) ++ [nil])
    |> Enum.any?(fn
      {{before, %{"role" => "system"}}, next} ->
        not match?(%{"role" => "user"}, before) or
          not (is_nil(next) or next["role"] == "assistant")

      _other ->
        false
    end)
  end

  defp messages(conn, params) do
    last = params["messages"] |> Enum.reject(&(&1["role"] == "system")) |> List.last()

    # "Say nothing" gets an answer with no content, which the app must not keep.
    reply = if user_text(last) =~ ~r/say nothing/i, do: :empty, else: reply(params, last)

    {content, stop_reason} =
      case reply do
        :empty ->
          {[], "end_turn"}

        {:text, text} ->
          {[%{"type" => "text", "text" => text}], "end_turn"}

        {:tool, name, args} ->
          id = "toolu_#{System.unique_integer([:positive])}"
          {[%{"type" => "tool_use", "id" => id, "name" => name, "input" => args}], "tool_use"}
      end

    json(conn, %{
      "id" => "msg_#{System.unique_integer([:positive])}",
      "type" => "message",
      "role" => "assistant",
      "model" => params["model"],
      "content" => content,
      "stop_reason" => stop_reason,
      "usage" => %{"input_tokens" => 120, "output_tokens" => 20}
    })
  end

  # The model's reply to the last input: a tool result gets a text answer; a user message gets
  # a tool call or a text answer, by its words.
  defp reply(params, last) do
    case {tool_result(last), user_text(last)} do
      {result, _} when is_binary(result) ->
        {:text, "(stub model) The tool said: #{result}"}

      {_, text} ->
        library_id = first_library_id(params)

        cond do
          # The last step of a turn may not call tools.
          params["tool_choice"] in ["none", %{"type" => "none"}] ->
            {:text, "(stub model) You said: #{text}"}

          text =~ ~r/ski|snow|mountain/i and library_id != nil ->
            {:tool, "appcues_agent_context", tool_args("load", experience_id: library_id)}

          text =~ ~r/wrong|incorrect/i ->
            {:tool, "appcues_agent_context", tool_args("track", name: "answer_disputed")}

          text =~ ~r/\bhours\b/i ->
            {:tool, "check_hours", %{"place" => "the front desk"}}

          true ->
            {:text, "(stub model) You said: #{text}"}
        end
    end
  end

  defp tool_args(action, fields) do
    Map.merge(
      %{
        "action" => action,
        "experience_id" => nil,
        "name" => nil,
        "attributes" => nil,
        "properties" => nil
      },
      Map.new(fields, fn {key, value} -> {to_string(key), value} end)
    )
  end

  # A Responses function_call_output, or an Anthropic tool_result.
  defp tool_result(%{"type" => "function_call_output", "output" => output}), do: text_of(output)

  defp tool_result(%{"content" => [_ | _] = parts}) do
    Enum.find_value(parts, fn
      %{"type" => "tool_result", "content" => content} -> text_of(content)
      _part -> nil
    end)
  end

  defp tool_result(_item), do: nil

  # The user's words: the last text block, after any context block in the same message.
  defp user_text(%{"content" => [_ | _] = parts}), do: parts |> List.last() |> text_of()
  defp user_text(%{"content" => content}), do: text_of(content)
  defp user_text(text) when is_binary(text), do: text
  defp user_text(_item), do: ""

  defp text_of(text) when is_binary(text), do: text
  defp text_of(%{"text" => text}) when is_binary(text), do: text

  defp text_of(parts) when is_list(parts) do
    Enum.map_join(parts, "", fn
      %{"text" => text} when is_binary(text) -> text
      _part -> ""
    end)
  end

  defp text_of(_other), do: ""

  # The first id in the library table of the request's instructions, wherever the client put them.
  defp first_library_id(params) do
    case Regex.run(~r/\| --- \| --- \|\n\| (\S+) \|/, Enum.join(strings(params), "\n")) do
      [_, id] -> id
      nil -> nil
    end
  end

  defp strings(value) when is_binary(value), do: [value]
  defp strings(value) when is_map(value), do: Enum.flat_map(Map.values(value), &strings/1)
  defp strings(value) when is_list(value), do: Enum.flat_map(value, &strings/1)
  defp strings(_value), do: []

  # A Responses API reply as server-sent events: each item added, its text or arguments in
  # deltas, the item done, then `response.completed` with the whole response and its usage (with
  # `terminal?` false, not that).
  defp stream_response(conn, response, newline, terminal?) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(200)

    events =
      response["output"]
      |> Enum.with_index()
      |> Enum.flat_map(fn {item, index} -> item_events(item, index) end)

    Enum.reduce(
      if(terminal?,
        do: events ++ [%{"type" => "response.#{response["status"]}", "response" => response}],
        else: events
      ),
      conn,
      fn event, conn ->
        {:ok, conn} =
          chunk(
            conn,
            Enum.join(
              ["event: #{event["type"]}", "data: #{JSON.encode!(event)}", "", ""],
              newline
            )
          )

        conn
      end
    )
  end

  defp item_events(%{"type" => "message"} = item, index) do
    text = item["content"] |> hd() |> Map.fetch!("text")
    open = %{item | "status" => "in_progress", "content" => []}

    [%{"type" => "response.output_item.added", "output_index" => index, "item" => open}] ++
      for(
        piece <- pieces(text),
        do: %{"type" => "response.output_text.delta", "output_index" => index, "delta" => piece}
      ) ++
      [
        %{"type" => "response.output_text.done", "output_index" => index, "text" => text},
        %{"type" => "response.output_item.done", "output_index" => index, "item" => item}
      ]
  end

  defp item_events(%{"type" => "reasoning"} = item, index) do
    [
      %{"type" => "response.output_item.added", "output_index" => index, "item" => item},
      %{"type" => "response.output_item.done", "output_index" => index, "item" => item}
    ]
  end

  defp item_events(%{"type" => "function_call"} = item, index) do
    open = %{item | "status" => "in_progress", "arguments" => ""}

    [
      %{"type" => "response.output_item.added", "output_index" => index, "item" => open},
      %{
        "type" => "response.function_call_arguments.delta",
        "output_index" => index,
        "delta" => item["arguments"]
      },
      %{"type" => "response.output_item.done", "output_index" => index, "item" => item}
    ]
  end

  # The text in word-sized pieces, as a model streams it.
  defp pieces(text), do: Regex.split(~r/(?<=\s)/, text, trim: true)

  defp json(conn, status \\ 200, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end

  defp log(line), do: IO.puts("  [stub] appcues #{line}")
end
