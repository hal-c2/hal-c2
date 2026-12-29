defmodule HalC2.SourceControl do
  @moduledoc """
  Source control hosts through their own CLIs: which are installed and signed in
  (`server.discoverSourceControl`), and repository lookup, clone, and publish
  (`sourceControl.*`, see `HalC2.SourceControl.Publish`) for GitHub (`gh`), GitLab
  (`glab`), Forgejo / Gitea (`fj` or `tea`, see `HalC2.SourceControl.Forgejo`), Azure
  DevOps (`az`) and Bitbucket (its REST API).

  A rescan first reads the login shell's `PATH` again (`HalC2.LoginShell.Refresh`, 5
  seconds at most), then asks every tool at once, each command bounded by
  `HalC2.SourceControl.Probe`: the slowest is `az`, with two commands of 20 seconds, so a
  scan of hung tools takes about 45 seconds. A Forgejo server that stops answering after
  `fj` confirmed the login can add the account lookup's two 30-second limits. A tool found
  working is kept for 5 seconds (`HalC2.SourceControl.RecentTools`).

  `Option` fields travel in their JSON encoding: `%{"_tag" => "Some", "value" => v}`
  or `%{"_tag" => "None"}`.
  """

  alias HalC2.Orchestration.UserFacingErrors
  alias HalC2.SourceControl.{Cli, CloneAddress, EnvTokens, HostGate, HostTokens, Http}
  alias HalC2.SourceControl.{HttpsInstead, Probe, Publish}
  alias HalC2.SourceControl.RecentTools

  @timeout 10_000
  @bitbucket_timeout 30_000
  @bitbucket_probe_timeout 3_000
  @bitbucket_redirects 3

  @vcs [
    {"git", "Git", "git", true,
     "Install Git from https://git-scm.com/downloads or with your package manager."},
    {"jj", "Jujutsu", "jj", false,
     "Install Jujutsu with `brew install jj` or from https://github.com/jj-vcs/jj."}
  ]

  @providers [
    {"github", "GitHub", "gh", ~w(auth status --json hosts),
     "Install the GitHub command-line tool (`gh`) via https://cli.github.com/ or your package manager (for example `brew install gh`)."},
    {"gitlab", "GitLab", "glab", ~w(auth status),
     "Install the GitLab command-line tool (`glab`) from https://gitlab.com/gitlab-org/cli or your package manager (for example `brew install glab`)."},
    {"azure-devops", "Azure DevOps", "az", ~w(account show --query user.name -o tsv),
     "Install the Azure command-line tools (`az`), then enable Azure DevOps support with `az extension add --name azure-devops`."}
  ]

  @doc """
  `server.discoverSourceControl`. The tools are asked together, each command within
  `HalC2.SourceControl.Probe.timeout/1`, and one found working is not asked again for a
  few seconds (`HalC2.SourceControl.RecentTools`). Each hosting provider says whether it is
  offered when a project is added or published (`HalC2.SourceControl.Offered`).
  """
  def discover(_input \\ %{}) do
    HalC2.LoginShell.Refresh.refresh()

    vcs =
      for {kind, label, exe, implemented, hint} <- @vcs do
        Task.async(fn ->
          RecentTools.fetch({kind, find(exe)}, fn ->
            tool(label, exe, hint)
            |> Map.merge(%{"kind" => kind, "implemented" => implemented})
          end)
        end)
      end

    providers =
      for {kind, label, exe, auth_args, hint} <- @providers do
        Task.async(fn ->
          RecentTools.fetch({kind, find(exe), saved(kind)}, fn ->
            item = tool(label, exe, hint)

            auth =
              cond do
                failure = saved_failure(kind) -> failure
                item["status"] == "available" -> auth(kind, exe, auth_args)
                true -> auth_json("unknown", nil, nil, nil)
              end

            Map.merge(item, %{"kind" => kind, "auth" => auth})
          end)
        end)
      end

    # Forgejo reads the MC's own checkout for its remote. Bitbucket's account check runs
    # beside the CLI probes, so the scan waits on the slowest of them, not their sum.
    forgejo =
      Task.async(fn ->
        RecentTools.fetch({"forgejo", find("fj"), find("tea")}, fn ->
          HalC2.SourceControl.Forgejo.discover(File.cwd!())
        end)
      end)

    bitbucket = Task.async(&bitbucket/0)
    # Each command a probe runs is bounded, so these end on their own.
    {github_gitlab, azure} = providers |> Task.await_many(:infinity) |> Enum.split(2)

    found =
      github_gitlab ++
        [Task.await(forgejo, :infinity)] ++ azure ++ [bitbucket_result(bitbucket)]

    {:ok,
     %{
       "versionControlSystems" => Task.await_many(vcs, :infinity),
       "sourceControlProviders" => HalC2.SourceControl.Offered.mark(found)
     }}
  end

  defp find(exe), do: HalC2.Executable.find(command(exe))

  # The logins saved in Settings a tool is asked with, so an answer is kept only while they
  # stay the same.
  defp saved("github"),
    do: for(host <- HostTokens.hosts("github"), do: HalC2.GitHub.account(host))

  defp saved(_kind), do: []

  # The sign-in of a provider with a saved credential that cannot be read: its error,
  # whoever its command-line tool is signed in as.
  defp saved_failure("github") do
    Enum.find_value(HostTokens.hosts("github"), fn host ->
      with {:error, message} <- HostTokens.fetch("github", host),
           do: auth_json("unknown", nil, host, message),
           else: (_ -> nil)
    end)
  end

  defp saved_failure(_kind), do: nil

  # The probe's own timeout bounds the check; a task still running past it (waiting on
  # the Bitbucket gate behind another request, say) is stopped and the sign-in is left
  # unchecked rather than holding up the scan.
  defp bitbucket_result(task) do
    case Task.yield(task, bitbucket_probe_timeout() + 2_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, item} -> item
      _ -> bitbucket(false)
    end
  end

  @bitbucket_hint "Set HAL_C2_BITBUCKET_EMAIL and HAL_C2_BITBUCKET_API_TOKEN on the server (use a Bitbucket API token with pull request, repository, and user read scopes)."

  # Bitbucket has no CLI: it is always offered, signed in with the token saved in Settings,
  # or through the server's environment (an access token, or an email with an API token),
  # which `/user` checks.
  # The check gets `bitbucket_probe_timeout/0`, not a request's 30 seconds: a Bitbucket
  # that does not answer leaves its sign-in unknown rather than holding up the scan.
  # `probe?` false skips the check, for a probe that did not finish in time.
  defp bitbucket(probe? \\ true) do
    auth =
      case bitbucket_config("bitbucket.org") do
        {:ok, config} -> bitbucket_auth(config, probe?)
        {:error, message} -> auth_json("unknown", nil, "bitbucket.org", message)
      end

    %{
      "kind" => "bitbucket",
      "label" => "Bitbucket",
      "status" => "available",
      "version" => option(nil),
      "installHint" => @bitbucket_hint,
      "detail" => option(nil),
      "auth" => auth
    }
  end

  defp bitbucket_auth(%{token: token, email: email, authorization: authorization}, probe?) do
    case authorization && probe? && bitbucket_get("/user", timeout: bitbucket_probe_timeout()) do
      %{} = user ->
        account = user["username"] || user["display_name"] || user["account_id"]
        auth_json("authenticated", account, "bitbucket.org", nil)

      _ when is_binary(token) ->
        auth_json("unknown", nil, "bitbucket.org", "Bitbucket access token is configured.")

      _ when is_binary(authorization) ->
        auth_json("unknown", email, "bitbucket.org", "Bitbucket API token is configured.")

      _ ->
        auth_json(
          "unauthenticated",
          nil,
          "bitbucket.org",
          "Set HAL_C2_BITBUCKET_EMAIL and HAL_C2_BITBUCKET_API_TOKEN, or HAL_C2_BITBUCKET_ACCESS_TOKEN."
        )
    end
  end

  @doc "Whether there is a login for the Bitbucket at `host`; a saved one that cannot be read counts."
  def bitbucket_configured?(host) do
    case bitbucket_config(host) do
      {:ok, %{authorization: authorization}} -> authorization != nil
      {:error, _message} -> true
    end
  end

  @doc """
  A fingerprint of the login for the Bitbucket at `host`, which tells one account from
  another without keeping its token; nil when there is none, or it cannot be read.
  """
  def bitbucket_credential(host) do
    case bitbucket_config(host) do
      {:ok, %{authorization: login}} when is_binary(login) ->
        :crypto.hash(:sha256, login) |> Base.encode16(case: :lower)

      _ ->
        nil
    end
  end

  # The API and the login requests for `host` go with. Without an API address in the
  # environment every one of them goes to Bitbucket Cloud. A token saved in Settings
  # (`HalC2.SourceControl.HostTokens`) replaces the environment's whole login, its API
  # address included: that may be another server's. Bitbucket's API tokens sign in with
  # the account's email, its access tokens alone.
  defp bitbucket_config(host) do
    cloud? = String.trim(System.get_env("HAL_C2_BITBUCKET_API_BASE_URL", "")) == ""
    host = if cloud?, do: "bitbucket.org", else: host

    case HostTokens.fetch("bitbucket", host) do
      {:ok, %{token: token, email: nil}} ->
        {:ok,
         %{base: bitbucket_cloud(), token: token, email: nil, authorization: "Bearer " <> token}}

      {:ok, %{token: token, email: email}} ->
        {:ok,
         %{base: bitbucket_cloud(), token: nil, email: email, authorization: basic(email, token)}}

      {:error, message} ->
        {:error, message}

      :none ->
        {:ok, bitbucket_environment()}
    end
  end

  # `:bitbucket_cloud_api` stands in for Bitbucket Cloud in tests.
  defp bitbucket_cloud,
    do: Application.get_env(:hal_c2, :bitbucket_cloud_api, "https://api.bitbucket.org/2.0")

  defp basic(email, token), do: "Basic " <> Base.encode64(email <> ":" <> token)

  defp bitbucket_environment do
    env =
      &(System.get_env(&1, "") |> String.trim() |> then(fn v -> if v == "", do: nil, else: v end))

    token = env.("HAL_C2_BITBUCKET_ACCESS_TOKEN")
    email = env.("HAL_C2_BITBUCKET_EMAIL")
    api_token = env.("HAL_C2_BITBUCKET_API_TOKEN")

    authorization =
      cond do
        token -> "Bearer " <> token
        email && api_token -> basic(email, api_token)
        true -> nil
      end

    %{
      base: env.("HAL_C2_BITBUCKET_API_BASE_URL") || bitbucket_cloud(),
      token: token,
      email: email,
      authorization: authorization
    }
  end

  @doc "A Bitbucket API GET's decoded JSON object (`path` under the API base), or nil."
  def bitbucket_get(path, opts \\ []) do
    case bitbucket_request(path, opts) do
      {:ok, object} -> object
      {:error, _} -> nil
    end
  end

  @doc """
  A Bitbucket API request (`path` under the API base; a GET unless `:method` and `:body`
  say otherwise): `{:ok, object}`, or `{:error, {reason, detail}}` with `reason`
  `:rate_limited`, `:timeout` (no whole answer within 30 seconds, or `:timeout` ms),
  `:unauthenticated` (HTTP 401), `:forbidden` (HTTP 403, a private repository this
  account may not read), `:not_found`, `:gone` (HTTP 410, an address Bitbucket retired) or
  `:failed`. What a request created, or left Bitbucket to carry out (HTTP 202), is `{:ok,
  %{}}` when Bitbucket's description of it cannot be read. It waits
  its turn at `HalC2.SourceControl.HostGate`, as a background read unless `user:
  true` (a request the user made), which goes out while Bitbucket's rate limit pauses
  the rest. With `text: true` the answer is no JSON but a text, as a patch is: `{:ok, text}`.
  A read's redirect is followed only on the same Bitbucket, a few times.

  The login is the one for `opts[:host]`, bitbucket.org by default. When the token saved
  for it cannot be read nothing is sent: `{:error, {:failed, why}}`.
  """
  def bitbucket_request(path, opts \\ []) do
    with {:ok, config} <- bitbucket_config(opts[:host] || "bitbucket.org"),
         do: bitbucket_request(path, opts, config),
         else: ({:error, message} -> {:error, {:failed, message}})
  end

  defp bitbucket_request(path, opts, %{base: base, authorization: authorization}) do
    url = String.trim_trailing(base, "/") <> path
    headers = if authorization, do: [{"authorization", authorization}], else: []
    timeout = opts[:timeout] || bitbucket_timeout()
    kind = if opts[:user], do: :user, else: :background
    text? = opts[:text] == true

    HostGate.run(
      "bitbucket.org",
      kind,
      fn ->
        case bitbucket_send(url, headers, timeout, opts) do
          {:ok, 200, _headers, text} when text? ->
            {:answered, {:ok, String.replace_invalid(text)}}

          answer ->
            bitbucket_answer(answer, timeout)
        end
      end,
      &bitbucket_now/0
    )
    |> case do
      # Held back unsent while the pause lasts.
      {:error, {:rate_limited, until}} when is_integer(until) ->
        {:error, {:rate_limited, "Bitbucket's rate limit was reached; try again shortly."}}

      other ->
        other
    end
  end

  # A pull request's diff is served as a redirect, and an address in an answer is the
  # server's word, not the user's: it is followed, credential and all, only while it stays
  # on the configured Bitbucket, and at most `@bitbucket_redirects` times. `timeout` covers
  # the whole chain.
  defp bitbucket_send(url, headers, timeout, opts, redirects \\ @bitbucket_redirects) do
    started = System.monotonic_time(:millisecond)
    method = opts[:method] || :get

    # Only a read is sent again: a create could make a second repository.
    with {:ok, status, %{"location" => location}, _body}
         when method == :get and status in [301, 302, 303, 307, 308] <-
           Http.request(method, url, headers, timeout: timeout, body: opts[:body]) do
      next = URI.merge(url, location)
      left = timeout - (System.monotonic_time(:millisecond) - started)

      cond do
        origin(next) != origin(URI.parse(url)) or next.userinfo != nil ->
          {:error,
           "The response pointed at #{next.host || "an unreadable address"}, outside the configured Bitbucket."}

        redirects == 0 ->
          {:error, "Bitbucket redirected too many times."}

        left <= 0 ->
          {:error, :timeout}

        true ->
          bitbucket_send(URI.to_string(next), headers, left, opts, redirects - 1)
      end
    end
  end

  defp origin(%URI{} = uri), do: {uri.scheme, String.downcase(uri.host || ""), uri.port}

  @doc "How long a Bitbucket request may take for its whole answer (ms): 30 seconds."
  def bitbucket_timeout, do: Application.get_env(:hal_c2, :bitbucket_timeout, @bitbucket_timeout)

  @doc "How long the source control scan waits on Bitbucket's account check (ms): 3 seconds."
  def bitbucket_probe_timeout,
    do: Application.get_env(:hal_c2, :bitbucket_probe_timeout, @bitbucket_probe_timeout)

  # `{outcome, result}` for the gate: what the answer tells it, and what the caller gets.
  defp bitbucket_answer({:ok, status, _headers, body}, _timeout) when status in [200, 201, 202] do
    case JSON.decode(body) do
      {:ok, %{} = object} -> {:answered, {:ok, object}}
      _ when status in [201, 202] -> {:answered, {:ok, %{}}}
      _ -> {:answered, {:error, {:failed, "Bitbucket answered in an unexpected shape."}}}
    end
  end

  defp bitbucket_answer({:ok, 429, headers, _body}, _timeout) do
    {{:limited, retry_after(headers["retry-after"])},
     {:error, {:rate_limited, "Bitbucket's rate limit was reached; try again shortly."}}}
  end

  defp bitbucket_answer({:ok, 401, _headers, _body}, _timeout),
    do: {:answered, {:error, {:unauthenticated, "Bitbucket refused the credentials."}}}

  # Bitbucket answers 403 for a private repository the account may not read, and 404
  # only for one that does not exist.
  defp bitbucket_answer({:ok, 403, _headers, body}, _timeout) do
    {:answered,
     {:error, {:forbidden, bitbucket_said("Bitbucket refused this account access", body)}}}
  end

  defp bitbucket_answer({:ok, 404, _headers, _body}, _timeout),
    do: {:answered, {:error, {:not_found, "Bitbucket has no such repository or pull request."}}}

  defp bitbucket_answer({:ok, 410, _headers, body}, _timeout),
    do: {:answered, {:error, {:gone, bitbucket_said("Bitbucket no longer answers this", body)}}}

  # A name already taken or not allowed, a pull request that cannot be merged.
  defp bitbucket_answer({:ok, status, _headers, body}, _timeout) do
    {:answered,
     {:error, {:failed, bitbucket_said("Bitbucket answered with HTTP #{status}", body)}}}
  end

  defp bitbucket_answer({:error, :timeout}, timeout) do
    seconds = if rem(timeout, 1000) == 0, do: div(timeout, 1000), else: timeout / 1000
    {:failed, {:error, {:timeout, "Bitbucket did not answer within #{seconds} seconds."}}}
  end

  defp bitbucket_answer({:error, :too_large}, _timeout),
    do: {:failed, {:error, {:failed, "Bitbucket answered with more than 8 MB."}}}

  defp bitbucket_answer({:error, detail}, _timeout), do: {:failed, {:error, {:failed, detail}}}

  defp bitbucket_said(what, body) do
    case JSON.decode(body) do
      {:ok, %{"error" => %{"message" => message}}} when is_binary(message) and message != "" ->
        "#{what}: #{String.slice(String.trim(message), 0, 500)}"

      _ ->
        "#{what}."
    end
  end

  # Retry-After in seconds, as Bitbucket gives it; a date or nothing leaves the backoff.
  defp retry_after(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds >= 0 -> seconds * 1000
      _ -> nil
    end
  end

  defp retry_after(_), do: nil

  # `:bitbucket_clock` (ms) stands in for the monotonic clock in tests.
  defp bitbucket_now,
    do:
      (Application.get_env(:hal_c2, :bitbucket_clock) ||
         fn -> System.monotonic_time(:millisecond) end).()

  defp tool(label, exe, hint) do
    base = %{"label" => label, "executable" => exe, "installHint" => hint}

    case Probe.run(exe, ["--version"]) do
      {:ok, out, _} ->
        Map.merge(base, %{
          "status" => "available",
          "version" => option(first_line(out)),
          "detail" => option(nil)
        })

      :absent ->
        unusable(base, "#{exe} is not installed")

      # The tool is there, so installing it is the wrong advice (upstream #23410, #35638,
      # and #21606 for one built for another processor).
      {:failed, failure} ->
        advice =
          case other_processor(exe) do
            nil -> broken_hint(failure)
            path -> other_processor_hint(label, path)
          end

        unusable(%{base | "installHint" => advice}, failure.said || Probe.describe(failure))
    end
  end

  defp unusable(base, detail),
    do:
      Map.merge(base, %{
        "status" => "missing",
        "version" => option(nil),
        "detail" => option(detail)
      })

  defp broken_hint(failure),
    do: "#{Probe.describe(failure)}. Run it on the server to see why, then rescan."

  # The path of `exe` when it was found but is built for another processor, else nil.
  defp other_processor(exe) do
    path = HalC2.Executable.find(command(exe))
    if path && built_for_another_processor?(path), do: path
  end

  @doc """
  Whether the executable at `path` is a binary this machine's processor cannot run.
  Decided by the file's header, not by what failing to run it said: that depends on the
  machine (`execvp` hands a binary it cannot run to `/bin/sh`, whose complaint differs).
  False for a script, and on a processor it does not know.
  """
  def built_for_another_processor?(path) do
    with {_, _} = machine <- machine_build(),
         {:ok, header} <- read_header(path),
         [_ | _] = builds <- builds(header) do
      machine not in builds
    else
      _ -> false
    end
  end

  # Reads the first bytes of an executable HalC2.Executable.find found on PATH,
  # never a path a client sent.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_header(path) do
    File.open(path, [:read, :binary], &IO.binread(&1, 4096))
  end

  # ELF `e_machine` and Mach-O `cputype` of this machine's processor.
  @machine_cpus %{
    "x86_64" => {62, 0x01000007},
    "amd64" => {62, 0x01000007},
    "aarch64" => {183, 0x0100000C},
    "arm64" => {183, 0x0100000C}
  }

  # `{format, cpu}` this machine runs natively, nil when it is not one we know.
  defp machine_build do
    arch = :erlang.system_info(:system_architecture) |> List.to_string()

    with {elf, macho} <-
           Enum.find_value(@machine_cpus, fn {name, cpus} ->
             String.starts_with?(arch, name) && cpus
           end) do
      if match?({:unix, :darwin}, :os.type()), do: {:macho, macho}, else: {:elf, elf}
    end
  end

  # Every `{format, cpu}` an executable's header says it is built for, [] when it is not
  # an ELF or Mach-O binary (a script, say).
  defp builds(<<0x7F, "ELF", _class, 1, _::binary-size(12), machine::little-16, _::binary>>),
    do: [{:elf, machine}]

  defp builds(<<0x7F, "ELF", _class, 2, _::binary-size(12), machine::big-16, _::binary>>),
    do: [{:elf, machine}]

  defp builds(<<magic::little-32, cpu::little-32, _::binary>>)
       when magic in [0xFEEDFACE, 0xFEEDFACF],
       do: [{:macho, cpu}]

  defp builds(<<magic::big-32, cpu::big-32, _::binary>>)
       when magic in [0xFEEDFACE, 0xFEEDFACF],
       do: [{:macho, cpu}]

  # A universal binary's whole table, or nothing: a cut-off one may name only the others.
  defp builds(<<0xCAFEBABE::32, count::32, archs::binary-size(count * 20), _::binary>>)
       when count < 32 do
    for <<cpu::32, _::binary-size(16) <- archs>>, do: {:macho, cpu}
  end

  defp builds(_), do: []

  defp other_processor_hint(label, path),
    do:
      "#{path} is built for another processor and cannot run on this machine. " <>
        "Remove it, or replace it with a #{label} build for this machine."

  # A host with a saved token is asked with that alone (`--active` leaves out gh's own
  # logins for it), so the other hosts gh knows are asked one at a time too.
  defp auth("github", exe, args) do
    case HostTokens.hosts("github") do
      [] -> usual_auth("github", exe, args)
      saved -> saved_auth(exe, args, saved)
    end
  end

  defp auth(kind, exe, args), do: usual_auth(kind, exe, args)

  defp saved_auth(exe, args, saved) do
    ours =
      for host <- saved, {:ok, %{token: token}} <- [HostTokens.fetch("github", host)] do
        {args ++ ["--hostname", host, "--active"], EnvTokens.saved_gh(host, token)}
      end

    others =
      for host <- EnvTokens.gh_hosts(), HostTokens.fetch("github", host) == :none do
        args = args ++ ["--hostname", host]
        {args, EnvTokens.env("gh", args)}
      end

    results =
      (ours ++ others)
      |> Task.async_stream(fn {args, env} -> Probe.run(exe, args, env: env) end,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    accounts =
      for {:ok, out, _} <- results,
          {:ok, %{"hosts" => %{} = hosts}} <- [JSON.decode(out)],
          %{} = account <- hosts |> Map.values() |> List.flatten(),
          do: account

    failed = Enum.find(results, &(not match?({:ok, _, _}, &1)))

    if failed && not Enum.any?(accounts, &(&1["state"] == "success")),
      do: auth("github", failed),
      else: github_login(accounts)
  end

  # A sign-in check asks every server a tool knows, so a token in the environment that is
  # for one of them is kept from it (`EnvTokens`) and that server is asked again with it.
  defp usual_auth(kind, exe, args) do
    apart = EnvTokens.apart(exe, args)

    [args, apart]
    |> Enum.filter(& &1)
    |> Task.async_stream(&Probe.run(exe, &1), timeout: :infinity)
    |> Enum.map(fn {:ok, result} -> result end)
    |> then(&auth(kind, both(kind, &1)))
  end

  defp both(_kind, [all]), do: all

  # gh leaves a server out of its answer rather than fail, or reports it signed out.
  defp both("github", [all, own]) do
    with {:ok, out, err} <- all,
         {:ok, own, _} <- own,
         {:ok, %{"hosts" => %{} = hosts}} <- JSON.decode(out),
         {:ok, %{"hosts" => %{} = its}} <- JSON.decode(own) do
      {:ok, JSON.encode!(%{"hosts" => Map.merge(hosts, its)}), err}
    else
      _ -> all
    end
  end

  defp both("gitlab", [all, own]), do: if(gitlab_login(own), do: own, else: all)

  # With nobody signed in `gh` still names its hosts, as an empty object.
  defp auth("github", {:ok, out, _}) do
    with {:ok, %{"hosts" => %{} = hosts}} <- JSON.decode(out),
         accounts = hosts |> Map.values() |> List.flatten(),
         true <- Enum.all?(accounts, &is_map/1) do
      github_login(accounts)
    else
      _ -> auth_json("unknown", nil, nil, "GitHub CLI auth status could not be parsed.")
    end
  end

  # glab checks its default host alone since 1.79, so an answer naming no account is asked
  # again for every host it knows (upstream #27840). An older glab rejects `--all`, and
  # then the first answer stands.
  defp auth("gitlab", result) do
    answered? = match?({:ok, _, _}, result) or match?({:failed, %{why: {:exit, _}}}, result)

    gitlab_login(result) ||
      (answered? && gitlab_login(Probe.run("glab", ~w(auth status --all)))) ||
      case result do
        {:ok, _, _} ->
          auth_json("unknown", nil, nil, "GitLab CLI auth status could not be parsed.")

        _ ->
          unchecked(result)
      end
  end

  defp auth("azure-devops", {:ok, out, _}) do
    case first_line(out) do
      nil ->
        auth_json(
          "unknown",
          nil,
          "dev.azure.com",
          "Azure CLI account status could not be parsed."
        )

      account ->
        auth_json("authenticated", account, "dev.azure.com", nil)
    end
  end

  # gh lists its accounts (`auth status --json`) from 2.81.0 on.
  defp auth("github", {:failed, %{output: output}} = result) do
    if String.contains?(output, "unknown flag: --json"),
      do:
        auth_json(
          "unknown",
          nil,
          nil,
          "GitHub CLI is too old to list its accounts. Update `gh` to 2.81.0 or newer " <>
            "(for example `brew upgrade gh`) and rescan."
        ),
      else: unchecked(result)
  end

  defp auth(_kind, result), do: unchecked(result)

  # The active signed-in account, else any signed-in one.
  defp github_login(accounts) do
    signed_in = Enum.filter(accounts, &(&1["state"] == "success"))

    case Enum.find(signed_in, &(&1["active"] == true)) || List.first(signed_in) do
      %{} = account ->
        auth_json("authenticated", account["login"], account["host"], nil)

      nil ->
        # `gh` exits 0 and reports a host it could not ask on the account.
        if Enum.any?(accounts, &(&1["state"] == "timeout" or Probe.unreachable?(&1["error"]))),
          do: auth_json("unknown", nil, nil, "GitHub did not answer the sign-in check."),
          else:
            auth_json("unauthenticated", nil, nil, "Run `gh auth login` to sign in to GitHub.")
    end
  end

  # The account `glab auth status` names, whatever it exited with: with several hosts, one
  # that fails makes it exit non-zero beside another that is signed in. glab reports on
  # stderr.
  defp gitlab_login(result) do
    text =
      case result do
        {:ok, out, err} -> out <> "\n" <> err
        {:failed, failure} -> failure.output
        :absent -> ""
      end

    with [_, host, account] <- Regex.run(~r/Logged in to (\S+) as ([^\s(]+)/, text),
         do: auth_json("authenticated", account, host, nil)
  end

  # A check that did not succeed: signed out only when the tool said so.
  defp unchecked({:failed, failure}) do
    if Probe.signed_out?(failure),
      do: auth_json("unauthenticated", nil, nil, failure.said),
      else: auth_json("unknown", nil, nil, Probe.describe(failure))
  end

  # Gone since its version was read.
  defp unchecked(_result), do: auth_json("unknown", nil, nil, nil)

  defp auth_json(status, account, host, detail),
    do: %{
      "status" => status,
      "account" => option(account),
      "host" => option(host),
      "detail" => option(detail)
    }

  # A repository name reaches host CLIs as a positional argument: never a
  # shape the CLI could read as its own option.
  defp safe_repository?(name) when is_binary(name) do
    name != "" and String.printable?(name) and not String.starts_with?(name, "-") and
      not String.contains?(name, ["\t", "\n"])
  end

  defp safe_repository?(_name), do: false

  @doc """
  `sourceControl.lookupRepository`: a repository's name and clone URLs. A caller that
  settled which project the name is passes it as `at`, `{path, host}`; it is then not
  worked out again from the user's sign-ins.
  """
  def lookup(%{"provider" => provider, "repository" => given} = input, at \\ nil) do
    {repository, host} =
      case provider do
        _ when at != nil -> at
        "github" -> {github_repository_name(given), nil}
        "gitlab" -> gitlab_repository(given)
        _ -> {given, nil}
      end

    result =
      if safe_repository?(repository),
        do: lookup_repository(provider, repository, Map.put(input, "host", host)),
        else: repository_error(provider, "lookupRepository", {:error, "invalid repository name"})

    naming(result, given, [given, repository])
  end

  # A failure names the repository or link the user gave, and what the host said
  # echoes it, only as `UserFacingErrors.safe_name/1` shows it: never its
  # credentials, query or fragment, a control character, or more than its start.
  defp naming({:error, %{"_tag" => "SourceControlRepositoryError"} = error}, given, names) do
    said = UserFacingErrors.scrub_names(error["detail"], names)

    detail =
      if is_binary(given),
        do: "Could not look up #{UserFacingErrors.safe_name(given)}: #{said}",
        else: said

    {:error, %{error | "detail" => detail, "message" => detail}}
  end

  defp naming(result, _given, _names), do: result

  # A pasted GitHub address names its repository: the scheme, credentials, query
  # and one trailing ".git" are not part of the name ("acme/web.git/" is
  # "acme/web", while "acme/web.git.git" is the repository "web.git").
  # Every host is kept, github.com included
  # ("https://github.com/acme/web.git?tab=readme" is
  # "github.com/acme/web"): `gh` reads HOST/OWNER/REPO as that host's
  # repository, where OWNER/REPO alone would name one on its default
  # host — GH_HOST's, or a sole Enterprise login's.
  # What names no repository is "", which is refused: a name with a part missing
  # ("me/", "/notes"), with too many, or with a space.
  defp github_repository_name(repository) when is_binary(repository) do
    given = repository |> String.trim() |> String.split(["?", "#"], parts: 2) |> hd()
    path = String.replace(given, ~r{^[a-z][a-z0-9+.-]*://(?:[^/@]*@)?}i, "")
    url? = path != given
    names = path |> String.trim_trailing("/") |> String.split("/", trim: url?)
    host? = url? or String.contains?(hd(names ++ [""]), ".")

    cond do
      "" in names or path =~ ~r/\s/ -> ""
      match?([_, _, _ | _], names) and host? -> names |> Enum.take(3) |> joined()
      match?([_, _], names) and not url? -> joined(names)
      # A bare name, which gh takes for the signed-in account's on its default host. What is
      # left of an address or of an odd host is no name.
      names == [path] and repository =~ ~r{://|[?#]} -> repository
      names == [path] -> joined(names)
      true -> ""
    end
  end

  defp github_repository_name(repository), do: repository

  defp joined(names) do
    if List.last(names) == ".git",
      do: "",
      else: names |> Enum.join("/") |> String.replace_suffix(".git", "")
  end

  # A pasted GitLab address (upstream #35209) is the project at its path, on its own host.
  defp gitlab_repository(given) when is_binary(given),
    do: EnvTokens.gitlab_path(given) || {given, nil}

  defp gitlab_repository(given), do: {given, nil}

  defp lookup_repository(provider, repository, input) do
    case provider do
      "github" ->
        with {:ok, out} <-
               gh(
                 input["cwd"],
                 ["repo", "view", repository, "--json", "nameWithOwner,url,sshUrl"],
                 signed_in: true
               ),
             {:ok, %{"nameWithOwner" => name, "url" => url, "sshUrl" => ssh}} <- JSON.decode(out) do
          {:ok, repo("github", name, url, ssh)}
        else
          error -> repository_error("github", "lookupRepository", error)
        end

      "gitlab" ->
        with {:ok, out, _} <- gitlab_view(repository, input),
             {:ok, info} <- JSON.decode(out),
             %{} = found <- repository("gitlab", info) do
          {:ok, found}
        else
          error -> repository_error("gitlab", "lookupRepository", error)
        end

      "azure-devops" ->
        # Without a project, `az` takes the one of the checkout in `cwd`.
        with {:ok, project, name} <- azure_repository(repository),
             project = if(project, do: ["--project", project], else: []),
             args =
               ~w(repos show --detect true --repository) ++
                 [name | project] ++ ~w(--only-show-errors --output json),
             {:ok, out, _} <- cli("az", args, cd: input["cwd"]),
             {:ok, info} <- JSON.decode(out),
             %{} = found <- repository("azure-devops", info) do
          {:ok, found}
        else
          error -> repository_error("azure-devops", "lookupRepository", error)
        end

      "forgejo" ->
        forgejo_lookup(repository, input["cwd"])

      "bitbucket" ->
        with {:ok, _workspace, path} <- bitbucket_repository(repository),
             {:ok, info} <- bitbucket_request(path, user: true),
             %{} = found <- repository("bitbucket", info) do
          {:ok, found}
        else
          {:error, message} when is_binary(message) ->
            repository_error("bitbucket", "lookupRepository", {:error, message})

          {:error, {_reason, detail}} ->
            repository_error("bitbucket", "lookupRepository", {:error, detail})

          _ ->
            repository_error(
              "bitbucket",
              "lookupRepository",
              {:error, "Bitbucket did not answer with the repository."}
            )
        end

      other ->
        repository_error(
          other,
          "lookupRepository",
          {:error, "#{other} repositories are not supported here yet."}
        )
    end
  end

  @doc """
  `workspace/repository` as its workspace and its path under the Bitbucket API, or
  `{:error, detail}` for any other name: Bitbucket has no repository outside a workspace.
  """
  def bitbucket_repository(name) do
    parts = name |> String.trim() |> String.replace_suffix(".git", "") |> String.split("/")

    with [workspace, slug] <- parts,
         false <- Enum.any?(parts, &(&1 in ["", ".", ".."])) do
      encode = &URI.encode(&1, fn char -> URI.char_unreserved?(char) end)
      {:ok, workspace, "/repositories/#{encode.(workspace)}/#{encode.(slug)}"}
    else
      _ -> {:error, "Bitbucket repositories must be specified as workspace/repository."}
    end
  end

  @doc """
  An Azure DevOps `name` or `project/name` as `{:ok, project | nil, name}` (an organization
  before them is the checkout's). Every part is a value after an `az` option, so none may be
  empty or read as an option itself.
  """
  def azure_repository(spec) do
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

  @doc """
  The repository `info`, a host's own description of it, as clients get it, or nil when
  it does not name the repository and its address. GitHub's is `%{"path", "url", "host"}`
  of a web address.
  """
  def repository("github", %{"path" => path, "url" => url, "host" => host}),
    do: repo("github", path, url, "git@#{host}:#{path}.git")

  def repository("gitlab", %{"path_with_namespace" => name} = info),
    do: repo("gitlab", name, info["web_url"] || info["http_url_to_repo"], info["ssh_url_to_repo"])

  def repository("azure-devops", %{"name" => name, "remoteUrl" => url} = info) do
    name =
      case info["project"] do
        %{"name" => project} when is_binary(project) -> project <> "/" <> name
        _ -> name
      end

    repo("azure-devops", name, url, info["sshUrl"])
  end

  def repository("bitbucket", %{"full_name" => name, "links" => links}) do
    clone = fn kind ->
      Enum.find_value(
        links["clone"] || [],
        &(String.downcase(&1["name"] || "") == kind && &1["href"])
      )
    end

    repo("bitbucket", name, clone.("https") || get_in(links, ["html", "href"]), clone.("ssh"))
  end

  def repository("forgejo", %{"full_name" => name} = info),
    do: repo("forgejo", name, info["clone_url"], info["ssh_url"])

  def repository(_provider, _info), do: nil

  # Through fj's token or `tea api` (`HalC2.SourceControl.Forgejo`).
  defp forgejo_lookup(repository, cwd) do
    alias HalC2.SourceControl.Forgejo
    path = "repos/" <> Forgejo.encode_repository(repository)

    with {:ok, out, _} <- Forgejo.api(cwd, [repository: repository], path),
         {:ok, info} <- JSON.decode(out),
         %{} = found <- repository("forgejo", info) do
      {:ok, found}
    else
      {:error, {_reason, detail}} ->
        repository_error("forgejo", "lookupRepository", {:error, detail})

      error ->
        repository_error("forgejo", "lookupRepository", error)
    end
  end

  @doc """
  The URL to clone from, and the repository when it was looked up. A `remoteUrl` is used
  as it is, unless it is a page of the repository or the user chose the protocol
  (`CloneAddress`).
  """
  def remote(input) do
    cond do
      is_binary(input["remoteUrl"]) ->
        case CloneAddress.over(CloneAddress.repository(input["remoteUrl"]), input["protocol"]) do
          {:ok, url} -> {:ok, url, nil}
          error -> repository_error(input["provider"] || "unknown", "cloneRepository", error)
        end

      is_binary(input["repository"]) ->
        with {:ok, repository} <- lookup(Map.put_new(input, "provider", "github")) do
          url =
            if protocol(input) == "ssh", do: repository["sshUrl"], else: repository["url"]

          {:ok, url, repository}
        end

      true ->
        repository_error(
          input["provider"] || "unknown",
          "cloneRepository",
          {:error, "A repository or remote URL is required."}
        )
    end
  end

  @doc "The protocol the user chose; `auto`, or none, follows gh's own git protocol setting."
  def protocol(%{"protocol" => protocol}) when protocol in ["ssh", "https"], do: protocol

  def protocol(_input) do
    case gh(nil, ~w(config get git_protocol), timeout: @timeout) do
      {:ok, out} -> if String.trim(out) == "ssh", do: "ssh", else: "https"
      _ -> "https"
    end
  end

  # A clone a client waits on gives up after this; a tracked clone
  # (`HalC2.ProjectClones`) has no deadline, as a user cancels it instead.
  @clone_timeout 120_000

  @doc """
  `sourceControl.cloneRepository`: clones and waits for it, for at most `timeout` ms
  (two minutes by default, as long as a client waits).
  """
  def clone(%{"destinationPath" => dest} = input, timeout \\ nil) do
    dest = dest |> HalC2.Projects.typed_folder() |> Path.expand()
    timeout = timeout || Application.get_env(:hal_c2, :clone_timeout, @clone_timeout)

    existed? = File.exists?(dest)

    naming(clone_into(input, dest, existed?, timeout), nil, [
      input["remoteUrl"],
      input["repository"]
    ])
  end

  defp clone_into(input, dest, existed?, timeout) do
    with {:ok, url, repository} <- remote(input),
         https = HttpsInstead.address(input, url, repository),
         {:ok, url} <- clone_from(url, https, dest, existed?, timeout) do
      {:ok,
       %{
         "cwd" => dest,
         "remoteUrl" => HalC2.ProjectClones.redact(url),
         "repository" => repository
       }}
    else
      {:error, detail} when is_binary(detail) ->
        repository_error(input["provider"] || "unknown", "cloneRepository", {:error, detail})

      error ->
        error
    end
  end

  # The address it was cloned from: `url`, or `https` once SSH refused the key, both
  # within `timeout`.
  defp clone_from(url, https, dest, existed?, timeout) do
    started = System.monotonic_time(:millisecond)

    with :ok <- HalC2.ProjectClones.still_writing(dest),
         {:error, failed} <- run_clone(url, dest, timeout) do
      said = with {_status, said} <- failed, do: said
      unless existed?, do: discard_clone(dest, url)
      left = timeout - (System.monotonic_time(:millisecond) - started)

      refused? = is_binary(said) and HttpsInstead.refused_key?(String.split(said, "\n"))

      if https && left > 0 && refused? do
        with {:error, again} <- clone_from(https, nil, dest, existed?, left),
             do: {:error, HttpsInstead.both_failed(said, again)}
      else
        {:error, said}
      end
    else
      {:ok, _} -> {:ok, url}
      error -> error
    end
  end

  defp run_clone(url, dest, timeout) do
    HalC2.Git.ok(Path.dirname(dest), ["clone", "--", url, dest],
      timeout: timeout,
      env: [HalC2.ProjectClones.folder_env(dest)],
      # git's children (index-pack, remote-https) must be gone before
      # `discard_clone/2` removes what they write into `dest`.
      stop_children: {:clone, dest}
    )
  end

  # A clone that failed or timed out may leave the folder it made; clean it the
  # way a cancelled tracked clone is (`HalC2.ProjectClones.remove_checkout/1`), and
  # like that one not while something it started is still at work there.
  defp discard_clone(dest, url) do
    with :ok <- HalC2.ProjectClones.still_writing(dest) do
      HalC2.ProjectClones.remove_checkout(%{
        dest: dest,
        real: HalC2.ProjectClones.canonical(dest),
        url: url
      })

      File.rmdir(dest)
    end
  end

  @doc """
  `sourceControl.publishRepository`: creates the repository on the host, adds it
  as a remote, and pushes the current branch when there is one to push
  (`HalC2.SourceControl.Publish`).
  """
  def publish(%{"cwd" => _, "provider" => provider, "repository" => name} = input) do
    published =
      cond do
        not safe_repository?(name) -> {:error, "invalid repository name"}
        not safe_repository?(input["remoteName"] || "origin") -> {:error, "invalid remote name"}
        true -> Publish.run(input)
      end

    with {:error, _} <- published,
         do:
           published
           |> then(&repository_error(provider, "publishRepository", &1))
           |> naming(nil, [name])
  end

  defp repo(_provider, _name, nil, _ssh), do: nil

  defp repo(provider, name, url, ssh),
    do: %{"provider" => provider, "nameWithOwner" => name, "url" => url, "sshUrl" => ssh || url}

  defp repository_error(provider, operation, error) do
    detail =
      case error do
        {:error, message} when is_binary(message) -> message
        {:ok, _, _} -> "The host answered in an unexpected shape."
        other -> inspect(other)
      end

    {:error,
     %{
       "_tag" => "SourceControlRepositoryError",
       "provider" => provider,
       "operation" => operation,
       "detail" => detail,
       "message" => detail
     }}
  end

  # GitHub's API is asked through `HalC2.GitHub`, past its rate limit gate, in the
  # shape `repository_error/3` takes.
  defp gh(cwd, args, opts) do
    with {:error, {_, detail}} <- HalC2.GitHub.gh(cwd, args, opts), do: {:error, detail}
  end

  # A public project is shown to anyone, so a server the user is not signed in to is
  # asked, and only its refusal says that they are not.
  defp gitlab_view(repository, input) do
    args = ["repo", "view", repository, "-F", "json"]

    with {:ok, host} <- gitlab_server(input["host"]),
         {:error, said} <- cli("glab", args, cd: input["cwd"], host: host) do
      case EnvTokens.signed_out("glab", args, host: host) do
        nil ->
          {:error, said}

        host ->
          {:error,
           "You are not signed in to #{host}. Run `glab auth login --hostname #{host}` to " <>
             "sign in. Without a sign-in it said: #{said}"}
      end
    end
  end

  defp gitlab_server(nil), do: EnvTokens.gitlab_server()
  defp gitlab_server(host), do: {:ok, host}

  # `Cli.run/3` in the shape `repository_error/3` takes.
  defp cli(exe, args, opts) do
    with {:error, {_, detail}} <- Cli.run(exe, args, [timeout: @timeout] ++ opts),
         do: {:error, detail}
  end

  # The command standing in for a CLI: `Application.get_env(:hal_c2, :gh_command)` and so on.
  defp command(exe), do: Application.get_env(:hal_c2, :"#{exe}_command", exe)

  # A tool's output can be bytes that are not text (a binary for another processor that
  # `/bin/sh` reads back), and what it said goes over the socket as a string.
  defp first_line(text), do: text |> String.replace_invalid() |> Cli.first_line()

  defp option(nil), do: %{"_tag" => "None"}
  defp option(value), do: %{"_tag" => "Some", "value" => value}
end
