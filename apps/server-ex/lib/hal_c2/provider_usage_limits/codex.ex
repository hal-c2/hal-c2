defmodule HalC2.ProviderUsageLimits.Codex do
  @moduledoc """
  Codex subscription usage.

  `account/rateLimits/read` and the `account/rateLimits/updated` notification carry
  the same snapshot, so `windows/1` serves the probe (`probe/1`) and a turn's update
  alike, and both land on the rows `primary` and `secondary`. `consume/2` redeems a
  reset credit (`account/rateLimitResetCredit/consume`). Each opens its own
  short-lived `codex app-server`.
  """

  alias HalC2.JsonRpc.Connection
  alias HalC2.ProviderUsageLimits, as: Limits

  @session 5 * 60
  @week 7 * 24 * 60
  @month 30 * 24 * 60

  def command(instance \\ "codex"), do: HalC2.Codex.Installation.command(instance)

  def installed?(instance \\ "codex") do
    case command(instance) do
      [executable | _] -> System.find_executable(executable) != nil
      _ -> false
    end
  end

  @doc """
  The main allowance's windows in a rate-limit snapshot. `primary` and `secondary`
  are positions, not durations: without `windowDurationMins`, paid plans have the
  five-hour and weekly pair and Free/Go one monthly allowance. An Enterprise
  workspace's per-member allowance (`individualLimit`, given as what is left) is a
  monthly credit limit. Model-specific snapshots (such as Spark) describe another
  allowance and yield nothing.
  """
  def windows(%{} = snapshot) do
    if snapshot["limitId"] not in [nil, "", "codex"],
      do: [],
      else: positioned(snapshot) ++ individual(snapshot["individualLimit"])
  end

  def windows(_), do: []

  defp positioned(snapshot) do
    monthly = snapshot["planType"] in ["free", "go"]

    for {id, fallback} <- [
          {"primary", if(monthly, do: @month, else: @session)},
          {"secondary", @week}
        ],
        %{"usedPercent" => used} = window <- [snapshot[id]],
        is_number(used) do
      mins =
        if is_number(window["windowDurationMins"]),
          do: window["windowDurationMins"],
          else: fallback

      kind = kind(mins)

      %{
        "id" => id,
        "kind" => kind,
        "label" => label(kind),
        "usedPercent" => Limits.clamp(used),
        "windowDurationMins" => mins
      }
      |> Limits.put_present("resetsAt", Limits.iso_from_seconds(window["resetsAt"]))
    end
  end

  defp individual(%{"remainingPercent" => left} = limit) when is_number(left) do
    [
      %{
        "id" => "individual",
        "kind" => "monthly",
        "label" => "Monthly credit limit",
        "usedPercent" => Limits.clamp(100 - left),
        "windowDurationMins" => @month
      }
      |> Limits.put_present("resetsAt", Limits.iso_from_seconds(limit["resetsAt"]))
    ]
  end

  defp individual(_), do: []

  @doc "The main allowance's snapshot in an `account/rateLimits/read` response, or nil."
  def snapshot(response),
    do: get_in(response, ["rateLimitsByLimitId", "codex"]) || response["rateLimits"]

  @doc "The `account/rateLimits/read` response as `ServerProviderUsageLimits`."
  def limits(response, checked_at) do
    checked_at
    |> Limits.limits(windows(snapshot(response)))
    |> Limits.put_present("resetCredits", reset_credits(response["rateLimitResetCredits"]))
  end

  defp reset_credits(%{"availableCount" => count} = summary) when is_integer(count) do
    expiries =
      for %{"status" => "available", "expiresAt" => at} <- summary["credits"] || [],
          is_number(at),
          do: at

    %{"availableCount" => max(0, count)}
    |> Limits.put_present(
      "nextExpiresAt",
      Limits.iso_from_seconds(Enum.min(expiries, fn -> nil end))
    )
  end

  defp reset_credits(_), do: nil

  @reset_text ~r/[Tt]ry again at (?:([A-Z][a-z]{2}) (\d{1,2})(?:st|nd|rd|th), (\d{4}) )?(\d{1,2}):(\d{2}) ([AP]M)\./
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc """
  The reset Codex wrote into a usage-limit failure (ISO), or nil: "Try again at
  3:37 PM." for today, "try again at Nov 11th, 2026 3:37 PM." otherwise, in Codex's
  own local time. It is all a proxy that strips the rate-limit snapshot (CLIProxyAPI)
  leaves (upstream #32188). `failed_at` dates today's form; `zone` is Codex's
  (`zone/1`). Codex drops the seconds, so the reset is the minute after; the later of
  a repeated hour is taken, so a resume never fires early, and a time already past is
  nil.
  """
  def message_reset(message, %DateTime{} = failed_at, zone) when is_binary(message) do
    with [_, month, day, year, hour, minute, meridiem] <- Regex.run(@reset_text, message),
         {:ok, date} <- reset_date(month, day, year, failed_at, zone),
         hour = rem(String.to_integer(hour), 12) + if(meridiem == "PM", do: 12, else: 0),
         {:ok, time} <- Time.new(hour, String.to_integer(minute), 0),
         %DateTime{} = reset <- local_to_utc(date, time, zone),
         reset = DateTime.add(reset, 60),
         :gt <- DateTime.compare(reset, failed_at) do
      Limits.iso(DateTime.to_iso8601(reset))
    else
      _ -> nil
    end
  end

  def message_reset(_message, _failed_at, _zone), do: nil

  @doc """
  The zone Codex prints reset times in: the `TZ` in `env` (its instance's variables)
  when it names a zone, else the MC's own (`:local`), which Codex inherits.
  """
  def zone(env) do
    name = String.trim_leading(to_string(Map.new(env)["TZ"]), ":")

    case DateTime.shift_zone(DateTime.utc_now(), name, Tz.TimeZoneDatabase) do
      {:ok, _} when name != "" -> name
      _ -> :local
    end
  end

  defp reset_date("", "", "", failed_at, zone), do: {:ok, local_date(failed_at, zone)}

  defp reset_date(month, day, year, _failed_at, _zone) do
    case Enum.find_index(@months, &(&1 == month)) do
      nil -> :error
      index -> Date.new(String.to_integer(year), index + 1, String.to_integer(day))
    end
  end

  defp local_date(at, :local) do
    {date, _} =
      :calendar.universal_time_to_local_time(NaiveDateTime.to_erl(DateTime.to_naive(at)))

    Date.from_erl!(date)
  end

  defp local_date(at, zone),
    do: DateTime.to_date(DateTime.shift_zone!(at, zone, Tz.TimeZoneDatabase))

  defp local_to_utc(date, time, :local) do
    case :calendar.local_time_to_universal_time_dst({Date.to_erl(date), Time.to_erl(time)}) do
      [] -> nil
      utc -> utc |> Enum.max() |> NaiveDateTime.from_erl!() |> DateTime.from_naive!("Etc/UTC")
    end
  end

  defp local_to_utc(date, time, zone) do
    case DateTime.new(date, time, zone, Tz.TimeZoneDatabase) do
      {:ok, local} -> local
      {:ambiguous, _, later} -> later
      {:gap, _, after_gap} -> after_gap
      _ -> nil
    end
    |> then(&(&1 && DateTime.shift_zone!(&1, "Etc/UTC", Tz.TimeZoneDatabase)))
  end

  @doc """
  The plan as the Codex provider labels it (`ChatGPT Pro 200 Subscription`), by
  the name OpenAI currently gives it. A plan a newer Codex names and this
  release does not know keeps its own name, so its account still reads as
  signed in on that plan; no plan at all labels nothing.
  """
  def plan_label(plan) do
    known_plan_label(plan) ||
      if(is_binary(plan) and String.trim(plan) != "", do: plan)
  end

  @doc "The label of a plan this release knows, or nil (no plan, or an unknown one)."
  def known_plan_label(plan) do
    case plan do
      "free" ->
        "ChatGPT Free Subscription"

      "go" ->
        "ChatGPT Go Subscription"

      "plus" ->
        "ChatGPT Plus Subscription"

      "pro" ->
        "ChatGPT Pro 200 Subscription"

      "prolite" ->
        "ChatGPT Pro 100 Subscription"

      "promax" ->
        "ChatGPT Pro 500 Subscription"

      "team" ->
        "ChatGPT Business Subscription"

      "self_serve_business_prolite" ->
        "ChatGPT Business Premium Subscription"

      p when p in ~w(self_serve_business_usage_based business) ->
        "ChatGPT Business Subscription"

      p when p in ~w(ent26 enterprise_cbp_automation enterprise_cbp_usage_based enterprise) ->
        "ChatGPT Enterprise Subscription"

      p when p in ~w(edu edu_plus edu_pro) ->
        "ChatGPT Edu Subscription"

      "unknown" ->
        "ChatGPT Subscription"

      _ ->
        nil
    end
  end

  defp kind(mins) when mins >= @month, do: "monthly"
  defp kind(mins) when mins >= @week, do: "weekly"
  defp kind(_), do: "session"

  defp label("session"), do: "Session"
  defp label("weekly"), do: "Weekly"
  defp label("monthly"), do: "Monthly"

  @doc """
  Reads the signed-in account's limits. An API key account has none, and an instance
  routed to an endpoint other than OpenAI's shows none (`unsupported`): what its home's
  ChatGPT login has left is not that endpoint's. A failed read is `probeFailed` with a
  short reason clients may show. The whole probe has one deadline, so a slow quota
  answer may take whatever the calls before it left.
  """
  def probe(checked_at, instance \\ "codex") do
    deadline = now_ms() + Application.get_env(:hal_c2, :codex_usage_deadline_ms, 20_000)

    with_app_server(instance, fn conn ->
      read = call(conn, "account/read", %{}, min(remaining(deadline), 10_000))

      managed? = HalC2.Codex.ChatGpt.managed?(instance)

      with {:ok, %{"account" => %{} = account}} <- read do
        if managed?, do: HalC2.Codex.ChatGpt.seen(instance, account)
        Limits.remember_account(instance, account(account, instance, login_workspace(instance)))
      end

      with {:ok, %{} = account} <- read,
           :native <- route(conn, instance, account, deadline) do
        quota(conn, instance, account, checked_at, deadline)
      else
        :signed_out -> signed_out(instance, managed?, checked_at)
        :custom -> Limits.unavailable(checked_at, "unsupported")
        failure -> Limits.unavailable(checked_at, "probeFailed", failure(failure))
      end
    end) ||
      Limits.unavailable(checked_at, "probeFailed", "Codex could not be started to read usage.")
  end

  # The workspace a quota answer is for, when the saved login can later tell of a switch.
  defp workspace(_instance, nil), do: nil
  defp workspace(instance, id), do: if(login_workspace(instance) == id, do: id)

  @doc """
  The ChatGPT workspace `instance`'s saved login is for, as Codex's quota answer names it
  (`accountId`); nil when Codex keeps the login elsewhere (the system's keyring).
  """
  # The file is the one Codex keeps for the instance the user set up.
  # sobelow_skip ["Traversal.FileModule"]
  def login_workspace(instance) do
    with {:ok, home} <- HalC2.Codex.Home.login_home(instance),
         {:ok, content} <- File.read(Path.join(home, "auth.json")),
         {:ok, %{"tokens" => %{"account_id" => id}}} when is_binary(id) <- JSON.decode(content) do
      id
    else
      _ -> nil
    end
  end

  # The limit says how to sign in rather than that the read failed.
  defp signed_out(instance, managed?, checked_at) do
    message =
      if(managed?,
        do: HalC2.Codex.ChatGpt.seen(instance, nil),
        else: "Codex CLI is not authenticated. #{sign_in_hint(instance)} and try again."
      )

    Limits.remember_account(instance, %{"status" => "unauthenticated", "message" => message})
    Limits.unavailable(checked_at, "probeFailed", message)
  end

  defp quota(conn, instance, account, checked_at, deadline) do
    case call(conn, "account/rateLimits/read", nil, remaining(deadline)) do
      {:ok, %{} = response} ->
        remember_usage_plan(instance, account["account"] || %{}, response)
        Limits.remember_workspace(instance, workspace(instance, response["accountId"]))
        limits(response, checked_at)

      failure ->
        Limits.unavailable(checked_at, "probeFailed", failure(failure))
    end
  end

  # Whose allowance the instance's turns use: OpenAI's own (`:native`), an API key's or
  # another endpoint's (`:custom`), or nobody's until they sign in (`requiresOpenaiAuth` is
  # the app-server's own "needs signing in"). The session's launch arguments and a plugin's route
  # are not on this app-server's command line, so its own config does not tell of them.
  defp route(_conn, _instance, %{"account" => %{"type" => "apiKey"}}, _deadline), do: :custom
  defp route(_conn, _instance, %{"requiresOpenaiAuth" => false}, _deadline), do: :custom
  defp route(_, _, %{"account" => nil, "requiresOpenaiAuth" => true}, _deadline), do: :signed_out

  defp route(conn, instance, _account, deadline) do
    if HalC2.Codex.Provider.custom_route?(instance) do
      :custom
    else
      case call(conn, "config/read", %{"includeLayers" => false}, remaining(deadline)) do
        {:ok, %{"config" => %{} = config}} -> if(native?(config), do: :native, else: :custom)
        {:ok, _malformed} -> {:error, :malformed}
        failure -> failure
      end
    end
  end

  defp native?(config) do
    provider = config["model_provider"]

    provider in [nil, "", "openai"] and
      Enum.all?(
        [
          config["openai_base_url"],
          config["chatgpt_base_url"],
          get_in(config, ["model_providers", "openai", "base_url"])
        ],
        &openai_url?/1
      )
  end

  defp openai_url?(url) when url in [nil, ""], do: true

  defp openai_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} -> host in ["api.openai.com", "chatgpt.com"]
      _ -> false
    end
  end

  defp openai_url?(_), do: false

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp remaining(deadline), do: max(deadline - now_ms(), 0)

  # Signing in without the instance's own home would sign in the default one.
  defp sign_in_hint(instance) do
    case HalC2.Codex.Home.own_home(instance) do
      nil -> "Run `codex login`"
      home -> ~s(Run `codex login` with CODEX_HOME set to "#{home}")
    end
  end

  # `account/1` with the workspace it is signed in to, known before (and without) a quota
  # answer when Codex keeps the login in a file. Without one it is the last answer's, so
  # the account does not lose its workspace while a check runs or fails.
  defp account(acct, instance, workspace) do
    case account(acct) do
      %{"email" => email} = account ->
        id = Limits.workspace_id(workspace) || Limits.published_workspace(instance, email)
        Limits.put_present(account, "workspaceId", id)

      account ->
        account
    end
  end

  defp present(value), do: if(is_binary(value) and value != "", do: value)

  # The plan in Codex's cached login can lag a downgrade: a plan its usage read
  # names (and this release knows) is the account's plan. A usage read naming
  # none, or one unknown here, leaves the login's label as it was.
  defp remember_usage_plan(instance, %{"type" => "chatgpt"} = acct, response) do
    label = known_plan_label((snapshot(response) || %{})["planType"])
    workspace = present(response["accountId"]) || login_workspace(instance)

    Limits.remember_account(
      instance,
      acct |> account(instance, workspace) |> Limits.put_present("label", label)
    )
  end

  defp remember_usage_plan(_instance, _account, _response), do: :ok

  @doc false
  # `auth` fields for the signed-in account.
  def account(%{"type" => "apiKey"}), do: %{"type" => "apiKey", "label" => "OpenAI API Key"}

  def account(%{"type" => "amazonBedrock"}),
    do: %{"type" => "amazonBedrock", "label" => "Amazon Bedrock"}

  def account(%{"type" => "chatgpt"} = account) do
    %{"type" => "chatgpt"}
    |> Limits.put_present("label", plan_label(account["planType"]))
    |> Limits.put_present("email", account["email"])
  end

  def account(_), do: %{}

  @doc """
  Redeems one of `instance`'s reset credits; `key` names the attempt, so a retry reuses it.
  `{:refused, message}` never reached Codex; `{:error, reason}` may have been applied. The
  reason is safe to log.
  """
  def consume(key, instance \\ "codex") do
    with_app_server(instance, fn conn ->
      case call(conn, "account/rateLimitResetCredit/consume", %{"idempotencyKey" => key}, 20_000) do
        {:ok, %{"outcome" => outcome}}
        when outcome in ["reset", "nothingToReset", "noCredit", "alreadyRedeemed"] ->
          {:ok, outcome}

        {:error, %{"code" => code}} when is_integer(code) ->
          {:error, {:code, code}}

        {:error, reason} when is_atom(reason) ->
          {:error, reason}

        _ ->
          {:error, :unconfirmed}
      end
    end) || {:refused, "Codex could not redeem the reset credit."}
  end

  # Runs `fun` against a fresh, initialized app-server of `instance` (its executable,
  # its home, as its sessions run in, and its variables); nil when it cannot start.
  defp with_app_server(instance, fun) do
    Process.flag(:trap_exit, true)
    env = HalC2.Codex.Provider.app_server_env(HalC2.Codex.Home.instance_env(instance))
    cmd = command(instance) ++ HalC2.Codex.Home.login_args(instance)

    with {:ok, home} <- HalC2.Codex.Home.env(instance),
         {:ok, conn} <-
           Connection.start_link(cmd: cmd, handler: self(), env: home ++ env) do
      try do
        with {:ok, _} <-
               call(
                 conn,
                 "initialize",
                 %{
                   "clientInfo" => %{
                     "name" => "hal_c2_desktop",
                     "title" => "HAL-C2 Desktop",
                     "version" => "0.1.0"
                   },
                   "capabilities" => %{"experimentalApi" => true}
                 },
                 15_000
               ) do
          Connection.notify(conn, "initialized", nil)
          fun.(conn)
        else
          _ -> nil
        end
      after
        stop(conn)
      end
    else
      _ -> nil
    end
  end

  defp stop(conn) do
    Connection.stop(conn)
  catch
    :exit, _ -> :ok
  end

  defp call(conn, method, params, timeout) do
    Connection.call(conn, method, params, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :closed}
  end

  defp failure({:error, %{"code" => code}}), do: "Codex could not read usage (JSON-RPC #{code})."
  defp failure({:error, :closed}), do: "Codex exited before it could report usage."
  defp failure(_), do: "Codex did not answer the usage request."
end
