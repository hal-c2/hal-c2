defmodule HalC2.Test.FakeTailscale do
  @moduledoc """
  The command for `fake_tailscale.py` over a JSON state file, as the
  `:tailscale_command` setting takes it. It names a real interpreter instead of
  the script's `python3` shebang: a version manager's shim on PATH rejects the
  scenario's fake HOME. `hung/1` is one that never answers.
  """

  @script Path.expand("fake_tailscale.py", __DIR__)

  def command(state) do
    ["env", "FAKE_TAILSCALE_STATE=#{state}", interpreter(), @script]
  end

  @doc "The arguments of each call of `command(state)`, oldest first."
  def calls_of(state) do
    case File.read(state <> ".calls") do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  @doc """
  A `tailscale` in `dir` that never answers and ignores SIGTERM, as the
  `:tailscale_command` setting takes it, and a watch on it for `await_gone/2`.

  A call writes its pid to `dir/pids` and holds the FIFO `dir/alive` open until it dies.
  `cat` reads the FIFO and exits once no call holds it, which the kernel brings about
  only when the call is gone, so its exit status is the receipt that nothing is left
  running. One call per watch: a second would wait for a reader that has gone.
  """
  def hung(dir, hang_on \\ :all) do
    fifo = Path.join(dir, "alive")
    script = Path.join(dir, "tailscale")
    {_, 0} = System.cmd("mkfifo", [fifo])

    # `exec` keeps one process, and an ignored signal stays ignored across it.
    hang = """
    echo $$ >>"$dir/pids"
    exec 3>"$dir/alive"
    trap '' TERM
    exec sleep 600
    """

    body =
      case hang_on do
        :all ->
          hang

        # Only `serve status` hangs; `status` names this machine, and any other call
        # (`serve --bg`) is written to `dir/other` and succeeds.
        :serve_status ->
          """
          case "$*" in
            "serve status --json")
          #{hang}
              ;;
            "status --json")
              echo '{"Self":{"DNSName":"box.tail.ts.net."}}'
              exit 0
              ;;
            *)
              echo "$*" >>"$dir/other"
              exit 0
              ;;
          esac
          """

        # Only `serve --bg` hangs, on a machine with nothing served yet.
        :serve ->
          """
          case "$*" in
            "status --json")
              echo '{"Self":{"DNSName":"box.tail.ts.net."}}'
              ;;
            "serve status --json")
              echo '{}'
              ;;
            *)
          #{hang}
              ;;
          esac
          """
      end

    File.write!(script, "#!/bin/sh\ndir=$(dirname \"$0\")\n" <> body)

    File.chmod!(script, 0o755)

    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [fifo]])
    {:os_pid, cat_pid} = Port.info(port, :os_pid)
    watch = %{command: [script], port: port, dir: dir}

    # A failed test leaves neither the reader nor a call behind.
    ExUnit.Callbacks.on_exit(fn ->
      pids = Enum.map([cat_pid | calls(watch)], &to_string/1)
      System.cmd("kill", ["-KILL" | pids], stderr_to_stdout: true)
    end)

    watch
  end

  @doc """
  Waits until no call of `hung/1`'s `tailscale` is running and returns their pids.
  `bound` only limits a failing wait; nothing waits on the clock to pass.
  """
  def await_gone(%{port: port} = watch, bound \\ 5_000) do
    receive do
      {^port, {:exit_status, 0}} -> calls(watch)
    after
      bound ->
        ExUnit.Assertions.flunk(
          "a Tailscale call is still running #{bound} ms on, or never started: #{inspect(calls(watch))}"
        )
    end
  end

  @doc "The arguments of the calls to `hung(dir, :serve_status)` that did not hang."
  def other_calls(%{dir: dir}) do
    case File.read(Path.join(dir, "other")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, _} -> []
    end
  end

  defp calls(%{dir: dir}) do
    case File.read(Path.join(dir, "pids")) do
      {:ok, text} -> text |> String.split() |> Enum.map(&String.to_integer/1)
      {:error, _} -> []
    end
  end

  defp interpreter do
    # PATH entries that are shim directories (mise, asdf, pyenv, rtx) are skipped.
    dirs =
      for dir <- String.split(System.get_env("PATH", ""), ":", trim: true),
          not String.contains?(dir, "shims"),
          do: dir

    Enum.find_value(dirs, "python3", fn dir ->
      path = Path.join(dir, "python3")
      File.regular?(path) && path
    end)
  end
end
