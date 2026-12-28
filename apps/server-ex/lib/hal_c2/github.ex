defmodule HalC2.GitHub do
  @moduledoc """
  The one way the MC runs `gh`. Pull requests, issues, the branch status, commit
  messages, repository lookups and plugins all call `gh/3`, so every call that reaches
  GitHub's API passes `HalC2.GitHub.Limits`: while the budget it spends is used up for
  the account it is made as (`account/1`), the call is refused without asking GitHub.
  A `gh api` call shows GitHub's own numbers (`--include`): the `Retry-After` or reset
  of a limit it meets sets the pause, and the quota left after it answers keeps a
  tenth back for what the user asks for. A limit met without them (`gh pr`, `gh issue` and the rest show no headers) asks
  GitHub when it resets (`gh api rate_limit`, which costs nothing). What the user
  asked for (`asked/1`) goes through a pause.

  Failures are `{:error, {reason, detail}}` with `reason` one of `:missing`,
  `:unauthenticated`, `:rate_limited`, `:not_found` or `:failed`. The executable is
  `Application.get_env(:hal_c2, :gh_command, "gh")`, and `:github_clock` stands in for
  the system clock (milliseconds).
  """

  alias HalC2.GitHub.Limits
  alias HalC2.SourceControl.{EnvTokens, HostTokens}

  @timeout 30_000
  @asked {__MODULE__, :asked}
  @pinned {__MODULE__, :pinned}

  # `gh api` flags that take a value, so the endpoint is told from them.
  @api_value_flags ~w(--hostname -X --method --input -q --jq -f --raw-field -F --field -H --header -t --template --cache -p --preview)

  @doc """
  Runs `gh args` in `cwd`: `{:ok, stdout}` when it exits 0. Options: `:input` (stdin),
  `:timeout` (ms, default 30 s), `:partial` (a GraphQL answer with both `data` and
  `errors` is an `:ok` answer, not a failure; or a function given the errors that says
  whether they do), `:max_bytes` (stdout, refused past it) and `:host`,
  for a call whose host its arguments do not name (`--hostname`, `--repo host/o/r`).

  `:etag` makes a `gh api` read conditional: given one (a string, or nil for none yet)
  the answer is `{:ok, body, etag}` with the answer's own ETag, or `{:ok, :not_modified}`
  when GitHub answers 304 to the ETag sent, which costs no quota.

  A call naming a host that is not a plain host name is refused before gh starts
  (`odd_host?/1`). With `:signed_in`, so is one naming a server the user is not signed in
  to. A token in the MC's environment reaches gh only for its own server
  (`HalC2.SourceControl.EnvTokens`).

  A token saved in Settings for the server the call goes to
  (`HalC2.SourceControl.HostTokens`) is used instead of every other sign-in. When it
  cannot be read the call fails with the reason, and gh is not started.
  """
  def gh(cwd, args, opts \\ []) do
    pin = pin()

    cond do
      pin && not targets?(args, elem(pin, 0)) ->
        {:error, {:failed, "The GitHub command does not target the verified credential's host."}}

      odd_host?(args) ->
        {:error, {:failed, "The repository's host is not a plain host name."}}

      true ->
        with {:ok, opts} <- if(pin, do: {:ok, opts}, else: login(cwd, args, opts)),
             do: signed_in(cwd, args, opts, pin)
    end
  end

  defp signed_in(cwd, args, opts, pin) do
    ask? = opts[:signed_in] && pin == nil && not Keyword.has_key?(opts, :saved)
    path = System.find_executable(Application.get_env(:hal_c2, :gh_command, "gh"))

    cond do
      host = ask? && EnvTokens.signed_out("gh", args) ->
        {:error,
         {:unauthenticated,
          "You are not signed in to #{host}. Run `gh auth login --hostname #{host}` to sign in."}}

      path ->
        bucket = if asked?(), do: nil, else: bucket(args)
        host = bucket && (opts[:host] || named_host(args) || remote_host(cwd) || "github.com")
        gated(path, cwd, args, opts, host, bucket)

      true ->
        {:error, {:missing, "gh is not installed."}}
    end
  end

  # The options with the login a call runs with once a token is saved for any GitHub host
  # (`HalC2.SourceControl.HostTokens`): `:env`, and `:saved` when it is a saved token.
  # The server is worked out first and gh is then kept on it, so the login is always that
  # server's. The environment is a function: no crash report that prints the options
  # shows the token.
  defp login(cwd, args, opts) do
    if match?(["config" | _], args) or HostTokens.hosts("github") == [] do
      {:ok, opts}
    else
      case servers(cwd, args, opts) do
        [host] ->
          with {:ok, login} <- login_to(host, args),
               do: {:ok, [host: host, repository: repository(cwd, args, host)] ++ login ++ opts}

        several ->
          if Enum.all?(several, &(HostTokens.fetch("github", &1) == :none)),
            do: {:ok, opts},
            else: {:error, {:failed, "The GitHub command names more than one server."}}
      end
    end
  end

  defp login_to(host, args) do
    case HostTokens.fetch("github", host) do
      {:ok, %{token: token}} ->
        if match?(["api" | _], args) and Enum.any?(args, &(&1 =~ ~r/\Ahttp:/i)),
          do: {:error, {:failed, "A saved token is not sent over plain http."}},
          else: {:ok, [saved: true, env: fn -> EnvTokens.saved_gh(host, token) end]}

      {:error, message} ->
        {:error, {:failed, message}}

      :none ->
        {:ok, [env: fn -> EnvTokens.env("gh", args, host: host) ++ [{"GH_HOST", host}] end]}
    end
  end

  # The servers a call goes to: those it names, else the caller's `:host`, else the one gh
  # would pick.
  defp servers(cwd, args, opts) do
    case named_hosts(args) do
      [] -> [opts[:host] || picked(cwd, args)]
      hosts -> hosts |> Enum.map(&(&1 || EnvTokens.gh_default())) |> Enum.uniq()
    end
  end

  # gh goes by the checkout's remotes only for what is about a repository, and only to
  # servers it knows; one a token is saved for counts as known.
  defp picked(_cwd, [command | _]) when command in ~w(api auth search),
    do: EnvTokens.gh_default()

  defp picked(cwd, _args) do
    hosts =
      if System.get_env("GH_HOST", "") == "",
        do: for({host, _} <- remotes(cwd), do: host),
        else: []

    Enum.find(
      hosts,
      &(HostTokens.fetch("github", &1) != :none or EnvTokens.gh_knows?(&1))
    ) || List.first(hosts) || EnvTokens.gh_default()
  end

  @doc """
  Runs `fun` with `token`, the credential an account was verified by on `host`, pinned:
  its `gh` calls, and those of tasks it starts, run with that token alone, whatever gh
  or the MC's environment would pick, and a call that does not name `host` by every
  host it names (`--hostname`, `--repo host/owner/name`, an address) is refused before
  gh starts, so the token never reaches another host. A nil token pins nothing.
  """
  def pinned(_host, nil, fun), do: fun.()

  def pinned(host, token, fun) when is_binary(token) do
    previous = Process.put(@pinned, {String.downcase(host), token})

    try do
      fun.()
    after
      if previous, do: Process.put(@pinned, previous), else: Process.delete(@pinned)
    end
  end

  @doc """
  The token the MC calls `host` with: the one saved for it, else the one gh holds
  (`gh auth token`); nil when there is none, or the saved one cannot be read.
  """
  def token(cwd, host) do
    case pin() == nil && HostTokens.fetch("github", host) do
      {:ok, %{token: token}} ->
        token

      {:error, _message} ->
        nil

      _none_or_pinned ->
        case gh(cwd, ["auth", "token", "--hostname", host]) do
          {:ok, out} -> if String.trim(out) != "", do: String.trim(out)
          _ -> nil
        end
    end
  end

  defp pin do
    Enum.find_value([self() | Process.get(:"$callers", [])], fn pid ->
      case Process.info(pid, :dictionary) do
        {:dictionary, entries} ->
          with {@pinned, pin} <- List.keyfind(entries, @pinned, 0), do: pin

        nil ->
          nil
      end
    end)
  end

  defp login_env(args, nil), do: EnvTokens.env("gh", args)
  defp login_env(_args, env), do: env.()

  # gh reads its token for a host from these before its own sign-in; GH_DEBUG would
  # print the request headers.
  defp pin_env do
    case pin() do
      {host, token} ->
        [{"GH_HOST", host}, {"GH_DEBUG", ""}] ++
          for name <- ~w(GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN),
              do: {name, token}

      nil ->
        nil
    end
  end

  # Whether every host `args` name is `host`, and they name one.
  defp targets?(args, host) do
    hosts = named_hosts(args)
    hosts != [] and Enum.all?(hosts, &(&1 == host))
  end

  @doc "The hosts a call names, nil for a repository named without one (`owner/name`)."
  @spec named_hosts([String.t()]) :: [String.t() | nil]
  def named_hosts(["repo", command, repo | rest] = args) when command in ~w(view create) do
    if String.starts_with?(repo, "-"),
      do: flag_hosts(args),
      else: [address_host(repo) | flag_hosts(rest)]
  end

  def named_hosts(args), do: flag_hosts(args)

  defp flag_hosts([]), do: []

  # What a user wrote: an address in it is not where the call goes.
  defp flag_hosts([flag, _text | rest]) when flag in ~w(--title --body --subject),
    do: flag_hosts(rest)

  defp flag_hosts(["--hostname", host | rest]), do: [String.downcase(host) | flag_hosts(rest)]
  defp flag_hosts(["--hostname"]), do: [nil]

  defp flag_hosts([flag, repo | rest]) when flag in ["--repo", "-R"],
    do: [address_host(repo) | flag_hosts(rest)]

  defp flag_hosts([flag]) when flag in ["--repo", "-R"], do: [nil]
  defp flag_hosts(["--hostname=" <> host | rest]), do: [String.downcase(host) | flag_hosts(rest)]
  defp flag_hosts(["--repo=" <> repo | rest]), do: [address_host(repo) | flag_hosts(rest)]
  defp flag_hosts(["-R" <> repo | rest]), do: [address_host(repo) | flag_hosts(rest)]

  defp flag_hosts([arg | rest]) do
    if Regex.match?(~r/^https?:\/\//i, arg),
      do: [address_host(arg) | flag_hosts(rest)],
      else: flag_hosts(rest)
  end

  @plain_host ~r/\A[a-z0-9_](?:[a-z0-9._-]*[a-z0-9_])?(?::\d{1,5})?\z/i

  # Whether a repository or `--hostname` names a host that is not a plain host name.
  # gh picks the token by how the host ends (`*.ghe.com` gets GitHub's own) and then puts
  # the host in an address, where "evil.com#.ghe.com" is evil.com (upstream #26176).
  # An address (`https://...`) is not looked at: gh parses its host out itself.
  defp odd_host?(args) do
    args =
      Enum.flat_map(args, fn
        "--repo=" <> repository -> ["--repo", repository]
        "--hostname=" <> host -> ["--hostname", host]
        "-R" <> repository when repository != "" -> ["-R", String.trim_leading(repository, "=")]
        arg -> [arg]
      end)

    positional = with ["repo", _, repository | _] <- args, do: [repository], else: (_ -> [])
    flags = for {flag, repository} when flag in ["--repo", "-R"] <- pairs(args), do: repository

    named =
      for repository <- positional ++ flags,
          not Regex.match?(~r/^https?:\/\//i, repository),
          [host, _, _ | _] <- [String.split(repository, "/")],
          do: host

    hosts = named ++ for({"--hostname", host} <- pairs(args), do: host)
    not Enum.all?(hosts, &Regex.match?(@plain_host, &1))
  end

  # `host/owner/name` or an address names its host, `owner/name` none. As gh reads them:
  # an address without its port, and neither with a leading `www.`.
  defp address_host(repo) do
    host =
      case {EnvTokens.address(repo), String.split(repo, "/")} do
        {address, _} when is_binary(address) -> String.replace(address, ~r/:\d*$/, "")
        {nil, [host, _, _]} -> host
        _ -> ""
      end

    if host != "", do: host |> String.downcase() |> String.replace_prefix("www.", "")
  end

  @doc """
  Runs `fun` as something the user asked for (a merge, a comment, a new pull request):
  its `gh` calls, the reads it needs among them, go through a pause, and their answers
  neither end nor shorten it. Tasks `fun` starts are covered too.
  """
  def asked(fun) do
    previous = Process.put(@asked, true)

    try do
      fun.()
    after
      if previous, do: Process.put(@asked, previous), else: Process.delete(@asked)
    end
  end

  @doc "Whether the calling process runs under `asked/1`, itself or through a task it started."
  def asked?, do: Enum.any?([self() | Process.get(:"$callers", [])], &asked?/1)

  defp asked?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, entries} -> List.keyfind(entries, @asked, 0) == {@asked, true}
      nil -> false
    end
  end

  defp gated(path, cwd, args, opts, _host, nil), do: run(path, cwd, args, opts)

  defp gated(path, cwd, args, opts, host, bucket) do
    account = account(host)

    case Limits.check(account, bucket, now()) do
      {:paused, until} ->
        {:error, {:rate_limited, paused(host, until)}}

      {:reserved, until} ->
        {:error, {:rate_limited, reserved(host, until)}}

      :ok ->
        case answer(path, cwd, args, opts) do
          {{:error, {:rate_limited, _}}, head} ->
            {scope, reset} = resume(head, bucket, now()) || budget(path, cwd, opts, host, bucket)
            until = Limits.limited(account, scope, now(), reset)
            {:error, {:rate_limited, paused(host, until)}}

          {ok, head} when elem(ok, 0) == :ok ->
            Limits.answered(account, bucket, now(), quota(head, bucket))
            ok

          {error, _} ->
            error
        end
    end
  end

  @doc "What a call held back by `host`'s rate limit says, until `until` (Unix ms)."
  def paused(host, until),
    do: "#{host}'s API rate limit was reached; calls are paused until it resets at #{at(until)}."

  defp reserved(host, until),
    do:
      "#{host}'s API quota is nearly used up; background reads wait until it resets at " <>
        "#{at(until)}, keeping the rest for what you ask for."

  defp at(ms), do: DateTime.from_unix!(ms, :millisecond) |> Calendar.strftime("%H:%M:%S UTC")

  # What GitHub's own headers say of a limit: `{scope, when calls may resume}` from its
  # `Retry-After` (on the whole account unless the bucket is spent), else from the
  # reset of a spent bucket; nil when they say neither.
  defp resume(nil, _bucket, _now), do: nil

  defp resume(head, bucket, now) do
    spent? = head.headers["x-ratelimit-remaining"] == "0"
    scope = if spent?, do: bucket, else: :all
    reset = integer(head.headers["x-ratelimit-reset"])

    cond do
      at = retry_at(head.headers["retry-after"], now) -> {scope, at}
      spent? and is_integer(reset) and reset * 1_000 > now -> {scope, reset * 1_000}
      true -> nil
    end
  end

  # What is left of the bucket an answer spent, as `HalC2.GitHub.Limits` keeps it.
  defp quota(nil, _bucket), do: nil

  defp quota(%{headers: headers}, bucket) do
    with resource when resource in [nil, bucket] <- headers["x-ratelimit-resource"],
         remaining when is_integer(remaining) <- integer(headers["x-ratelimit-remaining"]),
         limit when is_integer(limit) <- integer(headers["x-ratelimit-limit"]),
         reset when is_integer(reset) <- integer(headers["x-ratelimit-reset"]) do
      %{remaining: remaining, limit: limit, reset: reset * 1_000}
    else
      _ -> nil
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc """
  The time (Unix ms) a header gives as an HTTP date, or as `Retry-After`'s seconds from
  `now`; nil for neither.
  """
  def retry_at(nil, _now), do: nil

  def retry_at(value, now) do
    with nil <- integer(value),
         [_, day, month, year, time] <-
           Regex.run(~r/^\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d\d:\d\d:\d\d) GMT$/, value),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)),
         month = String.pad_leading("#{index + 1}", 2, "0"),
         {:ok, at, _} <- DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}Z") do
      DateTime.to_unix(at, :millisecond)
    else
      seconds when is_integer(seconds) -> now + seconds * 1_000
      _ -> nil
    end
  end

  defp integer(nil), do: nil

  defp integer(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  # Which budget ran out: the bucket, until its reset, when it has nothing left;
  # otherwise a secondary limit, on the whole host.
  defp budget(path, cwd, opts, host, bucket) do
    opts = [timeout: 10_000] ++ Keyword.take(opts, [:env])

    case run(path, cwd, ["api", "rate_limit", "--hostname", host], opts) do
      {:ok, out} ->
        case JSON.decode(out) do
          {:ok, %{"resources" => %{^bucket => %{"remaining" => 0, "reset" => reset}}}}
          when is_integer(reset) ->
            {bucket, reset * 1_000}

          {:ok, %{"resources" => %{^bucket => %{"remaining" => left}}}}
          when is_integer(left) and left > 0 ->
            {:all, nil}

          _ ->
            {bucket, nil}
        end

      _ ->
        {bucket, nil}
    end
  end

  @doc """
  The budget a `gh` call spends: `"core"`, `"graphql"` or `"search"`, or nil for one
  that never reaches the API's budget (`auth`, `config`, `api rate_limit`).
  """
  def bucket(["auth" | _]), do: nil
  def bucket(["config" | _]), do: nil

  def bucket(["api" | rest]) do
    case endpoint(rest) do
      "rate_limit" -> nil
      "graphql" -> "graphql"
      "search/" <> _ -> "search"
      _ -> "core"
    end
  end

  def bucket([command | _]) when command in ~w(run workflow release), do: "core"
  # `gh pr`, `gh issue`, `gh repo` and the rest ask GraphQL.
  def bucket(_), do: "graphql"

  defp endpoint([flag, _ | rest]) when flag in @api_value_flags, do: endpoint(rest)
  defp endpoint(["-" <> _ | rest]), do: endpoint(rest)
  defp endpoint([endpoint | _]), do: String.trim_leading(endpoint, "/")
  defp endpoint([]), do: nil

  @doc """
  The host a `gh` call names (`--hostname`, `--repo [host/]owner/name`, `repo view`'s
  repository), else github.com.
  """
  def host(args), do: named_host(args) || "github.com"

  # `gh repo view [host/]owner/name` names its repository without a flag.
  defp named_host(["repo", "view", "-" <> _ | _] = args), do: flagged_host(args)

  defp named_host(["repo", "view", repo | _] = args),
    do: repo_host(repo) || flagged_host(args)

  defp named_host(args), do: flagged_host(args)

  defp flagged_host(args) do
    Enum.find_value(pairs(args), fn
      {"--hostname", host} -> String.downcase(host)
      {flag, repo} when flag in ["--repo", "-R"] -> repo_host(repo)
      _ -> nil
    end)
  end

  @doc """
  The account `gh` calls `host` as, `{host, who}`, read without running gh so it costs
  nothing per call: who is a digest of the token saved for the host
  (`HalC2.SourceControl.HostTokens`), "unreadable" when that cannot be read, else a digest
  of the token the MC's environment gives gh for the
  host (`HalC2.SourceControl.EnvTokens.github_names/1`), else the user gh's hosts file
  has active on it, which `gh auth login` and `gh auth switch` change, else "".
  """
  def account(host) do
    host = String.downcase(host)

    who =
      case HostTokens.fetch("github", host) do
        {:ok, %{token: token}} ->
          digest(token)

        {:error, _message} ->
          "unreadable"

        :none ->
          case Enum.find_value(EnvTokens.github_names(host), &set/1) do
            token when is_binary(token) -> digest(token)
            _ -> hosts_user(host) || ""
          end
      end

    {host, who}
  end

  @doc """
  Which credential `gh/3` calls `host` with, for a message that names it and never its
  value: `:saved` in Settings, `{:env, name}` of the MC's environment, or gh's own `:login`.
  """
  @spec credential(String.t()) :: :saved | {:env, String.t()} | :login
  def credential(host) do
    host = String.downcase(host)

    if HostTokens.fetch("github", host) == :none do
      name = Enum.find(EnvTokens.github_names(host), &set/1)
      if name, do: {:env, name}, else: :login
    else
      :saved
    end
  end

  defp digest(token),
    do: "token:" <> (:crypto.hash(:sha256, token) |> binary_part(0, 12) |> Base.encode16())

  defp set(name), do: with("" <- System.get_env(name, ""), do: nil)

  @doc "gh's configuration directory, where its `hosts.yml` names who is signed in."
  def config_dir do
    System.get_env("GH_CONFIG_DIR") ||
      Path.join(System.get_env("XDG_CONFIG_HOME") || Path.expand("~/.config"), "gh")
  end

  # The `user:` directly under the host's entry of `hosts.yml`, not one of its `users:`.
  defp hosts_user(host) do
    with {:ok, text} <- File.read(Path.join(config_dir(), "hosts.yml")),
         [_ | _] = entry <- host_entry(String.split(text, ~r/\r?\n/), host),
         [indent | _] <- Regex.run(~r/^\s+/, hd(entry)) do
      Enum.find_value(entry, fn line ->
        with true <- String.starts_with?(line, indent <> "user:"),
             [_, user] <- Regex.run(~r/^\s*user:\s*["']?([^"'\s]+)/, line),
             do: "user:" <> user,
             else: (_ -> nil)
      end)
    else
      _ -> nil
    end
  end

  # A call that names no host asks the one gh picks from `cwd`'s remotes: `upstream`,
  # then `github`, then `origin`, then any.
  defp remote_host(cwd) do
    with [url | _] <- remote_urls(cwd),
         %{} = remote <- HalC2.PullRequests.parse_remote(url) do
      HalC2.PullRequests.web_server(url) || remote.host
    else
      _ -> nil
    end
  end

  # `{server, repository}` of `cwd`'s remotes in that order: a web address with its port,
  # which is part of whose token it is, and an SSH alias as the server it stands for.
  defp remotes(cwd) do
    for url <- remote_urls(cwd),
        %{} = remote <- [HalC2.PullRequests.parse_remote(url)] do
      {HalC2.PullRequests.web_server(url) || HalC2.PullRequests.resolve_ssh_alias(remote).host,
       remote.repository}
    end
  end

  # The repository of `cwd`'s remote on `host`, for a call that names none, when the server
  # has a port: gh knows such a server but not a checkout's remote on it, and goes by
  # `GH_REPO`. Else nil.
  defp repository(cwd, args, host) do
    with [] <- named_hosts(args),
         true <- String.contains?(host, ":"),
         {_host, repository} <- List.keyfind(remotes(cwd), host, 0),
         do: "#{host}/#{repository}",
         else: (_ -> nil)
  end

  defp remote_urls(cwd) do
    if is_binary(cwd) and File.dir?(cwd) do
      remotes = HalC2.Git.listed_remotes(cwd)
      first = Enum.flat_map(~w(upstream github origin), &List.wrap(List.keyfind(remotes, &1, 0)))
      for {_name, url, _use} <- Enum.uniq(first ++ remotes), do: url
    else
      []
    end
  end

  defp host_entry(lines, host) do
    lines
    |> Enum.drop_while(&(String.downcase(String.trim_trailing(&1)) != host <> ":"))
    |> Enum.drop(1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.take_while(&String.match?(&1, ~r/^\s/))
  end

  defp pairs(args), do: Enum.zip(args, Enum.drop(args, 1))

  defp repo_host(repo) do
    case String.split(repo, "/") do
      [host, _, _] -> String.downcase(host)
      # `owner/name` alone is github.com's (or GH_HOST's), whatever the checkout's remote.
      [_, _] -> System.get_env("GH_HOST", "github.com") |> String.downcase()
      _ -> nil
    end
  end

  defp now, do: (Application.get_env(:hal_c2, :github_clock) || (&system_ms/0)).()
  defp system_ms, do: System.system_time(:millisecond)

  defp run(path, cwd, args, opts) do
    {result, _head} = answer(path, cwd, args, opts)
    result
  end

  # Once `gh` has a turn (`HalC2.CommandTurns`); its time limit starts after that wait.
  defp answer(path, cwd, args, opts) do
    cwd = if cwd && File.dir?(cwd), do: cwd

    run = fn cwd, env ->
      HalC2.CommandTurns.run(:gh, fn -> start(path, cwd, args, env, opts) end)
    end

    with {:error, reason} when is_binary(reason) <- HalC2.Git.Contained.for_cli("gh", cwd, run),
         do: {{:error, {:failed, reason}}, nil}
  end

  # `{result, head}`. A `gh api` call is made with `--include`, so GitHub's status and
  # headers (its rate limit numbers among them) come ahead of the body; head is them,
  # `%{status: 403, headers: %{"lowercase name" => value}}`, and the result has only
  # the body. `gh pr`, `gh issue` and the rest show no headers: their head is nil.
  defp start(path, cwd, args, env, opts) do
    include? = include?(args)
    args = if include?, do: args ++ ["--include"], else: args

    args =
      if is_binary(opts[:etag]), do: args ++ ["-H", "If-None-Match: " <> opts[:etag]], else: args

    # No chunk for empty input (a pull request with no body): Exile raises on an
    # empty write.
    exile =
      [
        stderr: :consume,
        ignore_epipe: true,
        env:
          HalC2.Subprocess.Env.overlay([
            {"GH_PROMPT_DISABLED", "1"} | aimed(args, opts) ++ env
          ])
      ] ++
        if(cwd, do: [cd: cwd], else: []) ++
        if(opts[:input],
          do: [input: Enum.reject([opts[:input]], &(IO.iodata_length(&1) == 0))],
          else: []
        )

    max = opts[:max_bytes] || :infinity

    # Output past `:max_bytes` is dropped rather than held, and the answer refused.
    task =
      Task.async(fn ->
        [path | unported(args)]
        |> Exile.stream(exile)
        |> Enum.reduce({[], [], 0, nil}, fn
          {:stdout, data}, {out, err, size, status} when size < max ->
            {[out, data], err, size + byte_size(data), status}

          {:stdout, data}, {out, err, size, status} ->
            {out, err, size + byte_size(data), status}

          {:stderr, data}, {out, err, size, status} ->
            {out, [err, data], size, status}

          {:exit, status}, {out, err, size, _} ->
            {out, err, size, status}
        end)
      end)

    case Task.yield(task, opts[:timeout] || @timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {out, err, size, status}} ->
        {head, out} = if include?, do: head(IO.iodata_to_binary(out)), else: {nil, out}

        result =
          case status do
            {:status, 0} when size > max ->
              {:error, {:too_large, "gh answered with more than #{max} bytes."}}

            {:status, 0} ->
              {:ok, IO.iodata_to_binary(out)}

            _ ->
              out = IO.iodata_to_binary(out)

              if(opts[:partial], do: partial(out, opts[:partial])) ||
                {:error, failure(IO.iodata_to_binary(err), out, head)}
          end

        {if(Keyword.has_key?(opts, :etag), do: conditional(result, head), else: result), head}

      nil ->
        {{:error, {:failed, "gh did not answer in time."}}, nil}
    end
  rescue
    error -> {{:error, {:failed, Exception.message(error)}}, nil}
  end

  # The login and the server a call runs with. gh refuses a port in `--hostname`, so an API
  # call that names one there (`unported/1`) gets it in GH_HOST, which gh takes.
  defp aimed(args, opts) do
    env = pin_env() || login_env(args, opts[:env])
    host = if unported(args) != args, do: hd(named_hosts(args))

    for {name, value} <- [{"GH_HOST", host}, {"GH_REPO", opts[:repository]}],
        value != nil,
        reduce: env,
        do: (env -> List.keystore(env, name, 0, {name, value}))
  end

  defp unported(["api" | _] = args) do
    with at when is_integer(at) <- Enum.find_index(args, &(&1 == "--hostname")),
         true <- args |> Enum.at(at + 1, "") |> String.contains?(":") do
      Enum.take(args, at) ++ Enum.drop(args, at + 2)
    else
      _ -> args
    end
  end

  defp unported(args), do: args

  # With `:partial`, a GraphQL answer that carries `data` next to its `errors` (gh exits 1
  # for it) is returned as the answer, for a caller that reads the errors per field.
  # `:partial` is `true` for any such answer, or a function given its errors that says
  # whether they leave an answer.
  defp partial(out, accept) do
    case JSON.decode(String.trim(out)) do
      {:ok, %{"data" => %{}, "errors" => [_ | _] = errors}} ->
        if accept == true or (is_function(accept, 1) and accept.(errors)), do: {:ok, out}

      _ ->
        nil
    end
  end

  # A conditional read (`:etag`): gh exits 1 on a 304, which is no failure.
  defp conditional(_result, %{status: 304}), do: {:ok, :not_modified}
  defp conditional({:ok, body}, head), do: {:ok, body, head && head.headers["etag"]}
  defp conditional(error, _head), do: error

  # `--paginate` would print a head per page, and `--silent` none.
  defp include?(["api" | rest]),
    do: not Enum.any?(rest, &(&1 in ~w(--include -i --paginate --silent)))

  defp include?(_args), do: false

  @doc """
  What a CLI's `api --include` printed: `{%{status: status, headers: headers}, body}`,
  the header names lowercase, or `{nil, out}` when it printed no head.
  """
  def head("HTTP/" <> _ = out) do
    [head, body] =
      case String.split(out, ~r/\r?\n\r?\n/, parts: 2) do
        [head, body] -> [head, body]
        [head] -> [head, ""]
      end

    [status | lines] = String.split(head, ~r/\r?\n/)

    headers =
      for line <- lines,
          [name, value] <- [String.split(line, ":", parts: 2)],
          into: %{},
          do: {String.downcase(String.trim(name)), String.trim(value)}

    status =
      case String.split(status, " ") do
        [_, code | _] -> integer(code)
        _ -> nil
      end

    {%{status: status, headers: headers}, body}
  end

  def head(out), do: {nil, out}

  # gh's own messages, auth trouble, a rate limit or a missing object, are matched only on
  # stderr: a GraphQL answer with `errors` still prints its body, user-written titles
  # and comments included, on stdout.
  defp failure(err, out, head) do
    told = String.downcase(err)

    refusal = rest_error(out, err, head)

    detail =
      (refusal || api_error(err) || first_line(err) || first_line(out) || "gh failed.")
      |> String.replace_prefix("gh: ", "")
      # All gh says of an answer that is not GitHub's JSON, a proxy's page say.
      |> String.replace(~r/^HTTP \d{3}$/, "GitHub returned \\0.")

    cond do
      String.contains?(told, [
        "gh auth login",
        "not logged in",
        "authentication failed",
        "no oauth token",
        "bad credentials",
        "http 401"
      ]) ->
        {:unauthenticated, detail}

      limited?(told <> "\n" <> String.downcase(refusal || ""), head) ->
        {:rate_limited, detail}

      String.contains?(told, ["http 404", "could not resolve to a pullrequest", "not found"]) ->
        {:not_found, detail}

      true ->
        {:failed, detail}
    end
  end

  # A 403 is a limit only when GitHub says so: in its text, or by no quota left. Without
  # them it is a plain refusal, which pauses nothing, `Retry-After` or not: a proxy in
  # front of GitHub sends that header too (upstream #33676).
  defp limited?(told, head) do
    String.contains?(told, [
      "api rate limit",
      "secondary rate limit",
      "rate limit exceeded",
      "http 429",
      "abuse detection mechanism"
    ]) or
      match?(%{status: 429}, head) or
      (match?(%{status: 403}, head) and head.headers["x-ratelimit-remaining"] == "0")
  end

  # `gh api` puts GitHub's message and each of its `errors` on a line of their own,
  # the last ending in `(HTTP 422)`; the reason is usually in the later lines.
  defp api_error(err) do
    lines = err |> String.split(~r/\r?\n/) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    case Enum.split_while(lines, &(not (&1 =~ ~r/\(HTTP \d{3}\)$/))) do
      {["gh: " <> _ | _] = before, [last | _]} -> Enum.join(before ++ [last], ": ")
      _ -> nil
    end
  end

  # GitHub refuses a REST call with `{"message": …, "errors": […]}` on stdout. gh's
  # stderr keeps the message and drops `errors`, strings or objects, where the reason
  # usually is ("User can only have one pending review per pull request"). A GraphQL
  # answer has no top-level `message` and is left to gh's own line.
  defp rest_error(out, err, head) do
    with "{" <> _ = text <- String.trim(out),
         {:ok, %{"message" => message} = body} when is_binary(message) <- JSON.decode(text) do
      reasons = body["errors"] |> List.wrap() |> Enum.map(&reason/1)

      reason =
        [clip(message) | reasons]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.uniq()
        |> Enum.join(": ")

      status = http_status(err) || (head && head.status)

      cond do
        reason == "" -> nil
        status -> "#{reason} (HTTP #{status})"
        true -> reason
      end
    else
      _ -> nil
    end
  end

  defp reason(text) when is_binary(text), do: clip(text)
  defp reason(%{"message" => text}) when is_binary(text), do: clip(text)

  # A validation error without a message: `{"resource": "Label", "field": "name",
  # "code": "already_exists"}`.
  defp reason(%{} = error) do
    case for(key <- ~w(resource field code), is_binary(error[key]), do: error[key]) do
      [] -> nil
      parts -> clip(Enum.join(parts, " "))
    end
  end

  defp reason(_), do: nil

  defp clip(text) do
    text = String.trim(text)
    if String.length(text) > 200, do: String.slice(text, 0, 199) <> "…", else: text
  end

  defp http_status(err) do
    case Regex.run(~r/\(HTTP (\d{3})\)/, err) do
      [_, code] -> String.to_integer(code)
      _ -> nil
    end
  end

  defp first_line(text) do
    text |> String.split(~r/\r?\n/) |> Enum.map(&String.trim/1) |> Enum.find(&(&1 != ""))
  end
end
