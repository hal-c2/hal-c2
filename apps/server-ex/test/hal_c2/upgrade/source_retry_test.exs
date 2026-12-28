defmodule HalC2.Upgrade.SourceRetryTest do
  @moduledoc """
  A release location whose gateway is away for a moment (`HalC2.Upgrade.Source`) is asked
  again; one that stays away, or has no such file, is not waited on for long.
  """
  use ExUnit.Case, async: false

  alias HalC2.Test.ReleaseHost
  alias HalC2.Upgrade
  alias HalC2.Upgrade.Source

  @moduletag :tmp_dir
  @platform "darwin-arm64"
  @version "2.0.0"
  @name "hal-c2-mc-2.0.0-darwin-arm64.tar.gz"

  setup %{tmp_dir: dir} do
    # `HAL_C2_UPGRADE_URL` would win over the host of the test.
    url = System.get_env("HAL_C2_UPGRADE_URL")
    System.delete_env("HAL_C2_UPGRADE_URL")
    on_exit(fn -> if url, do: System.put_env("HAL_C2_UPGRADE_URL", url) end)

    ReleaseHost.put(:home, dir)
    ReleaseHost.put(:upgrade_retry_ms, [1, 1])

    archive = Path.join(dir, "bundle.tar.gz")
    manifest = JSON.encode!(%{"version" => @version, "marker" => "whole"})
    entry = {~c"releases/#{@version}/upgrade.json", manifest}
    :ok = :erl_tar.create(String.to_charlist(archive), [entry], [:compressed])
    %{archive: archive}
  end

  for status <- [502, 503, 504] do
    test "each file is asked for again after a #{status}", %{archive: archive} do
      ReleaseHost.start(archive, @name, fn _name, count ->
        if count == 1, do: unquote(status), else: :ok
      end)

      assert {:ok, unpacked} = Source.fetch(@version, @platform)
      assert Upgrade.manifest(unpacked)["marker"] == "whole"

      for file <- [@name <> ".sha256", @name <> ".minisig", @name],
          do: assert_received({:release_host, ^file, 2})
    end
  end

  test "one that stays away is given up on, and says what it answered", %{archive: archive} do
    ReleaseHost.start(archive, @name, fn name, _count -> if name == @name, do: 504, else: :ok end)

    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "#{@name} answered 504"
    assert_received {:release_host, @name, 3}
    refute_received {:release_host, @name, 4}
    assert Path.wildcard(Path.join(Source.cache_dir(@version), "*.tar.gz*")) == []
  end

  test "a file that is not there is asked for once", %{archive: archive} do
    ReleaseHost.start(archive, @name, fn _name, _count -> 404 end)

    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "no checksum at"
    assert_received {:release_host, _, 1}
    refute_received {:release_host, _, _}
  end
end
