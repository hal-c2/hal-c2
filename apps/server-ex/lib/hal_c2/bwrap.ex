defmodule HalC2.Bwrap do
  @moduledoc """
  What every bubblewrap sandbox of the MC needs to know about this machine: where
  `bwrap` is, and whether it may create the namespaces a sandbox asks for. The agent
  sandbox (`HalC2.AgentSandbox.Bubblewrap`) and the plugin sandbox
  (`HalC2.Plugins.Sandbox`) share it.

  `purpose` names the sandbox in what the errors say ("Sandboxed plugin code", "The
  agent sandbox"). Whether bubblewrap may create namespaces is probed once and kept for
  the MC's life, so the plugin list can say it without starting a program each time; a
  sandbox that is about to start asks again when the last answer was a refusal, so a
  machine the user fixes works on the next try.
  """

  @doc """
  `bwrap` as found on PATH, on Linux only: `{:ok, path}` or `{:error, reason}`.
  `:os_type` in the application environment stands in for the OS in tests.
  """
  @spec executable(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def executable(purpose) do
    cond do
      Application.get_env(:hal_c2, :os_type, :os.type()) != {:unix, :linux} ->
        {:error, "#{purpose} runs only on Linux for now."}

      bwrap = find("bwrap") ->
        {:ok, bwrap}

      true ->
        {:error, "#{purpose} needs bubblewrap (bwrap), which this machine lacks."}
    end
  end

  @doc """
  A program on PATH, or nil. `:bwrap_paths` in the application environment (a map of
  name to path, `false` for missing) stands in for PATH in tests.
  """
  @spec find(String.t()) :: String.t() | nil
  def find(name) do
    case Application.get_env(:hal_c2, :bwrap_paths, %{}) do
      %{^name => false} -> nil
      %{^name => path} -> path
      _ -> System.find_executable(name)
    end
  end

  @doc """
  Whether `bwrap` may create the namespaces `namespaces` (bubblewrap's `--unshare-*`
  arguments) here, by running `true` in them: `:ok`, or `{:error, reason}` saying how
  to allow them. The answer is kept per `bwrap` and `namespaces`; `retry: true` probes
  again when the kept answer is a refusal, as a sandbox about to start does.
  """
  @spec namespaces(String.t(), [String.t()], String.t(), keyword) :: :ok | {:error, String.t()}
  def namespaces(bwrap, namespaces, purpose, opts \\ []) do
    key = {__MODULE__, bwrap, namespaces}

    answer =
      case :persistent_term.get(key, nil) do
        nil -> probe(key, bwrap, namespaces)
        :ok -> :ok
        refused -> if opts[:retry], do: probe(key, bwrap, namespaces), else: refused
      end

    case answer do
      :ok ->
        :ok

      {:refused, status, output} ->
        {:error,
         "#{purpose} needs unprivileged user namespaces, and bubblewrap could not create " <>
           "them here (status #{status}: #{output}). This machine's AppArmor likely blocks " <>
           "them, as Ubuntu 24.04 and later do: give bwrap an AppArmor profile, or set the " <>
           "sysctl kernel.apparmor_restrict_unprivileged_userns=0."}

      {:unrunnable, message} ->
        {:error, "#{purpose} could not run bubblewrap: #{message}"}
    end
  end

  # bubblewrap as found on PATH, with fixed arguments and no shell. A changed answer
  # only is stored: a `:persistent_term` write is costly, and the answer rarely changes.
  # sobelow_skip ["CI.System"]
  defp probe(key, bwrap, namespaces) do
    answer =
      try do
        case System.cmd(bwrap, namespaces ++ ~w(--ro-bind / / true), stderr_to_stdout: true) do
          {_, 0} -> :ok
          {output, status} -> {:refused, status, String.trim(output)}
        end
      rescue
        error in ErlangError -> {:unrunnable, Exception.message(error)}
      end

    if :persistent_term.get(key, nil) != answer, do: HalC2.PersistentTerm.put(key, answer)
    answer
  end
end
