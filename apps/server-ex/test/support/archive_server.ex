defmodule HalC2.Test.ArchiveServer do
  @moduledoc """
  A loopback server for one archive a registry agent is installed from, that answers
  wrongly: more than the MC takes, nothing, or a part of what it announced.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  @doc """
  Starts one and returns the archive's URL. `answer` is `{:announces, bytes}`, `:silent`
  or `:stalls`.
  """
  def start(answer) do
    test = self()

    # The listening socket belongs to the server, so it closes with it.
    start_supervised!(
      {Task,
       fn ->
         {:ok, listen} =
           :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}])

         {:ok, port} = :inet.port(listen)
         send(test, {__MODULE__, port})
         serve(listen, answer)
       end},
      id: make_ref()
    )

    port =
      receive do
        {__MODULE__, port} -> port
      after
        5_000 -> raise "the archive server did not start"
      end

    "http://127.0.0.1:#{port}/agent.tar.gz"
  end

  # The connections stay open: the MC is the one to give up.
  defp serve(listen, answer) do
    {:ok, socket} = :gen_tcp.accept(listen)
    {:ok, _request} = :gen_tcp.recv(socket, 0)

    case answer do
      {:announces, bytes} -> :gen_tcp.send(socket, head(bytes))
      :stalls -> :gen_tcp.send(socket, [head(1000), "half"])
      :silent -> :ok
    end

    serve(listen, answer)
  end

  defp head(bytes), do: "HTTP/1.1 200 OK\r\ncontent-length: #{bytes}\r\n\r\n"
end
