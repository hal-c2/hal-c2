defmodule HalC2.OpencodeAsksPausePropTest do
  @moduledoc """
  The watcher of an OpenCode 1 server (`HalC2.Acp.OpenCode.Asks`), stepped without its
  process: whatever order its calls answer and fail in, it goes on for as long as the agent
  runs. After each failure it waits twice as long as after the one before, from the first
  pause up to 30 seconds, and from the first again once the server has said which sessions
  work, the last of what is asked of it on each connection. An event stream that ends is no
  failure, and counts neither way; one that goes silent is.

  The calls are answered here; the event stream is a connection to a socket of the test's,
  whose messages are made here too.
  """
  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Acp.OpenCode.{Activity, Asks}

  @longest 30_000
  @connected ~s(HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n) <>
               ~s(data: {"type":"server.connected"}\n\n)

  property "it never gives up, and its pause grows with the failures in a row" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, backlog: 1_024])
    {:ok, port} = :inet.port(listener)

    forall {first, happenings} <- {range(1, 5_000), list(happening())} do
      HalC2.Test.Env.put_app(:opencode_asks_pause_ms, first)
      start = {Asks.step(watcher(), :timeout), 0}

      {{action, _failures}, wrong} =
        Enum.reduce(happenings, {start, nil}, fn happening, {{action, failures}, wrong} ->
          {event, state, failures, pause} = event(happening, action, failures, first, port)
          action = Asks.step(state, event)
          {{action, failures}, wrong || wrong(action, pause)}
        end)

      # The stream left open, and what the watcher told its runtime.
      if stream = elem(action, tuple_size(action) - 1)[:stream],
        do: HalC2.Acp.OpenCode.hang_up(stream)

      flush()

      (wrong == nil)
      |> when_fail(IO.puts("#{inspect(wrong)}"))
      |> aggregate(happenings)
    end
  end

  defp happening, do: frequency([{4, :fails}, {5, :goes_on}, {1, :ends}])

  # What happens to a watcher that does `action`: the event it steps on, how often it has
  # then failed in a row, and the pause it owes, nil for none.
  defp event(:fails, {:call, _, state}, failures, first, _port),
    do: {{:called, {:error, "HTTP 503"}}, state, failures + 1, pause(failures + 1, first)}

  defp event(_, {:call, _, state}, failures, _first, port) do
    {answer, failures} =
      case state.doing do
        :folder -> {"/srv/a", failures}
        :listen -> {connect(port), failures}
        :list -> {[], failures}
        {:working, _at} -> {%{}, 0}
      end

    {{:called, {:ok, answer}}, state, failures, nil}
  end

  # A pause, over.
  defp event(_, {:receive, _, _, %{stream: nil} = state}, failures, _first, _port),
    do: {:timeout, state, failures, nil}

  defp event(:fails, {:receive, _, _, state}, failures, first, _port),
    do: {:timeout, state, failures + 1, pause(failures + 1, first)}

  defp event(happening, {:receive, _, _, state}, failures, first, _port) do
    {conn, phase} = state.stream
    socket = Mint.HTTP.get_socket(conn)

    cond do
      phase == :asked -> {{:message, {:tcp, socket, @connected}}, state, failures, nil}
      happening == :goes_on -> {{:message, {:tcp, socket, ": beat\n\n"}}, state, failures, nil}
      true -> {{:message, {:tcp_closed, socket}}, state, failures, pause(failures, first)}
    end
  end

  defp pause(failures, first),
    do: min(first * Integer.pow(2, max(failures - 1, 0)), @longest)

  # What is wrong with doing `action`, nil when nothing is.
  defp wrong({:call, _, _}, nil), do: nil
  defp wrong({:receive, _, _, %{stream: stream}}, nil) when stream != nil, do: nil
  defp wrong({:receive, %{DOWN: true}, pause, %{stream: nil}}, pause), do: nil
  defp wrong(action, pause), do: {:owed, pause, :does, action}

  defp connect(port) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http1])
    {:ok, conn, _ref} = Mint.HTTP.request(conn, "GET", "/event", [], nil)
    {conn, :asked}
  end

  defp flush do
    receive do
      {:opencode_asks, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp watcher do
    %{
      runtime: self(),
      conn: self(),
      server: %{url: "http://127.0.0.1:1", password: "pw"},
      session: "ses_own",
      grants: false,
      folder: nil,
      stream: nil,
      buffer: "",
      todo: [],
      doing: nil,
      activity: %Activity{},
      failures: 0
    }
  end
end
