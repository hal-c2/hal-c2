defmodule HalC2.SourceControl.EnvTokens do
  @moduledoc """
  Which server a token in the MC's environment is for, and so which `gh` and `glab`
  commands get it. Every command the MC starts takes its environment from `env/3`.

  The CLIs do not ask: gh sends `GH_ENTERPRISE_TOKEN` to whichever server a command
  names, and glab sends `GITLAB_TOKEN` to every server in its configuration, or, before
  1.126, to any at all. A lookup names its server in what a client pasted, and a sign-in
  check asks every server there is.

  A token is for one server (`meant/1`):

    * gh's `GH_TOKEN` and `GITHUB_TOKEN` are for github.com, its subdomains and the
      `*.ghe.com` tenancies, as gh has it.
    * the others are for `GH_HOST` or `GITLAB_HOST` when it is set;
    * else for the one server the CLI has a login for (glab's own configured default
      first, and gitlab.com when it has no login at all);
    * else for none. With several logins nothing says which one the token belongs to, a
      guess would send it to the wrong one, and each of them has its own stored login to
      go by. Setting `GH_HOST` or `GITLAB_HOST` says it.

  A command keeps a token only when every server it can reach is the one the token is
  for, and never the other CLI's. The CLIs' configuration is read again for each command,
  so a login made while the MC runs counts from the next one; it is one small file, and no
  process is started.
  """

  alias HalC2.GitHub

  @github ~w(GH_TOKEN GITHUB_TOKEN)
  @enterprise ~w(GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN)
  # What glab reads a credential from, with what says how to use it. They go together: an
  # OAuth marker without its token would spoil the stored login's.
  @gitlab ~w(GITLAB_TOKEN GITLAB_ACCESS_TOKEN OAUTH_TOKEN JOB_TOKEN CI_JOB_TOKEN
             GLAB_IS_OAUTH2 GLAB_ENABLE_CI_AUTOLOGIN)
  @names %{"gh" => @github ++ @enterprise, "glab" => @gitlab}
  # The repository every command is about unless it names one, whatever its checkout: the
  # MC's commands are about their checkout.
  @repository %{"gh" => "GH_REPO", "glab" => "GITLAB_REPO"}
  @gitlab_com "gitlab.com"

  @typedoc "`:host` is the server the command is for, `:any` for one that answers for any."
  @type opts :: [host: String.t() | :any | nil, env: [{String.t(), String.t()}] | nil]

  @doc """
  The environment `exe args` runs with, on top of the MC's: `opts[:env]` without any
  token in it, `GITLAB_HOST` for glab's `:host`, and each token that is not for the
  servers the command can reach, unset (`""`). For any other tool, `opts[:env]`.
  """
  @spec env(String.t(), [String.t()], opts) :: [{String.t(), String.t()}]
  def env(exe, args, opts \\ [])

  def env(exe, args, opts) when is_map_key(@names, exe) do
    tokens = @names |> Map.values() |> List.flatten()
    given = for {name, value} <- opts[:env] || [], name not in tokens, do: {name, value}
    host = opts[:host] || given_host(exe, given)
    pin = if exe == "glab" and is_binary(host), do: [{"GITLAB_HOST", host}], else: []

    Enum.reject(given, &(pin != [] and elem(&1, 0) == "GITLAB_HOST")) ++
      pin ++
      for name <- [@repository[exe] | foreign(exe) ++ withheld(exe, args, host, config(exe))],
          do: {name, ""}
  end

  def env(_exe, _args, opts), do: opts[:env] || []

  @doc """
  The arguments that keep a glab command on `host`. `GITLAB_HOST=gitlab.com` is glab's
  default and so says nothing to it: from a checkout with a remote on another server it
  knows, the command would go there.
  """
  @spec aim([String.t()], String.t() | nil) :: [String.t()]
  def aim(args, host) do
    if is_binary(host) and same?(host, @gitlab_com) and
         Enum.any?(config("glab").hosts, &(not same?(&1, @gitlab_com))) do
      case args do
        ["api" | _] ->
          if flag(args, ["--hostname"]), do: args, else: args ++ ["--hostname", @gitlab_com]

        ["repo", "view", path | rest] ->
          if address(path) || known(path, [@gitlab_com]),
            do: args,
            else: ["repo", "view", "#{@gitlab_com}/#{path}" | rest]

        _ ->
          args
      end
    else
      args
    end
  end

  @doc "The server the MC's environment tells glab to use, as written there, or nil."
  @spec gitlab_host() :: String.t() | nil
  def gitlab_host do
    if ci_login?(),
      do: value("CI_SERVER_FQDN"),
      else: Enum.find_value(~w(GITLAB_HOST GITLAB_URI GL_HOST), &value/1)
  end

  @doc "The server glab goes to when nothing names one, as written where it is set."
  @spec gitlab_default() :: String.t()
  def gitlab_default, do: gitlab_host() || config("glab").default || @gitlab_com

  @doc """
  The project and the server of a GitLab name that says both, as `{group/project, host}`:

    * an address, `https://host[:port]/group/project`, `ssh://git@host[:port]/group/project`
      or `git@host:group/project`, of the project or a page of it (`/-/...`). Only a web
      address's port is the server's: over SSH it is glab's server on that host.
    * `HOST/group/project` when glab knows a server by that name.

  Nil for any other path, whose first part is a group on glab's default server.
  """
  @spec gitlab_path(String.t()) :: {String.t(), String.t()} | nil
  def gitlab_path(name) do
    config = config("glab")

    servers =
      for host when is_binary(host) <- [gitlab_host(), config.default | config.hosts], do: host

    name = String.trim(name)

    if host = known(name, [@gitlab_com | servers]),
      do: {String.replace_prefix(name, host <> "/", ""), host},
      else: addressed(name, servers)
  end

  # A `host:8443/group/project` glab does not know is no address of ssh's: that is a port.
  defp addressed(name, servers) do
    [project | _] = String.split(name, "/-/", parts: 2)

    with {host, path} <- HalC2.RepositoryKey.parts(project),
         true <- host =~ ~r/\A[^-?#%\s][^?#%\s]*\z/,
         false <- project =~ ~r{\A[^/@:]+:\d+/} do
      case Regex.run(~r{\Ahttps?://(?:[^/?#]*@)?([^/?#]+)}i, project) do
        [_, authority] -> {path, String.downcase(authority)}
        nil -> {path, web_server(if(host =~ ":", do: "[#{host}]", else: host), servers)}
      end
    else
      _ -> nil
    end
  end

  # An SSH address does not say which port the server's web address has: glab's
  # configuration does, when it has one server on that host.
  defp web_server(host, servers) do
    key = host_key(host)
    on_host = Enum.filter(servers, &(&1 |> host_key() |> String.replace(~r/:\d+\z/, "") == key))

    # As glab has it, whose configuration is looked up by that spelling.
    Enum.find(on_host, &same?(&1, host)) || only(Enum.uniq_by(on_host, &host_key/1)) || key
  end

  @doc """
  The server for a GitLab project named without one, when glab's own default is not it:
  `{:ok, host}` for the only server the user is signed in to while the default is signed
  out, `{:ok, nil}` for the default, and an error that names the servers when they are
  signed in to several others, as nothing says which of them is meant.
  """
  @spec gitlab_server() :: {:ok, String.t() | nil} | {:error, String.t()}
  def gitlab_server do
    config = config("glab")
    default = config.default || @gitlab_com
    named? = gitlab_host() != nil
    token? = token?("glab") and same?(default, meant("glab", config))

    cond do
      named? or token? or config.logins == [] -> {:ok, nil}
      Enum.any?(config.logins, &same?(&1, default)) -> {:ok, nil}
      only = only(config.logins) -> {:ok, only}
      true -> {:error, several(config.logins, default)}
    end
  end

  defp several(logins, default) do
    {last, others} = List.pop_at(logins, -1)

    "You are not signed in to #{bare(default)}, but to #{Enum.join(others, ", ")} and #{last}. " <>
      "Start the name with the one you mean, as in #{hd(logins)}/group/project."
  end

  @doc """
  The variables whose token gh calls `host` with, the first one set being the one it
  takes.
  """
  @spec github_names(String.t()) :: [String.t()]
  def github_names(host) do
    cond do
      github?(host) -> @github
      same?(host, meant("gh", config("gh"))) -> @enterprise
      true -> []
    end
  end

  @doc """
  The environment a `gh` command for `host` runs with when a token is saved for it
  (`HalC2.SourceControl.HostTokens`): that token, in the variable gh reads for that server,
  and no other. `GH_HOST` keeps the command on the server, and `GH_DEBUG` would print the
  request's headers.
  """
  @spec saved_gh(String.t(), String.t()) :: [{String.t(), String.t()}]
  def saved_gh(host, token) do
    holder = if github?(host), do: "GH_TOKEN", else: "GH_ENTERPRISE_TOKEN"

    [{"GH_HOST", host}, {"GH_DEBUG", ""}, {@repository["gh"], ""}] ++
      for name <- @github ++ @enterprise ++ @gitlab,
          do: {name, if(name == holder, do: token, else: "")}
  end

  @doc "The server gh asks when nothing says which: `GH_HOST`, the only one it knows, or github.com."
  @spec gh_default() :: String.t()
  def gh_default do
    case {value("GH_HOST"), config("gh").hosts} do
      {nil, [only]} -> only
      {nil, _none_or_several} -> "github.com"
      {host, _} -> host
    end
  end

  @doc "The servers gh knows, with those a token in the MC's environment is for."
  @spec gh_hosts() :: [String.t()]
  def gh_hosts do
    config = config("gh")
    github = if Enum.any?(@github, &value/1), do: ["github.com"], else: []
    other = if token?("gh"), do: List.wrap(meant("gh", config)), else: []
    Enum.uniq_by(config.hosts ++ github ++ other, &host_key/1)
  end

  @doc "Whether gh takes a checkout's remote on `host` for one of its servers."
  @spec gh_knows?(String.t()) :: boolean
  def gh_knows?(host) do
    Enum.any?(config("gh").hosts, &same?(&1, host)) or
      (github?(host) and Enum.any?(@github, &value/1))
  end

  @doc """
  The server `exe args` names that the user is not signed in to there: neither by a login
  of the CLI's nor by a token meant for it. Nil when it names none, or github.com, which
  gh itself says.
  """
  @spec signed_out(String.t(), [String.t()], opts) :: String.t() | nil
  def signed_out(exe, args, opts \\ []) do
    config = config(exe)

    with [host | _] when is_binary(host) <- named(exe, args, opts[:host], config),
         false <- exe == "gh" and github?(host),
         false <- Enum.any?(config.logins, &same?(&1, host)),
         false <- same?(host, meant(exe, config)) and token?(exe) do
      host
    else
      _ -> nil
    end
  end

  @doc """
  What asks the token's own server for what `args`, a sign-in check of every server, had
  to ask without it; nil when nothing was kept from it.
  """
  @spec apart(String.t(), [String.t()]) :: [String.t()] | nil
  def apart(exe, args) when is_map_key(@names, exe) do
    config = config(exe)
    host = meant(exe, config)
    kept_back = withheld(exe, args, given_host(exe, []), config)

    if host && Enum.any?(kept_back, &(&1 in token_names(exe) and value(&1) != nil)),
      do: args ++ ["--hostname", host]
  end

  def apart(_exe, _args), do: nil

  # --- which server a token is for ------------------------------------------------------

  defp meant("gh", config) do
    case value("GH_HOST") do
      nil -> only(Enum.reject(config.logins, &github?/1))
      host -> if github?(host), do: nil, else: host
    end
  end

  defp meant("glab", config) do
    cond do
      host = gitlab_host() -> bare(host)
      config.default && not same?(config.default, @gitlab_com) -> bare(config.default)
      config.logins == [] -> @gitlab_com
      true -> only(config.logins)
    end
  end

  defp only([host]), do: host
  defp only(_none_or_several), do: nil

  # --- which servers a command reaches --------------------------------------------------

  # The tokens `exe args` must not have.
  defp withheld("gh", args, host, config) do
    reached = reached("gh", args, host, config)
    {github, others} = Enum.split_with(reached, &(&1 != :any and github?(&1)))
    meant = meant("gh", config)

    # gh itself keeps the plain ones for GitHub's own servers, whatever server it is asked.
    if(github == [] and :any not in others, do: @github, else: []) ++
      if(others != [] and Enum.all?(others, &same?(&1, meant)), do: [], else: @enterprise)
  end

  defp withheld("glab", args, host, config) do
    meant = meant("glab", config)

    if Enum.all?(reached("glab", args, host, config), &same?(&1, meant)),
      do: [],
      else: @gitlab
  end

  # Every server `exe args` can go to: those it names, and where it goes by itself when it
  # names none or only part of an address.
  defp reached(_exe, _args, :any, _config), do: [:any]

  defp reached(exe, args, host, config) do
    named = named(exe, args, host, config)
    left? = named == [] or nil in named
    Enum.reject(named, &is_nil/1) ++ if(left?, do: unnamed(exe, args, host, config), else: [])
  end

  # The servers a command's arguments, or `host`, name; nil for a repository without one.
  defp named("gh", args, host, _config) do
    with [] <- GitHub.named_hosts(args), do: List.wrap(host)
  end

  defp named("glab", args, host, config) do
    host = host || gitlab_host()

    cond do
      named = flag(args, ["--hostname", "--host"]) ->
        [named]

      match?(["auth", "status" | _], args) ->
        [nil]

      named = viewed(args) && address(viewed(args)) ->
        [named]

      # glab takes the first part of a path for a server when it knows one by that name.
      first = viewed(args) && known(viewed(args), [@gitlab_com, host | config.hosts]) ->
        [first, host]

      # Told gitlab.com, glab still goes by the checkout's remotes (`aim/2`).
      is_binary(host) and not same?(host, @gitlab_com) ->
        [bare(host)]

      true ->
        []
    end
  end

  # gh goes to `GH_HOST`, or by the checkout's remotes to any server in its
  # configuration, one with no login included. A sign-in check asks them all.
  defp unnamed("gh", args, _host, config) do
    all = ["github.com" | config.hosts]

    case {value("GH_HOST"), args} do
      {nil, _} -> all
      {host, ["auth", "status" | _]} -> [host | all]
      {host, _} -> [host]
    end
  end

  # A repository given without a server is on glab's default one, whatever the checkout.
  defp unnamed("glab", ["repo", "view", _path | _], host, config),
    do: [bare(host || gitlab_host() || config.default || @gitlab_com)]

  # glab before 1.79 checks every server it knows without being told `--all`.
  defp unnamed("glab", ["auth", "status" | _], host, config) do
    default = host || gitlab_host() || config.default || @gitlab_com
    Enum.map([default | config.hosts], &bare/1)
  end

  defp unnamed("glab", _args, host, config) do
    for host <- [host, gitlab_host(), config.default, @gitlab_com | config.hosts],
        is_binary(host),
        do: bare(host)
  end

  # The repository `glab repo view` is given.
  defp viewed(["repo", "view", path | _]), do: path
  defp viewed(_args), do: nil

  # `owner/project` names no server, whatever its owner is called.
  defp known(path, hosts) do
    with [first, _, _ | _] <- String.split(path, "/"),
         true <- Enum.any?(hosts, &same?(&1, first)) do
      first
    else
      _ -> nil
    end
  end

  defp flag(args, flags) do
    args
    |> Enum.zip(Enum.drop(args, 1))
    |> Enum.find_value(fn {flag, value} -> flag in flags && value end)
  end

  # --- hosts ----------------------------------------------------------------------------

  # The servers gh gives `GH_TOKEN` to.
  defp github?(host) do
    host = String.downcase(host)

    host in ["github.com", "github.localhost"] or
      String.ends_with?(host, [".github.com", ".github.localhost", ".ghe.com"])
  end

  defp same?(one, other) when is_binary(one) and is_binary(other),
    do: host_key(one) == host_key(other)

  defp same?(_one, _other), do: false

  @doc """
  The host, with its port, of an address that a CLI takes for one: `https://host/o/r`,
  `ssh://git@host/o/r` or `git@host:o/r`. Nil for anything else.
  """
  @spec address(String.t()) :: String.t() | nil
  def address(text) do
    text = String.trim(text)

    cond do
      text =~ ~r{\A[a-z][a-z0-9+.-]*://}i -> bare(text)
      match = Regex.run(~r{\Agit@([^:/?#]+)}, text) -> List.last(match)
      true -> nil
    end
  end

  @doc """
  A host, or an address with one, as it is compared: `https://Git.Example.com:443/` and
  `git.example.com` are one server; another port is another. An IPv6 host is compared in
  its shortest spelling.
  """
  @spec host_key(String.t()) :: String.t()
  def host_key(host) do
    key = host |> bare() |> String.downcase() |> String.replace_suffix(":443", "")

    with [bracketed, address] <- Regex.run(~r/\A\[([^\]]+)\]/, key),
         {:ok, ip} <- :inet.parse_ipv6strict_address(String.to_charlist(address)) do
      String.replace_prefix(key, bracketed, "[#{:inet.ntoa(ip)}]")
    else
      _ -> key
    end
  end

  # glab's host variables may hold an address.
  defp bare(host) do
    host
    |> String.trim()
    |> String.replace(~r{\A[a-z][a-z0-9+.-]*://(?:[^/?#]*@)?}i, "")
    |> String.split(["/", "?", "#"])
    |> hd()
  end

  # --- the environment ------------------------------------------------------------------

  defp given_host("glab", env),
    do: Enum.find_value(env, fn {name, value} -> name == "GITLAB_HOST" && value end)

  defp given_host("gh", _env), do: nil

  # The other CLI's: this one has no use for them.
  defp foreign(exe), do: @names |> Map.delete(exe) |> Map.values() |> List.flatten()

  defp token?(exe), do: Enum.any?(token_names(exe), &value/1)

  defp token_names("gh"), do: @enterprise

  defp token_names("glab"),
    do: @gitlab -- ~w(CI_JOB_TOKEN GLAB_IS_OAUTH2 GLAB_ENABLE_CI_AUTOLOGIN)

  defp ci_login?,
    do: value("GLAB_ENABLE_CI_AUTOLOGIN") == "true" and value("GITLAB_CI") == "true"

  defp value(name) do
    case System.get_env(name, "") do
      "" -> nil
      value -> value
    end
  end

  # --- the CLIs' configuration ----------------------------------------------------------

  # The servers `exe` has an entry for, those of them it has a login for, and the default
  # it is configured with. Values are looked at only for being there.
  defp config("gh") do
    entries = "gh" |> lines() |> children()

    %{
      hosts: for({host, _, _} <- entries, do: host),
      logins:
        for({host, _, entry} <- entries, filled?(entry, ~w(user users oauth_token)), do: host),
      default: nil
    }
  end

  defp config("glab") do
    top = "glab" |> lines() |> children()

    entries =
      Enum.find_value(top, [], fn {key, _, entry} -> key == "hosts" && children(entry) end)

    %{
      hosts: for({host, _, _} <- entries, do: host),
      logins:
        for(
          {host, _, entry} <- entries,
          # glab starts out with an entry for gitlab.com that has no login in it.
          filled?(entry, ~w(token job_token oauth2_refresh_token user)) or keyring?(entry),
          do: host
        ),
      default: Enum.find_value(top, fn {key, value, _} -> key == "host" && value end)
    }
  end

  defp filled?(entry, names) do
    Enum.any?(children(entry), fn {key, value, below} ->
      key in names and (value != nil or below != [])
    end)
  end

  defp keyring?(entry),
    do:
      Enum.any?(children(entry), fn {key, value, _} -> {key, value} == {"use_keyring", "true"} end)

  # The CLIs' own configuration, where they keep it: no part of it is a client's.
  # sobelow_skip ["Traversal.FileModule"]
  defp lines(exe) do
    case File.read(file(exe)) do
      {:ok, text} ->
        text
        |> String.replace_invalid()
        |> String.split(~r/\r?\n/)
        |> Enum.reject(&(&1 =~ ~r/^\s*(#|$)/))

      _ ->
        []
    end
  end

  defp file("gh"), do: Path.join(GitHub.config_dir(), "hosts.yml")

  defp file("glab") do
    own = &Path.join([&1, "glab-cli", "config.yml"])
    home = own.(Path.expand("~/.config"))

    data =
      if match?({:unix, :darwin}, :os.type()),
        do: Path.expand("~/Library/Application Support"),
        else: Path.expand("~/.config")

    shared = (value("XDG_CONFIG_DIRS") || "/etc/xdg") |> String.split(":", trim: true)

    if dir = value("GLAB_CONFIG_DIR") do
      Path.join(dir, "config.yml")
    else
      files = [home, own.(value("XDG_CONFIG_HOME") || data) | Enum.map(shared, own)]
      Enum.find(files, home, &File.regular?/1)
    end
  end

  # One level of the block YAML both CLIs write: `{key, value or nil, the lines below it}`
  # for each key at the first line's indentation. A key may be quoted or hold a port.
  defp children([]), do: []

  defp children([first | _] = lines) do
    indent = indent(first)

    lines
    |> Enum.chunk_while(
      nil,
      fn line, entry ->
        cond do
          indent(line) != indent -> {:cont, entry && add(entry, line)}
          entry -> {:cont, done(entry), start(line)}
          true -> {:cont, start(line)}
        end
      end,
      &{:cont, &1 && done(&1), nil}
    )
    |> Enum.reject(&is_nil/1)
  end

  defp start(line) do
    case Regex.run(~r/^\s*(?:"([^"]*)"|'([^']*)'|([^\s"'][^\s]*?)):(?:\s+(.*))?$/, line) do
      [_ | parts] ->
        [double, single, plain | rest] = parts ++ List.duplicate("", 3 - min(length(parts), 3))
        {double <> single <> plain, filled(List.first(rest) || ""), []}

      nil ->
        nil
    end
  end

  defp add({key, value, below}, line), do: {key, value, [line | below]}
  defp done({key, value, below}), do: {key, value, Enum.reverse(below)}

  # glab writes a token as `!!null glpat-…`.
  defp filled(value) do
    value =
      value
      |> String.replace(~r/^!!\w+\s*/, "")
      |> String.trim()
      |> String.trim("\"")
      |> String.trim("'")

    if value in ["", "null", "~", "{}", "[]"], do: nil, else: value
  end

  defp indent(line), do: byte_size(line) - byte_size(String.trim_leading(line))
end
