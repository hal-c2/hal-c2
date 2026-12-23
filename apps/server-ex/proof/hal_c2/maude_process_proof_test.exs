defmodule HalC2.MaudeProcessProofTest do
  # No model of the MC here: that the Maude of a proof does not outlive its VM.
  use ExUnit.Case, async: true

  @moduletag timeout: 60_000

  # What HalC2.Proof.pool_spec/1 needs of the machine: a setpriv with --pdeathsig.
  if match?({:unix, :linux}, :os.type()) and System.find_executable("setpriv") != nil and
       match?({_, 0}, System.cmd("setpriv", ~w(--pdeathsig KILL true), stderr_to_stdout: true)) do
    @tag :tmp_dir
    test "Maude dies with a VM that is killed while it searches", %{tmp_dir: dir} do
      script = Path.join(dir, "vm.exs")

      # Rewrites forever, so Maude never gets back to reading its input.
      File.write!(script, """
      {:ok, _} = Application.ensure_all_started(:ex_maude)
      Application.put_env(:ex_maude, :maude_path, #{inspect(Application.fetch_env!(:ex_maude, :maude_path))})
      {:ok, _} = Supervisor.start_link([HalC2.Proof.pool_spec(Spin)], strategy: :one_for_one)

      :ok =
        ExMaude.load_module(
          "mod SPIN is sort S . ops a b : -> S . rl a => b . rl b => a . endm",
          pool: Spin
        )

      maude = ExMaude.Pool.transaction(&:sys.get_state(&1).os_pid, pool: Spin)
      spawn(fn -> ExMaude.execute("rew a .", pool: Spin, timeout: 60_000) end)
      IO.puts("pids \#{System.pid()} \#{maude}")
      # Ends with the test, should it fail before killing this VM.
      IO.read(:line)
      """)

      paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 4096},
          args: paths ++ [script]
        ])

      {vm, maude} = pids(port)
      on_exit(fn -> Enum.each([vm, maude], &kill/1) end)

      # A scheduler or a helper thread of the VM ending could not fire the signal.
      parent = field(maude, "PPid")
      assert File.read!("/proc/#{parent}/comm") == "erl_child_setup\n"
      assert field(parent, "Threads") == "1"

      busy_from = cpu_ticks(maude)
      # Only the search uses this much. The test's timeout bounds the wait.
      Enum.find(Stream.interval(20), fn _ -> cpu_ticks(maude) > busy_from + 20 end)

      kill(vm)
      assert_receive {^port, {:exit_status, _}}, 10_000
      # `tail --pid` returns once the process is gone, which nothing tells us of one
      # that is not our child.
      {_, status} = System.cmd("timeout", ~w(2 tail --pid=#{maude} -s 0.05 -f /dev/null))
      assert status == 0, "Maude outlived its VM"
    end

    defp pids(port) do
      receive do
        {^port, {:data, {:eol, "pids " <> pids}}} ->
          [vm, maude] = String.split(pids)
          {vm, maude}

        {^port, {:data, _}} ->
          pids(port)

        {^port, {:exit_status, status}} ->
          flunk("the VM ended with #{status}")
      after
        30_000 -> flunk("the VM did not start its Maude")
      end
    end

    defp kill(pid), do: System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)

    defp field(pid, name) do
      [_, value] = Regex.run(~r/^#{name}:\s+(\S+)/m, File.read!("/proc/#{pid}/status"))
      value
    end

    # User and system time: the 14th and 15th fields of stat.
    defp cpu_ticks(pid) do
      [_, rest] = String.split(File.read!("/proc/#{pid}/stat"), ") ", parts: 2)
      fields = String.split(rest)
      String.to_integer(Enum.at(fields, 11)) + String.to_integer(Enum.at(fields, 12))
    end
  end
end
