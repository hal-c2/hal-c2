defmodule HalC2.SourceControl.HttpTest do
  @moduledoc """
  What a host can answer the MC's own requests with (hal-c2#3895), said by a server that
  writes its bytes itself: a web server would not send a wrong length.
  """
  use ExUnit.Case, async: true

  alias HalC2.SourceControl.Http

  @mb 1024 * 1024
  @limit 8 * @mb
  @ok "HTTP/1.1 200 OK\r\n"

  # What `Http.request/4` gives for a server that runs `say.(socket)` once it has the
  # request. Asked from a process of its own, which must hold no message at the end, when
  # the server is done too; `sent` is what `say` gave back.
  defp ask(say, opts \\ []) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    {:ok, sent} = Agent.start_link(fn -> nil end)

    server =
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)
           request = head(socket, "")
           said = say.(socket)
           Agent.update(sent, fn _ -> %{request: request, said: said} end)
         end},
        id: make_ref()
      )

    {method, opts} = Keyword.pop(opts, :method, :get)

    {answer, left} =
      Task.await(
        Task.async(fn ->
          url = "http://127.0.0.1:#{port}/api/pulls?page=2&q=a%20b"
          answer = Http.request(method, url, [{"Authorization", "token t"}], opts)
          ref = Process.monitor(server)

          receive do
            {:DOWN, ^ref, _, _, _} -> :ok
          after
            20_000 -> flunk("the server is still sending")
          end

          {answer, Process.info(self(), :messages)}
        end),
        30_000
      )

    assert left == {:messages, []}
    {answer, Agent.get(sent, & &1)}
  end

  defp head(socket, read) do
    if read =~ "\r\n\r\n" do
      read
    else
      {:ok, more} = :gen_tcp.recv(socket, 0)
      head(socket, read <> more)
    end
  end

  defp say(socket, text) do
    :ok = :gen_tcp.send(socket, text)
    :gen_tcp.close(socket)
  end

  # Sends `piece` until the other side hangs up, or `most` bytes went: how many did.
  defp pour(socket, piece, most, sent \\ 0) do
    with true <- sent < most, :ok <- :gen_tcp.send(socket, piece) do
      pour(socket, piece, most, sent + byte_size(piece))
    else
      _ -> sent
    end
  end

  test "an answer comes with its status, its headers by lowercase name and its body" do
    {answer, %{request: request}} =
      ask(&say(&1, "#{@ok}Content-Length: 2\r\nLocation: /next\r\n\r\n{}"))

    assert {:ok, 200, %{"location" => "/next", "content-length" => "2"}, "{}"} = answer
    assert request =~ ~r{\AGET /api/pulls\?page=2&q=a%20b HTTP/1.1\r\n}
    assert request =~ ~r{\r\nauthorization: token t\r\n}i
    assert request =~ ~r{\r\nhost: 127.0.0.1:\d+\r\n}i
  end

  test "a body is sent as JSON, with its length" do
    created = "HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n"
    {answer, %{request: request}} = ask(&say(&1, created), method: :post, body: %{"a" => 1})

    assert {:ok, 201, _, ""} = answer
    assert request =~ ~r{\APOST }
    assert request =~ ~r{\r\ncontent-type: application/json\r\n}i
    assert request =~ ~r{\r\ncontent-length: 7\r\n}i
  end

  test "an early hint is not the answer, nor an answer without a body one that stalls" do
    hint = "HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\n"
    held = &(:ok = :gen_tcp.send(&1, "#{hint}HTTP/1.1 204 No Content\r\nX: y\r\n\r\n"))

    assert {{:ok, 204, %{"x" => "y"} = headers, ""}, _} = ask(held)
    refute Map.has_key?(headers, "link")
  end

  test "a body that says no length ends with the connection, or with its last chunk" do
    assert {{:ok, 200, _, "all of it"}, _} = ask(&say(&1, "#{@ok}\r\nall of it"))

    chunks = "#{@ok}Transfer-Encoding: chunked\r\n\r\n4\r\nall \r\n5\r\nof it\r\n0\r\n\r\n"
    assert {{:ok, 200, _, "all of it"}, _} = ask(&say(&1, chunks))
  end

  test "a body of exactly the limit is whole, and one byte more is refused" do
    body = String.duplicate("a", @limit)
    assert {{:ok, 200, _, ^body}, _} = ask(&say(&1, [@ok, "\r\n", body]))

    assert {{:error, :too_large}, _} =
             ask(fn socket -> :gen_tcp.send(socket, [@ok, "\r\n", body, "a"]) end)
  end

  test "a body over the limit is read no further, whatever it says of its length or status" do
    piece = String.duplicate("a", @mb)
    chunk = "#{Integer.to_string(@mb, 16)}\r\n#{piece}\r\n"

    for {head, piece} <- [
          {"#{@ok}\r\n", piece},
          {"#{@ok}Transfer-Encoding: chunked\r\n\r\n", chunk},
          {"#{@ok}Content-Length: #{1000 * @mb}\r\n\r\n", piece},
          {"HTTP/1.1 500 Internal Server Error\r\n\r\n", piece},
          {"HTTP/1.1 404 Not Found\r\nContent-Length: #{1000 * @mb}\r\n\r\n", piece}
        ] do
      {answer, %{said: sent}} =
        ask(fn socket ->
          :ok = :gen_tcp.send(socket, head)
          pour(socket, piece, 200 * @mb)
        end)

      assert answer == {:error, :too_large}, head
      # What the two ends' own buffers took is all that went past the limit.
      assert sent < 60 * @mb, "#{head} went on for #{div(sent, @mb)} MB"
    end
  end

  test "a length the body does not have is no whole answer, and no more than the length is read" do
    assert {{:error, "The host could not be reached: " <> _}, _} =
             ask(&say(&1, "#{@ok}Content-Length: 100\r\n\r\ncut sho"))

    assert {{:ok, 200, _, "ab"}, _} = ask(&say(&1, "#{@ok}Content-Length: 2\r\n\r\nabcdef"))
  end

  test "the time limit is over the whole answer, however steadily it comes" do
    drip = fn head ->
      fn socket ->
        :ok = :gen_tcp.send(socket, head)
        Stream.repeatedly(fn -> drop(socket) end) |> Enum.find(&(&1 != :ok))
      end
    end

    for head <- ["HTTP/1.1 200 ", "#{@ok}X: ", "#{@ok}\r\n", "HTTP/1.1 502 Bad Gateway\r\n\r\n"] do
      # Had it not hung up, the server would still be at it and `ask` would not return.
      assert {{:error, :timeout}, %{said: {:error, _}}} = ask(drip.(head), timeout: 300)
    end
  end

  # A byte every 20 ms, as a host does that never goes quiet for long.
  defp drop(socket) do
    receive do
    after
      20 -> :gen_tcp.send(socket, "a")
    end
  end

  test "a host that is not there, or an address that is none, is an error" do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)

    assert {:error, "The host could not be reached: " <> _} =
             Http.request(:get, "http://127.0.0.1:#{port}/", [])

    assert {:error, detail} = Http.request(:get, "nowhere", [])
    assert is_binary(detail)
  end
end
