defmodule HalC2.ManagedPolicy.ClientsTest do
  # A policy whose `limits.clients` leaves out `remote`: what the MC listens on, answers and
  # hands out. Who is unpaired, and when, is `prop/hal_c2/auth_policy_prop_test.exs`.
  use ExUnit.Case, async: false

  alias HalC2.{Cluster, ManagedPolicy, OpenShell, Pair, Web}
  alias HalC2.Test.{FakeOpenShell, Policy}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @said "Acme's policy does not allow connecting from other devices."

  setup %{tmp_dir: dir} do
    # No program of this machine's answers for Tailscale.
    before =
      for key <- [:home, :host, :tailscale_command],
          do: {key, Application.fetch_env(:hal_c2, key)}

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :tailscale_command, [Path.join(dir, "no-tailscale")])

    on_exit(fn ->
      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    :ok
  end

  test "an address others could reach becomes loopback, and one they could not stays", ctx do
    addresses = [nil, "127.0.0.1", "127.0.0.5", "::1", "0.0.0.0", "::", "192.0.2.1"]

    hosts = fn ->
      for host <- addresses do
        if host,
          do: Application.put_env(:hal_c2, :host, host),
          else: Application.delete_env(:hal_c2, :host)

        Web.host()
      end
    end

    assert hosts.() == addresses
    limit(ctx, ["desktop", "remote"])
    assert hosts.() == addresses
    limit(ctx, ["desktop", "local-browser"])
    loopback = "127.0.0.1"
    assert hosts.() == [nil, loopback, "127.0.0.5", "::1", loopback, loopback, loopback]

    # The last of them, an address this machine does not have, is no more than loopback.
    assert %{start: {_, _, [options]}} = Web.child_spec([])
    assert options[:ip] == {127, 0, 0, 1}
    assert Web.base_url() =~ "http://127.0.0.1:"
    assert Web.direct_endpoints() == []
    assert HalC2.RuntimeRecord.record()["host"] == loopback
  end

  test "a request a proxy on this machine passes on is refused", ctx do
    asked = fn host, headers ->
      conn = Plug.Test.conn(:get, "http://#{host}/.well-known/hal-c2/proof")
      headers = [{"host", host} | headers]

      conn =
        Enum.reduce(headers, conn, fn {k, v}, conn ->
          %{conn | req_headers: [{k, v} | conn.req_headers]}
        end)

      Web.remote_refusal(conn)
    end

    remote = [
      {"box.example.ts.net", []},
      {"192.0.2.1:3780", []},
      {"127.0.0.1:3780", [{"x-forwarded-for", "192.0.2.9"}]},
      {"localhost:3780", [{"tailscale-user-login", "ana@example.com"}]}
    ]

    for {host, headers} <- remote, do: assert(asked.(host, headers) == nil)
    limit(ctx, ["desktop"])
    for {host, headers} <- remote, do: assert(asked.(host, headers) == @said, host)

    for host <- ["127.0.0.1:3780", "localhost", "[::1]:3780"],
        do: assert(asked.(host, []) == nil, host)

    conn = Plug.Test.conn(:get, "http://box.example.ts.net/.well-known/hal-c2/environment")
    assert %{status: 403, resp_body: @said} = HalC2.Web.Entry.call(conn, HalC2.Web.Entry.init([]))
  end

  test "a command beside the MC hands out no access, and goes by the policy as it is now", ctx do
    write(ctx, ["desktop"])
    # The MC of this VM has not read it.
    assert ManagedPolicy.current() == nil

    for args <- [[], ["http://192.0.2.1:3780"], ["--tailscale"]],
        do: assert(Pair.command(args) == {:error, @said})

    assert_raise Mix.Error, @said, fn -> Mix.Tasks.HalC2.Auth.run(["session", "issue", "ci"]) end
    refute File.exists?(Path.join(ctx.tmp_dir, "hal-c2.sqlite"))

    Policy.deploy(ctx.tmp_dir, "{")
    assert {:error, message} = Pair.command([])
    assert message =~ "cannot use the managed policy"

    Policy.remove()
    assert {:ok, [link | _]} = Pair.command(["http://127.0.0.1:3780"])
    assert link =~ "/pair#token="
  end

  test "the MC is not published to the tailnet", ctx do
    limit(ctx, ["desktop"])
    assert Web.address(%{"tailscale" => true}) == {:error, {:tailscale, @said}}
  end

  defmodule Transport do
    @moduledoc false
    def start(_dir, _id), do: :ok
    def connected, do: []
    def allow(_ids), do: :ok
    def disconnect(_mc), do: :ok
    def send(_mc, _message), do: :ok
    def version_changed(_dir), do: :ok
  end

  test "the cluster is off, and its members are kept for when the policy goes", ctx do
    Application.put_env(:hal_c2, :cluster_transport, Transport)
    on_exit(fn -> Application.delete_env(:hal_c2, :cluster_transport) end)
    start_supervised!({HalC2.Store, path: HalC2.Store.home_path()})
    start_supervised!(HalC2.Auth)
    start_supervised!(Cluster)
    entry = %{"id" => "m1", "fingerprint" => String.duplicate("a", 64), "version" => "1.0.0"}
    {:ok, _} = Cluster.admit(entry)
    assert [{"m1", _}] = Cluster.peers()

    restart = fn ->
      for service <- [HalC2.Auth, Cluster], do: :ok = stop_supervised(service)
      for service <- [HalC2.Auth, Cluster], do: start_supervised!(service)
    end

    limit(ctx, ["desktop"])
    restart.()
    assert Cluster.status() == %{"clustered" => false, "reason" => "managed_policy"}
    assert Cluster.peers() == []

    for {:error, reason} <- [Cluster.admit(entry), Cluster.join("x"), Cluster.invite()] do
      assert Cluster.reason(reason) == "managed_policy"
      assert Cluster.describe(reason) == @said
    end

    assert Cluster.describe("managed_policy") == @said
    # No certificate of a member's is admitted.
    assert :ets.tab2list(Cluster) == []

    Policy.remove()
    :ok = ManagedPolicy.load()
    restart.()
    assert %{"clustered" => true, "members" => [%{"id" => "m1"}]} = Cluster.status()
  end

  test "the report broker of review sandboxes listens on loopback, whatever is set", ctx do
    FakeOpenShell.put_env(
      home: Path.join(ctx.tmp_dir, "mc"),
      openshell_broker: [bind: "192.0.2.1"]
    )

    OpenShell.put_state(%{"driver" => "docker"})
    limit(ctx, ["desktop"])
    assert {:ok, _reached, pid} = OpenShell.Broker.listen()
    assert {:ok, {{127, 0, 0, 1}, _port}} = ThousandIsland.listener_info(pid)
  end

  defp write(ctx, clients),
    do: Policy.deploy(ctx.tmp_dir, Policy.document(%{}, %{"limits" => %{"clients" => clients}}))

  defp limit(ctx, clients) do
    write(ctx, clients)
    assert ManagedPolicy.load() == :ok
  end
end
