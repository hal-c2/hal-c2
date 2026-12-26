defmodule HalC2.SourceControl.Publish do
  @moduledoc """
  Publishes a checkout: creates its repository on a host, adds it as a remote and
  pushes the current branch (`HalC2.SourceControl.publish/1`).

  The repository is created once and never retried. Whatever can be refused without the
  host is refused before it, and every failure after it says that the repository exists,
  where, and what is left to do, as publishing again would ask for another one.
  """

  alias HalC2.{AgentSessions, Git, GitHub, Projects, SourceControl}
  alias HalC2.SourceControl.{Cli, EnvTokens, Forgejo}

  @hosts %{
    "github" => "GitHub",
    "gitlab" => "GitLab",
    "azure-devops" => "Azure DevOps",
    "bitbucket" => "Bitbucket",
    "forgejo" => "Forgejo"
  }

  # What git says when the program carrying SSH could not reach or sign in to the host,
  # and not when the host was reached and turned the push down.
  @ssh_refused "Could not read from remote repository"

  # An answer that never came whole, so the host may have done what it was asked.
  @unanswered ~r/in time|within .* seconds|timed? ?out|HTTP 5\d\d|connection reset|closed|\bEOF\b/i

  @doc """
  Publishes `input["cwd"]`: `{:ok, result}` as the contract has it, or `{:error, detail}`.
  A checkout with no commits only gets the remote.
  """
  @spec run(map) :: {:ok, map} | {:error, String.t()}
  def run(%{"cwd" => cwd, "provider" => provider, "repository" => name} = input) do
    preferred = input["remoteName"] || "origin"

    with :ok <- ready(cwd, preferred),
         {:ok, at} <- at(provider, name),
         {:ok, answered} <- create(provider, cwd, at || name, visibility(input)),
         {:ok, repository} <- address(answered, input, at) do
      protocol = SourceControl.protocol(input)
      url = if protocol == "ssh", do: repository["sshUrl"], else: repository["url"]

      case ensure_remote(cwd, preferred, repository, url) do
        {:ok, remote} ->
          published = first_push(cwd, remote, repository, input["protocol"] == "ssh")
          follow(cwd)
          published

        {:error, detail} ->
          {:error,
           "#{made(repository)}, but it could not be added as a remote: #{sentence(detail)} " <>
             "Add it with `git remote add` and push, rather than publish again."}
      end
    end
  end

  # Private unless the user chose otherwise.
  defp visibility(%{"visibility" => chosen}) when chosen in ["public", "internal"], do: chosen
  defp visibility(_input), do: "private"

  defp ready(cwd, remote) do
    with {:repository, {:ok, _}} <- {:repository, Git.ok(cwd, ~w(rev-parse --git-dir))},
         {:remote, {:ok, _}} <-
           {:remote, Git.ok(cwd, ["check-ref-format", "refs/remotes/#{remote}/main"])} do
      :ok
    else
      {:repository, _} -> {:error, "#{cwd} is not a git repository."}
      {:remote, _} -> {:error, "invalid remote name"}
    end
  end

  # --- creating -----------------------------------------------------------------------

  # Where a GitLab project goes, `{path, host}`, settled once: the user's sign-ins, which
  # say it for a name without a server, can change before the project is asked about. Nil
  # for the other hosts, whose CLIs go by the name.
  defp at("gitlab", name) do
    with nil <- EnvTokens.gitlab_path(name),
         {:ok, host} <- EnvTokens.gitlab_server() do
      {:ok, {name, host || EnvTokens.gitlab_default()}}
    else
      {:error, detail} -> {:error, detail}
      at -> {:ok, at}
    end
  end

  defp at(_provider, _name), do: {:ok, nil}

  # `{:ok, repository}` as the host described it, nil when its answer does not say. The
  # user asked for it, so it goes out while a rate limit pauses background reads.
  defp create(provider, cwd, name, visibility) do
    with {:error, {_reason, detail}} <-
           GitHub.asked(fn -> ask(provider, cwd, name, visibility) end) do
      if detail =~ @unanswered,
        do:
          {:error,
           "#{sentence(detail)} The repository may have been created: look for it on " <>
             "#{@hosts[provider]} before publishing again."},
        else: {:error, detail}
    end
  end

  defp ask("github", cwd, name, visibility) do
    with {:ok, out} <- GitHub.gh(cwd, ["repo", "create", name, "--" <> visibility]),
         do: {:ok, printed(out)}
  end

  defp ask("gitlab", cwd, {name, host}, visibility) do
    with {groups, [path]} <- name |> String.split("/", trim: true) |> Enum.split(-1),
         opts = [cd: cwd, host: host],
         {:ok, namespace} <- gitlab_namespace(Enum.join(groups, "/"), opts) do
      fields =
        ["path=#{path}", "name=#{path}", "visibility=#{visibility}" | namespace]
        |> Enum.flat_map(&["--raw-field", &1])

      described("gitlab", Cli.run("glab", ~w(api --method POST projects) ++ fields, opts))
    else
      {_, []} -> {:error, "invalid repository name"}
      error -> error
    end
  end

  # Azure Repos have no visibility of their own: a repository is as visible as its
  # project, so none is asked. `project/name` names the project to create it in.
  defp ask("azure-devops", cwd, spec, _visibility) do
    with {:ok, project, name} <- azure_repository(spec) do
      project = if project, do: ["--project", project], else: []

      args =
        ~w(repos create --detect true --name) ++
          [name | project] ++ ~w(--only-show-errors --output json)

      described("azure-devops", Cli.run("az", args, cd: cwd))
    end
  end

  defp ask("bitbucket", _cwd, name, visibility) do
    with {:ok, workspace, path} <- SourceControl.bitbucket_repository(name) do
      case SourceControl.bitbucket_request(path,
             method: :post,
             body: %{"scm" => "git", "is_private" => visibility != "public"},
             user: true
           ) do
        {:ok, info} -> {:ok, SourceControl.repository("bitbucket", info)}
        {:error, {:not_found, _}} -> {:error, "Bitbucket has no workspace \"#{workspace}\"."}
        error -> error
      end
    end
  end

  # Under the signed-in account when it is the owner named, else in that organization.
  defp ask("forgejo", cwd, name, visibility) do
    with {:ok, %{repository: repository}} <- Forgejo.resolve(cwd, repository: name),
         [owner, slug] = repository |> String.split("/") |> Enum.take(-2),
         {:ok, out, _} <- Forgejo.api(cwd, [repository: name], "user"),
         {:ok, %{"login" => account}} <- JSON.decode(out) do
      own? = String.downcase(owner) == String.downcase(account)
      path = if own?, do: "user/repos", else: "orgs/#{URI.encode_www_form(owner)}/repos"
      body = %{"name" => slug, "private" => visibility != "public", "auto_init" => false}

      case Forgejo.api(cwd, [repository: name], path, method: "POST", body: body) do
        {:error, {:not_found, _}} when not own? ->
          {:error, "Forgejo has no organization \"#{owner}\"."}

        answer ->
          described("forgejo", answer)
      end
    else
      {:error, {_reason, detail}} -> {:error, detail}
      _ -> {:error, "Forgejo returned an invalid account response."}
    end
  end

  defp ask(other, _cwd, _name, _visibility),
    do: {:error, "#{other} repositories are not supported here yet."}

  defp described(provider, {:ok, out, _}) do
    case JSON.decode(out) do
      {:ok, %{} = info} -> {:ok, SourceControl.repository(provider, info)}
      _ -> {:ok, nil}
    end
  end

  defp described(_provider, error), do: error

  # The address `gh repo create` prints. It is used as it is: a lookup right after can
  # still answer that there is no such repository.
  defp printed(out) do
    with [address] <- Regex.run(~r{https?://\S+}, out),
         %URI{host: host, path: "/" <> path} = uri when is_binary(host) <- URI.parse(address),
         path = path |> String.trim_trailing("/") |> String.replace_suffix(".git", ""),
         [_owner, _name] <- String.split(path, "/") do
      url = URI.to_string(%URI{uri | userinfo: nil, path: "/" <> path, query: nil, fragment: nil})
      SourceControl.repository("github", %{"path" => path, "url" => url, "host" => host})
    else
      _ -> nil
    end
  end

  # The field naming the group a project goes in; none for the user's own namespace.
  defp gitlab_namespace("", _opts), do: {:ok, []}

  defp gitlab_namespace(group, opts) do
    case Cli.run("glab", ["api", "namespaces/#{URI.encode_www_form(group)}"], opts) do
      {:ok, out, _} ->
        case JSON.decode(out) do
          {:ok, %{"id" => id} = found} when is_integer(id) ->
            # GitLab reads a group named "42" as the group with that id.
            if String.downcase(found["full_path"] || group) == String.downcase(group),
              do: {:ok, ["namespace_id=#{id}"]},
              else: {:error, "GitLab has no group \"#{group}\"."}

          _ ->
            {:error, "GitLab did not say which group \"#{group}\" is."}
        end

      # Nothing was asked to be created yet, so no answer leaves no doubt here.
      {:error, {_reason, detail}} ->
        {:error, "GitLab could not find the group \"#{group}\": #{sentence(detail)}"}
    end
  end

  # `name` or `project/name` (an organization before them is the checkout's). Every part is
  # a value after an `az` option, so none may be empty or read as an option itself.
  defp azure_repository(spec) do
    parts = String.split(spec, "/", trim: true)

    case Enum.split(parts, -1) do
      {project, [name]} ->
        if Enum.any?(parts, &String.starts_with?(&1, "-")),
          do: {:error, "invalid repository name"},
          else: {:ok, List.last(project), name}

      _ ->
        {:error, "invalid repository name"}
    end
  end

  # A host that did not say where it put the repository is asked.
  defp address(%{} = repository, _input, _at), do: {:ok, repository}

  defp address(nil, %{"provider" => provider, "repository" => name} = input, at) do
    with {:error, %{"detail" => detail}} <-
           SourceControl.lookup(Map.take(input, ["provider", "repository", "cwd"]), at) do
      {:error,
       "#{name} was created on #{@hosts[provider]}, but its address could not be read: " <>
         "#{sentence(detail)} Add it with `git remote add` and push, rather than publish again."}
    end
  end

  # --- the remote and the first push --------------------------------------------------

  # A remote that fetches from the repository and pushes to it, over either protocol, else
  # a new one named `preferred`, numbered when that name is taken: no remote is ever
  # changed here. The addresses are compared as configured, before `insteadOf`, which a
  # user's ssh host alias goes through.
  defp ensure_remote(cwd, preferred, repository, url) do
    remotes = remotes(cwd)
    keys = Enum.map([repository["url"], repository["sshUrl"]], &AgentSessions.remote_key/1)

    at_repository? = fn {_name, urls, push_urls} ->
      urls != [] and Enum.all?(urls ++ push_urls, &(AgentSessions.remote_key(&1) in keys))
    end

    case Enum.find(remotes, at_repository?) do
      {name, [at | _], _} ->
        {:ok, %{name: name, url: at, added?: false}}

      nil ->
        names = Enum.map(remotes, &elem(&1, 0))

        name =
          Stream.iterate(0, &(&1 + 1))
          |> Stream.map(&if(&1 == 0, do: preferred, else: "#{preferred}-#{&1}"))
          |> Enum.find(&(&1 not in names))

        case Git.ok(cwd, ["remote", "add", "--", name, url]) do
          {:ok, _} -> {:ok, %{name: name, url: url, added?: true}}
          {:error, {_status, detail}} -> {:error, detail}
          {:error, detail} -> {:error, detail}
        end
    end
  end

  # Each remote with its configured `url`s and `pushurl`s.
  defp remotes(cwd) do
    case Git.ok(cwd, ["config", "--get-regexp", ~S"^remote\..*\.(url|pushurl)$"]) do
      {:ok, out} ->
        configured =
          for line <- String.split(out, "\n", trim: true),
              [_, name, key, url] <- [Regex.run(~r/^remote\.(.+)\.(url|pushurl) (.*)$/, line)],
              do: {name, key, url}

        for name <- configured |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
          of = fn key -> for {^name, ^key, url} <- configured, do: url end
          {name, of.("url"), of.("pushurl")}
        end

      _ ->
        []
    end
  end

  defp first_push(cwd, remote, repository, chose_ssh?) do
    branch = Git.current_branch(cwd)

    result = %{
      "repository" => repository,
      "remoteName" => remote.name,
      "remoteUrl" => remote.url,
      "branch" => branch || "main",
      "status" => "remote_added"
    }

    if branch && match?({:ok, _}, Git.ok(cwd, ~w(rev-parse -q --verify HEAD))) do
      case push(cwd, remote.name, branch) do
        :ok ->
          {:ok,
           Map.merge(result, %{
             "status" => "pushed",
             "upstreamBranch" => "#{remote.name}/#{branch}"
           })}

        {:error, said} ->
          refused(cwd, remote, repository, chose_ssh?, said)
      end
    else
      {:ok, result}
    end
  end

  defp push(cwd, remote, branch) do
    case Git.run(cwd, ["push", "-u", "--", remote, branch], env: [{"GIT_TERMINAL_PROMPT", "0"}]) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{err: err}} -> {:error, err}
      {:error, detail} -> {:error, detail}
    end
  end

  # Only a remote added just now, over a protocol the user did not pick, is moved to
  # HTTPS; the push over it is the last one tried.
  defp refused(cwd, remote, repository, chose_ssh?, said) do
    https = repository["url"]

    ssh? =
      said =~ @ssh_refused and not String.match?(remote.url, ~r/^https?:/i) and
        String.match?(https, ~r/^https?:/i)

    if ssh? and remote.added? and not chose_ssh? and
         match?({:ok, _}, Git.ok(cwd, ["remote", "set-url", "--", remote.name, https])) do
      first_push(cwd, %{remote | url: https}, repository, chose_ssh?)
    else
      switch =
        if ssh?,
          do:
            " To use HTTPS instead of SSH, run: git remote set-url " <>
              "#{quoted(remote.name)} #{quoted(https)}",
          else: ""

      {:error,
       "#{made(repository)} and is the remote \"#{remote.name}\", but the first push " <>
         "failed: #{reason(said)} Push again rather than publish again.#{switch}"}
    end
  end

  defp made(repository),
    do:
      "#{repository["nameWithOwner"]} was created on #{@hosts[repository["provider"]]} " <>
        "at #{repository["url"]}"

  # The last of what git said, without the address it repeats and its general advice.
  defp reason(said) do
    said
    |> String.replace_invalid()
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(
      &(&1 == "" or
          String.starts_with?(&1, ["To ", "hint:", "Please make sure you have the correct"]) or
          &1 == "and the repository exists.")
    )
    |> Enum.take(-3)
    |> case do
      [] -> "git gave no reason."
      lines -> lines |> Enum.join(" ") |> sentence()
    end
  end

  defp sentence(text), do: String.trim_trailing(text, ".") <> "."

  defp quoted(word) do
    if String.match?(word, ~r{\A[A-Za-z0-9_.:/@+-]+\z}),
      do: word,
      else: "'" <> String.replace(word, "'", ~S('\'')) <> "'"
  end

  # The checkout has a remote now, pushed to or not: Git actions offer to push rather
  # than publish, and its project groups with the repository's other checkouts.
  defp follow(cwd) do
    HalC2.Vcs.Watch.refresh(cwd)
    if project = Projects.at(cwd), do: Projects.identify_repository(project)
  end
end
