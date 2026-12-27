defmodule HalC2.AntigravityInstallCheckPropTest do
  @moduledoc """
  The check of the account's access after an install (`HalC2.Acp.Antigravity.Installation`).
  Over any order of installs that succeed, fail their checksum or are cancelled, with the
  instance on or off, each one that succeeded with the instance on is followed by exactly
  one check, and nothing else is.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.Antigravity
  alias HalC2.Acp.Antigravity.Installation
  alias HalC2.Settings

  @moduletag timeout: :infinity
  @instance "antigravity"

  # Answers `initialize` as the release does, refuses the rest and logs each call: only the
  # account check goes on to `authenticate`.
  @runtime """
  #!/bin/sh
  while IFS= read -r line; do
    id=${line#*'"id":'}
    id=${id%%[,\\}]*}
    case $line in
      *'"method":"initialize"'*)
        echo '{"jsonrpc":"2.0","id":'"$id"',"result":{"protocolVersion":1,"agentInfo":{"name":"antigravity-acp","version":"1.1.1"},"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"resume":{}},"auth":{"logout":{}}},"authMethods":[{"id":"oauth-personal","name":"Google"}]}}' ;;
      *'"method":"authenticate"'*)
        echo checked >> "$GEMINI_HOME/checks"
        echo '{"jsonrpc":"2.0","id":'"$id"',"error":{"code":-32000,"message":"no"}}' ;;
    esac
  done
  """

  property "only an install that succeeded with the instance on checks its account, once",
    numtests: HalC2.Prop.numtests(15),
    max_size: 8 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              # A last install that is checked: one check too many before it shows by then.
              last? =
                result != :ok or
                  (enable(true) == :ok and install(:ok) == "succeeded" and
                     checked?(state.checks + 1))

              if result != :ok or not last?,
                do: IO.puts(HalC2.Prop.report(cmds, history, state, result))

              result == :ok and last?
            after
              HalC2.Prop.stop_services()
            end
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  def initial_state, do: %{enabled: true, checks: 0}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :install, [oneof([:ok, :corrupt, :cancel])]}},
      {2, {:call, __MODULE__, :enable, [boolean()]}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :enable, [enabled]}), do: %{state | enabled: enabled}

  def next_state(%{enabled: true} = state, _result, {:call, _, :install, [:ok]}),
    do: %{state | checks: state.checks + 1}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :install, [how]} = call, phase) do
    phase == %{ok: "succeeded", corrupt: "failed", cancel: "cancelled"}[how] and
      checked?(next_state(state, phase, call).checks)
  end

  def postcondition(_state, _call, result), do: result == :ok

  # --- commands -------------------------------------------------------------------------

  def enable(enabled) do
    {_, version} = Settings.get()
    # A key, so the check needs no saved Google login.
    config = %{"authMethod" => "gemini-api-key", "apiKey" => "fake"}
    entry = %{"driver" => "antigravity", "enabled" => enabled, "config" => config}
    {:ok, _} = Settings.put(%{"providerInstances" => %{@instance => entry}}, version)
    :ok
  end

  # A new install each time, not the stored release activated again.
  def install(how) do
    File.rm_rf!(Antigravity.managed_dir())
    HalC2.Prop.put_env(:antigravity_fetch, fetch(how))
    {:ok, %{"operationId" => op}} = Installation.start(%{"instanceId" => @instance})

    if how == :cancel,
      do: {:ok, _} = Installation.cancel(%{"instanceId" => @instance, "operationId" => op})

    ended(op)
  end

  defp fetch(:cancel), do: fn _url, _dest, _progress -> Process.sleep(600_000) end

  defp fetch(how) do
    data = Process.get(:archive)
    data = if how == :corrupt, do: String.reverse(data), else: data
    fn _url, dest, _progress -> File.write!(dest, data) end
  end

  defp ended(op) do
    receive do
      {:hal_c2_provider_install, _, %{"operationId" => ^op, "phase" => phase}}
      when phase in ["succeeded", "failed", "cancelled"] ->
        phase

      {:hal_c2_provider_install, _, _} ->
        ended(op)
    after
      30_000 -> "no end"
    end
  end

  # Whether `count` checks were made: the provider list is told when one is over.
  defp checked?(count) do
    case checks() do
      ^count ->
        true

      fewer when fewer < count ->
        receive do
          {:hal_c2_providers_changed, _} -> checked?(count)
        after
          30_000 -> false
        end

      _more ->
        false
    end
  end

  defp checks do
    case File.read(Path.join(Antigravity.profile(@instance), "checks")) do
      {:ok, log} -> length(String.split(log, "\n", trim: true))
      _ -> 0
    end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("antigravity-install-check")
    HalC2.Prop.put_system_env("HOME", home)
    HalC2.Prop.put_env(:antigravity_platform, {"linux", "x64"})
    HalC2.Prop.put_env(:antigravity_node, "/bin/true")
    release(home)

    HalC2.Prop.start_services([
      Settings,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      HalC2.Acp.Antigravity.SessionFiles,
      Installation
    ])

    Settings.watch(self())
    enable(true)
    {:ok, _} = Installation.subscribe(@instance, self())
  end

  defp release(home) do
    {exe, harness} = Antigravity.names()
    dir = Path.join(home, "release")
    File.mkdir_p!(dir)
    files = %{exe => @runtime, harness => "#!/bin/sh\n"}
    for {name, body} <- files, do: File.write!(Path.join(dir, name), body)
    archive = String.to_charlist(Path.join(home, "runtime.zip"))
    names = Enum.map([exe, harness], &String.to_charlist/1)
    {:ok, _} = :zip.create(archive, names, cwd: String.to_charlist(dir))
    data = File.read!(archive)
    Process.put(:archive, data)

    HalC2.Prop.put_env(:antigravity_release, %{
      version: "1.1.1",
      url: "https://release.test/runtime.zip",
      sha256: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower),
      archive_bytes: byte_size(data),
      executable: {exe, byte_size(@runtime)},
      harness: {harness, byte_size(files[harness])}
    })
  end
end
