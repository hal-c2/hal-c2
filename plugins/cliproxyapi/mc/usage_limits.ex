defmodule HalC2Plugins.CliProxyApi.UsageLimits do
  @moduledoc """
  The plugin's hubs (`HalC2Plugins.CliProxyApi.Hubs`) as usage limit sources:
  a hub's management API lists its pooled accounts (`auth-files`), and
  `api-call` makes a request with one account's own token, which is how each
  account's usage and a Codex account's reset credits are read and redeemed.
  The hub makes the upstream request, not this MC. A reading becomes windows
  through `HalC2.Plugins.Host.provider_usage_limits/3`, mapped the way the
  account's own provider maps them, so a hub account pools with the same
  account read natively.

  The proxy the plugin itself runs or connects to is a source too, `own`: the
  plugin's server hands it over as `%{"url", "key"}` while the proxy answers,
  `%{"url", "error"}` while it has failed, or nil while it is on its way (starting,
  connecting, downloading), when it is left out. It is read like a hub, and stands
  for any hub at its address, so that proxy is read and counted once.

  Every failure is a short message fit for the source's `error` row.
  """

  alias HalC2.Plugins.Host
  alias HalC2Plugins.CliProxyApi.Hubs

  @codex_base "https://chatgpt.com/backend-api/wham"
  @credit_url @codex_base <> "/rate-limit-reset-credits"
  @claude_usage "https://api.anthropic.com/api/oauth/usage"
  @outcomes %{
    "reset" => "reset",
    "nothing_to_reset" => "nothingToReset",
    "no_credit" => "noCredit",
    "already_redeemed" => "alreadyRedeemed"
  }
  # Makes a redemption's request id the same from every HAL-C2 environment.
  @redeem_namespace Base.decode16!("6f1c2a9e2d4b4c1e9a7f3b8d5e0c1a42", case: :lower)

  @own_id "cliproxyapi"
  @own_label "CLIProxyAPI"

  @doc "The id the plugin's own proxy reports under."
  def own_id, do: @own_id

  @doc """
  The plugin's own proxy, then every enabled hub, as usage limit source
  snapshots. A source that cannot be read keeps its row with `error` set;
  reads run a few at a time.
  """
  def sources(dir, own \\ nil) do
    dir
    |> targets(own)
    |> Task.async_stream(&read_target(dir, &1),
      max_concurrency: 4,
      timeout: 120_000,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.map(fn
      {:ok, snapshot} ->
        snapshot

      {:exit, {{:own, _} = target, _}} ->
        failed(target, "The CLIProxyAPI management request failed.")

      {:exit, {target, _}} ->
        failed(target, "The hub management request failed.")
    end)
  end

  @doc """
  What `sources/2` reads: `{:own, own}` first while the plugin's proxy reports,
  then `{:hub, hub}` for every enabled hub. The own proxy stands for a hub at
  its address while it answers; while it has failed, such a hub (perhaps with a
  key that works) stands for it instead.
  """
  def targets(dir, own) do
    hubs = Hubs.enabled(dir)

    case own do
      %{"url" => url, "key" => key} when is_binary(key) and key != "" ->
        [{:own, own} | for(hub <- hubs, not same_proxy?(hub["url"], url), do: {:hub, hub})]

      %{"url" => url, "error" => _} ->
        hubs = for hub <- hubs, do: {:hub, hub}

        if Enum.any?(hubs, fn {:hub, hub} -> same_proxy?(hub["url"], url) end),
          do: hubs,
          else: [{:own, own} | hubs]

      _ ->
        for hub <- hubs, do: {:hub, hub}
    end
  end

  @doc """
  Whether two addresses reach the same proxy: the same scheme, host and port,
  where `localhost`, `::1` and `127.x.x.x` are one host. The path does not
  count; a hub is read at its host (`management/4`).
  """
  def same_proxy?(a, b) do
    endpoint = endpoint(a)
    endpoint != nil and endpoint == endpoint(b)
  end

  defp endpoint(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        {scheme, loopback(String.downcase(host)), port}

      _ ->
        nil
    end
  end

  defp endpoint(_url), do: nil

  defp loopback(host) do
    case :inet.parse_address(to_charlist(host)) do
      {:ok, {127, _, _, _}} -> "127.0.0.1"
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> "127.0.0.1"
      _ -> if host == "localhost", do: "127.0.0.1", else: host
    end
  end

  @doc """
  Redeems a reset credit of an account of the plugin's own proxy or of a hub,
  for `provider.consumeResetCredit`.
  """
  def consume_source(dir, source_id, account_id, credit_id, own \\ nil)

  def consume_source(_dir, @own_id, account_id, credit_id, own) do
    case own do
      %{"url" => url, "key" => key} when is_binary(key) and key != "" ->
        consume(%{"url" => url}, key, account_id, credit_id)

      _ ->
        {:error, "CLIProxyAPI is not running."}
    end
  end

  def consume_source(dir, source_id, account_id, credit_id, _own) do
    hub = Hubs.get(dir, source_id)
    key = if hub, do: Hubs.key(dir, source_id), else: ""

    if hub == nil or hub["enabled"] == false or key == "" do
      {:error, "The usage limit source is missing or disabled."}
    else
      consume(hub, key, account_id, credit_id)
    end
  end

  defp read_target(_dir, {:own, %{"error" => error}} = target), do: failed(target, error)

  defp read_target(_dir, {:own, own} = target) do
    case read_accounts(own, own["key"]) do
      {:ok, accounts} -> Map.put(base(target), "accounts", accounts)
      {:error, _} -> failed(target, "CLIProxyAPI could not list its accounts.")
    end
  end

  defp read_target(dir, {:hub, hub}) do
    case Hubs.key(dir, hub["id"]) do
      "" ->
        failed({:hub, hub}, "No management key configured.")

      key ->
        case read_accounts(hub, key) do
          {:ok, accounts} -> Map.put(base({:hub, hub}), "accounts", accounts)
          {:error, detail} -> failed({:hub, hub}, detail)
        end
    end
  end

  defp failed(target, error),
    do: base(target) |> Map.merge(%{"accounts" => [], "error" => error})

  defp base({:own, _own}),
    do: %{"id" => @own_id, "label" => @own_label, "checkedAt" => now()}

  defp base({:hub, hub}),
    do: %{"id" => hub["id"], "label" => label(hub), "checkedAt" => now()}

  @doc "A hub's display label: its configured one, else its host, else its id."
  def label(hub) do
    with nil <- non_empty(hub["label"]),
         %URI{host: host, port: port, scheme: scheme} when host not in [nil, ""] <-
           URI.parse(hub["url"] || "") do
      if port && port != URI.default_port(scheme || ""),
        do: "#{host}:#{port}",
        else: host
    else
      label when is_binary(label) -> label
      _ -> hub["id"]
    end
  end

  defp non_empty(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp non_empty(_), do: nil

  @doc "`UsageLimitSourceAccount`s for the hub's enabled Codex and Claude accounts."
  def read_accounts(config, key) do
    case auth_files(config, key) do
      {:ok, files} ->
        accounts =
          files
          |> Enum.filter(&(&1["disabled"] != true and &1["provider"] in ["codex", "claude"]))
          |> Task.async_stream(&read_account(config, key, &1),
            max_concurrency: 4,
            timeout: 60_000,
            on_timeout: :kill_task,
            zip_input_on_exit: true
          )
          |> Enum.map(fn
            {:ok, account} -> account
            # A hub too slow to answer keeps the account's row, as a failed read.
            {:exit, {account, _}} -> read_failed(account, now())
          end)

        {:ok, accounts}

      {:error, _} ->
        {:error, "The hub could not list accounts."}
    end
  end

  @doc """
  Redeems `credit_id` for a Codex account, then clears the hub's own cooldown for it
  so routing resumes; a cooldown that could not be cleared is a warning, not a failure.
  """
  def consume(config, key, account_id, credit_id) do
    with {:ok, files} <- auth_files(config, key),
         {:ok, account} <- codex_account(files, account_id),
         {:ok, body} <-
           api_call(config, key, account, @credit_url <> "/consume", %{
             "redeem_request_id" =>
               redeem_request_id(
                 get_in(account, ["id_token", "chatgpt_account_id"]) || account["id"],
                 credit_id
               ),
             "credit_id" => credit_id
           }),
         {:ok, outcome} <- outcome(body) do
      if outcome in ["reset", "alreadyRedeemed"] do
        case management(config, key, "reset-quota", %{"auth_index" => account["auth_index"]}) do
          {:ok, _} ->
            {:ok, %{"outcome" => outcome}}

          {:error, _} ->
            {:ok,
             %{
               "outcome" => outcome,
               "warning" =>
                 "Credit redeemed, but the hub cooldown could not be cleared. Routing may resume after its cooldown expires."
             }}
        end
      else
        {:ok, %{"outcome" => outcome}}
      end
    end
  end

  @doc "A UUIDv5-shaped id per account and credit, so retries anywhere are one attempt."
  def redeem_request_id(account_id, credit_id) do
    <<a::binary-size(6), b6, b7, b8, rest::binary-size(7), _::binary>> =
      :crypto.hash(:sha, [@redeem_namespace, "#{account_id}:#{credit_id}"])

    hex =
      <<a::binary, Bitwise.bor(Bitwise.band(b6, 0x0F), 0x50), b7,
        Bitwise.bor(Bitwise.band(b8, 0x3F), 0x80), rest::binary>>
      |> Base.encode16(case: :lower)

    <<p1::binary-size(8), p2::binary-size(4), p3::binary-size(4), p4::binary-size(4),
      p5::binary-size(12)>> = hex

    Enum.join([p1, p2, p3, p4, p5], "-")
  end

  defp codex_account(files, account_id) do
    case Enum.find(files, &(&1["id"] == account_id)) do
      %{"provider" => "codex", "disabled" => true} -> {:error, missing_account()}
      %{"provider" => "codex"} = account -> {:ok, account}
      _ -> {:error, missing_account()}
    end
  end

  defp missing_account, do: "The Codex hub account is missing or disabled."

  defp outcome(body) do
    case JSON.decode(body) do
      {:ok, %{"code" => code}} when is_map_key(@outcomes, code) -> {:ok, @outcomes[code]}
      _ -> {:error, "The hub returned an unexpected reset-credit response."}
    end
  end

  defp read_account(config, key, account) do
    checked_at = now()

    case read_usage(config, key, account, checked_at) do
      {:ok, fields} -> Map.merge(account_base(account), fields)
      _ -> read_failed(account, checked_at)
    end
  rescue
    # Usage in a shape this reader does not know fails that account, not the hub.
    _ -> read_failed(account, now())
  end

  defp read_failed(account, checked_at) do
    Map.put(
      account_base(account),
      "usageLimits",
      Host.usage_limits_unavailable(
        checked_at,
        "probeFailed",
        "The hub could not read this account's usage."
      )
    )
  end

  defp account_base(account) do
    %{"id" => account["id"], "driver" => driver(account)}
    |> put_present("email", present(account["email"]))
  end

  defp read_usage(config, key, %{"provider" => "claude"} = account, checked_at) do
    with {:ok, body} <- api_call(config, key, account, @claude_usage),
         {:ok, %{} = usage} <- JSON.decode(body) do
      scoped =
        for %{"kind" => "weekly_scoped", "percent" => percent} = limit <-
              List.wrap(usage["limits"]),
            is_number(percent),
            %{"display_name" => name} <- [get_in(limit, ["scope", "model"])],
            is_binary(name),
            do: %{
              "display_name" => name,
              "utilization" => percent,
              "resets_at" => limit["resets_at"]
            }

      {:ok, limits} =
        Host.provider_usage_limits(
          "claudeAgent",
          %{
            "rate_limits_available" => true,
            "rate_limits" => %{
              "five_hour" => usage["five_hour"],
              "seven_day" => usage["seven_day"],
              "model_scoped" => scoped,
              "extra_usage" => usage["extra_usage"]
            }
          },
          checked_at
        )

      {:ok, %{"plan" => "Claude Subscription", "usageLimits" => limits}}
    end
  end

  defp read_usage(config, key, account, checked_at) do
    with {:ok, body} <- api_call(config, key, account, @codex_base <> "/usage"),
         {:ok, %{} = usage} <- JSON.decode(body) do
      rate_limit = usage["rate_limit"] || %{}
      # The usage report may leave the plan out; the sign-in details still name it, and
      # a Free or Go plan's one allowance is a monthly window, not a session.
      plan_type = usage["plan_type"] || get_in(account, ["id_token", "chatgpt_plan_type"])

      {:ok, limits} =
        Host.provider_usage_limits(
          "codex",
          %{
            "rateLimits" => %{
              "planType" => plan_type,
              "primary" => codex_window(rate_limit["primary_window"]),
              "secondary" => codex_window(rate_limit["secondary_window"])
            }
          },
          checked_at
        )

      limits =
        limits
        # A credits outage must not hide windows that were read.
        |> put_present("resetCredits", credits(config, key, account))

      plan = Host.provider_plan_label("codex", plan_type)

      {:ok, put_present(%{"usageLimits" => limits}, "plan", plan)}
    end
  end

  defp codex_window(%{"used_percent" => used} = window) do
    mins =
      case window["limit_window_seconds"] do
        s when is_integer(s) and rem(s, 60) == 0 -> div(s, 60)
        s when is_number(s) -> s / 60
        _ -> nil
      end

    %{"usedPercent" => used, "resetsAt" => window["reset_at"]}
    |> put_present("windowDurationMins", mins)
  end

  defp codex_window(_), do: nil

  defp credits(config, key, account) do
    now = DateTime.utc_now()

    with {:ok, body} <- api_call(config, key, account, @credit_url),
         {:ok, %{"credits" => credits}} when is_list(credits) <- JSON.decode(body) do
      available =
        for %{"id" => id, "status" => "available", "reset_type" => "codex_rate_limits"} = credit <-
              credits,
            {:ok, expires, _} <- [DateTime.from_iso8601(credit["expires_at"] || "")],
            DateTime.after?(expires, now) do
          {id, expires}
        end
        |> Enum.sort_by(&elem(&1, 1), DateTime)

      case available do
        [{id, expires} | _] ->
          %{
            "availableCount" => length(available),
            "nextCreditId" => id,
            "nextExpiresAt" => iso(DateTime.to_iso8601(expires))
          }

        [] ->
          %{"availableCount" => 0}
      end
    else
      _ -> nil
    end
  end

  defp driver(%{"provider" => "codex"}), do: "codex"
  defp driver(_), do: "claudeAgent"

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_), do: nil

  defp auth_files(config, key) do
    case management(config, key, "auth-files") do
      {:ok, %{"files" => files}} when is_list(files) ->
        {:ok, Enum.filter(files, &(is_binary(&1["id"]) and is_binary(&1["auth_index"])))}

      {:ok, _} ->
        {:error, "The hub management request failed."}

      error ->
        error
    end
  end

  # A request made by the hub with the account's own token (`$TOKEN$`).
  defp api_call(config, key, account, url, data \\ nil) do
    header =
      case account["provider"] do
        "codex" ->
          %{
            "Authorization" => "Bearer $TOKEN$",
            "Content-Type" => "application/json",
            "OpenAI-Beta" => "codex-1",
            "Originator" => "Codex Desktop"
          }
          |> put_present(
            "Chatgpt-Account-Id",
            get_in(account, ["id_token", "chatgpt_account_id"])
          )

        _ ->
          %{"Authorization" => "Bearer $TOKEN$", "anthropic-beta" => "oauth-2025-04-20"}
      end

    request =
      %{
        "auth_index" => account["auth_index"],
        "method" => if(data == nil, do: "GET", else: "POST"),
        "url" => url,
        "header" => header
      }
      |> put_present("data", data && JSON.encode!(data))

    case management(config, key, "api-call", request) do
      {:ok, %{"status_code" => status, "body" => body}}
      when status in 200..299 and is_binary(body) ->
        {:ok, body}

      {:ok, %{"status_code" => status}} when is_integer(status) ->
        {:error, "The provider refused the hub request (HTTP #{status})."}

      {:ok, _} ->
        {:error, "The hub management request failed."}

      error ->
        error
    end
  end

  defp management(config, key, path, body \\ nil) do
    with {:ok, url} <- url(config["url"], "/v0/management/" <> path) do
      headers = [{~c"authorization", ~c"Bearer " ++ to_charlist(key)}]

      request =
        if body == nil,
          do: {:get, {url, headers}},
          else: {:post, {url, headers, ~c"application/json", JSON.encode!(body)}}

      options = [
        timeout: 15_000,
        connect_timeout: 10_000,
        ssl: :httpc.ssl_verify_host_options(true)
      ]

      with {:ok, {{_, status, _}, _, response}} when status in 200..299 <-
             :httpc.request(elem(request, 0), elem(request, 1), options, body_format: :binary),
           {:ok, json} <- JSON.decode(response) do
        {:ok, json}
      else
        _ -> {:error, "The hub management request failed."}
      end
    end
  end

  defp url(base, path) when is_binary(base) do
    case URI.parse(base) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        {:ok, uri |> URI.merge(path) |> URI.to_string() |> to_charlist()}

      _ ->
        {:error, "The hub URL is not valid."}
    end
  end

  defp url(_, _), do: {:error, "The hub URL is not valid."}

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # An ISO timestamp normalised to UTC milliseconds, or nil.
  defp iso(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        {us, _} = dt.microsecond
        DateTime.to_iso8601(%{dt | microsecond: {div(us, 1000) * 1000, 3}})

      _ ->
        nil
    end
  end

  defp iso(_), do: nil
end
