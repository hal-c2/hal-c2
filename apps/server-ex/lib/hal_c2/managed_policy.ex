defmodule HalC2.ManagedPolicy do
  @moduledoc """
  The policy an organization's administrator put on this machine: defaults and locks for
  the MC's settings. It is read once, when the MC starts (`load/0`), and one this version
  cannot enforce, down to a single key it does not know, stops the start.

  It comes from one of two places: a file only an administrator can write (`path/1`), or
  the system's own store for managed settings (`HalC2.ManagedPolicy.Native`). Neither can
  be pointed elsewhere by an environment variable or a setting, which would let anyone who
  runs the MC leave the policy behind. Only a build with `:managed_policy_seam` (the
  tests') takes them from the app environment.

      {
        "schemaVersion": 1,
        "organization": "Acme",
        "supportUrl": "https://help.acme.example",
        "settings": {"defaultRuntimeMode": {"value": "approval-required", "locked": true}},
        "limits": {"maxRuntimeMode": "auto-accept-edits"}
      }

  `HalC2.Settings` lays the policy over the user's document as it publishes it
  (`overlay/1`) and takes it out of what is written back (`written/2`), so settings.json
  only ever holds the user's own choices. `HalC2.ManagedPolicy.Limits` holds what the MC
  may do whatever the settings say.
  """

  alias HalC2.ManagedPolicy.Limits
  alias HalC2.ManagedPolicy.Providers

  @max_bytes 1_000_000

  # The settings a policy may set, by the values each takes: those the MC itself acts on,
  # so that a lock holds whichever client asks. One that only clients read, or that the MC
  # does not follow yet, must not be added: the policy would be accepted and not enforced.
  @settings %{
    "agentSandbox" => {:one_of, ~w(off os microvm)},
    "autoResumeLimitedThreads" => :boolean,
    "continueThreadsAfterServerUpdate" => :boolean,
    "defaultAutoPull" => :boolean,
    "defaultRuntimeMode" => {:one_of, ~w(approval-required auto-accept-edits auto full-access)},
    "enableAgentBrowserAccess" => :boolean,
    "enableProviderUpdateChecks" => :boolean,
    "keepAwakeWhileAgentsWork" => :boolean,
    "nativeSubagents" => {:one_of, ~w(provider hal-c2)},
    "pullRequestWakesEnabled" => :boolean,
    "responseStreamingMode" => {:one_of, ~w(turn paragraph)},
    "sidebarAutoSettleAfterDays" => {:days, 1, 90},
    "sidebarAutoSettleKeepPullRequests" => :boolean,
    "sidebarAutoSettleOnMerge" => :boolean,
    "snoozeLimitedThreads" => :boolean,
    "threadTitleInstructions" => :text,
    "worktreeSubmodules" => {:one_of, ~w(recursive top-level none)}
  }

  @mode "defaultRuntimeMode"

  # `limits` is missing from a policy loaded by a release that had none.
  @type t :: %{
          required(:organization) => String.t(),
          required(:support_url) => String.t() | nil,
          required(:source) => String.t(),
          required(:defaults) => map,
          required(:locked) => map,
          optional(:limits) => map
        }

  if Application.compile_env(:hal_c2, :managed_policy_seam, false) do
    # No path set is no file: a test never reads this machine's.
    defp policy_file do
      case Application.get_env(:hal_c2, :managed_policy_path) do
        nil -> {:ok, nil}
        path -> read_file(path)
      end
    end

    defp owner, do: Application.get_env(:hal_c2, :managed_policy_owner, 0)
    defp native, do: Application.get_env(:hal_c2, :managed_policy_native, :none)
  else
    defp policy_file, do: read_file(path(:os.type()))
    defp owner, do: 0
    defp native, do: HalC2.ManagedPolicy.Native.read(:os.type())
  end

  @doc "Where the policy file is on a system."
  @spec path(:os.type() | {:unix | :win32, atom}) :: String.t()
  def path({:unix, :darwin}), do: "/Library/Application Support/HAL-C2/policy.json"
  # Written out: `%ProgramFiles%` is the environment of whoever starts the MC.
  def path({:win32, _}), do: "C:/Program Files/HAL-C2/policy.json"
  def path(_os), do: "/etc/hal-c2/policy.json"

  @doc """
  Reads the machine's policy, for `current/0` to give until the next start. `{:error,
  message}` says what is wrong with one that cannot be enforced, and the MC must not start.
  """
  @spec load() :: :ok | {:error, String.t()}
  def load do
    with {:ok, policy} <- read() do
      if policy,
        do: HalC2.PersistentTerm.put(__MODULE__, policy),
        else: :persistent_term.erase(__MODULE__)

      :ok
    end
  end

  @doc """
  The machine's policy as it is now, nil without one, or why it cannot be enforced: for a
  command that runs beside the MC, where `current/0` has none.
  """
  @spec read() :: {:ok, t | nil} | {:error, String.t()}
  def read do
    with {:ok, file} <- policy_file(),
         {:ok, native} <- read_native(native()),
         {:ok, found} <- only_one(file, native),
         {:ok, policy} <- parse(found) do
      {:ok, policy}
    else
      {:error, source, reason} ->
        {:error,
         "HAL-C2 cannot use the managed policy at #{source}: #{reason}. " <>
           "The MC will not start until an administrator fixes it."}
    end
  end

  @doc """
  The policy the MC started with, or nil. An MC updated in place from a release without
  policies has none until its next start.
  """
  @spec current() :: t | nil
  def current, do: :persistent_term.get(__MODULE__, nil)

  @doc "What clients are told of the policy: who set it, what it locks and what it limits."
  @spec summary() :: map | nil
  def summary do
    with %{} = policy <- current() do
      summary = %{
        "organization" => policy.organization,
        "lockedSettings" => policy.locked |> Map.keys() |> Enum.sort()
      }

      for {key, value} <- [
            {"supportUrl", policy.support_url},
            {"limits", Limits.summary(Limits.current())}
          ],
          value != nil,
          into: summary,
          do: {key, value}
    end
  end

  @doc """
  `settings`, the user's document, as the policy has it: a default where the user has not
  chosen, and a locked value whatever the user or a project chose. A project's entry stays
  in `projectSettingsOverrides` even when a locked setting was all it held. Under a cap on
  the permission mode, the modes new threads start with are at most the cap.
  """
  @spec overlay(map) :: map
  def overlay(settings) do
    case current() do
      nil ->
        settings

      %{defaults: defaults, locked: locked} ->
        defaults
        |> Map.merge(settings)
        |> Map.merge(locked)
        |> each_override(&Map.drop(&1, Map.keys(locked)))
        |> within(Limits.current())
    end
  end

  defp within(settings, limits) when limits == %{}, do: settings

  defp within(settings, limits) do
    capped = &Map.replace_lazy(&1, @mode, fn mode -> Limits.clamp(mode, limits) end)

    # Unset, new threads would start with full access.
    settings =
      if Limits.max_mode(limits),
        do: Map.put_new(settings, @mode, "full-access"),
        else: settings

    settings |> capped.() |> each_override(capped) |> Providers.overlay(limits)
  end

  @doc """
  The user's document to keep for `settings`, a whole document written by someone who read
  the policy over `stored`, the user's own. What the policy put there goes, and what it
  hid comes back. `{:error, error}`, a `ServerSettingsError`, when it changes a locked
  setting or goes past a limit. One that leaves a locked setting out changes nothing: an older client drops the
  keys it does not know.
  """
  @spec written(map, map) :: {:ok, map} | {:error, map}
  def written(settings, stored) do
    case current() do
      nil ->
        {:ok, settings}

      policy ->
        with :ok <- unlocked(settings, policy),
             :ok <- overrides_unlocked(settings, policy) do
          unchosen =
            for {key, value} <- policy.defaults,
                settings[key] == value and not Map.has_key?(stored, key),
                do: key

          locked = Map.keys(policy.locked)

          settings
          |> Map.drop(locked ++ unchosen)
          |> Map.merge(Map.take(stored, locked))
          |> with_hidden_overrides(stored, locked)
          |> within_limits(stored, policy, Limits.current())
        end
    end
  end

  defp within_limits(settings, _stored, _policy, limits) when limits == %{}, do: {:ok, settings}

  defp within_limits(settings, stored, policy, limits) do
    shown = overlay(stored)
    overrides = &map(map(&1["projectSettingsOverrides"])[&2])

    settings = keep_mode(settings, stored, shown)

    settings =
      each_override_by(settings, &keep_mode(&2, overrides.(stored, &1), overrides.(shown, &1)))

    # A mode that was there before the cap is the user's own to keep.
    broader? = fn entry, own ->
      Map.has_key?(entry, @mode) and entry[@mode] != own[@mode] and
        Limits.above?(entry[@mode], Limits.max_mode(limits))
    end

    broader =
      broader?.(settings, stored) or
        Enum.any?(map(settings["projectSettingsOverrides"]), fn {project, entry} ->
          broader?.(map(entry), overrides.(stored, project))
        end)

    if broader do
      {:error, %{refusal(policy, @mode) | "message" => Limits.mode_refusal("full-access")}}
    else
      with {:error, path, message} <- Providers.written(settings, stored, limits) do
        refusal = refusal(policy, path)
        {:error, if(message, do: %{refusal | "message" => message}, else: refusal)}
      end
    end
  end

  # The capped mode sent back as it was read is not a choice.
  defp keep_mode(entry, own, shown) do
    cond do
      not Map.has_key?(entry, @mode) or entry[@mode] != shown[@mode] -> entry
      Map.has_key?(own, @mode) -> Map.put(entry, @mode, own[@mode])
      true -> Map.delete(entry, @mode)
    end
  end

  defp unlocked(settings, policy) do
    case Enum.find(policy.locked, fn {key, value} -> Map.get(settings, key, value) != value end) do
      nil -> :ok
      {key, _} -> {:error, refusal(policy, key)}
    end
  end

  # What was read holds no override of a locked setting, so any is one being made.
  defp overrides_unlocked(settings, policy) do
    overridden =
      for {_project, %{} = entry} <- map(settings["projectSettingsOverrides"]),
          key <- Map.keys(entry),
          Map.has_key?(policy.locked, key),
          do: key

    case Enum.sort(overridden) do
      [] -> :ok
      [key | _] -> {:error, refusal(policy, key)}
    end
  end

  defp refusal(policy, key) do
    %{
      "_tag" => "ServerSettingsError",
      "settingsPath" => policy.source,
      "operation" => "write-managed-setting",
      "managedSetting" => key,
      "managedBy" => policy.organization,
      "message" => "#{key} is managed by #{policy.organization} and cannot be changed."
    }
  end

  # The client was not shown these, so it cannot have meant to remove them, even where it
  # left out a project whose entry it saw empty.
  defp with_hidden_overrides(settings, stored, locked) do
    hidden =
      for {project, %{} = entry} <- map(stored["projectSettingsOverrides"]),
          kept = Map.take(entry, locked),
          kept != %{},
          into: %{},
          do: {project, kept}

    if hidden == %{} do
      settings
    else
      overrides = map(settings["projectSettingsOverrides"])
      merged = Map.merge(overrides, hidden, fn _, entry, kept -> Map.merge(map(entry), kept) end)
      Map.put(settings, "projectSettingsOverrides", merged)
    end
  end

  defp each_override(settings, fun),
    do: each_override_by(settings, fn _, entry -> fun.(entry) end)

  defp each_override_by(%{"projectSettingsOverrides" => %{} = overrides} = settings, fun) do
    overrides =
      Map.new(overrides, fn
        {project, %{} = entry} -> {project, fun.(project, entry)}
        other -> other
      end)

    Map.put(settings, "projectSettingsOverrides", overrides)
  end

  defp each_override_by(settings, _fun), do: settings

  defp map(%{} = map), do: map
  defp map(_other), do: %{}

  # --- where it is read from --------------------------------------------------------------

  defp read_file(path) do
    stat = File.stat(path)

    with {:ok, _} <- stat,
         :ok <- administrators(path, stat, "the file"),
         folder = Path.dirname(path),
         :ok <- administrators(folder, File.stat(folder), "its folder"),
         {:ok, text} <- HalC2.Paths.read_regular(path, @max_bytes, stat) do
      {:ok, {path, text}}
    else
      {:error, :enoent} -> {:ok, nil}
      {:error, :too_big} -> {:error, path, "it is larger than #{@max_bytes} bytes"}
      {:error, :not_regular} -> {:error, path, "it is not a file"}
      {:error, reason} when is_atom(reason) -> {:error, path, "#{:file.format_error(reason)}"}
      {:error, reason} -> {:error, path, reason}
    end
  end

  # A policy others can write, or put another in the place of, is no policy. Windows keeps
  # its folder for administrators by other means than an owner and a mode.
  defp administrators(path, {:ok, stat}, what) do
    cond do
      match?({:win32, _}, :os.type()) ->
        :ok

      stat.uid != owner() ->
        {:error, "#{what} must belong to root (chown root #{path})"}

      Bitwise.band(stat.mode, 0o022) != 0 ->
        {:error, "users other than root can write to #{what} (chmod go-w #{path})"}

      true ->
        :ok
    end
  end

  defp administrators(_path, {:error, reason}, _what), do: {:error, reason}

  defp read_native(:none), do: {:ok, nil}
  defp read_native({:ok, source, text}), do: {:ok, {source, text}}
  defp read_native({:error, source, reason}), do: {:error, source, reason}

  defp only_one({path, _}, {source, _}),
    do: {:error, source, "there is also a policy file at #{path}, and only one of them may be"}

  defp only_one(file, native), do: {:ok, file || native}

  # --- what it may say -------------------------------------------------------------------

  defp parse(nil), do: {:ok, nil}

  defp parse({source, text}) do
    with {:ok, document} <- decode(text),
         :ok <-
           known(document, ~w(schemaVersion organization supportUrl settings limits), "a policy"),
         :ok <- expect(document["schemaVersion"] == 1, "schemaVersion must be 1"),
         :ok <- expect(text?(document["organization"]), "organization must be a name"),
         :ok <-
           expect(
             not Map.has_key?(document, "supportUrl") or text?(document["supportUrl"]),
             "supportUrl must be an address"
           ),
         {:ok, settings} <- settings(Map.get(document, "settings", %{})),
         {:ok, limits} <- Limits.parse(Map.get(document, "limits", %{})),
         :ok <-
           expect(
             not is_map_key(settings, @mode) or
               not Limits.above?(settings[@mode]["value"], Limits.max_mode(limits)),
             "settings.defaultRuntimeMode is above limits.maxRuntimeMode"
           ) do
      {locked, defaults} = Enum.split_with(settings, fn {_, entry} -> entry["locked"] end)

      values = fn entries ->
        Map.new(entries, fn {key, entry} -> {key, kept(entry["value"])} end)
      end

      {:ok,
       %{
         organization: String.trim(document["organization"]),
         support_url: document["supportUrl"] && String.trim(document["supportUrl"]),
         source: source,
         defaults: values.(defaults),
         locked: values.(locked),
         limits: limits
       }}
    else
      {:error, reason} -> {:error, source, reason}
    end
  end

  defp decode(text) do
    case HalC2.TextJSON.decode_file(text) do
      {:ok, %{} = document} -> {:ok, document}
      {:ok, _} -> {:error, "it must be a JSON object"}
      {:error, {:invalid_byte, at, _}} -> {:error, "it is not valid JSON (at byte #{at})"}
      {:error, _} -> {:error, "it is not valid JSON"}
    end
  end

  defp settings(%{} = settings) do
    settings
    |> Enum.sort()
    |> Enum.find_value({:ok, settings}, fn {key, entry} ->
      with :ok <- setting(key, entry), do: nil
    end)
  end

  defp settings(_), do: {:error, "settings must be an object"}

  defp setting(key, entry) when is_map_key(@settings, key) do
    type = @settings[key]

    with :ok <- expect(is_map(entry), "settings.#{key} must be an object"),
         :ok <- known(entry, ~w(value locked), "settings.#{key}"),
         :ok <-
           expect(is_boolean(entry["locked"]), "settings.#{key}.locked must be true or false") do
      expect(
        Map.has_key?(entry, "value") and valid?(type, entry["value"]),
        "settings.#{key}.value must be #{wanted(type)}"
      )
    end
  end

  defp setting(key, _entry),
    do: {:error, "settings.#{key} is not a setting this version of HAL-C2 can manage"}

  @doc false
  def known(map, keys, where) do
    case Enum.sort(Map.keys(map) -- keys) do
      [] -> :ok
      [key | _] -> {:error, "#{key} is not a key this version of HAL-C2 knows in #{where}"}
    end
  end

  @doc false
  def expect(true, _reason), do: :ok
  def expect(false, reason), do: {:error, reason}

  # Clients trim the texts of the settings, and one that wrote a locked text back trimmed
  # would be refused every save.
  defp kept(value) when is_binary(value), do: String.trim(value)
  defp kept(value), do: value

  @doc false
  def text?(value), do: is_binary(value) and String.trim(value) != ""

  defp valid?(:boolean, value), do: is_boolean(value)
  defp valid?(:text, value), do: is_binary(value)
  defp valid?({:one_of, values}, value), do: value in values
  defp valid?({:days, _, _}, nil), do: true
  defp valid?({:days, min, max}, value), do: is_number(value) and value >= min and value <= max

  defp wanted(:boolean), do: "true or false"
  defp wanted(:text), do: "a text"
  defp wanted({:one_of, values}), do: "one of #{Enum.join(values, ", ")}"
  defp wanted({:days, min, max}), do: "a number of days from #{min} to #{max}, or null"
end
