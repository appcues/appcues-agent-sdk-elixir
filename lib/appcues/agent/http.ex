defmodule Appcues.Agent.HTTP do
  @moduledoc """
  The SDK's transport for context, the tool and writes, over Req. The `:http` option of
  `Appcues.Agent.init/1` (or `config :appcues_agent`) replaces it with a module implementing this
  behaviour: a stub for tests, or one that sends through a proxy.

  `post/4` gets the full URL, the headers (`authorization`, `content-type` and `user-agent`, as
  `{name, value}` pairs, to send as given), the body as a map to encode as JSON, and
  `timeout: ms`. It returns `{:ok, %{status: status, body: body}}` for any HTTP response, with
  `body` decoded when it is JSON, else the text, or `{:error, reason}` when no response came. It
  must send the request once: never retry it (the SDK retries a context call itself, and a write
  sent again is recorded again) and never follow a redirect (that could take the key to another
  host). The SDK calls it in a process of its own, with the caller in `$callers`, and stops
  waiting at the timeout.

  The default builds each request itself, so the host's `Req.default_options/1` don't apply to
  the SDK's requests.
  """

  @type response :: %{status: pos_integer(), body: term()}

  @callback post(
              url :: String.t(),
              headers :: [{String.t(), String.t()}],
              body :: map(),
              opts :: [timeout: non_neg_integer()]
            ) :: {:ok, response()} | {:error, term()}

  @spec post(String.t(), [{String.t(), String.t()}], map(), keyword()) ::
          {:ok, response()} | {:error, term()}
  def post(url, headers, body, opts) do
    # The content type goes in the request itself.
    headers = [
      {"content-type", "application/json"}
      | Enum.reject(headers, fn {key, _} -> String.downcase(key) == "content-type" end)
    ]

    body = JSON.encode!(body)

    with {:ok, status, raw, headers} <- request(url, headers, body, opts[:timeout]),
         do: {:ok, %{status: status, body: raw |> decompress(headers) |> decode()}}
  end

  # The bare request asks for no encoding, but a server or proxy may gzip the answer anyway.
  # One that can't be gunzipped stays as it came, and reads as unreadable.
  defp decompress(raw, headers) do
    encodings =
      for value <- Map.get(headers, "content-encoding", []),
          encoding <- String.split(value, ","),
          do: encoding |> String.trim() |> String.downcase()

    if Enum.any?(encodings, &(&1 in ["gzip", "x-gzip"])) do
      try do
        :zlib.gunzip(raw)
      rescue
        ErlangError -> raw
      end
    else
      raw
    end
  end

  # One POST, sent once: a write sent again is recorded again, and a redirect could take the key to
  # another host. A context call is retried above this (`Appcues.Agent.context/2`). The body is
  # sent as given. Req's one default pool serves every request (no per-request pool options, which
  # would start a pool for each), and Mint verifies the host's certificate against the OS's CA store and its name by default. Trace
  # exports retry above this (`Appcues.Agent.Tracing`), reading the answer's headers.
  @doc false
  @spec request(String.t(), [{String.t(), String.t()}], iodata(), non_neg_integer()) ::
          {:ok, pos_integer(), binary(), %{optional(String.t()) => [String.t()]}}
          | {:error, term()}
  def request(url, headers, body, timeout) do
    # A bare request: none of Req's steps, and none of the host's `Req.default_options/1`, which
    # `Req.new/1` would merge in (a global `auth:` would replace the key). So no retry, no
    # redirect, no decoding or compression (`post/4` gunzips a gzip answer itself): only these headers, this body and the timeout.
    request =
      Req.Request.new(
        method: :post,
        url: url,
        headers: headers,
        body: body,
        options: [receive_timeout: timeout]
      )

    case Req.Request.run_request(request) do
      {_request, %Req.Response{status: status, body: raw, headers: headers}} ->
        {:ok, status, raw, headers}

      # Only the reason: never the request, so never the key.
      {_request, %{reason: reason}} ->
        {:error, reason}

      {_request, exception} ->
        {:error, exception.__struct__}
    end
  end

  # A response body: decoded when it is JSON, else the text; `%{}` when empty. Every endpoint's
  # `{:http, status, body}` holds it this way.
  @doc false
  def decode(raw) when is_binary(raw) and raw != "" do
    case JSON.decode(raw) do
      {:ok, decoded} -> decoded
      {:error, _} -> raw
    end
  end

  def decode(_raw), do: %{}
end
