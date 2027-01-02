defmodule HalC2.Upgrade.CodeChangeTest do
  @moduledoc """
  An upgrade in place runs each server's `code_change/3` while the release handler holds
  the others suspended, so one that waits on another there never answers and fails the
  whole upgrade.
  """
  use ExUnit.Case, async: false

  alias HalC2.Plugins
  alias HalC2.Test.{CodeChangeSweep, PeerEnv}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  describe "the plugin host" do
    setup %{tmp_dir: dir} do
      support = Path.expand("../../support", __DIR__)

      env = [
        home: Path.join(dir, "home"),
        settings_check_ms: nil,
        codex_command: ["python3", Path.join(support, "fake_codex.py")],
        bundled_plugins: [HalC2.Plugins.Bundled.Codex],
        bundled_packages: []
      ]

      before = for {key, _} <- env, do: {key, Application.fetch_env(:hal_c2, key)}

      on_exit(fn ->
        for {key, value} <- before do
          case value do
            {:ok, value} -> Application.put_env(:hal_c2, key, value)
            :error -> Application.delete_env(:hal_c2, key)
          end
        end
      end)

      Application.put_all_env(hal_c2: env)
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(HalC2.Settings)
      start_supervised!(Plugins)
      start_supervised!(HalC2.Flows.Supervisor)
      :ok
    end

    test "takes new code while the flows' index and its plugins are suspended" do
      # The index's stream is up, as it is on an MC with flows.
      _ = HalC2.Streams.state(HalC2.Flows.index())
      [{index, _}] = Registry.lookup(HalC2.Streams.Registry, HalC2.Flows.index())

      plugins =
        for {_, %{sup: sup}} <- :sys.get_state(Plugins, 60_000).plugins, sup != nil, do: sup

      assert plugins != []

      # An older version's provider rows, which the new code writes again.
      :sys.replace_state(Plugins, fn state ->
        :ets.delete_all_objects(HalC2.Plugins.Providers)
        state
      end)

      held = [index | plugins]

      # A timeout exits, naming the call that was waiting.
      try do
        Enum.each(held, &:sys.suspend(&1, 60_000))
        :ok = :sys.suspend(Plugins, 60_000)
        assert :sys.change_code(Plugins, Plugins, nil, [], 4_000) == :ok
      after
        Enum.each(held, &:sys.resume(&1, 60_000))
        :sys.resume(Plugins, 60_000)
      end

      _ = :sys.get_state(Plugins, 60_000)
      assert [%{"driver" => "codex"}] = Plugins.providers()
    end
  end

  @tag timeout: 180_000
  test "every server of a running MC takes new code while the others are suspended",
       %{tmp_dir: dir} do
    {:ok, peer, _} =
      :peer.start_link(%{
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    call = &:peer.call(peer, &1, &2, &3, 120_000)

    # The tests' settings keep the model refresh, the login watch and machine files
    # off, and a server that never starts is never swept; on, their first looks are
    # after the sweep (machine files finds no cluster member to serve).
    PeerEnv.start_mc(call,
      start_mc: true,
      home: Path.join(dir, "mc"),
      port: 0,
      model_refresh_ms: :timer.hours(24),
      codex_login_check_ms: :timer.hours(24),
      machine_files: true
    )

    result = call.(CodeChangeSweep, :run, [])

    assert result.failed == []
    # A server no process of this MC reached is one `CodeChangeSweep` has to start.
    assert result.unreached == []
    assert HalC2.Plugins in result.swept
  end
end
