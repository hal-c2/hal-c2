defmodule HalC2.ProviderUsageLimits.Claude do
  @moduledoc """
  Claude Code subscription usage.

  Two sources produce windows with the same ids, so a turn's update lands on the row
  the probe drew:

    * `get_usage` (the probe, `probe/1`) reports every window at once as 0–100
      percentages with ISO reset times, plus model-scoped weeklies.
    * `rate_limit_event` (streamed in a turn, `event_window/2`) names one window
      with a 0–1 utilization and an epoch-seconds reset.

  The event names the model-scoped bucket by type (`seven_day_overage_included`)
  while `get_usage` names it by the model, so the probe hands back the name it saw
  for events to reuse; until a probe has named it, such events are dropped.

  The resets banked on the account come with the probe
  (`HalC2.ProviderUsageLimits.ClaudeResetCredits`).
  """

  alias HalC2.Claude.Session
  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.ProviderUsageLimits.ClaudeResetCredits

  @session 5 * 60
  @week 7 * 24 * 60
  @windows %{
    "five_hour" => {"session", "Session", @session},
    "seven_day" => {"weekly", "Weekly", @week}
  }

  def command(instance \\ "claudeAgent"), do: HalC2.Claude.Provider.command(instance)

  def installed?(instance \\ "claudeAgent") do
    case command(instance) do
      [executable | _] -> System.find_executable(executable) != nil
      _ -> false
    end
  end

  @doc """
  The `get_usage` response as `{ServerProviderUsageLimits, overage_name}`. An account
  without plan limits (API key, Bedrock, Vertex) is `unsupported`.
  """
  def limits(%{"rate_limits_available" => true, "rate_limits" => %{} = rate_limits}, checked_at) do
    windows =
      for {id, _} <- @windows,
          %{"utilization" => used} = window <- [rate_limits[id]],
          is_number(used),
          do: window(id, used, Limits.iso(window["resets_at"]))

    scoped =
      for %{"display_name" => name, "utilization" => used} = entry <-
            List.wrap(rate_limits["model_scoped"]),
          is_binary(name) and is_number(used),
          do: {name, scoped_window(name, used, Limits.iso(entry["resets_at"]))}

    names = with [{name, _} | _] <- scoped, do: name, else: (_ -> nil)

    # The account's monthly spending limit (`extra_usage`) is a window of its own.
    monthly =
      case rate_limits["extra_usage"] do
        %{"utilization" => used} = extra when is_number(used) ->
          if extra["is_enabled"] == false, do: [], else: [monthly_window(used, extra)]

        _ ->
          []
      end

    # An account that says it has limits but returns none is a failed check to repeat,
    # not one that can never report.
    if windows == [] and scoped == [] and monthly == [],
      do: {Limits.unavailable(checked_at, "probeFailed"), nil},
      else:
        {Limits.limits(checked_at, windows ++ Enum.map(scoped, &elem(&1, 1)) ++ monthly), names}
  end

  def limits(_response, checked_at), do: {Limits.unavailable(checked_at, "unsupported"), nil}

  defp monthly_window(used, extra) do
    %{
      "id" => "monthly_spending",
      "kind" => "monthly",
      "label" => "Monthly spending",
      "windowDurationMins" => 30 * 24 * 60,
      "usedPercent" => Limits.clamp(used)
    }
    |> Limits.put_present("resetsAt", Limits.iso(extra["resets_at"]))
  end

  @doc "The window a `rate_limit_event`'s `rate_limit_info` names, or nil."
  def event_window(%{"rateLimitType" => type, "utilization" => used} = info, overage_name)
      when is_number(used) do
    resets_at = Limits.iso_from_seconds(info["resetsAt"])

    cond do
      Map.has_key?(@windows, type) ->
        window(type, used * 100, resets_at)

      type == "seven_day_overage_included" and overage_name != nil ->
        scoped_window(overage_name, used * 100, resets_at)

      true ->
        nil
    end
  end

  def event_window(_info, _overage_name), do: nil

  defp window(id, used, resets_at) do
    {kind, label, mins} = @windows[id]

    %{
      "id" => id,
      "kind" => kind,
      "label" => label,
      "windowDurationMins" => mins,
      "usedPercent" => Limits.clamp(used)
    }
    |> Limits.put_present("resetsAt", resets_at)
  end

  defp scoped_window(name, used, resets_at) do
    slug = name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_")

    %{
      "id" => "seven_day_" <> slug,
      "kind" => "weekly",
      "label" => "Weekly · " <> name,
      "windowDurationMins" => @week,
      "usedPercent" => Limits.clamp(used)
    }
    |> Limits.put_present("resetsAt", resets_at)
  end

  @doc """
  Asks a short-lived `claude` session for `get_usage`. The session never gets a
  prompt, so nothing reaches the model, and it runs without the user's hooks or MCP
  servers since it recurs every few minutes. It is `instance`'s own `claude`, with the
  variables its account lives under.

  `skip_behaviors` leaves out what Claude Code reads from every local transcript, which
  takes longer than the check may when there are gigabytes of them (upstream #16358).

  The limits come with the bucket name, or with `:unanswered` when Claude never said who
  is signed in: that check says nothing about the account.
  """
  def probe(checked_at, instance \\ "claudeAgent") do
    Process.flag(:trap_exit, true)
    # Taken first: a setup that changes under the check leaves it outdated.
    setup = HalC2.Claude.Provider.setup(instance)

    opts = [
      handler: self(),
      command:
        HalC2.Claude.Provider.scrubbed_command(
          command(instance) ++
            ["--settings", ~s({"disableAllHooks":true})] ++
            HalC2.Claude.Provider.strict_mcp(),
          instance
        ),
      persist_session: false,
      env:
        HalC2.Claude.Provider.spawn_env(
          instance,
          Enum.to_list(HalC2.Settings.instance_env(instance)) ++
            HalC2.Claude.Provider.check_home(instance) ++
            [
              {"ENABLE_CLAUDEAI_MCP_SERVERS", "false"},
              {"CLAUDE_CODE_AUTO_CONNECT_IDE", "0"},
              {"CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL", "1"}
            ]
        )
    ]

    with {:ok, session} <- Session.start_link(HalC2.Claude.Provider.check_dir() ++ opts) do
      try do
        result =
          case Session.control(session, "get_usage", %{"skip_behaviors" => true}, 20_000) do
            {:ok, response} -> limits(response, checked_at)
            _ -> {Limits.unavailable(checked_at, "probeFailed"), nil}
          end

        # The initialize reply came first; it names the account.
        receive do
          {:claude, ^session, {:initialized, {:ok, init}}} ->
            env = HalC2.Claude.Provider.effective_env(instance)
            workspace = ClaudeResetCredits.workspace_id(instance, init["account"])

            account =
              account(init["account"], env) |> Limits.put_present("workspaceId", workspace)

            Limits.remember_check(instance, setup, checked_at)
            Limits.remember_account(instance, account, key(account, env))

            Limits.remember_commands(instance, commands(init["commands"]))
            put_reset_credits(result, instance, init["account"])
        after
          1_000 -> {elem(result, 0), :unanswered}
        end
      catch
        :exit, _ -> {Limits.unavailable(checked_at, "probeFailed"), :unanswered}
      after
        stop(session)
      end
    else
      _ -> {Limits.unavailable(checked_at, "probeFailed"), :unanswered}
    end
  end

  # Read after `get_usage`, for which Claude Code renewed a sign-in token that had run out.
  defp put_reset_credits({limits, name}, instance, account)
       when not is_map_key(limits, "unavailable") do
    credits = ClaudeResetCredits.read(instance, account)
    {Limits.put_present(limits, "resetCredits", credits), name}
  end

  defp put_reset_credits(result, _instance, _account), do: result

  @doc false
  # `auth` fields for the account `initialize` reports. `env` is the environment
  # the instance runs under: with a custom `ANTHROPIC_BASE_URL` an API-key login
  # is a custom endpoint, not Anthropic's own API key. A key Claude read by itself (a
  # helper's, the Console login's) is named by `apiKeySource` alone, and pays for the
  # turns even beside a subscription (upstream #29855).
  def account(account, env \\ %{})

  def account(%{} = account, env) do
    method = String.downcase(String.replace(account["tokenSource"] || "", ~r/[\s_-]+/, ""))
    subscription = account["subscriptionType"]

    auth =
      cond do
        cloud = HalC2.Claude.Provider.cloud_backend(env) ->
          cloud

        account["apiProvider"] == "bedrock" ->
          %{"type" => "bedrock", "label" => "Amazon Bedrock"}

        account["apiProvider"] == "vertex" ->
          %{"type" => "vertex", "label" => "Google Vertex AI"}

        method in ~w(apikey anthropicapikey anthropicauthtoken) or
            account["apiKeySource"] not in [nil, "", "none"] ->
          label = if custom_endpoint?(env), do: "Custom API endpoint", else: "Claude API Key"
          %{"type" => "apiKey", "label" => label}

        is_binary(subscription) and subscription != "" ->
          %{"type" => subscription, "label" => subscription_label(subscription)}

        true ->
          %{}
      end

    Limits.put_present(auth, "email", account["email"])
  end

  def account(_, _env), do: %{}

  @doc false
  # Tells one API key from another (#2326): a short hash of the keys the instance runs
  # under, nil for an account that is not an API key.
  def key(%{"type" => "apiKey"}, env) do
    keys = {env["ANTHROPIC_AUTH_TOKEN"], env["ANTHROPIC_API_KEY"], env["ANTHROPIC_BASE_URL"]}
    binary_part(:crypto.hash(:sha256, :erlang.term_to_binary(keys)), 0, 8)
  end

  def key(_account, _env), do: nil

  defp custom_endpoint?(env) do
    case env["ANTHROPIC_BASE_URL"] do
      url when is_binary(url) -> String.trim(url) != ""
      _ -> false
    end
  end

  @doc "The slash commands `initialize` reports (skills among them), as `ServerProviderSlashCommand`s."
  def commands(commands) when is_list(commands) do
    for %{"name" => name} = command <- commands, is_binary(name) and name != "" do
      %{"name" => name}
      |> Limits.put_present("description", blank_nil(command["description"]))
      |> then(fn entry ->
        case blank_nil(command["argumentHint"]) do
          nil -> entry
          hint -> Map.put(entry, "input", %{"hint" => hint})
        end
      end)
    end
    |> Enum.uniq_by(& &1["name"])
  end

  def commands(_), do: []

  defp blank_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp blank_nil(_), do: nil

  # Anthropic renamed Max 5x to Max and Max 20x to Ultra; the CLI still reports
  # the old subscription ids.
  @plans %{
    "claudemaxsubscription" => "Max",
    "claudemax5xsubscription" => "Max",
    "claudemax20xsubscription" => "Ultra",
    "claudeenterprisesubscription" => "Enterprise",
    "claudeteamsubscription" => "Team",
    "claudeprosubscription" => "Pro",
    "claudefreesubscription" => "Free",
    "max" => "Max",
    "maxplan" => "Max",
    "max5" => "Max",
    "max20" => "Ultra",
    "ultra" => "Ultra",
    "enterprise" => "Enterprise",
    "team" => "Team",
    "pro" => "Pro",
    "free" => "Free"
  }

  defp subscription_label(type) do
    plan = @plans[String.downcase(String.replace(type, ~r/[\s_-]+/, ""))] || title_case(type)
    squashed = String.downcase(String.replace(plan, ~r/[\s_-]+/, ""))

    cond do
      String.starts_with?(squashed, "claude") and String.ends_with?(squashed, "subscription") ->
        plan

      String.starts_with?(squashed, "claude") ->
        "#{plan} Subscription"

      String.ends_with?(squashed, "subscription") ->
        "Claude #{plan}"

      true ->
        "Claude #{plan} Subscription"
    end
  end

  defp title_case(value) do
    value
    |> String.split(~r/[\s_-]+/, trim: true)
    |> Enum.map_join(
      " ",
      &(String.upcase(String.first(&1)) <> String.downcase(String.slice(&1, 1..-1//1)))
    )
  end

  defp stop(session) do
    GenServer.stop(session)
  catch
    :exit, _ -> :ok
  end
end
