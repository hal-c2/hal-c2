defmodule HalC2.TailscaleServeTest do
  # The `tailscale` command and the tailnet that answers are application config.
  use ExUnit.Case, async: false

  alias HalC2.Test.{FakeTailscale, TailnetFront}
  alias HalC2.Test.Mc.World
  alias HalC2.TailscaleServe

  @moduletag :tmp_dir
  @name "box.tail.ts.net"
  @id "this-mc"
  @own JSON.encode!(%{"environmentId" => "this-mc"})
  @other JSON.encode!(%{"environmentId" => "another-mc"})

  defp serving(state), do: JSON.decode!(File.read!(state))["serve"] || %{}

  describe "what Serve forwards to" do
    test "the address the MC is bound to, and loopback when it listens on all of them" do
      for {host, origin} <- [
            {nil, "http://127.0.0.1:3780"},
            {"0.0.0.0", "http://127.0.0.1:3780"},
            {"::", "http://127.0.0.1:3780"},
            {"100.64.0.10", "http://100.64.0.10:3780"},
            {"::1", "http://[::1]:3780"},
            {"fd7a::2", "http://[fd7a::2]:3780"}
          ] do
        assert HalC2.RuntimeRecord.origin(host, 3780) == origin
      end
    end

    test "reaches tailscale whole, an IPv6 address in its brackets", %{tmp_dir: dir} do
      state = TailnetFront.join(dir, @name, %{}, @own)

      for {origin, port} <- [{"http://[fd7a::2]:3780", 443}, {"http://100.64.0.10:3780", 8443}] do
        base = TailscaleServe.base_url(@name, port)
        assert {:ok, ^base} = TailscaleServe.publish(origin, port, @id)
        assert serving(state)["#{@name}:#{port}"] == origin
      end
    end
  end

  describe "an address that does not answer as this MC" do
    test "is refused and its new mapping taken down", %{tmp_dir: dir} do
      for answer <- [@other, "<html>a login page</html>", "[]", "{}"] do
        state = TailnetFront.join(dir, @name, %{}, answer)

        assert {:error, message} = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
        assert message =~ "cannot be reached over Tailscale at https://#{@name}"
        assert message =~ "not this MC"
        assert serving(state) == %{}
      end
    end

    test "is refused while an id that could not be read matches nothing", %{tmp_dir: dir} do
      TailnetFront.join(dir, @name, %{}, JSON.encode!(%{"environmentId" => ""}))
      assert {:error, _} = TailscaleServe.publish("http://127.0.0.1:3780", 443, "")
    end

    test "keeps the mapping that was there before, and others", %{tmp_dir: dir} do
      serve = %{"#{@name}:443" => "http://127.0.0.1:3780", "#{@name}:8443" => "http://10.0.0.9"}
      state = TailnetFront.join(dir, @name, %{"serve" => serve}, @other)

      assert {:error, message} = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
      assert serving(state) == serve
      assert message =~ "already had this mapping"
      assert message =~ "`tailscale serve --https=443 --set-path=/ off`"
    end

    test "is said to not answer once the wait is over", %{tmp_dir: dir} do
      state = TailnetFront.join(dir, @name)
      World.put_app_env(:tailscale_probe, connect: {"127.0.0.1", 1}, ms: 100)

      assert {:error, message} = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
      assert message =~ "nothing answered there within 1 seconds (connection refused)"
      assert message =~ "first certificate can take longer"
      assert serving(state) == %{}
    end

    test "is refused when its certificate is another name's", %{tmp_dir: dir} do
      state = TailnetFront.join(dir, @name)
      probe = TailnetFront.start(state, "elsewhere.tail.ts.net", @own)
      World.put_app_env(:tailscale_probe, Keyword.put(probe, :ms, 300))

      assert {:error, message} = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
      assert message =~ "TLS"
      assert serving(state) == %{}
    end
  end

  # Under userspace networking the machine has no route to its own tailnet address, though
  # other devices have one.
  test "an address the machine itself cannot reach is handed out unasked", %{tmp_dir: dir} do
    for {tun, reaches_itself} <- [{false, false}, {true, true}] do
      state = TailnetFront.join(dir, @name, %{"tun" => tun})
      World.put_app_env(:tailscale_probe, connect: {"127.0.0.1", 1}, ms: 100)
      result = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)

      if reaches_itself do
        assert {:error, _} = result
        assert serving(state) == %{}
      else
        assert {:ok, "https://#{@name}"} == result
        assert serving(state) == %{"#{@name}:443" => "http://127.0.0.1:3780"}
      end
    end
  end

  test "an address that answers a new connection once one has hung is no failure",
       %{tmp_dir: dir} do
    state = TailnetFront.join(dir, @name, %{}, {:late, @own})
    probe = Application.fetch_env!(:hal_c2, :tailscale_probe)
    World.put_app_env(:tailscale_probe, Keyword.put(probe, :ms, 300))

    assert {:ok, "https://#{@name}"} == TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
    assert serving(state) == %{"#{@name}:443" => "http://127.0.0.1:3780"}
  end

  test "a tailnet with HTTPS off is refused before anything is served", %{tmp_dir: dir} do
    # A daemon that lists no capabilities says nothing either way.
    for {allowed, refused} <- [{%{"funnel" => nil}, true}, {%{"https" => nil}, false}] do
      state = TailnetFront.join(dir, @name, %{"self" => %{"CapMap" => allowed}}, @own)
      result = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)

      if refused do
        assert {:error, "HTTPS is off for this tailnet" <> _} = result
        assert serving(state) == %{}
      else
        assert {:ok, "https://#{@name}"} == result
      end
    end
  end

  test "a Tailscale that only proxies to loopback says which address it refused", %{tmp_dir: dir} do
    state = TailnetFront.join(dir, @name, %{"loopback_only" => true}, @own)

    assert {:error, message} = TailscaleServe.publish("http://192.168.1.20:3780", 443, @id)
    assert message =~ "bound to 192.168.1.20."
    assert message =~ "HAL_C2_MC_HOST=127.0.0.1"
    assert message =~ "HAL_C2_MC_HOST=0.0.0.0"
    assert serving(state) == %{}

    assert {:ok, _} = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
  end

  test "another failure of serve keeps Tailscale's own words", %{tmp_dir: dir} do
    script = Path.join(dir, "tailscale")

    File.write!(script, """
    #!/bin/sh
    case "$*" in
      "status --json") echo '{"Self":{"DNSName":"#{@name}."}}' ;;
      "serve status --json") echo '{}' ;;
      *) echo "Access denied: serve config denied" >&2; exit 1 ;;
    esac
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:tailscale_command, [script])

    assert {:error, message} = TailscaleServe.publish("http://192.168.1.20:3780", 443, @id)
    assert message =~ "by hand to see why"
    assert message =~ "Access denied: serve config denied"
    refute message =~ "HAL_C2_MC_HOST"
  end

  test "a summary past the output limit is no failure", %{tmp_dir: dir} do
    TailnetFront.join(dir, @name, %{"summary_bytes" => 9 * 1024 * 1024}, @own)
    assert {:ok, _} = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
  end

  test "a mapping made by a serve that then hung stands if it answers, and is taken down if not",
       %{tmp_dir: dir} do
    # Long enough for the stand-in to have started and made the mapping.
    World.put_app_env(:tailscale_serve_timeout_ms, round(2_000 * HalC2.Test.Wait.scale()))

    state = TailnetFront.join(dir, @name, %{"serve_hangs" => true}, @own)
    assert {:ok, "https://#{@name}"} == TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
    assert serving(state) == %{"#{@name}:443" => "http://127.0.0.1:3780"}

    state = TailnetFront.join(dir, @name, %{"serve_hangs" => true}, @other)
    assert {:error, message} = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
    assert message =~ "not this MC"
    assert serving(state) == %{}
  end

  test "a serve that hangs is stopped and said so", %{tmp_dir: dir} do
    hung = FakeTailscale.hung(dir, :serve)
    World.put_app_env(:tailscale_command, hung.command)
    World.put_app_env(:tailscale_serve_timeout_ms, 500)

    assert {:error, message} = TailscaleServe.publish("http://127.0.0.1:3780", 443, @id)
    assert message =~ "Tailscale could not publish this MC on HTTPS port 443"
    assert [_pid] = FakeTailscale.await_gone(hung)
  end
end
