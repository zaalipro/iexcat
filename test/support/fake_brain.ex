defmodule Test.FakeBrain do
  @moduledoc """
  A local Brain endpoint for offline tests that speaks OpenAI Chat
  Completions (format `openai_chat`), on a raw `:gen_tcp` socket. It holds
  every request until the test answers it with `answer/2`, so a reply stays
  thinking for as long as the test wants.

  Start it from the test process and point the brain's `base_url` at the URL
  it returns. That process then gets, for request `n` (counting from 1):

    * `{:brain_request, n, body}`, with the JSON body decoded;
    * `{:brain_conn, n, conn}`, where `conn` is the process holding the
      connection;
    * `{:brain_closed, n}` when the client hangs up before the answer.

  Each answer is one write with `connection: close`.
  """

  import ExUnit.Assertions, only: [assert_receive: 2]
  import ExUnit.Callbacks, only: [start_supervised!: 2]

  @doc "Starts the endpoint and returns its base URL, `http://127.0.0.1:<port>/v1`."
  @spec start() :: String.t()
  def start do
    test = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    loop = fn -> receive(do: (:go -> accept(listen, test, 1))) end
    pid = start_supervised!({Task, loop}, id: __MODULE__)
    # The loop owns the socket, so the socket closes when the test's
    # supervisor stops the loop, and its connections with it.
    :ok = :gen_tcp.controlling_process(listen, pid)
    send(pid, :go)
    "http://127.0.0.1:#{port}/v1"
  end

  @doc """
  Answers request `n`, once it has arrived (within 5 s). `reply` is one of:

    * a string, streamed as one text chunk;
    * a list of deltas built with `text/1`, `tool_call/4` and `usage/2`,
      streamed one chunk each, in order. `%{error: …}` is an error in between;
    * `{:status, code, json}`, an error response with that JSON body. A
      string body is sent as it is, anything else is encoded.
  """
  @spec answer(pos_integer(), String.t() | [map()] | {:status, pos_integer(), term()}) :: :ok
  def answer(n, reply) do
    assert_receive {:brain_conn, ^n, conn}, 5_000
    send(conn, {:answer, response(reply)})
    :ok
  end

  @doc "A delta that streams `text`."
  @spec text(String.t()) :: map()
  def text(text), do: %{content: text}

  @doc "A delta with one OpenAI-chat `delta.tool_calls` entry, `args` JSON-encoded."
  @spec tool_call(non_neg_integer(), String.t(), String.t(), map()) :: map()
  def tool_call(index, id, name, args) do
    function = %{name: name, arguments: Jason.encode!(args)}
    %{tool_calls: [%{index: index, id: id, type: "function", function: function}]}
  end

  @doc "The token counts, sent as a chunk with no choices, as OpenAI sends them last."
  @spec usage(non_neg_integer(), non_neg_integer()) :: map()
  def usage(input, output), do: %{usage: %{prompt_tokens: input, completion_tokens: output}}

  defp response(text) when is_binary(text), do: response([text(text)])

  defp response(deltas) when is_list(deltas) do
    events = for delta <- deltas, do: ["data: ", Jason.encode!(chunk(delta)), "\n\n"]
    http(200, "text/event-stream", [events, "data: [DONE]\n\n"])
  end

  defp response({:status, code, json}),
    do: http(code, "application/json", if(is_binary(json), do: json, else: Jason.encode!(json)))

  defp chunk(%{usage: _} = usage), do: Map.put(usage, :choices, [])
  defp chunk(%{error: _} = error), do: error
  defp chunk(delta), do: %{choices: [%{delta: delta}]}

  defp http(status, type, body) do
    body = IO.iodata_to_binary(body)

    [
      "HTTP/1.1 #{status} #{reason(status)}\r\ncontent-type: #{type}\r\n",
      "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
      body
    ]
  end

  defp reason(status) do
    Plug.Conn.Status.reason_phrase(status)
  rescue
    ArgumentError -> "Unknown"
  end

  defp accept(listen, test, n) do
    {:ok, socket} = :gen_tcp.accept(listen)
    send(test, {:brain_request, n, read_request(socket, "")})
    watcher = spawn_link(fn -> watch(socket, test, n) end)
    :ok = :gen_tcp.controlling_process(socket, watcher)
    send(test, {:brain_conn, n, watcher})
    send(watcher, :go)
    accept(listen, test, n + 1)
  end

  defp read_request(socket, data) do
    with [head, body] <- :binary.split(data, "\r\n\r\n"),
         [_, length] <- Regex.run(~r/\r\ncontent-length: *(\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      Jason.decode!(body)
    else
      _ ->
        {:ok, more} = :gen_tcp.recv(socket, 0, 5_000)
        read_request(socket, data <> more)
    end
  end

  defp watch(socket, test, n) do
    receive do
      :go -> :ok = :inet.setopts(socket, active: true)
    end

    watch_closed(socket, test, n)
  end

  # Writes the answer, or tells the test once the client hangs up first.
  defp watch_closed(socket, test, n) do
    receive do
      {:answer, response} ->
        :ok = :gen_tcp.send(socket, response)
        :gen_tcp.close(socket)

      {:tcp, ^socket, _data} ->
        watch_closed(socket, test, n)

      {:tcp_closed, ^socket} ->
        send(test, {:brain_closed, n})

      {:tcp_error, ^socket, _reason} ->
        send(test, {:brain_closed, n})
    end
  end
end
