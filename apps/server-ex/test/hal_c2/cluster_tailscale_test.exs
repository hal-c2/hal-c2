defmodule HalC2.Cluster.TailscaleTest do
  # The `tailscale` command is application config.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Test.FakeTailscale

  @moduletag :tmp_dir

  test "online peers are tried at their IPv4 address" do
    status = %{
      "Self" => %{"TailscaleIPs" => ["100.67.211.56", "fd7a::1"]},
      "Peer" => %{
        "k1" => %{"Online" => true, "TailscaleIPs" => ["100.66.87.5", "fd7a::2"]},
        "k2" => %{"Online" => false, "TailscaleIPs" => ["100.79.210.10"]},
        "k3" => %{"Online" => true, "TailscaleIPs" => ["fd7a::3"]}
      }
    }

    assert HalC2.Cluster.Tailscale.peers(status) == ["100.66.87.5"]
    assert HalC2.Cluster.Tailscale.peers(%{"BackendState" => "Stopped"}) == []
  end

  describe "a Tailscale daemon that does not answer in time" do
    setup %{tmp_dir: dir} do
      hung = FakeTailscale.hung(dir)
      put_env(:tailscale_command, hung.command)
      put_env(:tailscale_timeout_ms, 1_000)
      %{hung: hung}
    end

    test "discovery lists no peers, says so, and leaves no tailscale running", %{hung: hung} do
      log = capture_log(fn -> assert HalC2.Cluster.Tailscale.addresses() == [] end)
      assert log =~ "The Tailscale check timed out"
      assert [_pid] = FakeTailscale.await_gone(hung)
    end

    test "the MagicDNS name fails as a timed-out check and leaves no tailscale running",
         %{hung: hung} do
      assert {:error, message} = HalC2.TailscaleServe.magic_dns_name()
      assert message =~ "The Tailscale check timed out"
      assert [_pid] = FakeTailscale.await_gone(hung)
    end
  end

  describe "a Tailscale daemon that hangs only on serve status" do
    test "publishing fails as a timed-out check, never serves, and leaves nothing running",
         %{tmp_dir: dir} do
      hung = FakeTailscale.hung(dir, :serve_status)
      put_env(:tailscale_command, hung.command)
      put_env(:tailscale_timeout_ms, 1_000)

      assert {:error, message} = HalC2.TailscaleServe.publish("http://127.0.0.1:3780")
      assert message =~ "The Tailscale check timed out"
      assert message =~ "serve status"
      assert [_pid] = FakeTailscale.await_gone(hung)
      assert FakeTailscale.other_calls(hung) == []
    end
  end

  # Upstream #35539: a stopped Tailscale still names the machine.
  test "the MagicDNS name is only given while Tailscale runs, or cannot say", %{tmp_dir: dir} do
    status = Path.join(dir, "status.json")
    command = Path.join(dir, "tailscale")
    File.write!(command, "#!/bin/sh\ncat \"$(dirname \"$0\")/status.json\"\n")
    File.chmod!(command, 0o755)
    put_env(:tailscale_command, [command])
    self = %{"Self" => %{"DNSName" => "box.tail.ts.net."}}

    for state <- ~w(Stopped NeedsLogin NoState Starting) do
      File.write!(status, JSON.encode!(Map.put(self, "BackendState", state)))
      assert {:error, message} = HalC2.TailscaleServe.magic_dns_name()
      assert message =~ "not running"
    end

    for status_map <- [self, Map.put(self, "BackendState", "Running")] do
      File.write!(status, JSON.encode!(status_map))
      assert HalC2.TailscaleServe.magic_dns_name() == {:ok, "box.tail.ts.net"}
    end
  end

  describe "a Tailscale status larger than the output cap" do
    setup %{tmp_dir: dir} do
      state = Path.join(dir, "state.json")

      File.write!(
        state,
        JSON.encode!(%{"self" => %{"DNSName" => "box.tail.ts.net.", "TailscaleIPs" => []}})
      )

      put_env(:tailscale_command, FakeTailscale.command(state))
      put_env(:tailscale_max_bytes, 50)
    end

    test "the MagicDNS name fails as too large, not as an absent daemon" do
      assert {:error, message} = HalC2.TailscaleServe.magic_dns_name()
      assert message =~ "too large"
      refute message =~ "Could not talk to Tailscale"
    end

    test "discovery lists no peers and says the output was too large" do
      log = capture_log(fn -> assert HalC2.Cluster.Tailscale.addresses() == [] end)
      assert log =~ "too large"
    end
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end
end
