defmodule HalC2.SourceControl.Cli do
  @moduledoc """
  Runs a source control host's CLI (`glab`, `az`, `tea`, `fj`, ...): bounded in time
  and output, and a failure named for what the host said.
  `Application.get_env(:hal_c2, :"<exe>_command")` stands in for the CLI.
  """

  alias HalC2.Git.Contained
  alias HalC2.SourceControl.{EnvTokens, Glab}

  @timeout 30_000
  @max_bytes 8 * 1024 * 1024

  @typedoc """
  Why a run failed: the CLI is not installed, did not answer in time, answered with too
  much, or exited non-zero as one of the kinds `classify/2` names.
  """
  @type reason ::
          :missing
          | :timeout
          | :too_large
          | :unauthenticated
          | :rate_limited
          | :not_found
          | :failed

  @doc """
  Runs `exe args`: `{:ok, stdout, stderr}` when it exits 0, else
  `{:error, {reason, detail}}` with what the CLI said. Options: `:cd`, `:input`
  (stdin), `:env`, `:timeout` (ms, default 30 s), `:max_bytes` (stdout, default 8 MB)
  and `:host`, the GitLab host a `glab` command is for (`GITLAB_HOST`): without it a
  command that names no host goes to the one glab picks from the checkout's remotes or
  the MC's environment, which need not be where the merge request was found
  (upstream #23695). A token in the MC's environment reaches a CLI only for its own
  server, whatever `:env` says (`HalC2.SourceControl.EnvTokens`). `:any_exit` takes what a
  command that exits non-zero printed as its answer: `glab auth status` does when one of
  several servers is not signed in to.

  A `glab api` call goes through its host's rate limit (`HalC2.SourceControl.Glab`); it
  cannot take `--paginate`, whose pages each print their own headers.
  """
  @spec run(String.t(), [String.t()], keyword) ::
          {:ok, binary, binary} | {:error, {reason, String.t()}}
  def run(exe, args, opts \\ []) do
    case executable(exe) do
      nil -> {:error, {:missing, "#{exe} is not installed"}}
      path -> run(exe, path, args, opts)
    end
  end

  @doc "Where the CLI `exe` is on this machine, or `nil` when it is not installed."
  @spec executable(String.t()) :: String.t() | nil
  def executable(exe),
    do: System.find_executable(Application.get_env(:hal_c2, :"#{exe}_command", exe))

  defp run("glab", path, ["api" | _] = args, opts) do
    Glab.api(opts[:host], fn ->
      case command("glab", path, args ++ ["--include"], opts) do
        {:ok, %{stdout: out} = ran} ->
          {head, body} = HalC2.GitHub.head(out)
          {head, answer({:ok, %{ran | stdout: body}}, "glab", opts)}

        failed ->
          {nil, answer(failed, "glab", opts)}
      end
    end)
  end

  defp run(exe, path, args, opts), do: exe |> command(path, args, opts) |> answer(exe, opts)

  # A CLI that writes past the limit is stopped there rather than read to its deadline.
  defp command(exe, path, args, opts) do
    host = if exe == "glab", do: opts[:host] || EnvTokens.gitlab_host()
    args = if exe == "glab", do: EnvTokens.aim(args, host), else: args

    run = fn cd, env ->
      run_opts =
        [
          timeout: opts[:timeout] || @timeout,
          max_bytes: opts[:max_bytes] || @max_bytes,
          env: EnvTokens.env(exe, args, host: host, env: opts[:env]) ++ env,
          input: opts[:input]
        ] ++ if(cd, do: [cd: cd], else: [])

      HalC2.Command.run(path, args, run_opts)
    end

    cd = if opts[:cd] && File.dir?(opts[:cd]), do: opts[:cd]

    with {:error, reason} when is_binary(reason) <- Contained.for_cli(exe, cd, run),
         do: {:error, {:not_started, reason}}
  end

  defp answer(ran, exe, opts) do
    any_exit? = opts[:any_exit] == true

    case ran do
      {:ok, %{code: 0, stdout: out, stderr: err}} ->
        {:ok, out, err}

      {:ok, %{stdout: out, stderr: err}} when any_exit? ->
        {:ok, out, err}

      {:ok, %{stdout: out, stderr: err}} ->
        {:error, {classify(exe, err), first_line(err) || first_line(out) || "#{exe} failed"}}

      {:error, {:output_limit, _}} ->
        {:error,
         {:too_large,
          "#{exe} produced more than #{opts[:max_bytes] || @max_bytes} bytes of output"}}

      {:error, {:timed_out, _}} ->
        {:error, {:timeout, "#{exe} did not answer in time"}}

      {:error, {:not_started, message}} ->
        {:error, {:failed, message}}
    end
  end

  @doc """
  What a CLI's non-zero exit means, from what it printed on stderr.
  """
  def classify(exe, stderr) do
    said = String.downcase(stderr)

    cond do
      String.contains?(said, [
        "authentication failed",
        "not logged in",
        "gh auth login",
        "glab auth login",
        "az devops login",
        "please run az login",
        "no oauth token",
        # An OAuth login glab can no longer renew (upstream #27511).
        "invalid_grant",
        "unauthorized"
      ]) ->
        :unauthenticated

      String.contains?(said, [
        "api rate limit",
        "rate limit exceeded",
        "secondary rate limit",
        "too many requests",
        "http 429",
        # Azure DevOps throttling, which `az` reports without an HTTP status (upstream #35929).
        "tf400733"
      ]) ->
        :rate_limited

      not_found?(exe, said) ->
        :not_found

      true ->
        :failed
    end
  end

  defp not_found?("gh", said),
    do:
      String.contains?(said, [
        "could not resolve to a pullrequest",
        "repository.pullrequest",
        "no pull requests found for branch",
        "pull request not found"
      ])

  defp not_found?("glab", said), do: String.contains?(said, ["not found", "404"])

  defp not_found?("az", said),
    do:
      String.contains?(said, "pull request") and
        String.contains?(said, ["not found", "does not exist"])

  defp not_found?(_exe, _said), do: false

  # "- Token: gho_…", "✓ Token found: …", "- Token scopes: …" of an auth status.
  @token_line ~r/^\W*token\b[^:]*:/iu
  # The hosts' own tokens, wherever else a tool prints one.
  @token ~r/\b(?:gh[a-z]_|github_pat_|gl[a-z]+-)[A-Za-z0-9_-]{16,}/

  @doc """
  The first line of `text` that says something, trimmed, or nil: what clients are shown
  of a tool's output, so a line with its token is passed over and any other token in it
  replaced.
  """
  def first_line(text) do
    text
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(&1 != "" and not token_line?(&1)))
    |> then(&(&1 && redact_tokens(&1)))
  end

  @doc "Whether `line` is one an auth status prints its token, or its scopes, on."
  def token_line?(line), do: Regex.match?(@token_line, line)

  @doc "`text` with every token of a hosting service replaced."
  def redact_tokens(text), do: Regex.replace(@token, text, "[REDACTED]")
end
