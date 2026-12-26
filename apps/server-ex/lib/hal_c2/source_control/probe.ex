defmodule HalC2.SourceControl.Probe do
  @moduledoc """
  The commands `server.discoverSourceControl` asks a tool with, and what a failed one
  means. A tool that is not found, one that is there but fails or hangs, one that says it
  is signed out, and one signed in are four different answers: a failed or slow check is
  never read as signed out (upstream #23410, #34777).

  Each command is stopped, with what it started, after `timeout/1`.
  """

  alias HalC2.SourceControl.{Cli, EnvTokens}

  @timeout 5_000
  # `az` starts slowly.
  @timeouts %{"az" => 20_000}
  @max_bytes 1024 * 1024
  @shown 240

  # What a CLI prints when it could not ask the host, which says nothing about the sign-in.
  @unreachable [
    "error sending request",
    "dial tcp",
    "timeout",
    "timed out",
    "connection refused",
    "connection reset",
    "no such host",
    "could not resolve",
    "network is unreachable",
    "tls:",
    "x509",
    "certificate"
  ]

  # What `gh`, `glab` and `az` print when there is no usable login, or (`invalid_grant`)
  # one that can no longer be renewed.
  @signed_out [
    "authentication failed",
    "invalid_grant",
    "not logged in",
    "auth login",
    "az login",
    "not been authenticated",
    "no token",
    "invalid token",
    "bad credentials",
    "unauthorized"
  ]

  @type failure :: %{
          path: String.t(),
          args: [String.t()],
          why: {:exit, integer} | {:timeout, pos_integer} | :not_started,
          said: String.t() | nil,
          output: String.t()
        }

  @doc """
  Runs `exe args`: `{:ok, stdout, stderr}` when it exits 0, `:absent` when there is no
  `exe` on the PATH, else `{:failed, failure}`. `opts`: `:cd` and `:env`. A failure's `said` is fit
  to show; its `output` is all of it, to be read and never sent anywhere. A token in the
  MC's environment is only given to a check of its own server (`EnvTokens`); `:env` is the
  environment instead, for a check with a token saved in Settings.
  """
  @spec run(String.t(), [String.t()], keyword) ::
          {:ok, String.t(), String.t()} | :absent | {:failed, failure}
  def run(exe, args, opts \\ []) do
    case path(exe) do
      nil -> :absent
      path -> ask(path, args, timeout(exe), opts, opts[:env] || EnvTokens.env(exe, args))
    end
  end

  @doc """
  How long one command of `exe` may take (ms): 5 seconds, or 20 for `az`.
  `config :hal_c2, :source_control_probe_timeout` replaces it, for every tool (a number)
  or by tool (`%{"gh" => 2_000}`).
  """
  @spec timeout(String.t()) :: pos_integer
  def timeout(exe) do
    default = Map.get(@timeouts, exe, @timeout)

    case Application.get_env(:hal_c2, :source_control_probe_timeout) do
      nil -> default
      %{} = by_tool -> Map.get(by_tool, exe, default)
      ms -> ms
    end
  end

  # Where `exe` is on the PATH, or nil.
  # `exe` is one of the MC's own tool names, never a client's.
  # sobelow_skip ["DOS.BinToAtom"]
  defp path(exe),
    do: System.find_executable(Application.get_env(:hal_c2, :"#{exe}_command", exe))

  defp ask(path, args, timeout, opts, env) do
    cd = if opts[:cd] && File.dir?(opts[:cd]), do: [cd: opts[:cd]], else: []

    failed =
      &{:failed,
       %{
         path: path,
         args: args,
         why: &1,
         said: said(&2),
         output: String.replace_invalid(Enum.join(&2, "\n"))
       }}

    case HalC2.Command.run(
           path,
           args,
           [timeout: timeout, max_bytes: @max_bytes, output: :truncate, env: env] ++ cd
         ) do
      {:ok, %{code: 0, stdout: out, stderr: err}} -> {:ok, out, err}
      {:ok, %{code: code, stdout: out, stderr: err}} -> failed.({:exit, code}, [out, err])
      {:error, {:timed_out, _}} -> failed.({:timeout, timeout}, [])
      {:error, {_, message}} -> failed.(:not_started, [message])
    end
  end

  @doc "The command that failed and how, with what it said."
  @spec describe(failure) :: String.t()
  def describe(%{path: path, args: args, why: why, said: said}) do
    what =
      case why do
        {:exit, code} -> "exited with status #{code}"
        {:timeout, ms} -> "timed out after #{ms} ms"
        :not_started -> "could not be started"
      end

    "`#{Enum.join([path | args], " ")}` #{what}" <> if(said, do: ": #{said}", else: "")
  end

  @doc "Whether the command ran to an exit and said there is no login, not that it failed."
  @spec signed_out?(failure) :: boolean
  def signed_out?(%{why: {:exit, _}, output: output}),
    do: not unreachable?(output) and String.contains?(String.downcase(output), @signed_out)

  def signed_out?(_failure), do: false

  @doc "Whether `text` says the host could not be reached."
  def unreachable?(text) when is_binary(text),
    do: String.contains?(String.downcase(text), @unreachable)

  def unreachable?(_text), do: false

  @doc """
  The last two lines of what a tool said (the first of `texts` given last that has any),
  but for those that print its token, without terminal colors, control characters,
  credentials or the home directory, at most
  #{@shown} characters; nil when it said nothing.
  """
  @spec said([String.t()]) :: String.t() | nil
  def said(texts) do
    texts |> Enum.reverse() |> Enum.find_value(&clean/1)
  end

  defp clean(text) do
    lines =
      text
      |> String.replace_invalid()
      |> String.replace(~r/\e\[[0-9;?]*[A-Za-z]/, "")
      |> String.split(~r/[\r\n]+/)
      |> Enum.map(&(&1 |> String.replace(~r/[\x00-\x1f\x7f]+/, " ") |> String.trim()))
      |> Enum.reject(&(&1 == "" or Cli.token_line?(&1)))
      |> Enum.take(-2)
      |> Enum.join(" ")
      |> Cli.redact_tokens()
      |> HalC2.Acp.Stderr.redact()
      |> HalC2.Redact.text()

    cond do
      lines == "" -> nil
      String.length(lines) > @shown -> "…" <> String.slice(lines, -@shown, @shown)
      true -> lines
    end
  end
end
