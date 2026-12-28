defmodule HalC2.ProviderUsageLimits.ClaudeResetCredits do
  @moduledoc """
  The usage resets Anthropic banks on a Claude subscription: `read/2` shapes them as
  `ServerProviderResetCredits` and `consume/3` uses one.

  Claude Code has no command for either, so both ask Anthropic with the token Claude
  Code saved when the user signed in, read from the instance's config directory when it
  is needed and kept nowhere. Neither the token nor the organization's id is logged or
  returned; `workspace_id/2` gives a short hash of the latter. On macOS the token is in
  the Keychain, which the MC does not read: nothing is offered there and no request is
  sent.

  `:claude_reset_credits_url` is Anthropic's address; nil turns all of this off.
  """

  alias HalC2.ProviderUsageLimits, as: Limits
  alias HalC2.SourceControl.Http

  @url "https://api.anthropic.com"
  @program "cedar_ember"
  @read_timeout 10_000
  @claim_timeout 25_000

  # The kinds of reset in the order they are offered, named as Claude Code names them.
  @kinds [
    {"session", "5-hour reset", "Refills your 5-hour limit."},
    {"weekly", "Weekly reset", "Refills your weekly limit."},
    {"fable", "Fable reset",
     "Refills your Fable allowance and gives back what Fable used on your weekly limit. " <>
       "It doesn't reset your whole week."},
    {"full", "Full reset", "Refills your 5-hour and weekly limits."}
  ]

  @doc """
  The resets banked for `instance`'s account, or nil when there are none to show: an
  account that is not a saved Claude subscription login (`account` is what `initialize`
  reported), macOS, or a read that failed.
  """
  @spec read(String.t(), term) :: map | nil
  def read(instance, account) do
    with true <- saved_login?(instance, account),
         url when is_binary(url) <- url(),
         {:ok, token} <- token(instance),
         {:ok, 200, _, body} <-
           Http.request(
             :get,
             url <> "/api/oauth/usage?#{@program}=1&skip_spend=1",
             headers(instance, token),
             timeout: @read_timeout
           ),
         {:ok, %{@program => block}} <- JSON.decode(body) do
      credits(block, DateTime.utc_now())
    else
      _ -> nil
    end
  end

  @doc """
  The `workspaceId` (`HalC2.ProviderUsageLimits.workspace_id/1`) of the organization
  `instance`'s saved login is for, nil when `account` (as in `read/2`) is not that login.
  """
  @spec workspace_id(String.t(), term) :: String.t() | nil
  def workspace_id(instance, account) do
    with true <- saved_login?(instance, account),
         {:ok, organization} <- organization(instance) do
      Limits.workspace_id(organization)
    else
      _ -> nil
    end
  end

  @doc """
  Uses the banked reset `grant` of `instance`'s account. `key` names the attempt, so
  Anthropic counts a repeat of it once. `{:refused, message}` is a reset Claude turned
  down or was never asked for; `{:error, reason}` one it may have applied.
  """
  @spec consume(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:refused, String.t()} | {:error, term}
  def consume(key, grant, instance) do
    with url when is_binary(url) <- url(),
         {:ok, token} <- token(instance),
         {:ok, organization} <- organization(instance) do
      path = "/api/organizations/#{URI.encode(organization, &URI.char_unreserved?/1)}"
      body = %{"program" => @program, "grant_id" => grant, "request_id" => key}

      (url <> path <> "/reset_rate_limits")
      |> then(
        &Http.request(:post, &1, headers(instance, token), body: body, timeout: @claim_timeout)
      )
      |> claimed()
    else
      _ -> {:refused, "Sign in to Claude again to redeem resets."}
    end
  end

  defp claimed({:ok, 200, _headers, body}) do
    case JSON.decode(body) do
      {:ok, %{"result" => "reset"}} ->
        {:ok, "reset"}

      {:ok, %{"result" => "not_limited"}} ->
        {:ok, "nothingToReset"}

      {:ok, %{"result" => "already_used"}} ->
        {:ok, "alreadyRedeemed"}

      {:ok, %{"result" => "ineligible"}} ->
        {:ok, "noCredit"}

      {:ok, %{"result" => "cooldown"}} ->
        refused("Claude resets are cooling down. Try again later.")

      _ ->
        {:error, :unconfirmed}
    end
  end

  defp claimed({:ok, 429, _, _}),
    do: refused("Claude is rate limiting resets. Try again soon.")

  defp claimed({:ok, status, _, _}) when status in [401, 403],
    do: refused("Sign in to Claude again to redeem resets.")

  defp claimed({:ok, status, _, _}), do: {:error, {:status, status}}
  # The detail can name the address, which holds the organization's id.
  defp claimed({:error, :timeout}), do: {:error, :timeout}
  defp claimed({:error, _detail}), do: {:error, :unreachable}

  defp refused(message), do: {:refused, message}

  @doc """
  Anthropic's `cedar_ember` block as `ServerProviderResetCredits`, or nil for an account
  that banks none. Only grants that can be used `now` count. `options` has one entry per
  kind of reset, naming the grant a redemption of it uses.
  """
  @spec credits(term, DateTime.t()) :: map | nil
  def credits(%{"eligible" => true} = block, now) do
    live = for grant <- List.wrap(block["grants"]), usable?(grant, now), do: grant

    case Enum.find(live, &(&1["id"] == block["next_grant_id"])) do
      nil ->
        %{"availableCount" => 0}

      next ->
        %{
          "availableCount" => count(live),
          "nextCreditId" => next["id"],
          "options" => options(live)
        }
        |> Limits.put_present("nextExpiresAt", Limits.iso(next["ends_at"]))
    end
  end

  def credits(_block, _now), do: nil

  defp options(live) do
    by_kind = live |> Enum.filter(&(&1["resets_left"] > 0)) |> Enum.group_by(&kind/1)

    for {kind, label, description} <- @kinds, [first | _] = grants <- [by_kind[kind]] do
      %{
        "creditId" => first["id"],
        "label" => label,
        "description" => description,
        "availableCount" => count(grants)
      }
      |> Limits.put_present("expiresAt", Limits.iso(first["ends_at"]))
    end
  end

  defp count(grants), do: grants |> Enum.map(& &1["resets_left"]) |> Enum.sum()

  defp usable?(%{"id" => id, "resets_left" => left, "usable_now" => true} = grant, now)
       when is_binary(id) and is_integer(left) and left >= 0 do
    id =~ ~r/\A[a-z0-9_-]{1,40}\z/ and grant["paused"] != true and ahead?(grant["ends_at"], now)
  end

  defp usable?(_grant, _now), do: false

  defp ahead?(nil, _now), do: true

  defp ahead?(ends_at, now) when is_binary(ends_at) do
    case DateTime.from_iso8601(ends_at) do
      {:ok, at, _} -> DateTime.after?(at, now)
      _ -> false
    end
  end

  defp ahead?(_ends_at, _now), do: false

  # Claude Code's own grouping: a grant that gives back weekly usage is a Fable reset,
  # else its declared type, else what it clears.
  defp kind(%{"gives_back_weekly" => true}), do: "fable"
  defp kind(%{"type" => type}) when type in ~w(session weekly full), do: type

  defp kind(grant) do
    case Enum.split_with(List.wrap(grant["clears"]), &(&1 == "five_hour")) do
      {[_ | _], []} -> "session"
      {[], [_ | _]} -> "weekly"
      _ -> "full"
    end
  end

  # --- the saved login -------------------------------------------------------------

  # A token given in the environment is not the account the saved login belongs to.
  defp saved_login?(instance, %{"subscriptionType" => type} = account)
       when is_binary(type) and type != "" do
    given =
      HalC2.Settings.instance_env(instance)["CLAUDE_CODE_OAUTH_TOKEN"] ||
        System.get_env("CLAUDE_CODE_OAUTH_TOKEN")

    account["apiKeySource"] in [nil, "", "none"] and String.trim(given || "") == ""
  end

  defp saved_login?(_instance, _account), do: false

  defp url, do: Application.get_env(:hal_c2, :claude_reset_credits_url, @url)

  defp token(instance) do
    if darwin?(),
      do: :error,
      else:
        instance
        |> HalC2.Claude.Provider.config_dir()
        |> Path.join(".credentials.json")
        |> value(["claudeAiOauth", "accessToken"])
  end

  defp organization(instance),
    do:
      instance
      |> HalC2.Claude.Provider.account_file()
      |> value(["oauthAccount", "organizationUuid"])

  # The files are the ones Claude Code keeps for the instance the user set up.
  # sobelow_skip ["Traversal.FileModule"]
  defp value(path, keys) do
    with {:ok, content} <- File.read(path),
         {:ok, %{} = json} <- JSON.decode(content),
         value when is_binary(value) <- dig(json, keys),
         trimmed when trimmed != "" <- String.trim(value) do
      {:ok, trimmed}
    else
      _ -> :error
    end
  end

  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: dig(map[key], rest)
  defp dig(_value, _keys), do: nil

  # What Claude Code itself sends with this token.
  defp headers(instance, token) do
    [
      {"authorization", "Bearer " <> token},
      {"anthropic-beta", "oauth-2025-04-20"},
      {"user-agent", "claude-cli/#{HalC2.Claude.Provider.cli_version(instance)} (external, cli)"}
    ]
  end

  defp darwin?, do: Application.get_env(:hal_c2, :host_os, host_os()) == :darwin
  defp host_os, do: if(match?({:unix, :darwin}, :os.type()), do: :darwin, else: :other)
end
