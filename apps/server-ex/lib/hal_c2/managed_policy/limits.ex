defmodule HalC2.ManagedPolicy.Limits do
  @moduledoc """
  What a policy lets the MC do at most (`limits` in `HalC2.ManagedPolicy`), whatever the
  settings say:

      {
        "maxRuntimeMode": "auto-accept-edits",
        "providers": {
          "allowedDrivers": ["claudeAgent", "codex"],
          "instances": {
            "claudeAgent": {
              "locked": true,
              "binaryPath": "/opt/acme/claude",
              "environment": [{"name": "ANTHROPIC_BASE_URL", "value": "https://llm.acme.example"}]
            }
          }
        },
        "webhookTasks": false,
        "browserCookieImport": false,
        "telemetry": false,
        "clients": ["desktop"],
        "updates": {"mode": "auto", "allowNightly": false}
      }

  The names are upstream's, so one policy file can serve both. A limit is added here only
  once everything it covers follows it: a policy naming any other stops the MC's start.
  `HalC2.ManagedPolicy.Providers` lays `maxRuntimeMode` and `providers` over the user's
  provider settings.
  """

  alias HalC2.ManagedPolicy
  alias HalC2.ManagedPolicy.Providers

  # From the least an agent may do unasked to the most.
  @modes ~w(approval-required auto-accept-edits auto full-access)
  @mode_names %{
    "approval-required" => "Supervised",
    "auto-accept-edits" => "Auto-accept edits",
    "auto" => "Auto",
    "full-access" => "Full access"
  }

  # What a policy turns off with `false`, as a refusal names it.
  @switches %{
    "browserCookieImport" => "importing browser cookies",
    "telemetry" => "exporting traces",
    "webhookTasks" => "webhook tasks"
  }

  # `desktop` stands for every client on the MC's machine, the terminal one too. HAL-C2 has
  # none in a browser, so `local-browser` lets in no other.
  @clients ~w(desktop local-browser remote)
  @update_modes ~w(auto off)

  @doc "`limits` as a policy holds them, or why this version cannot enforce them."
  @spec parse(term) :: {:ok, map} | {:error, String.t()}
  def parse(%{} = limits) do
    mode = Map.get(limits, "maxRuntimeMode", "full-access")

    with :ok <-
           ManagedPolicy.known(
             limits,
             ~w(maxRuntimeMode providers clients updates) ++ switches(),
             "limits"
           ),
         :ok <-
           ManagedPolicy.expect(
             mode in @modes,
             "limits.maxRuntimeMode must be one of #{Enum.join(@modes, ", ")}"
           ),
         :ok <- Enum.find_value(switches(), :ok, &unless_boolean(limits, &1)),
         :ok <- clients(Map.get(limits, "clients", @clients)),
         :ok <- updates(Map.get(limits, "updates", %{"mode" => "auto"})),
         {:ok, providers} <- Providers.parse(Map.get(limits, "providers", %{})) do
      # No limits at all are told from some: nothing is laid over the settings then.
      {:ok, if(providers == %{}, do: Map.delete(limits, "providers"), else: limits)}
    end
  end

  def parse(_limits), do: {:error, "limits must be an object"}

  defp switches, do: Enum.sort(Map.keys(@switches))

  defp unless_boolean(limits, switch) do
    if not is_boolean(Map.get(limits, switch, true)),
      do: {:error, "limits.#{switch} must be true or false"}
  end

  # The MC cannot tell the desktop app from another program of the same user.
  defp clients(clients) do
    with :ok <-
           ManagedPolicy.expect(
             is_list(clients) and clients -- @clients == [],
             "limits.clients must be a list of #{Enum.join(@clients, ", ")}"
           ),
         do:
           ManagedPolicy.expect(
             "desktop" in clients,
             "limits.clients must have desktop, as this version cannot keep out the clients on this machine"
           )
  end

  defp updates(%{} = updates) do
    with :ok <- ManagedPolicy.known(updates, ~w(mode allowNightly), "limits.updates"),
         :ok <-
           ManagedPolicy.expect(
             updates["mode"] in @update_modes,
             "limits.updates.mode must be one of #{Enum.join(@update_modes, ", ")}"
           ),
         do:
           ManagedPolicy.expect(
             is_boolean(Map.get(updates, "allowNightly", true)),
             "limits.updates.allowNightly must be true or false"
           )
  end

  defp updates(_updates), do: {:error, "limits.updates must be an object"}

  @doc "The limits the MC started with; an MC updated in place under an older policy has none."
  @spec current() :: map
  def current, do: Map.get(ManagedPolicy.current() || %{}, :limits, %{})

  @doc "The broadest permission mode a turn may run with, or nil without a cap."
  @spec max_mode(map) :: String.t() | nil
  def max_mode(limits \\ current()), do: limits["maxRuntimeMode"]

  @doc "Permission mode `mode`, or the cap where `mode` is broader. No mode is full access."
  @spec clamp(String.t() | nil, map) :: String.t() | nil
  def clamp(mode, limits \\ current()),
    do: if(above?(mode, max_mode(limits)), do: max_mode(limits), else: mode)

  @doc """
  Why nothing may start in permission mode `mode`, or nil. It names the organization and
  the mode it allows, for a client to show as it is.
  """
  @spec mode_refusal(String.t() | nil) :: String.t() | nil
  def mode_refusal(mode) do
    cap = max_mode()

    if above?(mode, cap),
      do: "#{ManagedPolicy.current().organization} limits threads to #{@mode_names[cap]}."
  end

  @doc "`mode_refusal/1` for a turn of a thread, which can go on once its mode is lowered."
  @spec turn_refusal(String.t() | nil) :: String.t() | nil
  def turn_refusal(mode) do
    if refusal = mode_refusal(mode), do: refusal <> " Switch this thread's mode to continue."
  end

  @doc "Whether permission mode `mode` grants more than `cap`; without a cap none does."
  @spec above?(String.t() | nil, String.t() | nil) :: boolean
  def above?(_mode, nil), do: false
  def above?(mode, cap), do: rank(mode) > rank(cap)

  # A mode this version does not know may allow anything.
  defp rank(mode), do: Enum.find_index(@modes, &(&1 == mode)) || length(@modes) - 1

  @doc """
  Why what `switch` names may not be done (`"webhookTasks"`, `"browserCookieImport"` or
  `"telemetry"`), for a client to show as it is, or nil where the policy leaves it on.
  """
  @spec switched_off(String.t()) :: String.t() | nil
  def switched_off(switch) when is_map_key(@switches, switch) do
    if current()[switch] == false,
      do: "#{ManagedPolicy.current().organization}'s policy does not allow #{@switches[switch]}."
  end

  @doc """
  Why no client but those on the MC's own machine may connect, or nil where `policy`, the
  one the MC started with unless given, lets others.
  """
  @spec remote_refusal(ManagedPolicy.t() | nil) :: String.t() | nil
  def remote_refusal(policy \\ ManagedPolicy.current()) do
    clients = Map.get(policy || %{}, :limits, %{})["clients"]

    if clients != nil and "remote" not in clients,
      do: "#{policy.organization}'s policy does not allow connecting from other devices."
  end

  @doc """
  Why HAL-C2 may not update to version `target`, or nil. Without a target, why it may not
  update at all.
  """
  @spec update_refusal(String.t() | nil) :: String.t() | nil
  def update_refusal(target \\ nil) do
    updates = current()["updates"] || %{}
    managed = fn -> "#{ManagedPolicy.current().organization} manages HAL-C2 updates." end

    cond do
      updates["mode"] == "off" -> managed.()
      updates["allowNightly"] != false or not nightly?(target) -> nil
      true -> managed.() <> " Only stable releases can be installed."
    end
  end

  # `1.4.0-nightly.20260101.3`, as the desktop's `channel_of` tells them.
  defp nightly?(target), do: is_binary(target) and target =~ "-nightly"

  @doc "What clients are told of the limits, or nil where the policy sets none."
  @spec summary(map) :: map | nil
  def summary(limits) do
    told =
      limits
      |> Map.take(~w(maxRuntimeMode clients updates) ++ switches())
      |> Map.merge(Providers.summary(limits))

    if told != %{}, do: told
  end
end
