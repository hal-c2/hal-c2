defmodule HalC2.JsonRpcConnectionPropTest do
  @moduledoc """
  `HalC2.JsonRpc.Connection` with a `:program` whose exit can fall anywhere among the
  calls its owner makes: before the program is told to exit, every call gets its
  answer; from then on every call fails with the program's exit and what it printed,
  whether it was written before the exit, failed to write, or found the connection
  already stopped (`Connection.gone/2`), and the connection stops with that error as its
  reason. Never a bare close, never an exit in the owner. A call is never told as unsent, by the
  mark `"unsent"` or by an exit for `gone/2`, when the program read it, and always is once
  the connection has stopped (hal-c2#4054). The same for a program the MC keeps
  (`:durable`), whose dying can also meet a write its helper fails on, with no end of
  output after it (hal-c2#3367).

  The program may end the connection the same way by answering with a message longer than
  its owner takes (`:max_message`), or in a line that is not JSON (`:strict`): that call
  and every later one fail with it.

  And the ids of the calls, near the largest an agent that counts in 32 bits takes and
  past those still waited on, before an upgrade or since: each is in range and its own.
  """

  # Not async: a kept program's run sets the MC's home and turns kept programs on.
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.JsonRpc.Connection

  @peer Path.expand("../../test/support/echo_rpc.py", __DIR__)
  @limit 2_000
  @said "Error: Missing optional dependency @openai/codex-darwin-arm64"

  property "a program's exit reaches every call made after it, however the race falls",
    numtests: HalC2.Prop.numtests(40),
    max_size: 12 do
    forall cmds <- commands(__MODULE__), do: run(cmds, [])
  end

  property "a kept program's exit reaches every call made after it, a failed write's too",
    numtests: HalC2.Prop.numtests(20),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      home = HalC2.Prop.scratch_home("conn")
      HalC2.Prop.put_env(:durable_programs, true)

      try do
        run(cmds, durable: "prop")
      after
        HalC2.Prop.restore_env()
        File.rm_rf!(home)
      end
    end
  end

  @max_id 2_147_483_647

  property "a call's id fits 32 bits and is no other open call's",
    numtests: HalC2.Prop.numtests(30),
    max_size: 12 do
    forall {next, earlier, calls} <-
             {near_the_end(), list(near_the_end()), list(elements(["id", "hold"]))} do
      {:ok, conn} =
        Connection.start_link(cmd: ["python3", "-u", @peer], handler: self(), program: "Peer")

      :sys.replace_state(
        conn,
        &%{&1 | next_id: next, earlier: Map.new(earlier, fn id -> {id, :before} end)}
      )

      {ids, open, _next} =
        Enum.reduce(calls, {[], MapSet.new(earlier), next}, fn method, {ids, open, next} ->
          expected = expected_id(next, open)
          reqids = Connection.request(conn, method, %{}, :call, :gen_server.reqids_new())
          sent = :sys.get_state(conn).last_sent

          if method == "id" do
            {{:reply, {:ok, %{"id" => ^sent}}}, :call, _} =
              :gen_server.receive_response(reqids, 5_000, true)

            {[{sent, expected} | ids], open, expected + 1}
          else
            {[{sent, expected} | ids], MapSet.put(open, sent), expected + 1}
          end
        end)

      Process.unlink(conn)
      Connection.stop(conn)
      flush(conn)

      (Enum.all?(ids, fn {sent, expected} -> sent == expected and sent in 1..@max_id end) and
         MapSet.size(open) ==
           MapSet.size(MapSet.new(earlier)) + Enum.count(calls, &(&1 == "hold")))
      |> when_fail(IO.puts("sent and expected, newest first: #{inspect(ids)}"))
    end
  end

  defp near_the_end, do: oneof([integer(1, 4), integer(@max_id - 3, @max_id)])

  # The first id not taken, from `next` on and round past the largest.
  defp expected_id(next, open) do
    next
    |> Stream.iterate(&if(&1 >= @max_id, do: 1, else: &1 + 1))
    |> Enum.find(&(&1 <= @max_id and &1 not in open))
  end

  defp run(cmds, opts) do
    Process.flag(:trap_exit, true)

    {:ok, conn} =
      Connection.start_link(
        [
          cmd: ["python3", "-u", @peer],
          handler: self(),
          program: "Peer",
          stderr_tail: true,
          strict: true,
          max_message: @limit
        ] ++
          opts
      )

    Process.put(:conn, {conn, Process.monitor(conn)})
    {history, state, result} = run_commands(__MODULE__, cmds)
    Connection.stop(conn)
    flush(conn)

    (result == :ok)
    |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
    |> aggregate(command_names(cmds))
  end

  defp flush(conn) do
    receive do
      {:EXIT, ^conn, _} -> flush(conn)
      {:DOWN, _, :process, ^conn, _} -> flush(conn)
      {:json_rpc, ^conn, _} -> flush(conn)
    after
      0 -> :ok
    end
  end

  # --- model: the exit code the program was told to exit with (`:too_large`: it sent a
  # message past the limit, `:not_json`: a line that is not JSON), and whether its stop
  # was seen

  def initial_state, do: %{exited: nil, down: false}

  def command(%{exited: nil}),
    do:
      oneof([
        {:call, __MODULE__, :call, [integer(1, 9)]},
        {:call, __MODULE__, :program_exit, [integer(1, 3), boolean()]},
        {:call, __MODULE__, :exit_unanswered, [integer(1, 3)]},
        {:call, __MODULE__, :answer_too_large, []},
        {:call, __MODULE__, :answer_not_json, []}
      ])

  def command(%{down: false}),
    do: oneof([{:call, __MODULE__, :call, [integer(1, 9)]}, {:call, __MODULE__, :await_down, []}])

  def command(_state), do: {:call, __MODULE__, :call, [integer(1, 9)]}

  def precondition(%{exited: code}, {:call, _, command, _})
      when command in [:program_exit, :exit_unanswered, :answer_too_large, :answer_not_json],
      do: code == nil

  def precondition(%{exited: code, down: down}, {:call, _, :await_down, _}),
    do: code != nil and not down

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :program_exit, [code, _close_first]}),
    do: %{state | exited: code}

  def next_state(state, _result, {:call, _, :exit_unanswered, [code]}),
    do: %{state | exited: code}

  def next_state(state, _result, {:call, _, :answer_too_large, _}),
    do: %{state | exited: :too_large}

  def next_state(state, _result, {:call, _, :answer_not_json, _}),
    do: %{state | exited: :not_json}

  def next_state(state, _result, {:call, _, :await_down, _}), do: %{state | down: true}
  def next_state(state, _result, _call), do: state

  def postcondition(%{exited: nil}, {:call, _, :call, [n]}, result),
    do: result == {:ok, %{"method" => "echo", "params" => %{"n" => n}}}

  def postcondition(%{exited: code, down: true}, {:call, _, :call, _}, result),
    do: result == {:gone, exit_error(code)}

  # The program reads nothing after its exit: whether the MC can prove it depends on the race.
  def postcondition(%{exited: code}, {:call, _, :call, _}, {kind, %{} = error})
      when code != nil and kind in [:error, :gone],
      do: Map.delete(error, "unsent") == exit_error(code)

  def postcondition(%{exited: code}, {:call, _, :call, _}, _result) when code != nil, do: false

  # It read this one.
  def postcondition(_state, {:call, _, :exit_unanswered, [code]}, result),
    do: result == {:error, exit_error(code)}

  def postcondition(_state, {:call, _, :answer_too_large, _}, result),
    do: result == {:error, exit_error(:too_large)}

  def postcondition(_state, {:call, _, :answer_not_json, _}, result),
    do: result == {:error, exit_error(:not_json)}

  def postcondition(%{exited: code}, {:call, _, :await_down, _}, reason),
    do: reason == {:shutdown, {:ended, exit_error(code)}}

  def postcondition(_state, _call, _result), do: true

  defp exit_error(:too_large),
    do: %{
      "message" => "Peer sent a message too large to read",
      "tooLarge" => true,
      "ended" => true
    }

  defp exit_error(:not_json),
    do: %{
      "message" => "Peer protocol operation 'decode-wire-message' failed.",
      "ended" => true
    }

  defp exit_error(code),
    do: %{
      "message" => "Peer process exited with code #{code}",
      "exitCode" => code,
      "stderr" => @said,
      "ended" => true
    }

  # --- commands, as the connection's owner makes them

  def call(n) do
    {conn, _ref} = Process.get(:conn)

    try do
      Connection.call(conn, "echo", %{"n" => n}, 5_000)
    catch
      :exit, reason ->
        {:error, error} = Connection.gone(conn, reason)
        {:gone, error}
    end
  end

  # With `close_first` the program closes its stdin, says so and exits a moment later: the
  # calls after it fail to write, and must still fail with the exit.
  def program_exit(code, close_first) do
    {conn, _ref} = Process.get(:conn)
    params = %{"code" => code, "said" => @said}

    if close_first,
      do: Connection.call(conn, "die", params),
      else: Connection.notify(conn, "exit", params)
  end

  # The program reads the call, and exits without an answer to it.
  def exit_unanswered(code) do
    {conn, _ref} = Process.get(:conn)
    Connection.call(conn, "exit", %{"code" => code, "said" => @said}, 5_000)
  end

  # The program answers in a message past the owner's limit, and runs on.
  def answer_too_large do
    {conn, _ref} = Process.get(:conn)
    Connection.call(conn, "echo", String.duplicate("x", @limit), 5_000)
  end

  # The program writes a line that is not JSON in the place of its answer, and runs on.
  def answer_not_json do
    {conn, _ref} = Process.get(:conn)
    Connection.call(conn, "print", %{"raw" => "Segmentation fault\n"}, 5_000)
  end

  # The connection's stop, so the calls after it find it gone.
  def await_down do
    {conn, ref} = Process.get(:conn)

    receive do
      {:DOWN, ^ref, :process, ^conn, reason} -> reason
    after
      5_000 -> :no_stop
    end
  end
end
