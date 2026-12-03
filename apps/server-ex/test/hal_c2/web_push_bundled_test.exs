defmodule HalC2.WebPushBundledTest do
  # The bundled web-push package on an MC that has never run it: a push
  # registration in the store's meta is the sign the core feature was in use,
  # so the migration grants `push:deliver` and the plugin runs; without one it
  # is on by default but waits for the user's approval (`HalC2.Plugins.Bundled`,
  # `HalC2.Plugins.Migration`). Delivery itself is `HalC2.PushTest`'s and the
  # scenarios' to prove.
  use ExUnit.Case, async: false

  alias HalC2.Plugins

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @checkout Path.expand("../../../../plugins", __DIR__)
  @keys [:bundled_plugins, :bundled_packages, :bundled_packages_dir]

  setup %{tmp_dir: dir} do
    saved = Map.new(@keys, &{&1, Application.fetch_env(:hal_c2, &1)})

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, ["web-push"])
    Application.put_env(:hal_c2, :bundled_packages_dir, @checkout)
    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    :ok
  end

  test "without a registration it ships on by default and waits for approval" do
    start_supervised!(Plugins)

    assert %{"status" => "awaitingConsent", "source" => "bundled", "bundled" => true} =
             entry("web-push")

    assert Plugins.granted("web-push") == []
  end

  test "a registration left by the old core turns it on with its grant" do
    registration = JSON.encode!(%{"endpoint" => "https://push.example/up"})
    :ok = HalC2.Store.put_meta("push:session-1", registration)
    start_supervised!(Plugins)

    assert %{"status" => "running", "source" => "bundled"} = entry("web-push")
    assert Plugins.granted("web-push") == ["push:deliver"]
    # The registration itself is the core's still, untouched by the migration.
    assert HalC2.Store.metas(HalC2.Store.path(), "push:") == %{"push:session-1" => registration}
  end

  defp entry(id) do
    {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    Enum.find(plugins, &(&1["id"] == id))
  end
end
