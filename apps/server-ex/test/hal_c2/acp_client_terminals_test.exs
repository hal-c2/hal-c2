defmodule HalC2.AcpClientTerminalsTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.ClientTerminals, as: Terminals
  alias HalC2.Acp.ClientTerminals.Output

  @session "s-1"
  @moduletag :tmp_dir

  setup ctx do
    {:ok, pid} = Terminals.start_link(thread_id: "t-#{System.unique_integer([:positive])}")
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    %{pid: pid, dir: ctx.tmp_dir}
  end

  defp sh(ctx, script, more \\ %{}) do
    spec = Map.merge(%{command: "sh", args: ["-c", script], cwd: ctx.dir}, more)
    Terminals.create(ctx.pid, Map.get(more, :session, @session), spec)
  end

  defp answer(pid, request) do
    assert_receive {:client_terminals, ^pid, {:answer, ^request, result}}, 10_000
    result
  end

  defp exit_of(ctx, id) do
    ref = make_ref()
    :ok = Terminals.wait(ctx.pid, @session, id, ref)
    answer(ctx.pid, ref)
  end

  # The pid a command wrote to `file`, once it has.
  defp pid_in(ctx, file) do
    path = Path.join(ctx.dir, file)

    case File.read(path) do
      {:ok, text} when text != "" -> text |> String.trim() |> String.to_integer()
      _ -> Process.sleep(5) && pid_in(ctx, file)
    end
  end

  defp alive?(os_pid), do: Exile.Process.Nif.nif_is_os_pid_alive(os_pid)

  test "a command's output and exit code", ctx do
    {:ok, id} = sh(ctx, "echo out; echo err >&2; exit 3")
    assert exit_of(ctx, id) == %{"exitCode" => 3, "signal" => nil}
    assert {:ok, output} = Terminals.output(ctx.pid, @session, id)
    assert output["output"] |> String.split() |> Enum.sort() == ["err", "out"]
    refute output["truncated"]
    assert output["exitStatus"] == %{"exitCode" => 3, "signal" => nil}
  end

  test "a wait returns when the command exits though a child it left holds its output", ctx do
    {:ok, id} = sh(ctx, "echo hi; sleep 60 & echo $! > child")
    started = System.monotonic_time(:millisecond)
    assert exit_of(ctx, id) == %{"exitCode" => 0, "signal" => nil}
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert {:ok, %{"output" => "hi\n"}} = Terminals.output(ctx.pid, @session, id)

    child = pid_in(ctx, "child")
    assert alive?(child)
    :ok = Terminals.release(ctx.pid, @session, id, :released)
    assert answer(ctx.pid, :released) == %{}
    refute alive?(child)
  end

  test "a signal is reported in place of an exit code", ctx do
    {:ok, id} = sh(ctx, "kill -TERM $$")
    assert exit_of(ctx, id) == %{"exitCode" => nil, "signal" => "SIGTERM"}
  end

  test "a command that ignores a stop is killed when its time is up", ctx do
    Application.put_env(:hal_c2, :acp_terminal_kill_ms, 100)
    on_exit(fn -> Application.delete_env(:hal_c2, :acp_terminal_kill_ms) end)
    {:ok, id} = sh(ctx, "trap '' TERM; echo $$ > pid; while :; do sleep 0.05; done")
    pid_in(ctx, "pid")
    :ok = Terminals.kill(ctx.pid, @session, id)
    assert exit_of(ctx, id) == %{"exitCode" => nil, "signal" => "SIGKILL"}
  end

  test "a command that cannot start is named and counts for nothing", ctx do
    for _ <- 1..70 do
      assert Terminals.create(ctx.pid, @session, %{
               command: "no-such-tool",
               args: [],
               cwd: ctx.dir
             }) ==
               {:error, "Could not start terminal command 'no-such-tool'."}
    end

    assert {:error, "Could not start terminal command 'sh'."} =
             sh(%{ctx | dir: Path.join(ctx.dir, "gone")}, "true")

    assert {:ok, _} = sh(ctx, "true")
  end

  test "a terminal is known to its own session, until it is released", ctx do
    {:ok, id} = sh(ctx, "echo hi")
    exit_of(ctx, id)

    for call <- [&Terminals.output/3, &Terminals.kill/3],
        do: assert(call.(ctx.pid, "s-2", id) == :unknown)

    assert Terminals.wait(ctx.pid, "s-2", id, :w) == :unknown
    assert Terminals.release(ctx.pid, "s-2", id, :r) == :unknown
    :ok = Terminals.release(ctx.pid, @session, id, :released)
    answer(ctx.pid, :released)
    assert Terminals.output(ctx.pid, @session, id) == :unknown
    assert Terminals.show(ctx.pid, id) == %{text: "hi\n", total: 3, running: false}
    assert Terminals.show(ctx.pid, "t-9") == nil
  end

  test "stopping the terminals stops what runs, what it left, and answers each wait", ctx do
    {:ok, one} = sh(ctx, "echo $$ > one; exec sleep 60")
    {:ok, two} = sh(ctx, "trap '' TERM; echo $$ > two; while :; do sleep 0.05; done")
    {:ok, _} = sh(ctx, "sleep 60 & echo $! > left")
    :ok = Terminals.wait(ctx.pid, @session, one, :one)
    :ok = Terminals.wait(ctx.pid, @session, two, :two)
    pids = for file <- ~w(one two left), do: pid_in(ctx, file)
    :ok = Terminals.stop(ctx.pid)
    refute Enum.any?(pids, &alive?/1)
    assert_received {:client_terminals, _, {:answer, :one, %{"signal" => "SIGTERM"}}}
    assert_received {:client_terminals, _, {:answer, :two, %{"signal" => "SIGKILL"}}}
    refute_received {:client_terminals, _, {:answer, _, _}}
  end

  test "what runs ends with the process, however it goes", ctx do
    Process.unlink(ctx.pid)
    {:ok, _} = sh(ctx, "sleep 60 & echo $! > left; echo $$ > main; wait")
    pids = for file <- ~w(left main), do: pid_in(ctx, file)
    [{_, %{guard: guard}}] = Enum.to_list(:sys.get_state(ctx.pid).terminals)
    ref = Process.monitor(guard)
    Process.exit(ctx.pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 10_000
    refute Enum.any?(pids, &alive?/1)
  end

  test "a shown terminal tells when it prints and when it ends", ctx do
    {:ok, id} =
      sh(
        ctx,
        "while ! [ -e go ]; do sleep 0.01; done; echo hi; while ! [ -e end ]; do sleep 0.01; done"
      )

    assert Terminals.show(ctx.pid, id) == %{text: "", total: 0, running: true}
    File.touch!(Path.join(ctx.dir, "go"))
    assert_receive {:client_terminals, _, {:output, ^id}}, 10_000
    assert Terminals.show(ctx.pid, id, 1) == %{text: "i\n", total: 3, running: true}
    File.touch!(Path.join(ctx.dir, "end"))
    assert_receive {:client_terminals, _, {:ended, ^id}}, 10_000
  end

  test "a command gets the agent's variables and its own, and none of the MC's", ctx do
    {:ok, pid} = Terminals.start_link(env: [{"ACME_KEY", "k"}, {"SHARED", "agent"}])
    System.put_env("HAL_C2_CLIENT_TERMINALS_TEST", "mc")
    on_exit(fn -> System.delete_env("HAL_C2_CLIENT_TERMINALS_TEST") end)

    {:ok, id} =
      Terminals.create(pid, @session, %{
        command: "sh",
        args: ["-c", ~s(echo "$ACME_KEY $SHARED [$HAL_C2_CLIENT_TERMINALS_TEST]"; pwd)],
        cwd: ctx.dir,
        env: [{"SHARED", "own"}]
      })

    :ok = Terminals.wait(pid, @session, id, :w)
    answer(pid, :w)
    assert {:ok, %{"output" => output}} = Terminals.output(pid, @session, id)
    assert output == "k own []\n#{ctx.dir}\n"
    refute inspect(:sys.get_status(pid), limit: :infinity) =~ "ACME_KEY"
  end

  test "a command without arguments is a line of shell only where the agent sends such", ctx do
    line = %{command: "echo one | tr a-z A-Z", args: [], cwd: ctx.dir}
    assert {:error, _} = Terminals.create(ctx.pid, @session, line)
    {:ok, pid} = Terminals.start_link(shell: true)
    {:ok, id} = Terminals.create(pid, @session, line)
    :ok = Terminals.wait(pid, @session, id, :w)
    answer(pid, :w)
    assert {:ok, %{"output" => "ONE\n"}} = Terminals.output(pid, @session, id)
  end

  describe "output" do
    test "keeps a character split over reads, whatever the other stream prints between" do
      <<first, rest::binary>> = "€"
      out = Output.new(100) |> Output.add(:stdout, <<first>>) |> Output.add(:stderr, "X")
      assert Output.text(out) == "X"
      assert out |> Output.add(:stdout, rest) |> Output.text() == "X€"
      assert out |> Output.close() |> Output.text() == "X\uFFFD"
    end

    test "keeps the newest bytes, from a whole character" do
      out = Output.new(5) |> Output.add(:stdout, "a€€b")
      assert Output.text(out) == "€b"
      assert Output.truncated?(out)
      refute Output.new(5) |> Output.add(:stdout, "abcde") |> Output.truncated?()
    end
  end

  # Regression: what the user is shown started and ended wherever the bytes read did.
  test "output that is cut starts after the colour code the cut lands in" do
    for into <- 1..4 do
      rest = String.duplicate("x", 100 - (5 - into))
      output = Output.new(100) |> Output.add(:stdout, "before\e[31m" <> rest)
      assert Output.text(output) == rest
      assert Output.since(output, 0, 100) == rest
    end
  end

  test "output since a point goes on exactly from there" do
    output = Output.new(100) |> Output.add(:stdout, "red \e[3")
    shown = Output.since(output, 0, 100)
    output = Output.add(output, :stdout, "1mhot")
    assert shown <> Output.since(output, byte_size(shown), 100) == "red \e[31mhot"
    assert Output.since(output, 13, 100) == ""
  end
end
