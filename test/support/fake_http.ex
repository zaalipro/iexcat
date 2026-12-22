defmodule Test.FakeHttp do
  @moduledoc """
  A local HTTP/1.1 endpoint for offline tests, on a raw `:gen_tcp` socket.

  Start it from the test process. That process then gets
  `{:http_request, name, req}` for every request (`requests/1` collects
  them), and `{:http_closed, name, conn}` when the client hangs up on a
  request that isn't answered yet. `req` holds `method`, `path`, `query`
  (decoded), `headers` (lowercase names), `body` (`""` without a
  content-length), `at`, when it arrived in monotonic milliseconds, and
  `conn`, the pid of the connection's process.

  Each connection carries one request and is answered with
  `connection: close`. The handler runs in the connection's process and
  returns `{status, headers, body}`, or `:hold` to answer later with
  `release(conn, {status, headers, body})`. It may also return
  `{:hold, fun}`: `release(conn, value)` then answers with `fun.(value)`.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  @type response :: {pos_integer(), Enumerable.t(), iodata()}
  @type handler :: (map() -> response() | :hold | {:hold, (term() -> response())})

  @doc "Starts the endpoint and returns its base URL, `http://127.0.0.1:<port>`."
  @spec start(term(), handler()) :: String.t()
  def start(name, handler) do
    test = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    loop = fn -> receive(do: (:go -> accept(listen, name, handler, test))) end
    pid = start_supervised!({Task, loop}, id: {__MODULE__, name})
    # The loop owns the socket, so the socket closes when the test's
    # supervisor stops the loop, and its connections with it.
    :ok = :gen_tcp.controlling_process(listen, pid)
    send(pid, :go)
    "http://127.0.0.1:#{port}"
  end

  @doc "Answers a held request."
  @spec release(pid(), term()) :: :ok
  def release(conn, response) do
    send(conn, {__MODULE__, :release, response})
    :ok
  end

  @doc """
  The requests the endpoint `name` got so far, oldest first, taken out of
  the calling process's mailbox. Each request's message is sent before it
  is answered, so once a call has returned its requests are all here.
  """
  @spec requests(term()) :: [map()]
  def requests(name) do
    receive do
      {:http_request, ^name, req} -> [req | requests(name)]
    after
      0 -> []
    end
  end

  defp accept(listen, name, handler, test) do
    {:ok, socket} = :gen_tcp.accept(listen)
    conn = spawn_link(fn -> receive(do: (:go -> serve(socket, name, handler, test))) end)
    :ok = :gen_tcp.controlling_process(socket, conn)
    send(conn, :go)
    accept(listen, name, handler, test)
  end

  defp serve(socket, name, handler, test) do
    with {:ok, req} <- read(socket, "") do
      req = Map.merge(req, %{conn: self(), at: System.monotonic_time(:millisecond)})
      send(test, {:http_request, name, req})

      case handler.(req) do
        :hold -> hold(socket, name, test, & &1)
        {:hold, answer} -> hold(socket, name, test, answer)
        response -> respond(socket, response)
      end
    end
  end

  # The head, then content-length bytes of body.
  defp read(socket, data) do
    case :binary.split(data, "\r\n\r\n") do
      [head, rest] ->
        [request_line | lines] = String.split(head, "\r\n")
        [method, target, _version] = String.split(request_line, " ", parts: 3)
        headers = Map.new(lines, &header/1)
        uri = URI.parse(target)
        length = String.to_integer(headers["content-length"] || "0")

        with {:ok, body} <- read_body(socket, rest, length) do
          {:ok,
           %{
             method: method,
             path: uri.path,
             query: URI.decode_query(uri.query || ""),
             headers: headers,
             body: body
           }}
        end

      [_incomplete] ->
        with {:ok, more} <- :gen_tcp.recv(socket, 0, 5_000), do: read(socket, data <> more)
    end
  end

  defp header(line) do
    [name, value] = String.split(line, ":", parts: 2)
    {String.downcase(name), String.trim(value)}
  end

  defp read_body(socket, body, length) when byte_size(body) < length do
    with {:ok, more} <- :gen_tcp.recv(socket, 0, 5_000),
         do: read_body(socket, body <> more, length)
  end

  defp read_body(_socket, body, length), do: {:ok, binary_part(body, 0, length)}

  # Waits for release/2, telling the test if the client hangs up first.
  defp hold(socket, name, test, answer) do
    case :inet.setopts(socket, active: true) do
      :ok -> wait(socket, name, test, answer)
      {:error, _} -> send(test, {:http_closed, name, self()})
    end
  end

  defp wait(socket, name, test, answer) do
    receive do
      {__MODULE__, :release, value} -> respond(socket, answer.(value))
      {:tcp, ^socket, _data} -> wait(socket, name, test, answer)
      {:tcp_closed, ^socket} -> send(test, {:http_closed, name, self()})
      {:tcp_error, ^socket, _reason} -> send(test, {:http_closed, name, self()})
    end
  end

  defp respond(socket, {status, headers, body}) do
    body = IO.iodata_to_binary(body)
    head = for {key, value} <- headers, do: [key, ": ", value, "\r\n"]

    :gen_tcp.send(socket, [
      "HTTP/1.1 #{status} #{reason(status)}\r\n",
      head,
      "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
      body
    ])

    :gen_tcp.close(socket)
  end

  defp reason(status) do
    Plug.Conn.Status.reason_phrase(status)
  rescue
    ArgumentError -> "Unknown"
  end
end
