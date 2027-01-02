defmodule HalC2.Codex.Provider do
  @moduledoc """
  The Codex entry in this MC's `ServerConfig.providers`, which is what lets a
  client's composer send to Codex here.

  The entry appears when the `codex` command is on the MC's PATH. Its model list
  comes from `codex app-server`'s `model/list`, read once in the background at boot
  (`load/0`); until then a single default model is offered.
  """

  alias HalC2.JsonRpc.Connection

  @key {__MODULE__, :models}
  @checked_with {__MODULE__, :checked_with}
  @status {__MODULE__, :status}
  @default_models [%{"slug" => "gpt-5.5", "name" => "GPT-5.5", "isDefault" => true}]

  @doc """
  The entries of every Codex instance: the built-in `codex` and each instance the
  settings add for the `codex` driver, which runs its own `binaryPath`.
  """
  @spec entries() :: [map]
  def entries do
    for id <- ["codex" | HalC2.Settings.instances_of("codex")], entry = entry(id), do: entry
  end

  @doc """
  The entry of Codex instance `id`, or nil when Codex is not installed on this MC.
  An instance whose `binaryPath` names nothing is listed as not installed, so the
  user sees why it cannot run and can correct the path.
  """
  @spec entry(String.t()) :: map | nil
  def entry(id \\ "codex") do
    enabled = HalC2.Settings.instance_enabled?(id, "codex")
    # Off on this MC but on for some project, it is checked as an enabled one is, so
    # that project's turns can run on it.
    checked? = enabled or HalC2.Settings.provider_on_in_a_project?(id)

    with true <- checked? || off_entry(id),
         [executable | _] <- command(id),
         path when is_binary(path) <- HalC2.Executable.find(executable) do
      path = HalC2.ProviderCli.target(id, path)
      version = version(path)

      %{
        "instanceId" => id,
        "driver" => "codex",
        # Turned off in settings (`providers.codex.enabled`), it stays listed so it can be
        # turned back on; clients leave it out of the model picker.
        "enabled" => enabled,
        "installed" => true,
        "version" => version,
        "versionAdvisory" => HalC2.ProviderUpdates.advisory("codex", path, version, id),
        "status" => "ready",
        "availability" => "available",
        "auth" => %{"status" => "authenticated"},
        "checkedAt" => HalC2.Orchestration.Entities.now(),
        "models" => shown_models(id, version),
        "slashCommands" => slash_commands(),
        "skills" => [],
        "workspaceSnapshots" =>
          {__MODULE__, id, :workspaces}
          |> :persistent_term.get(%{})
          |> Map.values()
      }
      |> with_update_required()
      |> with_health(id)
    else
      %{} = off -> off
      _ -> not_installed_or_checked(id, enabled)
    end
    |> with_continuation(id)
  end

  # Turned off here and in every project: its binary is not looked for, so neither a
  # version nor an update is known (upstream #16772). It stays listed, with the models
  # it had, so it can be turned back on.
  defp off_entry(id) do
    %{
      "instanceId" => id,
      "driver" => "codex",
      "enabled" => false,
      "installed" => true,
      "version" => nil,
      "status" => "disabled",
      "availability" => "available",
      "message" => "Codex is disabled in HAL-C2 settings.",
      "auth" => %{"status" => "unknown"},
      "checkedAt" => HalC2.Orchestration.Entities.now(),
      "models" => shown_models(id, "unknown"),
      "slashCommands" => [],
      "skills" => []
    }
  end

  defp shown_models(id, version),
    do: id |> eligible_models(version) |> Enum.map(&model_entry/1) |> with_manifest()

  # The models instance `id` offers, in lists and to its turns. Until a check of this
  # session has read them, they are those the last one that passed read, unless another
  # version of the CLI did.
  defp eligible_models(id, version) do
    with nil <- listed_models(id),
         %{"version" => last, "models" => [_ | _] = models} <- HalC2.Codex.LastCheck.read(id),
         true <- same_cli?(version, last) do
      entry_models(id, models)
    else
      _ -> entry_models(id)
    end
  end

  defp same_cli?(version, last), do: version == last or version == "unknown"

  # Codex lists only the models its own build knows. The manifest names those a newer
  # one brings (upstream `codexUpdateRequiredModels`).
  defp with_update_required(entry) do
    listed = Enum.map(entry["models"], &family(&1["slug"]))

    case HalC2.ModelManifest.update_required("codex", "codex", entry["version"])
         |> Enum.reject(&(family(&1["slug"]) in listed)) do
      [] -> entry
      models -> Map.put(entry, "updateRequiredModels", models)
    end
  end

  # What the last check (`load/0`) found, in the entry's own terms: a Codex nobody
  # has checked this session is listed as the check it passed before the MC restarted
  # left it, or warns rather than claims ready, and one that failed its
  # check says why (`checkCodexProviderStatus`).
  defp with_health(entry, id) do
    case check(id) do
      nil ->
        unchecked(entry, HalC2.Codex.LastCheck.read(id))

      :ok ->
        entry

      # Signed in and usable, but its model list did not arrive: the entry
      # warns and keeps offering the last list it read.
      %{"warning" => message} ->
        Map.merge(entry, %{"status" => "warning", "message" => message})

      %{"message" => message, "installed" => _installed} ->
        # This branch is only reached with an executable on the path, so Codex
        # is installed here even when its check could not start it: its version
        # (and with it any compatibility advisory and update offer) still reads.
        Map.merge(entry, %{
          "status" => "error",
          "availability" => "unavailable",
          "message" => message
        })
    end
  end

  # A CLI of another version than the one checked is not the one that passed.
  defp unchecked(%{"version" => version} = entry, last) do
    if last != nil and same_cli?(version, last["version"]),
      do:
        Map.merge(entry, %{
          "version" => last["version"] || version,
          "checkedAt" => last["checkedAt"],
          "message" =>
            "Codex was ready when it was last checked. It has not been checked in this session yet."
        }),
      else:
        Map.merge(entry, %{
          "status" => "warning",
          "message" => "Codex provider status has not been checked in this session yet."
        })
  end

  # No executable a path names: not installed — unless a check already ran and
  # could not start it, which is the answer that check gave.
  defp not_installed_or_checked(id, enabled) do
    case check(id) do
      %{"message" => message, "installed" => installed} ->
        %{
          "instanceId" => id,
          "driver" => "codex",
          "enabled" => enabled,
          "installed" => installed,
          "version" => nil,
          "status" => "error",
          "availability" => "unavailable",
          "message" => message,
          "auth" => %{"status" => "unknown"},
          "checkedAt" => HalC2.Orchestration.Entities.now(),
          "models" => [],
          "slashCommands" => [],
          "skills" => []
        }

      _ ->
        HalC2.Settings.not_installed_entry(id, "codex", "Codex")
    end
  end

  # Instances on one Codex home share a continuation group (`codexContinuationIdentity`):
  # a thread can move between those accounts, and only between those.
  defp with_continuation(nil, _id), do: nil

  defp with_continuation(entry, id) do
    home = HalC2.Codex.Home.shared(id) || Path.join(HalC2.Paths.user_home(), ".codex")
    Map.put(entry, "continuation", %{"groupKey" => "codex:home:#{home}"})
  end

  defp check(id), do: :persistent_term.get(@status, %{})[id]

  @doc """
  What the checks of every Codex instance last found: their results and model
  lists. Two reads differ exactly when a check changed what clients are shown.
  """
  def checked do
    ids = ["codex" | HalC2.Settings.instances_of("codex")]
    {:persistent_term.get(@status, %{}), Map.new(ids, &{&1, listed_models(&1)})}
  end

  @doc """
  What instance `id`'s last check found, without starting a new one: `:ok`,
  `:failed`, or `:pending` when no check has finished this session. Text
  generation reads it so a writer that failed its check is not asked to write.
  """
  def check_state(id) do
    case check(id) do
      nil -> :pending
      :ok -> :ok
      # A check that only warned (a slow model list) still found a usable Codex.
      %{"warning" => _} -> :ok
      %{} -> :failed
    end
  end

  @doc "Whether instance `id`'s last check read its models, not only its sign-in."
  @spec models_read?(String.t()) :: boolean
  def models_read?(id), do: check(id) == :ok

  @doc """
  Records what a check of instance `id` found (`:ok`, a failure map as
  `probe/2` writes, or `nil` for no finished check), as the probe does.
  """
  def record_check(id, nil) do
    locked(fn ->
      :persistent_term.erase({__MODULE__, id, :held})
      HalC2.PersistentTerm.put(@status, Map.delete(:persistent_term.get(@status, %{}), id))
      :ok
    end)
  end

  def record_check(id, value), do: locked(fn -> put_check(id, value) end)

  # What the checks found is held for all instances together, so one check at a time
  # writes it. Under `locked/1`.
  defp put_check(id, value) do
    :persistent_term.erase({__MODULE__, id, :held})
    if match?(%{"message" => _}, value), do: HalC2.Codex.LastCheck.forget(id)
    HalC2.PersistentTerm.put(@status, Map.put(:persistent_term.get(@status, %{}), id, value))
    :ok
  end

  defp locked(fun), do: :global.trans({{__MODULE__, :checks}, self()}, fun, [node()])

  # A check that starts, by what tells it from the others of its instance and the settings
  # it runs with. Settings that change under it leave the instance outdated.
  defp start_check(id) do
    check = %{
      ref: make_ref(),
      started_with: runs_with(id),
      ran_with: HalC2.Codex.LastCheck.runs_with(id)
    }

    locked(fn ->
      checked_with = :persistent_term.get(@checked_with, %{})
      HalC2.PersistentTerm.put(@checked_with, Map.put(checked_with, id, check.started_with))
      HalC2.PersistentTerm.put({__MODULE__, id, :check}, check.ref)
    end)

    check
  end

  # Records what `check` found with `record`, unless it says nothing of what the instance
  # is now: a later check has started, or its settings changed or were removed.
  defp finish_check(id, check, record) do
    locked(fn ->
      if :persistent_term.get({__MODULE__, id, :check}, nil) == check.ref and
           HalC2.Settings.known_instance?(id, "codex") and
           runs_with(id) == check.started_with,
         do: record.(),
         else: :superseded
    end)
  end

  @doc """
  Checks every Codex instance against its `codex app-server` and reads the model
  list; run once at boot and on a refresh. A missing binary stops the connection
  in `init`, which would take the linked caller with it, so the check runs in its
  own process. What it finds is what `entry/1` reports until the next check.
  """
  def load do
    load(["codex" | HalC2.Settings.instances_of("codex")])

    # No notify here: a refresh probes every agent and tells clients once they
    # are all read (`HalC2.Environment.probe/2`), and a list told mid-refresh
    # would show an agent being re-read with no models yet. The boot check
    # tells clients itself (`boot/0`).
  end

  @doc """
  Probes one Codex instance or a list of Codex instances (`model/list` + status). One
  turned off here and in every project is not started, and is checked as soon as it is
  turned on (`outdated/0`).
  """
  @spec load(String.t() | [String.t()]) :: :ok
  def load(id) when is_binary(id), do: load([id])

  def load(ids) when is_list(ids) do
    _ = check_on(ids, false)
    :ok
  end

  @doc """
  The periodic check of `ids` (`HalC2.ModelRefresh`): `load/1`, but one failure does not
  make a ready Codex unavailable. It is held back and its id returned, to be checked
  again soon: a second failure is recorded, unless a check of any kind recorded something
  in between.
  """
  @spec periodic_check([String.t()]) :: [String.t()]
  def periodic_check(ids), do: check_on(ids, true)

  defp check_on(ids, hold?) do
    {on, off} = Enum.split_with(ids, &on?/1)

    if off != [] do
      locked(fn ->
        checked_with = :persistent_term.get(@checked_with, %{})
        HalC2.PersistentTerm.put(@checked_with, Map.drop(checked_with, off))
      end)
    end

    if on == [], do: [], else: check_apart(on, hold?)
  end

  defp on?(id) do
    HalC2.Settings.instance_enabled?(id, "codex") or
      HalC2.Settings.provider_on_in_a_project?(id)
  end

  # Probes `ids` in a process of their own and answers those whose failure it held back.
  defp check_apart(ids, hold?) do
    check = fn -> for id <- ids, probe(id, hold?) == :held, do: id end
    # The answer comes with the process's end, however it ends, under a tag of its own.
    tag = make_ref()
    :erlang.spawn_opt(fn -> exit({:shutdown, {:held, check.()}}) end, monitor: [tag: tag])
    HalC2.Pump.run(__MODULE__, {:check, tag})
  end

  # The wait for a check's process, run by `HalC2.Pump`.
  @doc false
  def step({:check, tag} = state, :start), do: {:receive, %{tag => true}, :infinity, state}

  def step({:check, _}, {:message, {_, _, :process, _, {:shutdown, {:held, ids}}}}),
    do: {:done, ids}

  def step({:check, _}, {:message, _died}), do: {:done, []}

  @doc """
  The Codex instances, on here or in some project, whose last check ran with other
  settings than they have now, or that no check has reached: what `entry/1` says of them
  is not about what they would run (`HalC2.ModelRefresh` checks them once settings are
  applied).
  """
  @spec outdated() :: [String.t()]
  def outdated do
    for id <- ["codex" | HalC2.Settings.instances_of("codex")],
        on?(id),
        :persistent_term.get(@checked_with, %{})[id] != runs_with(id),
        do: id
  end

  # A digest, as the variables hold the instance's keys.
  defp runs_with(id) do
    variables = Enum.sort(HalC2.Settings.instance_env(id))
    :erlang.phash2({HalC2.Codex.LastCheck.runs_with(id), variables})
  end

  @doc false
  def installed?(id \\ "codex") do
    case command(id) do
      [executable | _] -> HalC2.Executable.find(executable) != nil
      _ -> false
    end
  end

  @doc """
  The boot check, run once as the MC starts: a client that connected while
  the MC booted still holds the unchecked entry, so what the check found is
  told again — there is no refresh to tell it for this one.
  """
  def boot do
    HalC2.Codex.LastCheck.forget_others(["codex" | HalC2.Settings.instances_of("codex")])
    load()
    HalC2.Settings.notify_providers()
  end

  # The whole check, from starting the app-server to its last answer, has twice the
  # budget other providers' checks get: it starts a server and reads the account,
  # models and config (pingdotgg/t3code#15945). `:codex_probe_timeout_ms` replaces
  # the budget and `:codex_probe_time_scale` scales it (tests run it shorter), and
  # `HalC2.ProbeTimeout` extends it for a slow machine.
  @check_budget_ms 20_000
  @config_read_ms 3_000
  @catalog_wait_ms 3_000
  @catalog_poll_ms 100

  # `hold?` holds back the first failure of a Codex whose last check passed
  # (`periodic_check/1`): `:held`.
  defp probe(id, hold?), do: probe(id, hold?, start_check(id))

  defp probe(id, hold?, check) do
    # The probe's connection is linked to it: a Codex that dies as it starts must
    # fail this check, not take the probe with it before it records anything.
    Process.flag(:trap_exit, true)
    spawned_at = System.os_time(:millisecond)
    deadline = System.monotonic_time(:millisecond) + check_budget(id)

    env = HalC2.Codex.Home.instance_env(id)
    cmd = command(id)
    started = HalC2.ProviderCli.starting(id, cmd)

    result =
      with [_ | _] <- cmd,
           {:ok, args} <- app_server_args(id),
           {:ok, home} <- HalC2.Codex.Home.env(id),
           {:ok, conn} <-
             start_probe(
               cmd ++ args,
               app_server_env(home ++ env ++ HalC2.Subprocess.Env.probe_vars()),
               started
             ),
           {:ok, %{} = init} <- initialize(conn, remaining(deadline)),
           :ok <- Connection.notify(conn, "initialized", nil) do
        # The account and binary checked out; only the model list can still be
        # slow. That must not throw the successful check away: the entry warns
        # and keeps the last list (`with_health/2`).
        result =
          case list_models(conn, init, spawned_at, deadline) do
            {:ok, models} ->
              config = codex_config(conn, deadline)
              cyber = cyber_access_config(conn, models, config, deadline)

              {:models,
               for(
                 m <- models,
                 do: %{
                   "slug" => m["model"] || m["id"],
                   "name" => m["displayName"] || m["model"] || m["id"],
                   "isDefault" => m["isDefault"] == true,
                   # A model Codex offers an upgrade from is superseded.
                   "isLegacy" => m["upgrade"] not in [nil, ""],
                   "capabilities" =>
                     m
                     |> capabilities(id)
                     |> with_configured_tier(config["service_tier"])
                     |> with_cyber_access(cyber)
                 }
               )}

            :error ->
              {:warning,
               "Codex did not answer its model list in time; showing the last one it gave."}
          end

        Connection.stop(conn)
        result
      else
        {:spawn, _reason} ->
          {:spawn, nil}

        # A process that dies before it answers at all never started, as far as
        # the user can tell: the binary path is where to look.
        {:error, reason} when reason in [:closed, :epipe] ->
          {:spawn, nil}

        # What the spawner says when the program is not there is not Codex speaking.
        {:error,
         %{"message" => "Codex App Server process exited" <> _, "stderr" => "[spawner]" <> _}} ->
          {:spawn, nil}

        # What the process said, unless it is the spawner's own report of a command
        # it could not exec, which only sometimes arrives before the exit is read.
        {:error, %{"message" => "Codex App Server process exited" <> _ = exit, "stderr" => said}}
        when said != "" ->
          if exit =~ "code 125" and said =~ "execvp(): failed",
            do: {:spawn, nil},
            else: {:exited, "#{exit}. It said:\n#{said}"}

        {:error, %{"message" => "Codex App Server process exited" <> _}} ->
          {:spawn, nil}

        {:error, %{"message" => message}} ->
          {:failed, message}

        {:error, reason} ->
          {:failed, HalC2.ProviderEnding.words(reason)}

        {:ok, _other} ->
          {:failed, "invalid response"}

        _ ->
          {:failed, "invalid response"}
      end

    if match?({kind, _} when kind in [:models, :warning], result),
      do: HalC2.ProviderCli.worked(started)

    # Another installed Codex takes the place of one that ended as it started.
    result =
      if match?({kind, _} when kind in [:spawn, :exited], result) and
           HalC2.ProviderCli.failover(started, result) == :next,
         do: :next,
         else: result

    case result do
      :next ->
        probe(id, hold?, check)

      {:models, models} ->
        version = installed_version(id)

        finish_check(id, check, fn ->
          record_models(id, models)
          put_check(id, :ok)
          HalC2.Codex.LastCheck.keep(id, check.ran_with, version, models)
        end)

      {:warning, message} ->
        finish_check(id, check, fn -> put_check(id, %{"warning" => message}) end)

      {:spawn, _} ->
        failed(id, hold?, check, %{"installed" => false, "message" => cannot_start(id)})

      {:exited, message} ->
        failed(id, hold?, check, %{"installed" => true, "message" => message})

      {:failed, message} ->
        failed(id, hold?, check, %{
          "installed" => true,
          "message" => "Codex app-server provider probe failed: #{message}."
        })
    end
  rescue
    # Starting the app-server is where a check can raise (a port that will not
    # open at all): that, too, is a Codex that could not be started.
    _error -> failed(id, hold?, check, %{"installed" => false, "message" => cannot_start(id)})
  catch
    :exit, {:timeout, _} ->
      failed(id, hold?, check, %{
        "installed" => true,
        "message" => "Timed out while checking Codex app-server provider status."
      })

    :exit, _reason ->
      failed(id, hold?, check, %{"installed" => false, "message" => cannot_start(id)})

    _, _ ->
      failed(id, hold?, check, %{
        "installed" => true,
        "message" => "Codex app-server provider probe failed: invalid response."
      })
  end

  defp failed(id, hold?, check, failure) do
    held = {__MODULE__, id, :held}

    finish_check(id, check, fn ->
      if hold? and check(id) == :ok and not :persistent_term.get(held, false) do
        HalC2.PersistentTerm.put(held, true)
        :held
      else
        put_check(id, failure)
      end
    end)
  end

  # A Codex that dies at once can stop its connection before this call reaches it;
  # the call then fails with its exit and what it printed (`Connection.gone/2`).
  defp initialize(conn, timeout) do
    Connection.call(
      conn,
      "initialize",
      %{
        "clientInfo" => %{
          "name" => "hal_c2_desktop",
          "title" => "HAL-C2 Desktop",
          "version" => "0.1.0"
        }
      },
      timeout
    )
  catch
    :exit, reason -> Connection.gone(conn, reason)
  end

  defp check_budget(id) do
    budget = Application.get_env(:hal_c2, :codex_probe_timeout_ms, @check_budget_ms)
    scaled = round(budget * Application.get_env(:hal_c2, :codex_probe_time_scale, 1))
    HalC2.ProbeTimeout.ms("codex", id, scaled)
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # The model list, as fetched for HAL-C2 (pingdotgg/t3code#18200). `model/list`
  # answers from `<codexHome>/models_cache.json` while it is fresh, and every Codex
  # client on the machine shares that file, though the backend tailors the catalog
  # to each client: the plain CLI's has no Ultrafast. A ChatGPT account's app-server
  # refreshes the catalog as it starts, so the first answer can be another client's;
  # once a write newer than this app-server's start lands, the list is read again.
  # No refresh within a few seconds keeps the first answer; the next check corrects it.
  defp list_models(conn, init, spawned_at, deadline) do
    chatgpt_home =
      with home when is_binary(home) and home != "" <- init["codexHome"],
           {:ok, %{"account" => %{"type" => "chatgpt"}}} <-
             safe_call(conn, "account/read", %{}, remaining(deadline)) do
        home
      else
        _ -> nil
      end

    case model_list(conn, remaining(deadline)) do
      {:ok, %{"data" => [_ | _] = models}} ->
        wait_until = min(deadline, System.monotonic_time(:millisecond) + @catalog_wait_ms)

        with home when is_binary(home) <- chatgpt_home,
             true <- catalog_refreshed?(home, spawned_at, wait_until),
             {:ok, %{"data" => [_ | _] = fresh}} <- model_list(conn, remaining(deadline)) do
          {:ok, fresh}
        else
          _ -> {:ok, models}
        end

      _ ->
        :error
    end
  end

  defp catalog_refreshed?(home, spawned_at, wait_until) do
    cond do
      catalog_fetched_at(home) >= spawned_at ->
        true

      System.monotonic_time(:millisecond) >= wait_until ->
        false

      true ->
        # Codex writes the file from its own process and says nothing when it does.
        Process.sleep(@catalog_poll_ms)
        catalog_refreshed?(home, spawned_at, wait_until)
    end
  end

  # When Codex last wrote its model catalog, in epoch milliseconds; -1 when unreadable.
  # `home` is the `codexHome` the app-server this MC started reports for itself, and
  # only its catalog file is read.
  # sobelow_skip ["Traversal.FileModule"]
  defp catalog_fetched_at(home) do
    with {:ok, text} <- File.read(Path.join(home, "models_cache.json")),
         {:ok, %{"fetched_at" => stamp}} when is_binary(stamp) <- JSON.decode(text),
         {:ok, at, _offset} <- DateTime.from_iso8601(stamp) do
      DateTime.to_unix(at, :millisecond)
    else
      _ -> -1
    end
  end

  # Codex's own config, for the service tier its turns run at when the thread picks none
  # and for Cyber Access; nil when it will not say.
  defp codex_config(conn, deadline) do
    case safe_call(
           conn,
           "config/read",
           %{"includeLayers" => false},
           min(remaining(deadline), @config_read_ms)
         ) do
      {:ok, %{"config" => %{} = config}} -> config
      _ -> nil
    end
  end

  # What decides the Cyber Access choice of the models that have one: whether Codex's
  # config turns Daybreak on (`:unknown` when it could not be read), and whether this login
  # may be one without the programs: an API key where the config turns them off, or may. A
  # login Codex does not name, or that could not be read, may be one too.
  defp cyber_access_config(conn, models, config, deadline) do
    off? = config == nil or config["features"]["api_key_cyber_access_programs"] == false

    %{
      daybreak: if(config, do: config["daybreak"] == true, else: :unknown),
      unavailable:
        off? and Enum.any?(models, &cyber_access/1) and
          not other_login?(safe_call(conn, "account/read", %{}, remaining(deadline)))
    }
  end

  # Whether `account/read` answered with a login that is not an API key.
  defp other_login?({:ok, %{"account" => %{"type" => type}}}) when is_binary(type),
    do: type != "apiKey"

  defp other_login?(_read), do: false

  defp safe_call(conn, method, params, timeout) do
    Connection.call(conn, method, params, timeout)
  catch
    :exit, _ -> {:error, :timeout}
  end

  defp model_list(conn, timeout) do
    Connection.call(conn, "model/list", %{}, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :closed}
  end

  @doc """
  The environment every `codex app-server` the MC starts runs with. Codex sends
  its client name as the `originator` the backend tailors the model catalog to,
  and it fetches that catalog before `initialize` names the client, so the name is
  set at spawn (`CODEX_INTERNAL_ORIGINATOR_OVERRIDE`). A value the user set, in the
  instance's environment or the MC's own, wins.
  """
  @spec app_server_env([{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def app_server_env(env) do
    if List.keymember?(env, "CODEX_INTERNAL_ORIGINATOR_OVERRIDE", 0) or
         System.get_env("CODEX_INTERNAL_ORIGINATOR_OVERRIDE") not in [nil, ""],
       do: env,
       else: [{"CODEX_INTERNAL_ORIGINATOR_OVERRIDE", "hal_c2_desktop"} | env]
  end

  # Starting the app-server, told apart from it answering badly: a process that
  # never starts means the binary path is wrong, not that Codex misbehaved.
  # What a Codex that died on start printed is the only account of why (a missing
  # optional dependency of the npm package, say), so the check keeps its stderr's end.
  defp start_probe(cmd, env, started) do
    case Connection.start_link(
           cmd: cmd,
           handler: self(),
           env: env,
           cli: started,
           program: "Codex App Server",
           stderr_tail: true,
           eof_grace: 250
         ) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:spawn, reason}
    end
  catch
    :exit, reason -> {:spawn, reason}
  end

  @doc """
  Reads the skills Codex loads in `cwd` (`skills/list` on a short-lived
  app-server) and keeps them as the instance's snapshot for that folder. A
  Codex that does not answer within 20 seconds fails the read naming the
  folder; the instance's checked status is not the read's to hold up. It reads them in
  the project's agent sandbox, and an untrusted project's own are left out.
  """
  @spec refresh_workspace(String.t(), String.t()) :: :ok | {:error, String.t()}
  def refresh_workspace(id, cwd) do
    default = Application.get_env(:hal_c2, :codex_skills_timeout_ms, 20_000)
    timeout = HalC2.ProbeTimeout.ms("codex", id, default)
    parent = self()
    {pid, ref} = spawn_monitor(fn -> send(parent, {:skills, read_skills(id, cwd, timeout)}) end)

    receive do
      {:skills, {:ok, skills}} ->
        Process.demonitor(ref, [:flush])

        snapshot = %{
          "cwd" => cwd,
          "checkedAt" => HalC2.Orchestration.Entities.now(),
          "slashCommands" => slash_commands(),
          "skills" => skills
        }

        workspaces = :persistent_term.get({__MODULE__, id, :workspaces}, %{})

        HalC2.PersistentTerm.put(
          {__MODULE__, id, :workspaces},
          Map.put(workspaces, cwd, snapshot)
        )

        HalC2.Settings.notify_providers()
        :ok

      {:skills, {:unstarted, reason}} ->
        Process.demonitor(ref, [:flush])
        {:error, reason}

      {:skills, {:error, _reason}} ->
        Process.demonitor(ref, [:flush])
        {:error, "Failed to probe Codex skills for '#{cwd}'"}

      {:DOWN, ^ref, :process, _pid, _reason} ->
        {:error, "Failed to probe Codex skills for '#{cwd}'"}
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        {:error, "Failed to probe Codex skills for '#{cwd}'"}
    end
  end

  defp read_skills(id, cwd, timeout) do
    env = HalC2.Codex.Home.instance_env(id)

    with [_ | _] = cmd <- command(id),
         {:args, {:ok, args}} <- {:args, app_server_args(id, cwd)},
         {:ok, home} <- HalC2.Codex.Home.env(id),
         {:contain, {:ok, contain}} <-
           {:contain, HalC2.AgentSandbox.outside_turn(id, cwd)},
         {:ok, conn} <-
           Connection.start_link(
             cmd: cmd ++ args ++ untrusted_args(cwd),
             handler: self(),
             cd: cwd,
             env: app_server_env(home ++ env ++ HalC2.Subprocess.Env.probe_vars()),
             contain: contain
           ),
         {:ok, _} <-
           Connection.call(
             conn,
             "initialize",
             %{
               "clientInfo" => %{
                 "name" => "hal_c2_desktop",
                 "title" => "HAL-C2 Desktop",
                 "version" => "0.1.0"
               }
             },
             timeout
           ),
         :ok <- Connection.notify(conn, "initialized", nil),
         {:ok, %{"data" => entries}} when is_list(entries) <-
           Connection.call(conn, "skills/list", %{"cwds" => [cwd]}, timeout) do
      Connection.stop(conn)

      skills =
        Enum.find(entries, &(&1["cwd"] == cwd)) ||
          %{"skills" => Enum.flat_map(entries, &(&1["skills"] || []))}

      {:ok, Enum.map(skills["skills"] || [], &skill_entry/1)}
    else
      {:contain, {:error, reason}} -> {:unstarted, reason}
      {:args, {:error, reason}} -> {:unstarted, "Codex could not start: #{reason}."}
      other -> {:error, other}
    end
  catch
    _, reason -> {:error, reason}
  end

  defp skill_entry(skill) do
    short = skill["shortDescription"] || get_in(skill, ["interface", "shortDescription"])

    %{"name" => skill["name"], "path" => skill["path"], "enabled" => skill["enabled"] == true}
    |> maybe_put("description", skill["description"])
    |> maybe_put("scope", skill["scope"])
    |> maybe_put("displayName", get_in(skill, ["interface", "displayName"]))
    |> maybe_put("shortDescription", short)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp slash_commands do
    [
      %{
        "name" => "compact",
        "description" => "Summarize the conversation and reduce context usage"
      },
      %{
        "name" => "feedback",
        "description" => "Send this thread and Codex logs to OpenAI",
        "input" => %{"hint" => "Describe the issue (optional)"}
      }
    ]
  end

  defp cannot_start(id) do
    case HalC2.Settings.instance_setting(id, "binaryPath") do
      path when is_binary(path) and path != "" ->
        "Could not start Codex CLI (`#{String.trim(path)}`). Check Settings › Providers › Codex › Binary path on the server. Make sure the configured executable exists and can be run."

      _ ->
        "Could not start Codex CLI (`codex`). Check Settings › Providers › Codex › Binary path on the server. Installing ChatGPT or Codex desktop may not add codex to PATH."
    end
  end

  @doc """
  The launch arguments set on a Codex instance (`launchArgs`), split as a shell
  would. Every Codex process the MC starts for the instance takes them: its sessions
  and this check as `app_server_args/2` has them, and `codex exec` those it knows
  (`exec_args/1`). Those of a ChatGPT account HAL-C2 connects end with where its login is (`HalC2.Codex.Home.login_args/1`).
  """
  @spec launch_args(String.t() | nil) :: {:ok, [String.t()]} | {:error, String.t()}
  def launch_args(instance) do
    # The MC's own environment can pin the arguments (`codexLaunchArgs.ts`): it wins
    # over the instance's, so a deployment fixes them without touching settings. Where the
    # machine's policy says what they are, only the policy does.
    policy? = HalC2.ManagedPolicy.Providers.locks?("codex", "launchArgs")

    configured =
      case not policy? && System.get_env("HAL_C2_CODEX_LAUNCH_ARGS") do
        args when is_binary(args) and args != "" ->
          args

        _ ->
          HalC2.Settings.instance_setting(instance, "launchArgs") || ""
      end

    {:ok,
     apply_route_args(instance, OptionParser.split(configured)) ++
       HalC2.Codex.Home.login_args(instance)}
  rescue
    RuntimeError -> {:error, "the launch arguments in settings have a quote that is never closed"}
  end

  @doc """
  The launch arguments as every `codex app-server` started for the instance takes them:
  it refuses `--oss`, `--local-provider` and `--profile`, which become the overrides that
  say the same (`HalC2.Codex.LaunchArgs`). `cwd` is the folder Codex starts in, the MC's
  own by default, and `env` its variables when they are not the instance's alone: a
  profile is read from the home Codex itself would use.
  """
  @spec app_server_args(
          String.t() | nil,
          String.t() | nil,
          [{String.t(), String.t() | false}] | nil
        ) :: {:ok, [String.t()]} | {:error, String.t()}
  def app_server_args(instance, cwd \\ nil, env \\ nil) do
    home = fn ->
      with {:ok, own} <- if(env, do: {:ok, env}, else: HalC2.Codex.Home.env(instance)) do
        env = env || own ++ HalC2.Codex.Home.instance_env(instance)
        {:ok, HalC2.Codex.Home.started_home(env, cwd || File.cwd!())}
      end
    end

    with {:ok, args} <- launch_args(instance),
         do: HalC2.Codex.LaunchArgs.app_server(args, home)
  end

  @doc """
  The arguments that keep the `.codex` configuration of an untrusted project out of a
  Codex started in `cwd`, none for a trusted one. The folder is named in a table: Codex
  splits an override's key at every dot, quoted or not.
  """
  @spec untrusted_args(String.t()) :: [String.t()]
  def untrusted_args(cwd) do
    if HalC2.Projects.trusted?(HalC2.Projects.at(cwd)),
      do: [],
      else: ["--config", ~s(projects={#{JSON.encode!(cwd)}={trust_level="untrusted"}})]
  end

  defp apply_route_args(instance, args) when is_binary(instance) do
    case HalC2.Plugins.ProviderRoutes.get(instance) do
      %{route: route} ->
        (route["prependLaunchArgs"] || []) ++ args ++ (route["appendLaunchArgs"] || [])

      nil ->
        args
    end
  end

  defp apply_route_args(_instance, args), do: args

  @doc """
  The launch arguments `codex exec` takes: config overrides and feature switches
  (`--strict-config`, `-c`/`--config`, `--enable`, `--disable`), the local model
  provider (`--oss`, `--local-provider`) and the profile (`-p`/`--profile`). The rest
  belong to `app-server` alone.
  """
  @spec exec_args([String.t()]) :: [String.t()]
  def exec_args([arg | rest]) when arg in ~w(--strict-config --oss), do: [arg | exec_args(rest)]

  def exec_args([arg, value | rest])
      when arg in ~w(--config -c --enable --disable --local-provider --profile -p) do
    if String.starts_with?(value, "-"),
      do: exec_args([value | rest]),
      else: [arg, value | exec_args(rest)]
  end

  # `-pNAME` and `-cKEY=VALUE`, apart as their readers have them.
  def exec_args([<<option::binary-size(2), first, value::binary>> | rest])
      when option in ~w(-c -p) and first != ?=,
      do: [option, <<first, value::binary>> | exec_args(rest)]

  # Words after a lone `--` are no options (upstream #25204).
  def exec_args(["--" | _words]), do: []

  def exec_args([arg | rest]) do
    if String.starts_with?(
         arg,
         ~w(--config= -c= --enable= --disable= --local-provider= --profile= -p=)
       ),
       do: [arg | exec_args(rest)],
       else: exec_args(rest)
  end

  def exec_args([]), do: []

  # Names older threads and settings saved a model under (`MODEL_SLUG_ALIASES_BY_PROVIDER`).
  @aliases %{
    "gpt-5-codex" => "gpt-5.4",
    "5.4" => "gpt-5.4",
    "5.3" => "gpt-5.3-codex",
    "gpt-5.3" => "gpt-5.3-codex",
    "5.3-spark" => "gpt-5.3-codex-spark",
    "gpt-5.3-spark" => "gpt-5.3-codex-spark"
  }

  @doc """
  `{version, recommended}` when the Codex installed for `instance` is one this
  HAL-C2 release marks broken, else nil. A broken verdict re-reads the version
  first: the user may have updated Codex since it was last read, and the next
  turn should run on the new one.
  """
  @spec broken_version(String.t()) :: {String.t(), String.t() | nil} | nil
  def broken_version(instance \\ "codex") do
    case advisory_of(instance) do
      %{"status" => "broken"} ->
        forget_version(instance)

        case advisory_of(instance) do
          %{"status" => "broken"} = advisory ->
            {entry(instance)["version"],
             advisory["recommendedRange"] || advisory["recommendedVersion"]}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp advisory_of(instance) do
    case entry(instance) do
      %{} = entry -> HalC2.ProviderCompatibility.put(entry)["compatibilityAdvisory"]
      _ -> nil
    end
  end

  defp forget_version(instance) do
    with [executable | _] <- command(instance),
         path when is_binary(path) <- HalC2.Executable.find(executable) do
      versions = :persistent_term.get({__MODULE__, :version}, %{})

      HalC2.PersistentTerm.put(
        {__MODULE__, :version},
        Map.delete(versions, HalC2.ProviderCli.target(instance, path))
      )
    end

    :ok
  end

  @doc """
  The models the last check of Codex instance `id` read from `codex app-server`
  (`model/list`), or nil when no check has read them this session. Each instance
  is on its own account, so each has its own list. Text generation resolves the
  model it asks for against the writing instance's list.
  """
  def listed_models(id \\ "codex"), do: :persistent_term.get(models_key(id), nil)

  @doc """
  Records the models a check of instance `id` read, as `probe/2` does; `nil`
  forgets them. The `codex` instance's list is also the catalog clients are shown.
  """
  def record_models(id \\ "codex", models)

  def record_models(id, nil) do
    :persistent_term.erase(models_key(id))
    :ok
  end

  def record_models(id, models) when is_list(models) do
    HalC2.PersistentTerm.put(models_key(id), models)
    :ok
  end

  # The instance's own list (its account's models and configured tier); an instance
  # not checked yet shows the built-in instance's, else the defaults. Codex lists only
  # the models it knows, never asking a proxy, so one a plugin's proxy serves besides
  # (`HalC2.Plugins.ProviderRoutes.put_models/2`) follows them. What this machine's login
  # may use says nothing of a proxy's, so an instance a plugin sends elsewhere offers no
  # cyber access programs, however its models came here.
  defp entry_models(id, own \\ nil) do
    listed = own || listed_models(id) || :persistent_term.get(@key, @default_models)
    known = MapSet.new(listed, & &1["slug"])
    routed = HalC2.Plugins.ProviderRoutes.models(id)
    routed? = routed != nil or HalC2.Plugins.ProviderRoutes.get(id) != nil

    served =
      for %{"slug" => slug} = model <-
            (routed || %{})["models"] || [],
          not MapSet.member?(known, current_slug(slug)) do
        without_cyber_access(
          model,
          for({_id, descriptor} <- Enum.sort(fallback_descriptors(slug)), do: descriptor)
        )
      end

    if routed?,
      do:
        Enum.map(
          listed,
          &without_cyber_access(&1, get_in(&1, ["capabilities", "optionDescriptors"]) || [])
        ) ++ served,
      else: listed
  end

  # `model` with those of its options `descriptors` a proxy's turns can have.
  defp without_cyber_access(model, descriptors) do
    kept = Enum.reject(descriptors, &(&1["id"] == "cyberAccessProgram"))

    Map.put(
      model,
      "capabilities",
      if(kept != [], do: %{"optionDescriptors" => kept})
    )
  end

  defp models_key("codex"), do: @key
  defp models_key(id), do: {@key, id}

  @doc "The name Codex's model list gives `slug`, or nil when the list does not have it."
  def model_name(slug) do
    slug = current_slug(slug)

    Enum.find_value(:persistent_term.get(@key, @default_models), fn model ->
      if model["slug"] == slug, do: model["name"]
    end)
  end

  @doc """
  The value instance `id`'s list marks as the default for `model`'s option `option`
  (`"reasoningEffort"`, say), or nil when the list does not know the model or the
  option has no default.
  """
  def default_option(id, model, option),
    do: Enum.find_value(option_values(id, model, option), &(&1["isDefault"] && &1["id"]))

  @doc """
  The cyber access program a turn on `model` sends Codex: `picked` where the model offers
  it, else the model's default. Nil for a model with no Cyber Access choice, whatever was
  picked, and for one whose default is unknown.
  """
  def cyber_access_program(id, model, picked) do
    offered = option_values(id, model, "cyberAccessProgram")

    if Enum.any?(offered, &(&1["id"] == picked)),
      do: picked,
      else: Enum.find_value(offered, &(&1["isDefault"] && &1["id"]))
  end

  # The values instance `id`'s list offers for `model`'s option `option`. Asked at each
  # turn, so it takes the version the turn's own gate (`broken_version/1`) read.
  defp option_values(id, model, option) do
    slug = current_slug(model)

    with %{"capabilities" => %{"optionDescriptors" => descriptors}} <-
           Enum.find(eligible_models(id, read_version(id)), &(&1["slug"] == slug)),
         %{"options" => options} <- Enum.find(descriptors, &(&1["id"] == option)) do
      options
    else
      _ -> []
    end
  end

  @doc "The model Codex knows `model` as today: an older alias names its current id."
  def current_slug(model), do: Map.get(@aliases, model, model)

  defp model_entry(model),
    do: %{
      "slug" => model["slug"],
      "name" => model["name"],
      # Clients show a thread saved under an alias by the model's current name.
      "aliases" => for({alias, slug} <- Enum.sort(@aliases), slug == model["slug"], do: alias),
      "isCustom" => false,
      "isDefault" => model["isDefault"] == true,
      "isLegacy" => model["isLegacy"] == true,
      "capabilities" => model["capabilities"]
    }

  # Codex's list as the model manifest has it (upstream `applyModelManifest`): a model
  # whose family the manifest lists as current is not legacy, whatever Codex offers to
  # upgrade it to, and the manifest's chat default, when Codex lists it, is the default.
  defp with_manifest(models) do
    current = get_in(HalC2.ModelManifest.current(), ["currentModels", "codex"]) || []

    models =
      for model <- models do
        if family(model["slug"]) in current, do: %{model | "isLegacy" => false}, else: model
      end

    default = get_in(HalC2.ModelManifest.catalog("codex") || %{}, ["defaults", "chat"])

    target =
      default &&
        (Enum.find(models, &(&1["slug"] == default)) ||
           Enum.find(models, &(family(&1["slug"]) == family(default))))

    previous = Enum.find(models, & &1["isDefault"])

    if target && previous && previous != target,
      do: Enum.map(models, &move_default(&1, previous, target)),
      else: models
  end

  # The names that pointed at the old default follow the flag.
  defp move_default(%{"slug" => slug} = model, %{"slug" => slug}, _target),
    do: %{model | "isDefault" => false, "aliases" => []}

  defp move_default(%{"slug" => slug} = model, previous, %{"slug" => slug}),
    do: %{model | "isDefault" => true, "aliases" => model["aliases"] ++ previous["aliases"]}

  defp move_default(model, _previous, _target), do: model

  # A dated or `openai.` spelling of a model is that model.
  defp family(slug),
    do:
      slug |> String.replace_prefix("openai.", "") |> String.replace(~r/-\d{4}-\d{2}-\d{2}$/, "")

  @effort_labels %{
    "none" => "None",
    "minimal" => "Minimal",
    "low" => "Low",
    "medium" => "Medium",
    "high" => "High",
    "xhigh" => "Extra High",
    "max" => "Max",
    "ultra" => "Ultra"
  }

  # The reasoning levels, service tiers and cyber access programs a model offers, as the
  # composer's options.
  # A proxied Codex instance whose `model/list` omits reasoning efforts or service tiers
  # falls back to the local `"codex"` catalog's descriptors for the same model slug.
  defp capabilities(model, id) do
    r = reasoning(model)
    t = service_tier(model)

    {r, t} =
      if (is_nil(r) or is_nil(t)) and custom_route?(id) do
        fallback = fallback_descriptors(model["model"] || model["id"])
        {r || fallback["reasoningEffort"], t || fallback["serviceTier"]}
      else
        {r, t}
      end

    case Enum.reject([r, t, cyber_access(model)], &is_nil/1) do
      [] -> nil
      descriptors -> %{"optionDescriptors" => descriptors}
    end
  end

  @doc """
  Whether HAL-C2 sends instance `id`'s turns to an endpoint of its own, as far as its
  settings and a plugin's route say; Codex's own config may too (`config/read`).
  """
  def custom_route?(id) do
    HalC2.Plugins.ProviderRoutes.get(id) != nil or
      custom_openai_base_url?(id) or
      custom_model_provider_arg?(id)
  end

  @doc """
  The endpoint HAL-C2 sends instance `id`'s turns to, without the API's `/v1`, as far as
  its settings and a plugin's route say; nil for OpenAI's own or one they do not name.
  """
  @spec custom_base_url(String.t()) :: String.t() | nil
  def custom_base_url(id) do
    config =
      case app_server_args(id) do
        {:ok, args} -> HalC2.Codex.LaunchArgs.overrides(args)
        _ -> %{}
      end

    url =
      case config["model_provider"] do
        provider when provider in [nil, "", "openai"] ->
          HalC2.Settings.instance_env(id)["OPENAI_BASE_URL"] || config["openai_base_url"]

        provider ->
          with %{^provider => %{"base_url" => url}} <- config["model_providers"],
               do: url,
               else: (_ -> nil)
      end

    with url when is_binary(url) <- url,
         url when url != "" <- url |> String.trim() |> String.trim_trailing("/"),
         do: String.replace_suffix(url, "/v1", ""),
         else: (_ -> nil)
  end

  defp custom_openai_base_url?(id) do
    case HalC2.Settings.instance_env(id)["OPENAI_BASE_URL"] do
      url when is_binary(url) -> String.trim(url) != ""
      _ -> false
    end
  end

  defp custom_model_provider_arg?(id) do
    case app_server_args(id) do
      {:ok, args} ->
        config = HalC2.Codex.LaunchArgs.overrides(args)

        Enum.any?(
          ~w(model_provider model_providers openai_base_url chatgpt_base_url),
          &is_map_key(config, &1)
        )

      _ ->
        false
    end
  end

  defp fallback_descriptors(slug) when is_binary(slug) do
    canonical = current_slug(slug)

    case Enum.find(listed_models("codex") || [], &(current_slug(&1["slug"]) == canonical)) do
      %{"capabilities" => %{"optionDescriptors" => descriptors}} when is_list(descriptors) ->
        Map.new(descriptors, &{&1["id"], &1})

      %{} ->
        %{}

      nil ->
        static_fallback_descriptors(canonical)
    end
  end

  defp fallback_descriptors(_slug), do: %{}

  defp static_fallback_descriptors(slug) when is_binary(slug) do
    down = String.downcase(String.trim(slug))

    if String.starts_with?(down, ["gpt-5", "o1", "o3", "o4", "codex"]) do
      baseline = %{
        "supportedReasoningEfforts" => [
          %{"reasoningEffort" => "low"},
          %{"reasoningEffort" => "medium"},
          %{"reasoningEffort" => "high"},
          %{"reasoningEffort" => "xhigh"}
        ],
        "defaultReasoningEffort" => "medium",
        "serviceTiers" => [%{"id" => "fast", "name" => "Fast"}]
      }

      [reasoning(baseline), service_tier(baseline)]
      |> Enum.reject(&is_nil/1)
      |> Map.new(&{&1["id"], &1})
    else
      %{}
    end
  end

  defp reasoning(%{"supportedReasoningEfforts" => [_ | _] = efforts} = model) do
    default = model["defaultReasoningEffort"]

    options =
      for %{"reasoningEffort" => id} <- efforts do
        option = %{"id" => id, "label" => @effort_labels[id] || id}
        if id == default, do: Map.put(option, "isDefault", true), else: option
      end

    descriptor = %{
      "id" => "reasoningEffort",
      "label" => "Reasoning",
      "type" => "select",
      "options" => options
    }

    if Enum.any?(options, & &1["isDefault"]),
      do: Map.put(descriptor, "currentValue", default),
      else: descriptor
  end

  defp reasoning(_model), do: nil

  # What HAL-C2 says of a tier in place of the catalog's own words.
  @tier_descriptions %{"ultrafast" => "Even faster, more expensive"}

  # Standard ("default") plus the model's faster tiers; older CLIs only name speed tiers.
  defp service_tier(model) do
    tiers =
      case model["serviceTiers"] do
        [_ | _] = tiers ->
          tiers

        _ ->
          for id <- model["additionalSpeedTiers"] || [],
              do: %{"id" => id, "name" => if(id == "fast", do: "Fast", else: id)}
      end

    if tiers != [] do
      default =
        if Enum.any?(tiers, &(&1["id"] == model["defaultServiceTier"])),
          do: model["defaultServiceTier"],
          else: "default"

      options =
        for tier <- [%{"id" => "default", "name" => "Standard"} | tiers] do
          description = @tier_descriptions[tier["id"]] || tier["description"]

          %{"id" => tier["id"], "label" => tier["name"] || tier["id"]}
          |> then(
            &if description in [nil, ""], do: &1, else: Map.put(&1, "description", description)
          )
          |> then(&if tier["id"] == default, do: Map.put(&1, "isDefault", true), else: &1)
        end

      %{
        "id" => "serviceTier",
        "label" => "Service Tier",
        "type" => "select",
        "options" => options,
        "currentValue" => default
      }
    end
  end

  @program_labels %{
    "standard" => "Standard",
    "daybreakBlue" => "Daybreak Blue",
    "daybreakRed" => "Daybreak Red"
  }

  # The cyber access programs a catalog model lists (`availableAccessPrograms.cyber`).
  # Standard is the default. A model that runs only under Daybreak starts on its first
  # program and still offers Standard, which Codex refuses in words where it must.
  defp cyber_access(%{"availableAccessPrograms" => %{"cyber" => [first | _] = programs}}) do
    standard? = "standard" in programs

    select_default(
      %{
        "id" => "cyberAccessProgram",
        "label" => "Cyber Access",
        "type" => "select",
        "options" =>
          for(
            program <- if(standard?, do: programs, else: ["standard" | programs]),
            do: %{"id" => program, "label" => @program_labels[program] || program}
          )
      },
      if(standard?, do: "standard", else: first)
    )
  end

  defp cyber_access(_model), do: nil

  # Codex's `daybreak = true` makes a Daybreak program the default, Blue before Red. An
  # unread config leaves no default: only an explicit pick is sent, and Codex's own config
  # decides the rest. A login without the programs gets no choice.
  defp with_cyber_access(%{"optionDescriptors" => descriptors} = capabilities, cyber) do
    {programs, others} = Enum.split_with(descriptors, &(&1["id"] == "cyberAccessProgram"))

    programs =
      for %{"options" => options} = descriptor <- programs, not cyber.unavailable do
        daybreak =
          Enum.find(["daybreakBlue", "daybreakRed"], fn id ->
            Enum.any?(options, &(&1["id"] == id))
          end)

        case cyber.daybreak do
          :unknown -> descriptor |> select_default(nil) |> Map.delete("currentValue")
          true when daybreak != nil -> select_default(descriptor, daybreak)
          _ -> descriptor
        end
      end

    case others ++ programs do
      [] -> nil
      descriptors -> %{capabilities | "optionDescriptors" => descriptors}
    end
  end

  defp with_cyber_access(capabilities, _cyber), do: capabilities

  # `descriptor` with the option `value` as its default and current one.
  defp select_default(descriptor, value) do
    descriptor
    |> Map.update!("options", fn options ->
      for option <- options do
        if option["id"] == value,
          do: Map.put(option, "isDefault", true),
          else: Map.delete(option, "isDefault")
      end
    end)
    |> Map.put("currentValue", value)
  end

  # The tier Codex's own config sets shows as the model's selected one, where the
  # model offers it ("fast" is the "priority" tier by its old name); a model that
  # does not keeps its own default (pingdotgg/t3code#15623).
  defp with_configured_tier(%{"optionDescriptors" => descriptors} = capabilities, tier)
       when is_binary(tier) do
    descriptors =
      for descriptor <- descriptors do
        with %{"id" => "serviceTier", "options" => options} <- descriptor,
             %{"id" => value} <-
               Enum.find(
                 options,
                 &(&1["id"] == tier or (tier == "fast" and &1["id"] == "priority"))
               ) do
          select_default(descriptor, value)
        else
          _ -> descriptor
        end
      end

    %{capabilities | "optionDescriptors" => descriptors}
  end

  defp with_configured_tier(capabilities, _tier), do: capabilities

  defp command(id), do: HalC2.Codex.Installation.command(id)

  # The version of the CLI instance `id` runs, nil when it does not say.
  defp installed_version(id) do
    with [executable | _] <- command(id),
         path when is_binary(path) <- HalC2.Executable.find(executable),
         version when version != "unknown" <- version(HalC2.ProviderCli.target(id, path)) do
      version
    else
      _ -> nil
    end
  end

  # The version already read of the CLI instance `id` runs, "unknown" where none was:
  # it never starts the CLI.
  defp read_version(id) do
    with [executable | _] <- command(id),
         path when is_binary(path) <- HalC2.Executable.find(executable),
         versions = :persistent_term.get({__MODULE__, :version}, %{}),
         version when is_binary(version) <- versions[HalC2.ProviderCli.target(id, path)] do
      version
    else
      _ -> "unknown"
    end
  end

  # Read once per executable, so each instance's binary path has its own. A read that
  # missed its deadline is "unknown" until `:codex_version_retry_ms` (a minute) has
  # passed, then read again: a CLI that stays hung costs one deadline a minute, not one
  # per server config.
  defp version(path) do
    versions = :persistent_term.get({__MODULE__, :version}, %{})
    now = System.monotonic_time(:millisecond)

    case versions do
      %{^path => {:retry_at, at}} when at > now ->
        "unknown"

      %{^path => version} when is_binary(version) ->
        version

      _ ->
        {kept, version} =
          case probe_version(path) do
            :timeout ->
              {{:retry_at, now + Application.get_env(:hal_c2, :codex_version_retry_ms, 60_000)},
               "unknown"}

            version ->
              {version, version}
          end

        HalC2.PersistentTerm.put({__MODULE__, :version}, Map.put(versions, path, kept))
        version
    end
  end

  # A client waits on this for its server config, so the run has a deadline. Exile
  # signals the CLI when the task is killed; a wrapper that forks must pass that on to
  # its child, or the child outlives the read.
  defp probe_version(path) do
    task = Task.async(fn -> run_version(path) end)
    timeout = Application.get_env(:hal_c2, :codex_version_timeout_ms, 5_000)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, version} -> version
      _ -> :timeout
    end
  end

  # Exile's process is linked to the task, and one whose spawn failed after it started
  # (#1682) would end the task and, through its link, the caller: trapped, its end is
  # only an exit of the stream's next call, read as an unknown version.
  defp run_version(path) do
    Process.flag(:trap_exit, true)

    [path, "--version"]
    |> Exile.stream(
      stderr: :redirect_to_stdout,
      ignore_epipe: true,
      env: HalC2.Subprocess.Env.overlay(HalC2.Subprocess.Env.probe_vars())
    )
    |> Enum.reduce({[], nil}, fn
      {:exit, status}, {out, _} -> {out, status}
      data, {out, status} when is_binary(data) -> {[out, data], status}
      _, acc -> acc
    end)
    |> case do
      {out, {:status, 0}} ->
        out |> IO.iodata_to_binary() |> String.split() |> List.last() |> Kernel.||("unknown")

      _ ->
        "unknown"
    end
  rescue
    _ -> "unknown"
  catch
    :exit, _ -> "unknown"
  end
end
