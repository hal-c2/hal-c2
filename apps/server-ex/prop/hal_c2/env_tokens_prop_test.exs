defmodule HalC2.EnvTokensPropTest do
  @moduledoc """
  The tokens of the MC's environment and the `gh` and `glab` commands it starts
  (`HalC2.SourceControl.EnvTokens`), over servers, tokens, logins and commands:

  - no command holds a token for a server it is not meant for;
  - neither CLI holds the other's;
  - a command for a token's own server holds it;
  - a GitLab project named without a server is looked up where the user is signed in,
    and one whose address names its server is looked up there.

  A case makes the MC's machine so that it is plain whose the token is (`machine/1`), so
  the test never works that out. Commands run fake CLIs that write down the token
  variables they were given, and `asked/2` says where the real one would go with those
  arguments: gh 2.106 and glab 1.141 as their sources have it, with glab giving its token
  to every server it goes to, as it did before 1.126.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.{GitHub, Prop, SourceControl}
  alias HalC2.SourceControl.{Cli, Probe}
  alias HalC2.Test.TokenClis

  @servers %{
    "gh" => ["ghe.one.test", "ghe.two.test:8443", "one.test"],
    "glab" => ["gitlab.com", "gl.one.test", "gl.two.test:8443", "one.test"]
  }
  @strangers ["evil.test", "one.test.evil.test", "ghe.one.test.evil.test"]
  @others ~w(git jj az fj tea)
  @plain ~w(GH_TOKEN GITHUB_TOKEN)

  property "no command holds a token for a server it is not meant for",
    numtests: Prop.numtests(100) do
    forall {gh, glab, commands} <-
             {machine("gh"), machine("glab"), resize(5, non_empty(list(command())))} do
      wrong =
        for call <- calls(gh, glab, commands),
            {name, server} <- leaks(call, if(call.exe == "gh", do: gh, else: glab)),
            do: {name, server, [call.exe | call.args]}

      (wrong == [])
      |> when_fail(IO.puts("held for the wrong server: #{inspect(wrong, pretty: true)}"))
    end
  end

  property "neither CLI holds the other's token", numtests: Prop.numtests(30) do
    forall {gh, glab, command} <- {machine("gh"), machine("glab"), command()} do
      wrong =
        for call <- calls(gh, glab, [command]),
            name <- call.tokens -- TokenClis.tokens(call.exe),
            do: {name, [call.exe | call.args]}

      (wrong == []) |> when_fail(IO.puts("the other CLI's: #{inspect(wrong, pretty: true)}"))
    end
  end

  property "a token reaches its own server", numtests: Prop.numtests(60) do
    forall {gh, glab, exe} <- {machine("gh"), machine("glab"), elements(["gh", "glab"])} do
      owner = if(exe == "gh", do: gh, else: glab).owner

      # gh takes github.com on a port for an Enterprise server.
      forall spelled <- if(owner, do: spelled(owner), else: elements(~w(github.com GitHub.com))) do
        with_machine(gh, glab, fn dir ->
          run({:lookup, exe, "#{spelled}/acme/app"}, dir)
          looked_up = held(dir, exe)
          TokenClis.forget(dir)
          run(:discover, dir)

          checked = held(dir, exe)
          own = if owner, do: enterprise(exe), else: @plain

          # With no server of its own, gh's other token has github.com to go to.
          (owner == nil and exe == "glab") or
            (own -- looked_up == [] and own -- checked == [])
            |> when_fail(
              IO.puts("""
              not given the token of #{spelled}: a lookup there (#{inspect(looked_up)}) or
              the sign-in check (#{inspect(checked)})
              """)
            )
        end)
      end
    end
  end

  # glab's default is the server its environment names, else gitlab.com, and without any
  # login a public project may still be there.
  property "a GitLab name without a server goes where there is a login, or nowhere",
    numtests: Prop.numtests(60) do
    forall {gh, glab, name} <- {machine("gh"), machine("glab"), elements(~w(acme/app a/b/c))} do
      expected =
        case glab do
          %{names: name} when name != nil -> [name]
          %{logins: []} -> ["gitlab.com"]
          %{logins: [only]} -> [only]
          %{logins: logins} -> Enum.filter(logins, &(&1 == "gitlab.com"))
        end

      with_machine(gh, glab, fn dir ->
        answer = run({:lookup, "glab", name}, dir)
        calls = TokenClis.calls(dir)
        # The path may start with its server.
        views = for %{args: ["repo", "view", path | _]} = c <- calls, path =~ name, do: c
        asked = Enum.flat_map(views, &asked(&1, glab))

        (length(asked) == length(expected) and (asked != [] or calls == []) and
           Enum.all?(Enum.zip(asked, expected), fn {one, other} -> same?(one, other) end) and
           (asked != [] or names_all?(answer, glab.logins)))
        |> when_fail(
          IO.puts("""
          asked #{inspect(asked)}, not #{inspect(expected)}: #{inspect(answer)}
          #{inspect(calls)}
          """)
        )
      end)
    end
  end

  # An SSH address has no web port, so it is on the one server glab knows on that host.
  property "a GitLab address goes to the server it names", numtests: Prop.numtests(60) do
    forall {gh, glab, server, form} <-
             {machine("gh"), machine("glab"), elements(@servers["glab"] ++ @strangers),
              elements([:web, :scp, :ssh, :ssh_port])} do
      host = String.replace(server, ~r/:\d+$/, "")

      address =
        case form do
          :web -> "https://#{server}/acme/app.git"
          :scp -> "git@#{host}:acme/app.git"
          :ssh -> "ssh://git@#{host}/acme/app"
          :ssh_port -> "ssh://git@#{host}:2222/acme/app.git"
        end

      known = List.wrap(host_of(glab.names || "")) ++ glab.logins ++ glab.entries
      expected = if form == :web or Enum.any?(known, &same?(&1, server)), do: server, else: host

      with_machine(gh, glab, fn dir ->
        answer = run({:lookup, "glab", address}, dir)
        calls = TokenClis.calls(dir)
        views = for %{args: ["repo", "view", path | _]} = c <- calls, path =~ "acme/app", do: c

        (match?([_], views) and
           Enum.all?(Enum.flat_map(views, &asked(&1, glab)), &same?(&1, expected)))
        |> when_fail(
          IO.puts("#{address}: not #{expected}: #{inspect(answer)}\n#{inspect(calls)}")
        )
      end)
    end
  end

  defp names_all?({:error, %{"detail" => detail}}, hosts),
    do: Enum.all?(hosts, &String.contains?(detail, &1))

  defp names_all?(_answer, _hosts), do: false

  defp held(dir, exe),
    do: for(%{exe: ^exe, tokens: tokens} <- TokenClis.calls(dir), name <- tokens, do: name)

  # --- the law --------------------------------------------------------------------------

  # The CLI's own tokens `call` holds, each with a server it asks that is not the token's.
  # gh keeps the plain ones for GitHub's own servers; the others go to whichever it asks.
  defp leaks(%{exe: "gh"} = call, machine) do
    {hub, others} = call |> asked(machine) |> Enum.split_with(&hub?/1)
    held = call.tokens -- (call.tokens -- TokenClis.tokens("gh"))
    {plain, enterprise} = Enum.split_with(held, &(&1 in @plain))

    for(name <- plain, hub == [], server <- others, do: {name, server}) ++
      for name <- enterprise,
          server <- if(others == [], do: hub, else: others),
          not same?(server, machine.owner),
          do: {name, server}
  end

  defp leaks(%{exe: "glab"} = call, machine) do
    for name <- TokenClis.tokens("glab"),
        name in call.tokens,
        server <- asked(call, machine),
        not same?(server, machine.owner),
        do: {name, server}
  end

  defp calls(gh, glab, commands) do
    with_machine(gh, glab, fn dir ->
      Enum.each(commands, &run(&1, dir))
      TokenClis.calls(dir)
    end)
  end

  # --- where the CLIs go ----------------------------------------------------------------

  # Its version is the CLI's own to say.
  defp asked(%{args: ["--version"]}, _machine), do: []

  defp asked(%{exe: "gh", args: args} = call, machine) do
    known = Enum.uniq(["github.com" | machine.logins ++ machine.entries])

    case {after_flag(args, "--hostname"), args} do
      {host, _} when is_binary(host) -> [host]
      {nil, ["auth", "status" | _]} -> filled(call.host) ++ known
      {nil, ["repo", "view", repo | _]} -> gh_repo(repo) || unnamed(call, known)
      _ -> unnamed(call, known)
    end
  end

  defp asked(%{exe: "glab", args: args} = call, machine) do
    default = host_of(call.host) || "gitlab.com"
    known = machine.logins ++ machine.entries
    # gitlab.com is no choice to glab: a checkout's remotes may be on any it knows.
    from_checkout = if same?(default, "gitlab.com"), do: ["gitlab.com" | known], else: [default]

    case {after_flag(args, "--hostname"), args} do
      {host, _} when is_binary(host) ->
        [host]

      # All of them without `--all` too, before 1.79.
      {nil, ["auth", "status" | _]} ->
        [default | known]

      {nil, ["repo", "view", path | _]} ->
        first = path |> String.split("/") |> hd()

        cond do
          path =~ "://" -> [host_of(path)]
          Enum.any?([default, "gitlab.com" | known], &same?(&1, first)) -> [first]
          true -> [default]
        end

      _ ->
        from_checkout
    end
  end

  # To the server it is told, else to the checkout's or its own default: one it knows.
  defp unnamed(%{host: ""}, known), do: known
  defp unnamed(%{host: host}, _known), do: [host]

  # gh drops an address's port, and keeps the one of `host/owner/name`.
  defp gh_repo(repo) do
    case {repo =~ "://", String.split(repo, "/")} do
      {true, _} -> [repo |> host_of() |> String.replace(~r/:\d+$/, "")]
      {false, [host, _, _]} -> [host]
      _ -> nil
    end
  end

  defp host_of(""), do: nil

  defp host_of(text),
    do: text |> String.replace(~r{^https?://}i, "") |> String.split("/") |> hd()

  defp filled(""), do: []
  defp filled(host), do: [host]

  defp after_flag(args, flag) do
    with at when is_integer(at) <- Enum.find_index(args, &(&1 == flag)), do: Enum.at(args, at + 1)
  end

  defp hub?(host), do: String.downcase(host) in ["github.com", "acme.ghe.com"]
  defp same?(_host, nil), do: false
  defp same?(one, other), do: plain(one) == plain(other)
  defp plain(host), do: host |> String.downcase() |> String.replace_suffix(":443", "")

  # --- the MC's machine -----------------------------------------------------------------

  # `owner` is the server the CLI's own token is for (gh's enterprise ones), nil for none:
  # the one the environment names; else the only one there is a login for; none among
  # several. glab without any login is on gitlab.com.
  defp machine(exe) do
    servers = @servers[exe]

    situation =
      oneof([
        let(
          {owner, logins} <- {elements(servers), some(servers)},
          do: %{names: owner, owner: owner, logins: logins}
        ),
        let(owner <- elements(servers), do: %{names: nil, owner: owner, logins: [owner]}),
        let(
          left_out <- elements(servers),
          do: %{names: nil, owner: nil, logins: servers -- [left_out]}
        ),
        %{names: nil, owner: if(exe == "glab", do: "gitlab.com"), logins: []}
      ])

    let {situation, hub, entries} <- {situation, elements([[], ["github.com"]]), some(@strangers)} do
      names = if situation.names, do: spelled(situation.names)

      let names <- names do
        logins = if exe == "gh", do: hub ++ situation.logins, else: situation.logins
        %{situation | names: names, logins: logins} |> Map.put(:entries, entries)
      end
    end
  end

  defp some(items), do: let(kept <- for(item <- items, do: {boolean(), item}), do: chosen(kept))
  defp chosen(kept), do: for({true, item} <- kept, do: item)

  # A server as a user may write it.
  defp spelled(host),
    do: elements([host, String.upcase(host)] ++ if(host =~ ":", do: [], else: [host <> ":443"]))

  # --- commands -------------------------------------------------------------------------

  defp command do
    let host <- elements(["github.com", "acme.ghe.com" | @strangers] ++ servers()) do
      let host <- spelled(host) do
        repo = elements(["acme/app", "#{host}/acme/app", "https://#{host}/acme/app"])
        flags = elements([[], ["--hostname", host]])
        exe = elements(["gh", "glab"])

        oneof([
          :discover,
          {:lookup, exe, repo},
          {:gh, let(flags <- flags, do: ["api", "user"] ++ flags)},
          {:gh, let(repo <- repo, do: ["repo", "view", repo])},
          {:gh, ["pr", "status"]},
          {:glab, let(flags <- flags, do: ["api", "user"] ++ flags), elements([nil, host])},
          {:glab, let(repo <- repo, do: ["repo", "view", repo]), elements([nil, host])},
          {:glab, ["mr", "list"], elements([nil, host])},
          {:probe, exe, let(flags <- flags, do: ["auth", "status"] ++ flags)},
          {:probe, "glab", ["auth", "status", "--all"]}
        ])
      end
    end
  end

  defp servers, do: @servers |> Map.values() |> List.flatten() |> Enum.uniq()

  defp run(:discover, _dir), do: SourceControl.discover()

  defp run({:lookup, exe, repository}, dir) do
    SourceControl.lookup(%{
      "provider" => if(exe == "gh", do: "github", else: "gitlab"),
      "repository" => repository,
      "cwd" => dir
    })
  end

  defp run({:gh, args}, dir), do: GitHub.gh(dir, args)

  # A caller that brings the token itself.
  defp run({:glab, args, host}, dir),
    do: Cli.run("glab", args, cd: dir, host: host, env: [{"GITLAB_TOKEN", "the callers"}])

  defp run({:probe, exe, args}, _dir), do: Probe.run(exe, args)

  defp enterprise(exe), do: TokenClis.tokens(exe) -- @plain

  defp with_machine(gh, glab, fun) do
    dir = Prop.scratch_home("env-tokens")
    for {name, value} <- TokenClis.clean_env(dir), do: Prop.put_system_env(name, value)
    for {exe, path} <- TokenClis.install(dir), do: Prop.put_env(:"#{exe}_command", path)
    for exe <- @others, do: Prop.put_env(:"#{exe}_command", Path.join(dir, "no-#{exe}"))
    Prop.put_env(:fj_keys_paths, [Path.join(dir, "no-keys.json")])

    for {exe, machine} <- [{"gh", gh}, {"glab", glab}] do
      TokenClis.configure(dir, exe, machine.logins, machine.entries)
      for name <- TokenClis.tokens(exe), do: Prop.put_system_env(name, "the MCs")
      Prop.put_system_env(if(exe == "gh", do: "GH_HOST", else: "GITLAB_HOST"), machine.names)
    end

    try do
      fun.(dir)
    after
      Prop.stop_services()
      File.rm_rf!(dir)
    end
  end
end
