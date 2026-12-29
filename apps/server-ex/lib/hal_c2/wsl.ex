defmodule HalC2.Wsl do
  @moduledoc """
  What an MC running inside WSL knows about the Windows host around it: its name
  (`cmd.exe /c hostname`) and the TCP ports its programs listen on (`netstat.exe`). WSL
  runs Windows programs from the PATH, so both are plain commands.

  Under WSL's default networking Windows reaches the distro through `localhost`, so a
  port a Windows program already holds makes a pairing link reach the wrong server
  (upstream #22962), and a distro's label needs its Windows host to tell two apart
  (upstream #22629).

  `config :hal_c2, wsl: true | false` stands in for the kernel check in tests.
  """

  # Candidates after the default port, so a busy default never leaves the MC without one.
  @port_span 100
  # Windows programs start slowly on a cold distro; the answer is only an improvement,
  # so a late one is left out rather than waited for.
  @command_ms 5_000
  # How soon a failed host read is tried again.
  @retry_ms 60_000

  @doc "Whether this MC runs under WSL: Microsoft's Linux kernel."
  def wsl? do
    case Application.fetch_env(:hal_c2, :wsl) do
      {:ok, value} ->
        value == true

      :error ->
        case File.read("/proc/sys/kernel/osrelease") do
          {:ok, release} -> String.contains?(String.downcase(release), "microsoft")
          _ -> false
        end
    end
  end

  @doc """
  The label of an MC under WSL: its Windows host's name and the distro, `HOST (WSL: Ubuntu)`.
  Nil when this is not WSL or the host does not say.
  """
  def label do
    with true <- wsl?(),
         host when is_binary(host) <- windows_host() do
      case System.get_env("WSL_DISTRO_NAME") do
        distro when distro in [nil, ""] -> "#{host} (WSL)"
        distro -> "#{host} (WSL: #{distro})"
      end
    else
      _ -> nil
    end
  end

  @doc """
  The port to serve on when none was configured: `default` unless a Windows program
  listens on it, else the next one above that neither Windows nor this distro uses.
  """
  def serve_port(default) do
    if wsl?() and default > 0 do
      case windows_ports() do
        taken when taken != [] ->
          if default in taken do
            Enum.find(default..(default + @port_span), default, &(&1 not in taken and free?(&1)))
          else
            default
          end

        _ ->
          default
      end
    else
      default
    end
  end

  # A name that was read is kept: a host does not rename itself while the MC runs. A failed
  # read (a cold distro past the timeout, a non-zero exit) is not kept, and is retried at
  # most once per `@retry_ms` so a Windows that keeps failing does not cost every label
  # read the full command timeout. The time of the last failure lives in an `:atomics`
  # whose reference is stored once, so a failure writes no persistent term.
  defp windows_host do
    case :persistent_term.get({__MODULE__, :host}, nil) do
      host when is_binary(host) -> host
      nil -> retry_host()
    end
  end

  defp retry_host do
    failed_at = failed_at()
    now = System.monotonic_time(:millisecond)

    if :atomics.get(failed_at, 2) == 0 or now - :atomics.get(failed_at, 1) >= retry_ms() do
      case read_host() do
        host when is_binary(host) ->
          HalC2.PersistentTerm.put({__MODULE__, :host}, host)
          host

        _ ->
          :atomics.put(failed_at, 1, now)
          :atomics.put(failed_at, 2, 1)
          nil
      end
    end
  end

  defp failed_at do
    case :persistent_term.get({__MODULE__, :failed_at}, nil) do
      nil ->
        ref = :atomics.new(2, signed: true)
        HalC2.PersistentTerm.put({__MODULE__, :failed_at}, ref)
        ref

      ref ->
        ref
    end
  end

  defp retry_ms, do: Application.get_env(:hal_c2, :wsl_retry_ms, @retry_ms)

  defp read_host do
    case run("cmd.exe", ["/c", "hostname"]) do
      {:ok, text} -> text |> String.split(["\r", "\n"], trim: true) |> List.first()
      _ -> nil
    end
  end

  @doc "The TCP ports Windows programs listen on; empty when Windows does not say."
  def windows_ports do
    case run("netstat.exe", ["-an", "-p", "TCP"]) do
      {:ok, text} ->
        for line <- String.split(text, ["\r", "\n"], trim: true),
            [_, port] <- [Regex.run(~r/^\s*TCP\s+\S+:(\d+)\s+\S+\s+LISTENING/i, line)],
            do: String.to_integer(port)

      _ ->
        []
    end
  end

  # A port this distro can bind on every address, which is how the MC may be asked to listen
  # where the machine's policy lets other devices connect.
  defp free?(port) do
    ip = if HalC2.ManagedPolicy.Limits.remote_refusal(), do: {127, 0, 0, 1}, else: {0, 0, 0, 0}

    case :gen_tcp.listen(port, ip: ip) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        false
    end
  end

  # sobelow_skip ["CI.System"]
  # The commands are fixed names looked up on the PATH, with fixed arguments.
  defp run(command, args) do
    with path when is_binary(path) <- HalC2.Executable.find(command) do
      task = Task.async(fn -> System.cmd(path, args, stderr_to_stdout: true) end)

      case Task.yield(task, @command_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, {text, 0}} -> {:ok, text}
        _ -> :error
      end
    else
      _ -> :error
    end
  end
end
