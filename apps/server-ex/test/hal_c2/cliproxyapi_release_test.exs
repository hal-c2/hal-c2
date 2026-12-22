Code.require_file("../../../../plugins/cliproxyapi/mc/release.ex", __DIR__)

defmodule HalC2.CliProxyApiReleaseTest do
  use ExUnit.Case, async: true

  alias HalC2Plugins.CliProxyApi.Release

  test "a version with a leading zero is not plain, so comparing it never raises" do
    refute Release.plain?("08.1.3")
    refute Release.plain?("8.01.3")
    refute Release.newer?("08.1.3", "8.1.35")
    refute Release.newer?("8.1.35", "8.1.035")
    assert Release.plain?("8.1.0")
    assert Release.newer?("8.1.36", "8.1.35")
  end
end
