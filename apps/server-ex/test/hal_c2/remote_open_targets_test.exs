defmodule HalC2.RemoteOpenTargetsTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.FakeTailscale
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  test "SSH on the tailnet address alone is named from one reading of the status", %{tmp_dir: dir} do
    # 127.0.0.2 stands in for the tailnet address: not one of the loopbacks asked first.
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 2})
    {:ok, port} = :inet.port(socket)
    state = Path.join(dir, "tailscale.json")
    self = %{"DNSName" => "box.tail.ts.net.", "TailscaleIPs" => ["127.0.0.2"]}
    File.write!(state, JSON.encode!(%{"self" => self}))

    World.put_app_env(:remote_open_ssh_port, port)
    World.put_app_env(:remote_open_budget_ms, 60_000)
    World.put_app_env(:tailscale_timeout_ms, 60_000)
    World.put_app_env(:tailscale_command, FakeTailscale.command(state))

    assert HalC2.RemoteOpenTargets.targets() ==
             [%{"kind" => "tailscale", "host" => "box.tail.ts.net"}]

    assert FakeTailscale.calls_of(state) == ["status --json"]
  end
end
