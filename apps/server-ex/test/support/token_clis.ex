defmodule HalC2.Test.TokenClis do
  @moduledoc """
  A `gh` and a `glab` that answer nothing and write down how they were called: their
  arguments, the server their environment names and which token variables they were
  given, by name. A token's value is never written.
  """

  import HalC2.Test.Shell, only: [sh: 1]

  @gh ~w(GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN)
  @glab ~w(GITLAB_TOKEN GITLAB_ACCESS_TOKEN OAUTH_TOKEN JOB_TOKEN CI_JOB_TOKEN)
  @said ~w(GH_HOST GH_REPO GITLAB_HOST GITLAB_REPO)
  @configured ~w(GITLAB_URI GL_HOST GITLAB_CI CI_SERVER_FQDN GLAB_ENABLE_CI_AUTOLOGIN
                 GLAB_IS_OAUTH2 XDG_CONFIG_HOME XDG_CONFIG_DIRS)

  @doc "The variables `exe` takes a token from."
  def tokens("gh"), do: @gh
  def tokens("glab"), do: @glab

  @doc """
  The OS environment a test of the two starts from, `{name, value or nil}`: `dir` holds
  their configuration and the home, and nothing of this machine's is left.
  """
  def clean_env(dir) do
    for(name <- @gh ++ @glab ++ @said ++ @configured, do: {name, nil}) ++
      for name <- ~w(HOME GH_CONFIG_DIR GLAB_CONFIG_DIR), do: {name, dir}
  end

  @doc "Writes the two into `dir`: `%{\"gh\" => path, \"glab\" => path}`. `say` is shell text."
  def install(dir, say \\ "") do
    names = Enum.join(@gh ++ @glab, " ")
    said = Enum.map_join(@said, " ", &~s("$#{&1}"))

    for exe <- ~w(gh glab), into: %{} do
      path = Path.join(dir, exe)

      # One write per call: the MC runs several at once.
      File.write!(path, """
      #!/bin/sh
      held=
      for name in #{names}; do
        eval "value=\\${$name-}"
        [ -n "$value" ] && held="$held $name"
      done
      line=$(printf '%s\\037' #{exe} "$held" #{said} "$@")
      printf '%s\\n' "$line" >> #{sh(log(dir))}
      #{say}
      """)

      File.chmod!(path, 0o755)
      {exe, path}
    end
  end

  @doc "Every call since `install/2` or `forget/1`, oldest first."
  def calls(dir) do
    case File.read(log(dir)) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&call/1)
      {:error, :enoent} -> []
    end
  end

  @doc "Forgets the calls so far."
  def forget(dir), do: File.rm(log(dir))

  defp call(line) do
    [exe, held, gh_host, gh_repo, gitlab_host, gitlab_repo | args] =
      line |> String.split("\x1f") |> Enum.drop(-1)

    {host, repo} = if exe == "gh", do: {gh_host, gh_repo}, else: {gitlab_host, gitlab_repo}
    %{exe: exe, args: args, tokens: String.split(held), host: host, repo: repo}
  end

  defp log(dir), do: Path.join(dir, "calls.log")

  @doc """
  Writes the configuration `gh auth login` or `glab auth login` leaves for `logins`, with
  the servers in `entries` known to it without a login. Its tokens are the CLI's own.
  """
  def configure(dir, exe, logins, entries \\ [])

  def configure(dir, "gh", logins, entries) do
    File.write!(Path.join(dir, "hosts.yml"), [
      for(
        host <- logins,
        do: [
          "#{key(host)}:\n    git_protocol: https\n    users:\n        ada:\n",
          "            oauth_token: stored\n    user: ada\n    oauth_token: stored\n"
        ]
      ),
      for(host <- entries, do: "#{key(host)}:\n    git_protocol: ssh\n")
    ])
  end

  def configure(dir, "glab", logins, entries) do
    File.write!(Path.join(dir, "config.yml"), [
      "# What protocol to use when performing Git operations.\ngit_protocol: ssh\n",
      "check_update: true\n# Configuration specific for GitLab instances.\nhosts:\n",
      for(
        host <- logins,
        do: [
          "    #{key(host)}:\n        # What protocol to use to access the API endpoint.\n",
          "        api_protocol: https\n        token: !!null stored\n        user: ada\n"
        ]
      ),
      for(
        host <- entries,
        do: "    #{key(host)}:\n        api_protocol: https\n        token:\n"
      ),
      "last_update_check_timestamp: 2026-12-24T10:00:00Z\n"
    ])
  end

  # Both write a key holding a port in quotes or plainly, by the YAML library's version.
  defp key(host), do: if(String.contains?(host, ":"), do: ~s("#{host}"), else: host)
end
