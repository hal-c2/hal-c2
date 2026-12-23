defmodule HalC2.Attachments.AppIconTest do
  # The stand-in Mac is found through the OS environment, which tests share.
  use ExUnit.Case, async: false

  alias HalC2.Attachments.AppIcon

  @moduletag :tmp_dir
  @hour 60 * 60_000
  @tools_env "FAKE_MAC_DIR"

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    fake = Path.expand("../../support/fake_mac.sh", __DIR__)
    for tool <- ~w(mdfind mdls plutil sips), do: File.ln_s!(fake, Path.join(bin, tool))
    File.write!(Path.join(dir, "calls.log"), "")
    File.write!(Path.join(dir, "mdfind.out"), "")

    System.put_env(@tools_env, dir)

    before =
      for key <- [:home, :host_os, :mac_tools_dir], do: {key, Application.get_env(:hal_c2, key)}

    Application.put_env(:hal_c2, :home, Path.join(dir, "mc"))
    Application.put_env(:hal_c2, :host_os, :darwin)
    Application.put_env(:hal_c2, :mac_tools_dir, bin)

    on_exit(fn ->
      System.delete_env(@tools_env)

      for {key, value} <- before do
        if value == nil,
          do: Application.delete_env(:hal_c2, key),
          else: Application.put_env(:hal_c2, key, value)
      end
    end)

    start_supervised!(AppIcon)
    :ok
  end

  defp app(name), do: %{"_tag" => "display-name", "displayName" => name}

  defp install(dir, name) do
    bundle = Path.join(dir, name <> ".app")
    resources = Path.join([bundle, "Contents", "Resources"])
    File.mkdir_p!(resources)
    File.write!(Path.join(resources, "AppIcon.icns"), name)
    File.write!(Path.join(dir, "mdfind.out"), bundle <> "\n")
  end

  defp searches(dir) do
    dir
    |> Path.join("calls.log")
    |> File.read!()
    |> String.split("\n")
    |> Enum.count(&String.starts_with?(&1, "mdfind\t"))
  end

  test "an app the host does not have is searched for once an hour", %{tmp_dir: dir} do
    assert AppIcon.resolve(app("Sample"), 0) == nil
    install(dir, "Sample")
    assert AppIcon.resolve(app("Sample"), @hour - 1) == nil
    assert searches(dir) == 1

    assert AppIcon.resolve(app("Sample"), @hour) =~ "native-app-icons"
    assert searches(dir) == 2
  end

  test "an icon found is searched for again once its file is gone", %{tmp_dir: dir} do
    install(dir, "Sample")
    icon = AppIcon.resolve(app("Sample"), 0)
    assert AppIcon.resolve(app("Sample"), 1) == icon
    assert searches(dir) == 1

    File.rm!(icon)
    assert AppIcon.resolve(app("Sample"), 2) == icon
    assert File.read!(icon) == "Sample"
    assert searches(dir) == 2
  end

  test "clients asking at the same moment share one search", %{tmp_dir: dir} do
    install(dir, "Sample")

    icons =
      1..5
      |> Enum.map(fn _ -> Task.async(fn -> AppIcon.resolve(app("Sample")) end) end)
      |> Task.await_many(30_000)

    assert [icon] = Enum.uniq(icons)
    assert File.regular?(icon)
    assert searches(dir) == 1
  end

  @tag :capture_log
  test "a search that fails answers none, and the next client searches again", %{tmp_dir: dir} do
    # A name that is no text cannot be put in a query.
    assert AppIcon.resolve(%{"_tag" => "app-id", "appId" => 1}, 0) == nil
    assert :ets.info(AppIcon, :size) == 0
    install(dir, "Sample")
    assert AppIcon.resolve(app("Sample"), 0)
  end

  test "only the 256 apps searched for last are kept", %{tmp_dir: dir} do
    # A name with nothing to search for is answered without a command, so 257 are cheap.
    unnamed = &%{"_tag" => "unknown", "n" => &1}
    for n <- 1..256, do: assert(AppIcon.resolve(unnamed.(n), n) == nil)
    assert :ets.info(AppIcon, :size) == 256
    kept = MapSet.new(:ets.tab2list(AppIcon))

    assert AppIcon.resolve(app("Sample"), 300) == nil
    assert :ets.info(AppIcon, :size) == 256

    assert [{_key, nil, until}] =
             MapSet.to_list(MapSet.difference(kept, MapSet.new(:ets.tab2list(AppIcon))))

    # The one searched for first went.
    assert until == @hour + 1
    assert AppIcon.resolve(app("Sample"), 301) == nil
    assert searches(dir) == 1
  end
end
