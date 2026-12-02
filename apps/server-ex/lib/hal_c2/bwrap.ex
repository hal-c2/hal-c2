defmodule HalC2.Bwrap do
  @moduledoc """
  What every bubblewrap sandbox of the MC needs to know about this machine: where
  `bwrap` is, and whether it may create the namespaces a sandbox asks for. The agent
  sandbox (`HalC2.AgentSandbox.Bubblewrap`) uses it, and so can the plugin sandbox of
  #1911, whose checks these are.

  `purpose` names the sandbox in what the errors say ("Sandboxed plugin code", "The
  agent sandbox"). Nothing is cached: a check takes milliseconds, and a machine the
  user fixes works at once.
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
  to allow them.
  """
  # bubblewrap as found on PATH, with fixed arguments and no shell.
  # sobelow_skip ["CI.System"]
  @spec namespaces(String.t(), [String.t()], String.t()) :: :ok | {:error, String.t()}
  def namespaces(bwrap, namespaces, purpose) do
    case System.cmd(bwrap, namespaces ++ ~w(--ro-bind / / true), stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {output, status} ->
        {:error,
         "#{purpose} needs unprivileged user namespaces, and bubblewrap could not create " <>
           "them here (status #{status}: #{String.trim(output)}). Ubuntu 24.04 and later " <>
           "block them with AppArmor: give bwrap an AppArmor profile, or set the sysctl " <>
           "kernel.apparmor_restrict_unprivileged_userns=0."}
    end
  rescue
    error in ErlangError ->
      {:error, "#{purpose} could not run bubblewrap: #{Exception.message(error)}"}
  end
end
