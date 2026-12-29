defmodule HalC2.Steps.Connections.Cluster do
  @moduledoc """
  Steps for `features/connections/cluster.feature`.

  The trust, joining and discovery scenarios boot each machine as an unnamed `:peer`
  VM with the boot flags a release gives it, running the whole MC on its own
  loopback address and driven over stdio, so the test VM never joins their cluster.
  They cluster through the same commands a user runs (`HalC2.Cluster.Command`). The
  sidebar, streaming, upload and device scenarios make the scenario's MC a
  distributed MC and start the second member as a peer running the whole
  application, as `test/hal_c2/cluster_test.exs` does.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.{Mc, WsClient}
  alias HalC2.Test.Mc.World

  @tailnet_name "box.tail5e3a.ts.net"
  @other_version "999.0.0"
  @valid_address "such as http://192.168.1.20:3780"

  @simulator %{
    "id" => "SIM-1",
    "name" => "iPhone 16",
    "version" => "iOS 18.0",
    "platform" => "ios",
    "physical" => false,
    "booted" => true
  }

  # --- an MC on its own --------------------------------------------------------------

  step "an MC starts", context do
    context |> machine(:a) |> boot(:a)
  end

  step "it has its own certificate, named after its environment", context do
    a = context.machines.a
    dir = HalC2.Cluster.dir(:peer.call(a.peer, HalC2.Paths, :data_dir, []))
    cert = X509.Certificate.from_pem!(File.read!(Path.join(dir, "mc.pem")))

    assert a.id == :peer.call(a.peer, HalC2.Environment, :id, [])
    assert X509.Certificate.subject(cert, "CN") == ["#{a.id}.hal-c2"]
    assert X509.Certificate.issuer(cert) == X509.Certificate.subject(cert)
    assert mode(Path.join(dir, "mc.key")) == 0o600
    assert :peer.call(a.peer, :erlang, :node, []) == HalC2.Cluster.mc_name(a.id)
    context
  end

  step "it listens for members over TLS on the cluster port without a port mapper", context do
    a = context.machines.a
    assert :peer.call(a.peer, HalC2.Cluster.Epmd, :listen_port, []) == context.cluster_port

    assert :peer.call(a.peer, Application, :get_env, [:kernel, :epmd_module]) ==
             HalC2.Cluster.Epmd

    # Anyone may reach the port, but only over TLS with a member's certificate.
    assert {:tls_alert, _} = handshake(context, a, verify: :verify_none)
    context
  end

  step "its cluster has only itself", context do
    status = status(context.machines.a)
    assert status["clustered"]
    assert status["label"] == "member-a"
    assert status["addresses"] == ["#{context.machines.a.address}:#{context.cluster_port}"]
    assert status["members"] == []
    context
  end

  # --- joining ------------------------------------------------------------------------

  step "two MCs that are not clustered", context do
    context |> machine(:a) |> boot(:a) |> machine(:b) |> boot(:b)
  end

  step "the user joins the second to the first with a cluster invite from the first", context do
    %{a: a, b: b} = context.machines
    Map.put(context, :joined, command(b, ["join", invite(a)]))
  end

  step "each lists the other as a member", context do
    %{a: a, b: b} = context.machines
    assert [%{"id" => b_id, "label" => "member-b"}] = status(a)["members"]
    assert [%{"id" => a_id, "label" => "member-a"}] = status(b)["members"]
    assert {a_id, b_id} == {a.id, b.id}
    context
  end

  step "they are connected without restarting", context do
    %{a: a, b: b} = context.machines
    assert await_connected(a, b)
    assert await_connected(b, a)
    # The same VMs that were running before the join.
    assert Process.alive?(a.peer) and Process.alive?(b.peer)
    context
  end

  step "the command lists both machines as connected", context do
    %{a: a, b: b} = context.machines
    assert {:ok, text} = context.joined
    assert text =~ "This machine: member-b (#{b.id})"
    assert text =~ "  member-a (#{a.id}): connected"
    assert {:ok, text} = command(a, ["status"])
    assert text =~ "  member-b (#{b.id}): connected"
    context
  end

  step "the user joins the second with an admin pairing link from the first that names the first's certificate",
       context do
    %{a: a, b: b} = context.machines

    {:ok, %{"credential" => token}} =
      auth(a, :create_pairing_link, [%{"scopes" => ["access:write"], "label" => "Admin"}])

    link = "#{origin(a)}/?token=#{token}#fingerprint=#{fingerprint(a)}"
    Map.put(context, :joined, command(b, ["join", link]))
  end

  step "the user joins the second with an admin pairing link from the first that names no certificate",
       context do
    %{a: a, b: b} = context.machines

    {:ok, %{"credential" => token}} =
      auth(a, :create_pairing_link, [%{"scopes" => ["access:write"], "label" => "Admin"}])

    Map.put(context, :joined, command(b, ["join", "#{origin(a)}/?token=#{token}"]))
  end

  step "the join is refused because the link is not a cluster invite", context do
    %{a: a, b: b} = context.machines
    assert {:error, message} = context.joined
    assert message =~ "not a cluster invite"
    assert status(a)["members"] == []
    assert status(b)["members"] == []
    context
  end

  step "the first makes a cluster invite", context do
    Map.put(context, :invite, invite(context.machines.a))
  end

  step "Tailscale serves the second at the machine's tailnet HTTPS name", context do
    serve = %{"#{@tailnet_name}:443" => origin(context.machines.b)}
    [_, "FAKE_TAILSCALE_STATE=" <> state, _] = context.machines.a.tailscale

    File.write!(
      state,
      JSON.encode!(%{"self" => %{"DNSName" => @tailnet_name <> "."}, "serve" => serve})
    )

    probe = HalC2.Test.TailnetFront.start(state, @tailnet_name)
    setting = [:hal_c2, :tailscale_probe, probe]
    :ok = :peer.call(context.machines.a.peer, Application, :put_env, setting)
    Map.put(context, :tailscale_state, state)
  end

  step "the first makes a cluster invite over Tailscale", context do
    assert {:ok, text} = command(context.machines.a, ["invite", "--tailscale"])
    Map.put(context, :invite, printed_link(text))
  end

  step "the invite points at the tailnet name on the first's own port", context do
    port = URI.parse(origin(context.machines.a)).port
    assert String.starts_with?(context.invite, "https://#{@tailnet_name}:#{port}/#token=")
    assert served(context)["#{@tailnet_name}:#{port}"] == origin(context.machines.a)
    context
  end

  step "the tailnet HTTPS name still reaches the second", context do
    assert served(context)["#{@tailnet_name}:443"] == origin(context.machines.b)
    context
  end

  step "the invite carries the fingerprint of the first's certificate", context do
    assert pin(context.invite) == fingerprint(context.machines.a)
    context
  end

  step "nothing of the invite is in the part of its link a browser sends", context do
    a = context.machines.a
    {token, invite, pin} = invite_parts(context.invite)
    assert auth(a, :cluster_invite?, [invite])
    assert is_binary(token) and pin == fingerprint(a)

    [sent, _fragment] = String.split(context.invite, "#")
    assert sent == origin(a) <> "/"
    context
  end

  step "the user runs the command an invite from the first prints on a computer", context do
    {:ok, text} = command(context.machines.a, ["invite"])
    [_, line] = Regex.run(~r/^  (hal-c2-service cluster join .+)$/m, text)

    # Stands in for the service and prints what a shell hands it, a word to a line.
    bin = Mc.tmp_dir(context.mc, "invite-bin")
    service = Path.join(bin, "hal-c2-service")
    File.write!(service, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
    File.chmod!(service, 0o755)

    path = bin <> ":" <> System.get_env("PATH")
    {output, status} = System.cmd("sh", ["-c", line], env: [{"PATH", path}])
    Map.merge(context, %{invite: printed_link(text), ran: {status, output}})
  end

  step "the service is given the whole link", context do
    assert context.ran == {0, "cluster\njoin\n#{context.invite}\n"}
    assert {token, invite, pin} = invite_parts(context.invite)
    assert is_binary(token) and is_binary(invite) and is_binary(pin)
    context
  end

  step "the user joins the second with an invite from the first that has its token in the query",
       context do
    %{a: a, b: b} = context.machines
    {token, invite, pin} = invite_parts(invite(a))
    link = "#{origin(a)}/?token=#{token}&invite=#{invite}#fingerprint=#{pin}"
    Map.put(context, :joined, command(b, ["join", link]))
  end

  step "the user joins the second with an invite from the first that has another token in the query",
       context do
    %{a: a, b: b} = context.machines
    invite = invite(a)
    link = String.replace(invite, "/#", "/?token=another#")
    assert link != invite
    context |> Map.put(:invite, invite) |> Map.put(:joined, command(b, ["join", link]))
  end

  step "the join is refused because the link holds two different invites", context do
    assert {:error, message} = context.joined
    assert message =~ "two different invites"
    {token, _invite, _pin} = invite_parts(context.invite)
    refute message =~ token
    context
  end

  step "the invite itself is not spent", context do
    {_token, invite, _pin} = invite_parts(context.invite)
    assert auth(context.machines.a, :cluster_invite?, [invite])
    context
  end

  step "the user joins the second with an invite from the first that names another certificate",
       context do
    %{a: a, b: b} = context.machines
    link = String.replace(invite(a), fingerprint(a), fingerprint(b))
    Map.put(context, :joined, command(b, ["join", link]))
  end

  step "the join is refused because the machine that answered is not the one the invite is from",
       context do
    assert {:error, message} = context.joined
    assert message =~ "not the one the invite is from"
    context
  end

  step "the second lists no other member", context do
    b = context.machines.b
    assert status(b)["members"] == []
    assert :peer.call(b.peer, Elixir.Node, :list, []) == []
    context
  end

  # The first really admits the second; a stand-in for the first's HTTP origin then
  # answers the second with a machine of its own added to the members.
  step "the second joins with an invite from the first whose answer was changed on the way to add a machine",
       context do
    %{a: a, b: b} = context.machines
    {:ok, entry} = :peer.call(b.peer, GenServer, :call, [HalC2.Cluster, :entry])
    {:ok, answer} = :peer.call(a.peer, HalC2.Cluster, :admit, [entry])
    added = %{answer["members"][a.id] | "fingerprint" => fingerprint(b), "label" => "added"}
    answer = put_in(answer["members"]["added"], added)

    {cert, key} = machine_identity(a)

    challenge = fn conn ->
      request = JSON.decode!(conn.assigns.fake_http_body)
      {:ok, response} = HalC2.Cluster.Join.answer(request, cert, key)
      {200, response}
    end

    {base, _log} =
      HalC2.Test.FakeHttp.start(%{
        "/api/cluster/join/challenge" => challenge,
        "/api/cluster/join/admit" => {200, answer}
      })

    link = "#{base}/#token=invite&invite=public&fingerprint=#{fingerprint(a)}"
    Map.put(context, :joined, command(b, ["join", link]))
  end

  step "the second connects to the first", context do
    %{a: a, b: b} = context.machines
    assert {:ok, _} = context.joined
    assert await_connected(b, a)
    context
  end

  step "the second does not list the added machine", context do
    %{a: a, b: b} = context.machines
    assert [%{"id" => id}] = status(b)["members"]
    assert id == a.id
    context
  end

  step "the join is refused because the link cannot add machines", context do
    assert {:error, message} = context.joined
    assert message =~ "cannot add machines to a cluster"
    context
  end

  step "neither lists the other", context do
    %{a: a, b: b} = context.machines
    assert status(a)["members"] == []
    assert status(b)["members"] == []
    assert :peer.call(a.peer, Elixir.Node, :list, []) == []
    context
  end

  step "a cluster invite from the first of two MCs that are not clustered", context do
    context = context |> machine(:a) |> boot(:a) |> machine(:b) |> boot(:b)
    Map.put(context, :invite, invite(context.machines.a))
  end

  step "the second joins with it over a network someone else can read", context do
    observed_join(context)
  end

  step "the invite's secret never crosses the network", context do
    {token, _id, _pin} = invite_parts(context.invite)

    for request <- HalC2.Test.FakeHttp.requests(context.observer) do
      refute inspect(request) =~ token
      refute request["authorization"]
    end

    context
  end

  step "the first admits the second because its request was made with that secret", context do
    %{a: a, b: b} = context.machines
    assert {:ok, _} = context.joined
    assert [%{"id" => id}] = status(a)["members"]
    assert id == b.id

    request =
      Enum.find(HalC2.Test.FakeHttp.requests(context.observer), fn request ->
        request["path"] == "/api/cluster/join/admit"
      end)

    assert %{"proof" => _} = JSON.decode!(request["body"])
    {token, _id, _pin} = invite_parts(context.invite)
    refute request["body"] =~ token
    context
  end

  step "the second joins with it and someone on the network swaps in their own certificate",
       context do
    swapped_join(context)
  end

  step "the first refuses the request because it no longer matches the invite's secret",
       context do
    assert {:error, message} = context.joined
    assert message =~ "used already or has expired"
    context
  end

  step "the first admits nobody", context do
    %{a: a, b: b} = context.machines
    assert status(a)["members"] == []
    {_token, id, _pin} = invite_parts(context.invite)
    assert :peer.call(a.peer, HalC2.Auth, :cluster_invite?, [id])
    assert status(b)["members"] == []
    context
  end

  step "the second joins with it", context do
    stand_in_join(context)
  end

  step "the second talks only to a machine holding the certificate the invite names", context do
    assert {:error, message} = context.joined
    assert message =~ "not the one the invite is from"

    refute Enum.any?(HalC2.Test.FakeHttp.requests(context.observer), fn request ->
             request["path"] == "/api/cluster/join/admit"
           end)

    context
  end

  step "a machine answering in the first's place learns nothing about the second", context do
    b = context.machines.b

    for request <- HalC2.Test.FakeHttp.requests(context.observer) do
      refute request["body"] =~ b.id
      refute request["body"] =~ fingerprint(b)
      refute request["body"] =~ "member-b"
    end

    context
  end

  # --- from a client ------------------------------------------------------------------

  step "a client of the first asks it for a cluster invite", context do
    a = context.machines.a
    assert {:ok, invite} = client_call(a, :admin, "cluster.invite", %{})
    assert invite["link"] =~ "#{origin(a)}/#token="
    Map.put(context, :invite, invite)
  end

  step "the user asks the first for a cluster invite at each of these addresses:", context do
    refusals =
      for [address] <- context.datatable.raw do
        {address, command(context.machines.a, ["invite", address])}
      end

    Map.put(context, :refusals, refusals)
  end

  step "each is refused, saying what a valid address looks like", context do
    assert context.refusals != []

    for {address, outcome} <- context.refusals do
      assert {:error, message} = outcome, "#{address} was accepted: #{inspect(outcome)}"
      assert message =~ @valid_address, address
    end

    context
  end

  step "a client of the first asks it for a cluster invite at {string}",
       %{args: [address]} = context do
    a = context.machines.a
    Map.put(context, :invited, client_call(a, :admin, "cluster.invite", %{"baseUrl" => address}))
  end

  step "the client is told what a valid address looks like", context do
    assert {:error, message, %{"_tag" => "ClusterError", "reason" => "invalid_address"}} =
             context.invited

    assert message =~ @valid_address
    context
  end

  step "the first has made no invite", context do
    assert cluster_invites(context.machines.a) == 0
    context
  end

  step "a client of the second joins it with that invite", context do
    b = context.machines.b

    Map.put(
      context,
      :joined,
      client_call(b, :admin, "cluster.join", %{"link" => context.invite["link"]})
    )
  end

  step "the client sees both machines connected", context do
    %{a: a, b: b} = context.machines
    assert {:ok, %{"clustered" => true, "id" => b_id, "members" => [member]}} = context.joined
    assert b_id == b.id
    assert %{"id" => a_id, "label" => "member-a", "connected" => true} = member
    assert a_id == a.id
    context
  end

  step "a client of the first removes the second", context do
    %{a: a, b: b} = context.machines
    Map.put(context, :removed, client_call(a, :admin, "cluster.remove", %{"id" => b.id}))
  end

  step "the client sees the first alone again", context do
    assert {:ok, %{"clustered" => true, "members" => []}} = context.removed
    assert status(context.machines.a)["members"] == []
    context
  end

  step "a client paired with a standard link asks the first for a cluster invite", context do
    a = context.machines.a

    context
    |> Map.put(:invited, client_call(a, :standard, "cluster.invite", %{}))
    |> Map.put(:read, client_call(a, :standard, "cluster.status", %{}))
  end

  step "the MC refuses both, saying access is required", context do
    for {reply, scope} <- [{context.invited, "access:write"}, {context.read, "access:read"}] do
      assert {:error, _message, %{"_tag" => "EnvironmentScopeRequiredError"} = detail} = reply
      assert detail["requiredScope"] == scope
    end

    assert status(context.machines.a)["members"] == []
    context
  end

  step "a client paired for access management without terminal operation asks the first for a cluster invite",
       context do
    a = context.machines.a
    Map.put(context, :invited, client_call(a, :access, "cluster.invite", %{}))
  end

  step "the MC refuses saying terminal operation is required", context do
    assert {:error, _message, %{"_tag" => "EnvironmentScopeRequiredError"} = detail} =
             context.invited

    assert detail["requiredScope"] == "terminal:operate"
    assert status(context.machines.a)["members"] == []
    context
  end

  step "a client with access and terminal scopes asks the first for a cluster invite over HTTP",
       context do
    a = context.machines.a
    assert {200, invite} = http_client_call(a, :admin, "/api/cluster/invite", %{})
    assert invite["link"] =~ "#{origin(a)}/#token="
    Map.put(context, :invite, invite)
  end

  step "a client with access and terminal scopes joins the second with that invite over HTTP",
       context do
    b = context.machines.b

    joined =
      case http_client_call(b, :admin, "/api/cluster/join", %{"link" => context.invite["link"]}) do
        {200, status} -> {:ok, status}
        other -> other
      end

    Map.put(context, :joined, joined)
  end

  step "an MC started without the cluster boot flags", context do
    context |> machine(:a) |> boot(:a, flags: false)
  end

  step "the user joins it to another machine", context do
    link = "http://127.0.0.1:9/?token=unused"
    Map.put(context, :joined, command(context.machines.a, ["join", link]))
  end

  step "the join is refused saying the MC was not started for clustering", context do
    assert {:error, message} = context.joined
    assert message =~ "MC was not started for clustering"
    assert {:ok, "Not clustering: " <> _} = command(context.machines.a, ["status"])
    context
  end

  step "a cluster of two members", context do
    cluster(context, [:a, :b])
  end

  step "a third machine joins through the second member", context do
    context = context |> machine(:c) |> boot(:c)
    %{b: b, c: c} = context.machines
    assert {:ok, _} = command(c, ["join", invite(b)])
    context
  end

  step "all three are connected to each other", context do
    %{a: a, b: b, c: c} = context.machines

    for {m, others} <- [{a, [b, c]}, {b, [a, c]}, {c, [a, b]}], other <- others do
      assert await_connected(m, other)
      assert %{"connected" => true} = Enum.find(status(m)["members"], &(&1["id"] == other.id))
    end

    context
  end

  # --- versions -----------------------------------------------------------------------

  step "the second restarts on another HAL-C2 version", context do
    context |> stop(:b) |> boot(:b, version: @other_version)
  end

  step "the two are connected", context do
    %{a: a, b: b} = context.machines
    assert await_connected(a, b)
    assert await_connected(b, a)
    context
  end

  step "each lists the other as connected, with the version it runs", context do
    %{a: a, b: b} = context.machines
    a_version = :peer.call(a.peer, HalC2.Upgrade, :version, [])
    assert a_version != @other_version

    # Each sends the other its table as it sees the other come up: a call the sender
    # has answered is behind that, and a call to the other made from the sender travels
    # behind it on the same connection.
    status(a)
    status(b)
    assert [%{"connected" => true, "version" => ^a_version}] = remote_status(a, b)["members"]

    assert [%{"connected" => true, "version" => @other_version}] =
             remote_status(b, a)["members"]

    context
  end

  # As `HalC2.Upgrade` does once it has loaded a version in place.
  step "the first moves to another HAL-C2 version in place", context do
    %{a: a, b: b} = context.machines
    assert await_connected(a, b)
    before = connection_id(a, b)
    :peer.call(a.peer, :persistent_term, :put, [{HalC2.Upgrade, :version}, @other_version])
    :ok = :peer.call(a.peer, HalC2.Cluster, :version_changed, [])
    :ok = :peer.call(a.peer, HalC2.Shell, :announce, [])
    Map.put(context, :connection, before)
  end

  step "the two stay connected", context do
    %{a: a, b: b} = context.machines
    # A call the first has answered is behind the version change it was cast.
    status(a)
    assert connection_id(a, b) == context.connection
    context
  end

  step "the second lists the first as connected, with the version the first moved to",
       context do
    %{a: a, b: b} = context.machines
    # The first tells its members as it takes up the version, before it answers this.
    status(a)

    assert [%{"connected" => true, "version" => @other_version}] =
             remote_status(a, b)["members"]

    # Its sidebar descriptor too, which clients read the server's version from.
    :peer.call(a.peer, HalC2.Shell, :version, [])

    :peer.call(a.peer, GenServer, :call, [{HalC2.Shell, HalC2.Cluster.mc_name(b.id)}, :sync])

    descriptor =
      :peer.call(b.peer, HalC2.Shell, :environments, [])
      |> List.keyfind(HalC2.Cluster.mc_name(a.id), 0)
      |> elem(1)

    assert descriptor["serverVersion"] == @other_version
    context
  end

  step "two MCs that are not clustered, the second on another HAL-C2 version", context do
    context |> machine(:a) |> boot(:a) |> machine(:b) |> boot(:b, version: @other_version)
  end

  # --- strangers ----------------------------------------------------------------------

  step "a member of a cluster and an MC that never joined it", context do
    context |> machine(:a) |> boot(:a) |> machine(:stranger) |> boot(:stranger)
  end

  step "the MC tries to connect to the member", context do
    %{a: a, stranger: stranger} = context.machines
    Map.put(context, :connected, connect(context, stranger, a))
  end

  step "the TLS handshake fails", context do
    refute context.connected
    # The same handshake by hand, with the stranger's certificate: the member does not
    # pin it.
    %{a: a, stranger: stranger} = context.machines
    dir = HalC2.Cluster.dir(:peer.call(stranger.peer, HalC2.Paths, :data_dir, []))

    assert {:tls_alert, _} =
             handshake(context, a,
               certfile: to_charlist(Path.join(dir, "mc.pem")),
               keyfile: to_charlist(Path.join(dir, "mc.key")),
               verify: :verify_none
             )

    context
  end

  step "it never joins the cluster", context do
    %{a: a, stranger: stranger} = context.machines
    assert :peer.call(a.peer, Elixir.Node, :list, []) == []
    assert :peer.call(stranger.peer, Elixir.Node, :list, []) == []
    assert status(a)["members"] == []
    context
  end

  step "a machine holding the second's certificate connects to the first as the third",
       context do
    %{a: a, b: b, c: c} = context.machines
    # The first's warnings go to a process there, which hands over the refusal once it
    # is logged; the peer is not distributed, so it cannot send them here.
    code = """
    tap =
      spawn(fn ->
        receive do
          {:await, from, claimed} ->
            # `error_logger` hands the line over as a report of its format and args.
            refused = fn refused ->
              receive do
                {:logged, :error, text} ->
                  if text =~ "disallowed node" and text =~ claimed,
                    do: true,
                    else: refused.(refused)
              after
                5_000 -> false
              end
            end

            send(from, {:refused, refused.(refused)})
        end
      end)

    Process.register(tap, :pin_log_tap)
    config = %{config: %{pid: tap}, level: :warning}
    :ok = :logger.add_handler(:pin_log, HalC2.Test.LogTap, config)
    """

    :peer.call(a.peer, Code, :eval_string, [code])
    Map.put(context, :connected, impostor(context, b, HalC2.Cluster.mc_name(c.id), a))
  end

  step "the first refuses it", context do
    %{a: a, c: c} = context.machines
    refute context.connected
    refute HalC2.Cluster.mc_name(c.id) in :peer.call(a.peer, Elixir.Node, :list, [])
    context
  end

  step "the first logs that it refused a machine claiming to be the third", context do
    claimed = Atom.to_string(HalC2.Cluster.mc_name(context.machines.c.id))

    code = """
    send(:pin_log_tap, {:await, self(), claimed})

    receive do
      {:refused, refused} -> refused
    end
    """

    binding = [claimed: claimed]

    assert {true, _} =
             :peer.call(context.machines.a.peer, Code, :eval_string, [code, binding], 10_000)

    context
  end

  # --- finding members ----------------------------------------------------------------

  step "both restart", context do
    context |> stop(:a) |> stop(:b) |> boot(:a) |> boot(:b)
  end

  step "they connect again at the addresses they reported", context do
    %{a: a, b: b} = context.machines
    assert await_connected(a, b)
    assert await_connected(b, a)
    assert %{"addresses" => [address]} = hd(status(a)["members"])
    assert address == "#{b.address}:#{context.cluster_port}"
    context
  end

  step "a cluster of two members that found the cluster port taken", context do
    context =
      Enum.reduce([:a, :b], context, fn name, context ->
        context = machine(context, name)
        holder = hold(context.machines[name].address, context.cluster_port)
        context |> boot(name) |> Map.update(:holders, [holder], &[holder | &1])
      end)

    %{a: a, b: b} = context.machines
    assert {:ok, _} = command(b, ["join", invite(a)])

    took =
      Map.new(context.machines, fn {name, machine} -> {name, status(machine)["addresses"]} end)

    Map.put(context, :took, took)
  end

  step "they connect again on the ports they took", context do
    %{a: a, b: b} = context.machines
    assert await_connected(a, b)
    assert await_connected(b, a)

    for {name, machine} <- context.machines do
      assert [address] = status(machine)["addresses"]
      assert [address] == context.took[name]
      refute address == "#{machine.address}:#{context.cluster_port}"
    end

    context
  end

  step "the cluster port is free again and both restart", context do
    context = context |> stop(:a) |> stop(:b)
    for holder <- context.holders, do: release(holder)
    context |> boot(:a) |> boot(:b)
  end

  step "they connect again on the cluster port", context do
    %{a: a, b: b} = context.machines
    assert await_connected(a, b)
    assert await_connected(b, a)

    for machine <- [a, b],
        do: assert(status(machine)["addresses"] == ["#{machine.address}:#{context.cluster_port}"])

    context
  end

  step "a cluster of two members whose recorded addresses are out of date", context do
    # Both come back on new addresses, so neither is where the other recorded it.
    context
    |> cluster([:a, :b])
    |> stop(:a)
    |> stop(:b)
    |> update_in([:machines, :a], &%{&1 | address: loopback_address()})
    |> update_in([:machines, :b], &%{&1 | address: loopback_address()})
  end

  step "the tailnet lists the second member's address", context do
    %{a: a, b: b} = context.machines
    put_in(context.machines.a.tailscale, tailnet(context, a, [b.address]))
  end

  step "HAL_C2_PEERS lists the second member's address", context do
    put_in(context.machines.a.env, [{~c"HAL_C2_PEERS", to_charlist(context.machines.b.address)}])
  end

  step "the first member looks for its peers", context do
    # The second is up first, so the first member's look when it starts can find it.
    context |> boot(:b) |> boot(:a)
  end

  step "it connects to the second member within about ten seconds", context do
    %{a: a, b: b} = context.machines
    assert await_connected(a, b, 12_000)
    context
  end

  # --- removing a member --------------------------------------------------------------

  step "a cluster of three members", context do
    cluster(context, [:a, :b, :c])
  end

  step "the user removes the third member on the first", context do
    assert {:ok, _} = command(context.machines.a, ["remove", "member-c"])
    context
  end

  step "no member admits the third any more", context do
    %{a: a, b: b, c: c} = context.machines

    for m <- [a, b] do
      assert await_disconnected(m, c)
      refute Enum.any?(status(m)["members"], &(&1["id"] == c.id))
      refute :peer.call(c.peer, Elixir.Node, :connect, [HalC2.Cluster.mc_name(m.id)])
    end

    context
  end

  step "the first two stay connected", context do
    %{a: a, b: b, c: c} = context.machines
    assert :peer.call(a.peer, Elixir.Node, :list, []) == [HalC2.Cluster.mc_name(b.id)]
    assert :peer.call(b.peer, Elixir.Node, :list, []) == [HalC2.Cluster.mc_name(a.id)]
    assert :peer.call(c.peer, Elixir.Node, :list, []) == []
    context
  end

  step "the third is offline", context do
    stop(context, :c)
  end

  step "the second's cluster process is down", context do
    :ok =
      :peer.call(context.machines.b.peer, Supervisor, :terminate_child, [
        HalC2.Supervisor,
        HalC2.Cluster
      ])

    context
  end

  step "the second's cluster process starts again", context do
    {:ok, _} =
      :peer.call(context.machines.b.peer, Supervisor, :restart_child, [
        HalC2.Supervisor,
        HalC2.Cluster
      ])

    context
  end

  step "the second no longer lists the third", context do
    assert await_removed(context.machines.b, context.machines.c)
    context
  end

  step "the first two list a project of the third", context do
    %{a: a, b: b, c: c} = context.machines

    project = %{
      "type" => "project.create",
      "projectId" => "garden",
      "title" => "Garden",
      "workspaceRoot" => Mc.tmp_dir(context.mc, "garden")
    }

    assert {:ok, _} = :peer.call(c.peer, HalC2.Projects, :mutate, [project])
    for m <- [a, b], do: assert(await_sidebar(m, c, true))
    context
  end

  step "the first two no longer list the third or its project", context do
    %{a: a, b: b, c: c} = context.machines

    for m <- [a, b] do
      assert await_sidebar(m, c, false)

      refute Enum.any?(:peer.call(m.peer, HalC2.Shell, :environments, []), fn {_mc, environment} ->
               environment["environmentId"] == c.id
             end)
    end

    context
  end

  # --- switching off, giving up and reconnecting -----------------------------------

  step "a client of the first switches the third {word}", %{args: [on]} = context do
    %{a: a, c: c} = context.machines
    payload = %{"id" => c.id, "on" => on == "on"}
    assert {:ok, %{"clustered" => true}} = client_call(a, :admin, "cluster.switch", payload)
    context
  end

  step "no member connects to the third any more", context do
    %{a: a, b: b, c: c} = context.machines

    for m <- [a, b] do
      assert await_disconnected(m, c)
      refute :peer.call(c.peer, Elixir.Node, :connect, [HalC2.Cluster.mc_name(m.id)])
    end

    context
  end

  step "the first two list the third as switched off", context do
    %{a: a, b: b, c: c} = context.machines

    for m <- [a, b], do: assert(await_off(m, c))

    context
  end

  step "the first two list the third's project again", context do
    %{a: a, b: b, c: c} = context.machines
    for m <- [a, b], do: assert(await_sidebar(m, c, true))
    context
  end

  step "a client of the first asks it to reconnect the third", context do
    %{a: a, c: c} = context.machines
    # Back to five minutes: with no grace the attempt the reconnect starts, which
    # cannot reach the stopped third, would make it offline again at once.
    :ok = :peer.call(a.peer, Application, :delete_env, [:hal_c2, :cluster_give_up_after])
    Map.put(context, :reconnect, client_call(a, :admin, "cluster.reconnect", %{"id" => c.id}))
  end

  step "the request is refused saying {string}", %{args: [message]} = context do
    assert {:error, ^message, %{"_tag" => "ClusterError"}} = context.reconnect
    context
  end

  step "a client follows the first's shell", context do
    a = context.machines.a
    access = client_access(a, :admin)
    {:ok, ticket, _} = auth(a, :issue_ticket, [access])
    port = URI.parse(origin(a)).port
    {:ok, client} = WsClient.connect(port, "/ws?wsTicket=#{ticket}", a.address)
    {%{"t" => "hello"}, client} = WsClient.recv(client, 5_000)
    client = Mc.sub(client, 1, %{"type" => "shell"})
    {_, client} = Mc.await(client, &(&1["t"] == "shell"), 5_000)
    Map.put(context, :shell_client, client)
  end

  # Five minutes of failed attempts, given up on at once instead of waited out.
  step "the first has failed to reach the third for five minutes", context do
    a = context.machines.a
    assert await_disconnected(a, context.machines.c)
    :ok = :peer.call(a.peer, Application, :put_env, [:hal_c2, :cluster_give_up_after, 0])
    :ok = :peer.call(a.peer, HalC2.Cluster.Discovery, :poll, [])
    context
  end

  step "the client is told the first stopped trying the third", context do
    await_link(context, false)
  end

  step "the client is told the first is trying the third again", context do
    await_link(context, true)
  end

  step "the first lists the third as offline", context do
    assert offline?(context.machines.a, context.machines.c)
    context
  end

  step "the first does not list the third as offline", context do
    refute offline?(context.machines.a, context.machines.c)
    context
  end

  # --- one socket, every member ------------------------------------------------------

  step "a client connected to one member of a two-machine cluster", context do
    context =
      context
      |> second_member()
      |> World.create_project("Home")
      |> World.create_thread("Local work")

    context = context |> remote_project("Garden") |> remote_thread("Garden work", "Garden")
    World.put_client(context, Mc.connect(context.mc))
  end

  step "it follows the shell", context do
    client = context |> World.client() |> Mc.sub(1, %{"type" => "shell"})
    World.put_client(context, client)
  end

  step "it sees projects and threads from both machines", context do
    here = :erlang.node()
    there = context.second.mc

    wanted = [
      {here, World.project(context, "Home").id},
      {here, World.thread_id(context, "Local work")},
      {there, context.remote["Garden"]},
      {there, context.remote["Garden work"]}
    ]

    {shell, client} =
      shell_until(
        World.client(context),
        &Enum.all?(wanted, fn key -> Map.has_key?(&1.rows, key) end)
      )

    assert Enum.map(wanted, &elem(shell.rows[&1], 0)) == [
             "project",
             "thread",
             "project",
             "thread"
           ]

    context |> World.put_client(client) |> Map.put(:shell, shell)
  end

  step "each row names the machine it lives on", context do
    # Rows carry their MC; the MC names its environment and the machine's label.
    here = Atom.to_string(:erlang.node())
    there = Atom.to_string(context.second.mc)
    assert context.shell.mcs[here]["environment"]["environmentId"] == context.mc.environment

    assert context.shell.mcs[there]["environment"]["environmentId"] ==
             context.second.environment

    assert context.shell.mcs[there]["environment"]["label"] == "garden-box"
    assert context.shell.mcs[there]["online"]
    context
  end

  step "a client follows the shell of a two-machine cluster", context do
    follow_remote_thread(context)
  end

  step "the other machine goes to sleep", context do
    sleep_second(context)
  end

  step "its threads stay listed", context do
    # A fresh follower still gets the thread, from the connected MC's copy.
    {shell, client} = resubscribe(context)

    assert {"thread", %{"title" => "Garden work"}} =
             shell.rows[{context.second.mc, context.remote["Garden work"]}]

    context |> World.put_client(client) |> Map.put(:shell, shell)
  end

  step "they are marked offline", context do
    refute context.shell.mcs[Atom.to_string(context.second.mc)]["online"]
    context
  end

  step "a member's rows are marked offline", context do
    context |> follow_remote_thread() |> sleep_second()
  end

  step "that member reconnects", context do
    start_second(context, context.second.name, context.second.home)
  end

  step "its rows are marked online", context do
    there = Atom.to_string(context.second.mc)

    {_, client} =
      Mc.await(
        World.client(context),
        &(&1 == %{"t" => "shell.mc", "id" => 1, "mc" => there, "online" => true, "trying" => true}),
        10_000
      )

    {shell, client} = resubscribe(World.put_client(context, client))
    assert shell.mcs[there]["online"]
    assert {"thread", _} = shell.rows[{context.second.mc, context.remote["Garden work"]}]
    World.put_client(context, client)
  end

  step "a client reads a member's environment descriptor", context do
    context = second_member(context)
    {200, descriptor} = Mc.http(context.mc, :get, "/.well-known/hal-c2/environment")
    Map.put(context, :descriptor, descriptor)
  end

  step "it lists every member's environment id and label", context do
    assert Enum.sort(context.descriptor["cluster"]) ==
             Enum.sort([
               %{
                 "environmentId" => context.mc.environment,
                 "label" => HalC2.Environment.descriptor()["label"]
               },
               %{"environmentId" => context.second.environment, "label" => "garden-box"}
             ])

    context
  end

  step "a client connected to the first member", context do
    context = second_member(context)

    {:ok, _} =
      :erpc.call(context.second.mc, HalC2.Streams, :commit, [
        "remote-th",
        :thread,
        [{"thread", "remote-th", %{"s" => %{"id" => "remote-th", "title" => "On b"}}}]
      ])

    World.put_client(context, Mc.connect(context.mc))
  end

  step "it follows a thread that lives on the second member", context do
    follow_second(context, %{"mc" => Atom.to_string(context.second.mc)})
  end

  step "it follows a thread that lives on the second member by that member's environment",
       context do
    follow_second(context, %{"environment" => context.second.environment})
  end

  step "a client connected to the first of two members that can lose each other", context do
    # Held over stdio: one held over distribution halts as it parts.
    context = second_member(context, nil, [], :standard_io)
    World.put_client(context, Mc.connect(context.mc))
  end

  step "it watches the second member's settings", context do
    {_, client} = watch_second_settings(context, World.client(context))
    World.put_client(context, client)
  end

  step "the members lose each other, the second's settings change and they meet again",
       context do
    %{mc: second, peer: peer} = context.second
    true = Node.monitor(second, true)
    :ok = :peer.call(peer, HalC2.Test.Parting, :from_settings, [node()], 60_000)
    assert_receive {:nodedown, ^second}, 30_000
    code = ~S|HalC2.Settings.update(&Map.put(&1, "addProjectBaseDirectory", "/garden"))|
    _ = :peer.call(context.second.peer, Code, :eval_string, [code], 15_000)
    true = Node.connect(context.second.mc)
    context
  end

  step "it follows a terminal on the second member", context do
    input = %{"threadId" => "far-th", "terminalId" => "term-1", "cwd" => context.second.home}
    shape = %{"type" => "terminal", "mc" => Atom.to_string(context.second.mc), "input" => input}
    client = Mc.sub(World.client(context), 5, shape)
    {_, client} = Mc.await(client, &(&1["t"] == "terminal" and &1["id"] == 5), 30_000)
    World.put_client(context, client)
  end

  step "the members lose each other, the terminal is lost and they meet again", context do
    second = context.second.mc
    cookie = Node.get_cookie()
    # Neither dials the other back until the client has heard of the loss.
    Node.set_cookie(second, :elsewhere)
    ExUnit.Callbacks.on_exit(fn -> Node.set_cookie(second, cookie) end)
    _ = Node.disconnect(second)
    lost? = &(&1["id"] == 5 and &1["event"]["type"] == "error")
    {_, client} = Mc.await(World.client(context), lost?, 30_000)
    Node.set_cookie(second, cookie)
    true = Node.connect(second) or Node.connect(second)
    World.put_client(context, client)
  end

  step "the client is told to attach the second member's terminal again", context do
    resync? = &(&1 == %{"t" => "resync", "id" => 5})
    {_, client} = Mc.await(World.client(context), resync?, 30_000)
    World.put_client(context, client)
  end

  step "its socket is from before sockets heard members come back", context do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    [web] = for {HalC2.Web, pid, _, _} <- Supervisor.which_children(supervisor), do: pid
    socket = HalC2.Test.WsClient.server_socket(web)

    :sys.replace_state(socket, fn {io, %{connection: connection} = handler} ->
      :ok = :net_kernel.monitor_nodes(false, node_type: :all)
      v12 = connection.websock_state |> Map.delete(:unreached) |> Map.put(:v, 12)
      {io, %{handler | connection: %{connection | websock_state: v12}}}
    end)

    Map.put(context, :older_socket, socket)
  end

  step "older code stopped its socket hearing members come back", context do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    [web] = for {HalC2.Web, pid, _, _} <- Supervisor.which_children(supervisor), do: pid
    socket = HalC2.Test.WsClient.server_socket(web)

    :sys.replace_state(socket, fn state ->
      :ok = :net_kernel.monitor_nodes(false, node_type: :all)
      state
    end)

    Map.put(context, :older_socket, socket)
  end

  step "the client's MC is upgraded in place", context do
    # The install's last instruction; a socket it can't tell moves with its next message.
    {:ok, _changes} = HalC2.Upgrade.Tree.sync()
    send(context.older_socket, :after_upgrade)
    context
  end

  step "the client is told to resync what it watches of the second member", context do
    {resync, before, client} =
      WsClient.recv_until(World.client(context), &(&1["t"] == "resync"), 30_000)

    assert resync == %{"t" => "resync", "id" => 4}
    # Its watch was dead when they changed: only watching again tells it of the change.
    changed? = &(get_in(&1, ["settings", "addProjectBaseDirectory"]) == "/garden")
    refute Enum.any?(before, changed?)
    World.put_client(context, client)
  end

  step "watching it again shows the settings as they are now", context do
    {config, client} = watch_second_settings(context, World.client(context))
    assert config["config"]["settings"]["addProjectBaseDirectory"] == "/garden"
    World.put_client(context, client)
  end

  defp watch_second_settings(context, client) do
    shape = %{"type" => "config", "mc" => Atom.to_string(context.second.mc)}
    Mc.await(Mc.sub(client, 4, shape), &(&1["t"] == "config" and &1["id"] == 4), 30_000)
  end

  defp follow_second(context, target) do
    shape = Map.merge(%{"type" => "stream", "stream" => "remote-th"}, target)
    client = Mc.sub(World.client(context), 2, shape)
    {_, client} = Mc.await(client, &(&1["t"] == "live" and &1["id"] == 2), 5_000)
    World.put_client(context, client)
  end

  step "the second member's relay to the client fails", context do
    stream = :erpc.call(context.second.mc, HalC2.Streams, :ensure, ["remote-th"])
    [relay] = Map.values(:erpc.call(context.second.mc, :sys, :get_state, [stream]).relays)
    true = :erpc.call(context.second.mc, Process, :exit, [relay, :failed])
    context
  end

  step "the client is told to resync the thread and follows it again", context do
    {resync, client} = Mc.await(World.client(context), &(&1["t"] == "resync"))
    assert resync == %{"t" => "resync", "id" => 2}
    follow_second(World.put_client(context, client), %{"mc" => Atom.to_string(context.second.mc)})
  end

  step "the thread streams over the client's one socket", context do
    {:ok, seq} =
      :erpc.call(context.second.mc, HalC2.Streams, :commit, [
        "remote-th",
        :thread,
        [{"turn-item", "i1", %{"s" => %{"text" => "from b"}}}]
      ])

    {events, client} = Mc.await(World.client(context), &(&1["t"] == "events" and &1["id"] == 2))
    assert [[^seq, "turn-item", "i1", %{"s" => %{"text" => "from b"}}, _at]] = events["events"]
    World.put_client(context, client)
  end

  # --- a pairing link for another member -----------------------------------------------

  step "a client that manages access is connected to the first member", context do
    context = second_member(context)
    client = Mc.connect_as(context.mc, Mc.pair(Mc.admin_scopes(), "Laptop"))
    World.put_client(context, client)
  end

  step "Tailscale names the second member's machine {string}", %{args: [name]} = context do
    state = Path.join(Mc.tmp_dir(context.mc, "tailscale"), "state.json")
    File.write!(state, JSON.encode!(%{"self" => %{"DNSName" => name <> "."}}))

    command = [
      "env",
      "FAKE_TAILSCALE_STATE=#{state}",
      Path.expand("test/support/fake_tailscale.py")
    ]

    probe = HalC2.Test.TailnetFront.start(state, name)

    for {key, value} <- [tailscale_command: command, tailscale_probe: probe],
        do: :ok = :erpc.call(context.second.mc, Application, :put_env, [:hal_c2, key, value])

    Map.put(context, :tailscale_state, state)
  end

  step "it asks the second member for a pairing link over Tailscale", context do
    payload = %{"label" => "Phone", "scopes" => HalC2.Auth.standard_scopes(), "tailscale" => true}

    {link, client} =
      Mc.call!(
        World.client(context),
        context.second.environment,
        "hal-c2.createPairingLink",
        payload
      )

    context |> World.put_client(client) |> Map.put(:link, link)
  end

  step "Tailscale serves the second member over HTTPS at {string}", %{args: [name]} = context do
    port = :erpc.call(context.second.mc, HalC2.Web, :port, [])
    assert port != context.mc.port
    assert served(context) == %{"#{name}:443" => "http://127.0.0.1:#{port}"}
    context
  end

  step "the link comes with the second member's tailnet address", context do
    assert %{"address" => "https://garden-box.tail5e3a.ts.net", "localOnly" => false} =
             context.link

    context
  end

  # The link is the second member's alone: the first, which the client asked through,
  # holds no such token, and the device the second pairs is its client.
  step "the link pairs a device with the second member, not the first", context do
    credential = context.link["credential"]
    second = "http://127.0.0.1:#{:erpc.call(context.second.mc, HalC2.Web, :port, [])}"

    assert {400, %{"error" => "invalid_grant"}} = Mc.pair_http(context.mc, credential, "Phone")
    assert {200, %{"access_token" => _}} = Mc.pair_http(second, credential, "Phone")

    labels = &for(%{"client" => %{"label" => label}} <- &1, do: label)
    assert "Phone" in labels.(:erpc.call(context.second.mc, HalC2.Auth, :clients, []))
    refute "Phone" in labels.(HalC2.Auth.clients())
    context
  end

  step "the second member is offline", context do
    context |> second_member() |> sleep_second()
  end

  step "a client asks for something only the second member can serve", context do
    {reply, client} =
      Mc.call(Mc.connect(context.mc), context.second.environment, "hal-c2.readSettings")

    context |> World.put_client(client) |> Map.put(:reply, reply)
  end

  step "that request fails saying the MC is unavailable", context do
    assert {:error, error, _} = context.reply
    assert error =~ "MC unavailable"
    context
  end

  step "the socket stays up", context do
    client = WsClient.send_json(World.client(context), %{"t" => "ping"})
    {%{"t" => "pong"}, client} = WsClient.recv(client, 1_000)
    World.put_client(context, client)
  end

  step "an upload link issued by the second member", context do
    context |> second_member() |> upload_link()
  end

  step "a client uploads to the first member with that link", context do
    Map.put(context, :upload_status, upload(context))
  end

  step "the first member forwards the upload to the second", context do
    assert context.upload_status == 204

    stored =
      :erpc.call(context.second.mc, HalC2.Attachments, :path, [%{"id" => context.upload.id}])

    assert :erpc.call(context.second.mc, File, :read!, [stored]) == png()
    assert HalC2.Attachments.path(%{"id" => context.upload.id}) == nil
    context
  end

  step "an upload link issued by a member that is no longer connected", context do
    context |> second_member() |> upload_link() |> sleep_second()
  end

  step "a client uploads with it", context do
    Map.put(context, :upload_status, upload(context))
  end

  step "the upload fails as a bad gateway", context do
    assert context.upload_status == 502
    context
  end

  step "a simulator running on the second member", context do
    home = Mc.tmp_dir(context.mc, "second")
    sdk = install_device_tools(home)

    context =
      second_member(context, home, [
        {~c"ANDROID_HOME", to_charlist(sdk)},
        {~c"SERVE_EMU_FFMPEG", to_charlist(Path.expand("../../support/fake_ffmpeg.sh", __DIR__))},
        {~c"FAKE_HUB_SIMULATORS", to_charlist(JSON.encode!([@simulator]))}
      ])

    {:ok, state} =
      :erpc.call(context.second.mc, HalC2.Devices, :configure, [%{"enabled" => true}])

    assert state["hostStatus"] == "ready"
    Map.put(context, :hub, state["hubBasePath"])
  end

  step "a client connected to the first member watches it", context do
    # The Device panel lists devices, then shows the stream in an <img>.
    {200, devices} =
      Mc.http(context.mc, :get, "#{context.hub}/api/devices?token=#{HalC2.Web.token()}")

    assert [%{"id" => "SIM-1"}] = devices["simulators"]

    url =
      "http://127.0.0.1:#{context.mc.port}#{context.hub}/vendor/serve-sim/helper/SIM-1/stream.mjpeg?token=#{HalC2.Web.token()}"

    {:ok, ref} = :httpc.request(:get, {to_charlist(url), []}, [], sync: false, stream: :self)
    ExUnit.Callbacks.on_exit(fn -> :httpc.cancel_request(ref) end)
    Map.put(context, :stream, ref)
  end

  step "the first member relays the stream from the second", context do
    ref = context.stream
    assert_receive {:http, {^ref, :stream_start, headers}}, 5_000
    assert {~c"content-type", ~c"multipart/x-mixed-replace; boundary=frame"} in headers
    assert_receive {:http, {^ref, :stream, frame}}, 5_000
    assert frame =~ "content-type: image/jpeg"
    :httpc.cancel_request(ref)
    context
  end

  # --- settings that follow the person ---------------------------------------------

  step "the user sets the default runtime mode to {string} on the {word}",
       %{args: [mode, which]} = context do
    write_settings(context.machines[member(which)], &Map.put(&1, "defaultRuntimeMode", mode))
    context
  end

  step "every member's default runtime mode is {string}", %{args: [mode]} = context do
    for {_, m} <- context.machines, do: assert(await_setting(m, "defaultRuntimeMode", mode))
    context
  end

  step "the second's default runtime mode is {string}", %{args: [mode]} = context do
    assert await_setting(context.machines.b, "defaultRuntimeMode", mode)
    context
  end

  step "the third's default runtime mode is {string}", %{args: [mode]} = context do
    assert await_setting(context.machines.c, "defaultRuntimeMode", mode)
    context
  end

  step "the user resets the default runtime mode on the second", context do
    write_settings(context.machines.b, &Map.delete(&1, "defaultRuntimeMode"))
    context
  end

  step "no member has a default runtime mode", context do
    for {_, m} <- context.machines, do: assert(await_setting(m, "defaultRuntimeMode", nil))
    context
  end

  step "the user binds {string} to the command palette on the second", %{args: [key]} = context do
    rule = %{"key" => key, "command" => "commandPalette.toggle"}
    assert {:ok, _} = client_call(context.machines.b, :standard, "hal-c2.upsertKeybinding", rule)
    context
  end

  step "the first has the same keybindings as the second", context do
    %{a: a, b: b} = context.machines
    rules = :peer.call(b.peer, HalC2.Keybindings, :rules, [])
    assert Enum.any?(rules, &(&1["command"] == "commandPalette.toggle"))
    assert await_keybindings(a, rules)
    context
  end

  step "the second is offline", context do
    stop(context, :b)
  end

  step "the second starts again", context do
    boot(context, :b)
  end

  # The file's time is all a document edited while its MC was down has to order it by.
  step "the second's settings file is edited to {string} an hour {word} that",
       %{args: [mode, side]} = context do
    %{"defaultRuntimeMode" => %{"at" => at}} =
      :peer.call(context.machines.a.peer, HalC2.Settings, :shared_records, [])

    dirs = HalC2.Paths.mc_dirs(context.machines.b.home, %{}, System.user_home!())
    path = Path.join(dirs.config, "settings.json")

    settings =
      case File.read(path) do
        {:ok, text} -> JSON.decode!(text)
        {:error, :enoent} -> %{}
      end

    File.mkdir_p!(dirs.config)
    File.write!(path, JSON.encode!(Map.put(settings, "defaultRuntimeMode", mode)))
    hour = if side == "after", do: 3600, else: -3600
    File.touch!(path, div(at, 1000) + hour)
    context
  end

  step "the user sets the environment icon, a provider's binary path and the default runtime mode to {string} on the first",
       %{args: [mode]} = context do
    write_settings(context.machines.a, fn settings ->
      settings
      |> Map.put("environmentIcon", "laptop")
      |> Map.put("providers", %{"codex" => %{"binaryPath" => "/opt/first/codex"}})
      |> Map.put("defaultRuntimeMode", mode)
    end)

    context
  end

  step "the second has neither the first's environment icon nor its provider settings",
       context do
    # Arrived with the runtime mode, in the same records, if they were shared at all.
    {settings, _} = :peer.call(context.machines.b.peer, HalC2.Settings, :get, [])
    refute settings["environmentIcon"] == "laptop"
    refute get_in(settings, ["providers", "codex", "binaryPath"]) == "/opt/first/codex"
    context
  end

  step "the user saves a provider API key and a usage limit source's management key on the first, with the default runtime mode {string}",
       %{args: [mode]} = context do
    write_settings(context.machines.a, fn settings ->
      settings
      |> Map.put("providerInstances", %{
        "codex_work" => %{
          "driver" => "codex",
          "environment" => [
            %{"name" => "OPENAI_API_KEY", "value" => "sk-first-secret", "sensitive" => true}
          ]
        }
      })
      # Disabled, so nothing reads the hub it names.
      |> Map.put("usageLimitSources", %{
        "hub" => %{
          "kind" => "cliproxy",
          "enabled" => false,
          "url" => "http://127.0.0.1:9",
          "managementKey" => "mk-first-secret"
        }
      })
      |> Map.put("defaultRuntimeMode", mode)
    end)

    context
  end

  step "neither key is in what the first shares or anywhere in the second's files", context do
    %{a: a, b: b} = context.machines
    shared = :peer.call(a.peer, HalC2.Settings, :shared_records, [])
    assert %{"defaultRuntimeMode" => _} = shared

    for secret <- ["sk-first-secret", "mk-first-secret"] do
      refute inspect(shared) =~ secret

      for file <- Path.wildcard(Path.join(b.home, "**"), match_dot: true),
          File.regular?(file),
          do: refute(File.read!(file) =~ secret, "#{file} holds a secret of the first's")
    end

    context
  end

  step "a client reads the first's settings", context do
    {:ok, result} = client_call(context.machines.a, :standard, "hal-c2.readSettings", %{})
    Map.put(context, :read_settings, result)
  end

  step "it is told which settings are shared with the other members, keybindings among them",
       context do
    assert %{"shared" => shared} = context.read_settings
    assert "keybindings" in shared
    assert "defaultRuntimeMode" in shared
    refute "environmentIcon" in shared
    context
  end

  step "none of them is one whose secrets the MC keeps apart", context do
    for key <- ~w(providers providerInstances usageLimitSources),
        do: refute(key in context.read_settings["shared"])

    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp code_path_args, do: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

  # A machine for the trust scenarios: its own home, loopback address and label. Every
  # machine in a scenario listens for members on one free port, apart from any MC
  # running on this computer.
  defp machine(context, name) do
    context = Map.put_new_lazy(context, :cluster_port, &free_port/0)

    machine = %{
      home: Mc.tmp_dir(context.mc, "machine-#{name}"),
      address: loopback_address(),
      label: "member-#{name}",
      tailscale: tailnet(context, nil, []),
      env: []
    }

    put_in(context, [Access.key(:machines, %{}), name], machine)
  end

  defp loopback_address do
    n = System.unique_integer([:positive])
    "127.#{rem(div(n, 250), 250) + 1}.#{rem(div(n, 62_500), 250)}.#{rem(n, 250) + 2}"
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # Another program listening on `address:port` until the scenario ends.
  defp hold(address, port) do
    {:ok, ip} = :inet.parse_address(to_charlist(address))
    test = self()

    holder =
      spawn(fn ->
        {:ok, _socket} = :gen_tcp.listen(port, ip: ip)
        send(test, {:held, self()})
        Process.sleep(:infinity)
      end)

    assert_receive {:held, ^holder}, 5_000
    ExUnit.Callbacks.on_exit(fn -> Process.exit(holder, :kill) end)
    holder
  end

  # Lets go of a port `hold/2` took, once its socket is closed.
  defp release(holder) do
    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, _}, 5_000
  end

  # Whether `machine` reaches `other` when told where it listens.
  defp connect(context, machine, other) do
    {:ok, ip} = :inet.parse_address(to_charlist(other.address))
    host = HalC2.Cluster.host(other.id)
    :peer.call(machine.peer, HalC2.Cluster.Epmd, :put, [host, ip, context.cluster_port])
    :peer.call(machine.peer, Elixir.Node, :connect, [HalC2.Cluster.mc_name(other.id)])
  end

  # Boots a machine's VM as a release does (`flags: false` leaves out the cluster boot
  # flags) and starts the whole MC in it, as `version:` when given.
  defp boot(context, name, opts \\ []) do
    machine = context.machines[name]
    optfile = Path.join(Mc.tmp_dir(context.mc, "dist"), "ssl_dist.conf")

    flags =
      if Keyword.get(opts, :flags, true),
        do: ~w(-proto_dist inet_tls -ssl_dist_optfile #{optfile} -setcookie hal_c2),
        else: []

    peer =
      case :peer.start_link(%{
             connection: :standard_io,
             args: Enum.map(flags, &to_charlist/1) ++ code_path_args(),
             env: [{~c"HAL_C2_LABEL", to_charlist(machine.label)} | machine.env]
           }) do
        {:ok, peer} -> peer
        {:ok, peer, _mc} -> peer
      end

    settings = [
      start_mc: true,
      home: machine.home,
      port: 0,
      host: machine.address,
      cluster_listen: machine.address,
      cluster_port: context.cluster_port,
      # Every second, so a scenario waits on gossip no longer than on a connection.
      cluster_gossip: 1_000,
      tailscale_command: machine.tailscale
    ]

    with version when version != nil <- opts[:version],
         do: :peer.call(peer, :persistent_term, :put, [{HalC2.Upgrade, :version}, version])

    HalC2.Test.PeerEnv.start_mc(&:peer.call(peer, &1, &2, &3, 30_000), settings)
    id = :peer.call(peer, HalC2.Environment, :id, [])
    put_in(context.machines[name], Map.merge(machine, %{peer: peer, id: id}))
  end

  # Whether a bare VM that took `holder`'s certificate and key, named `name`, reaches
  # `other`. It runs no MC: only distribution, with `holder`'s identity and no checks
  # of its own.
  defp impostor(context, holder, name, other) do
    dir = HalC2.Cluster.dir(:peer.call(holder.peer, HalC2.Paths, :data_dir, []))
    optfile = Path.join(Mc.tmp_dir(context.mc, "impostor"), "ssl_dist.conf")

    opts = [
      certfile: to_charlist(Path.join(dir, "mc.pem")),
      keyfile: to_charlist(Path.join(dir, "mc.key")),
      verify: :verify_none,
      versions: [:"tlsv1.3"]
    ]

    File.write!(optfile, :io_lib.format(~c"~p.~n", [[server: opts, client: opts]]))
    flags = ~w(-proto_dist inet_tls -ssl_dist_optfile #{optfile} -setcookie hal_c2)

    peer =
      case :peer.start_link(%{
             connection: :standard_io,
             args: Enum.map(flags, &to_charlist/1) ++ code_path_args()
           }) do
        {:ok, peer} -> peer
        {:ok, peer, _} -> peer
      end

    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:elixir])
    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:ssl])
    {:ok, ip} = :inet.parse_address(to_charlist(loopback_address()))
    {:ok, other_ip} = :inet.parse_address(to_charlist(other.address))

    code = """
    test = self()

    spawn(fn ->
      :ets.new(HalC2.Cluster, [:named_table, :public])
      send(test, :table)
      Process.sleep(:infinity)
    end)

    receive do
      :table -> :ok
    end

    Application.put_env(:kernel, :epmd_module, HalC2.Cluster.Epmd)
    Application.put_env(:kernel, :inet_dist_use_interface, ip)
    HalC2.Cluster.Epmd.put_listen_port(0)
    {:ok, _} = :net_kernel.start(name, %{name_domain: :longnames})
    HalC2.Cluster.Epmd.put(HalC2.Cluster.host(other_id), other_ip, port)
    Node.connect(HalC2.Cluster.mc_name(other_id))
    """

    binding = [
      name: name,
      ip: ip,
      other_ip: other_ip,
      other_id: other.id,
      port: context.cluster_port
    ]

    {connected, _} = :peer.call(peer, Code, :eval_string, [code, binding], 30_000)
    :peer.stop(peer)
    connected
  end

  defp stop(context, name) do
    :ok = :peer.stop(context.machines[name].peer)
    context
  end

  # Boots the machines and joins each later one to the first.
  defp cluster(context, [first | rest]) do
    context = context |> machine(first) |> boot(first)

    Enum.reduce(rest, context, fn name, context ->
      context = context |> machine(name) |> boot(name)
      %{^first => inviter, ^name => joiner} = context.machines
      assert {:ok, _} = command(joiner, ["join", invite(inviter)])
      context
    end)
  end

  defp command(machine, args),
    do: :peer.call(machine.peer, HalC2.Cluster.Command, :command, [args], 30_000)

  defp status(machine), do: :peer.call(machine.peer, HalC2.Cluster, :status, [])

  # `other`'s status, asked from `machine` over their cluster connection, so it arrives
  # behind whatever `machine` sent `other` before.
  defp remote_status(machine, other) do
    :peer.call(machine.peer, GenServer, :call, [
      {HalC2.Cluster, HalC2.Cluster.mc_name(other.id)},
      :status
    ])
  end

  # The distribution connection between two machines; another after a reconnect.
  defp connection_id(machine, other) do
    mc = HalC2.Cluster.mc_name(other.id)
    nodes = :peer.call(machine.peer, :erlang, :nodes, [:connected, %{connection_id: true}])
    assert {^mc, %{connection_id: id}} = List.keyfind(nodes, mc, 0)
    id
  end

  # One RPC over a fresh socket to the machine's MC, as the TUI and desktop send it.
  # `:admin` may manage access and operate terminals; `:access` may only manage access.
  defp client_call(machine, pairing, method, payload) do
    access = client_access(machine, pairing)
    {:ok, ticket, _} = auth(machine, :issue_ticket, [access])

    port = URI.parse(origin(machine)).port
    {:ok, client} = WsClient.connect(port, "/ws?wsTicket=#{ticket}", machine.address)
    {%{"t" => "hello"}, client} = WsClient.recv(client, 5_000)

    id = System.unique_integer([:positive])
    client = Mc.rpc(client, machine.id, id, method, payload)
    reply? = &(&1["id"] == id and &1["t"] in ["rpc.result", "rpc.error"])
    {frame, _client} = Mc.await(client, reply?, 30_000)

    case frame do
      %{"t" => "rpc.result", "result" => result} -> {:ok, result}
      %{"t" => "rpc.error", "error" => error} -> {:error, error, frame["detail"]}
    end
  end

  defp http_client_call(machine, pairing, path, body) do
    access = client_access(machine, pairing)
    Mc.http(origin(machine), :post, path, bearer: access, json: body)
  end

  defp client_access(machine, pairing) do
    scopes =
      case pairing do
        :admin -> ~w(orchestration:read access:read access:write terminal:operate)
        :access -> ~w(orchestration:read access:read access:write)
        :standard -> :peer.call(machine.peer, HalC2.Auth, :standard_scopes, [])
      end

    link = %{"label" => "Client", "scopes" => scopes}
    {:ok, %{"credential" => pairing_token}} = auth(machine, :create_pairing_link, [link])
    {:ok, access, _, _} = auth(machine, :exchange, [pairing_token, %{"label" => "Client"}])
    access
  end

  defp auth(machine, fun, args), do: :peer.call(machine.peer, HalC2.Auth, fun, args)

  # The unused cluster invites in the machine's store.
  defp cluster_invites(machine) do
    path = Path.join(:peer.call(machine.peer, HalC2.Paths, :data_dir, []), "hal-c2.sqlite")
    {:ok, db} = Exqlite.Sqlite3.open(path, [:readonly])
    count = "SELECT COUNT(*) FROM auth_pairing WHERE kind = 'cluster-invite'"
    {:ok, statement} = Exqlite.Sqlite3.prepare(db, count)
    {:row, [n]} = Exqlite.Sqlite3.step(db, statement)
    :ok = Exqlite.Sqlite3.release(db, statement)
    :ok = Exqlite.Sqlite3.close(db)
    n
  end

  # A link from `hal_c2.cluster invite` on the machine.
  defp invite(machine) do
    {:ok, text} = command(machine, ["invite"])
    printed_link(text)
  end

  # The link in the command an invite prints, which quotes it for a shell.
  defp printed_link(text) do
    [_, link] = Regex.run(~r/cluster join '?([^'\s]+)/, text)
    link
  end

  defp observed_join(context, substituted_admission \\ nil) do
    a = context.machines.a

    forward = fn conn ->
      body =
        if substituted_admission && conn.request_path == "/api/cluster/join/admit",
          do: JSON.encode!(substituted_admission),
          else: conn.assigns.fake_http_body

      forward(a, conn.request_path, body)
    end

    routes = %{
      "/api/cluster/join/challenge" => forward,
      "/api/cluster/join/admit" => forward
    }

    join_through(context, routes)
  end

  defp swapped_join(context) do
    a = context.machines.a
    attacker = standalone_identity("attacker")
    {cert, key} = machine_identity(a)
    {_token, invite, _pin} = invite_parts(context.invite)
    {:ok, request, private} = HalC2.Cluster.Join.challenge(invite)
    {:ok, answer} = HalC2.Cluster.Join.answer(request, cert, key)

    {:ok, admission} =
      HalC2.Cluster.Join.seal(
        request,
        answer,
        "not-the-invite-secret",
        fingerprint(a),
        attacker.entry,
        attacker.cert,
        attacker.key,
        private
      )

    observed_join(context, admission)
  end

  defp stand_in_join(context) do
    stand_in = standalone_identity("stand-in")

    challenge = fn conn ->
      request = JSON.decode!(conn.assigns.fake_http_body)
      {:ok, response} = HalC2.Cluster.Join.answer(request, stand_in.cert, stand_in.key)
      {200, response}
    end

    routes = %{
      "/api/cluster/join/challenge" => challenge,
      "/api/cluster/join/admit" => fn _conn -> {409, %{"reason" => "wrong_machine"}} end
    }

    # The real inviter's pin with the stand-in's address and certificate.
    join_through(context, routes)
  end

  defp join_through(context, routes) do
    %{a: a, b: b} = context.machines
    {base, log} = HalC2.Test.FakeHttp.start(routes)
    link = String.replace(context.invite, origin(a), base)

    context
    |> Map.put(:observer, log)
    |> Map.put(:joined, command(b, ["join", link]))
  end

  defp forward(machine, path, body) do
    request = {to_charlist(origin(machine) <> path), [], ~c"application/json", body}

    {:ok, {{_, status, _}, _, response}} =
      :httpc.request(:post, request, [timeout: 15_000], body_format: :binary)

    {status, JSON.decode!(response)}
  end

  defp invite_parts(link) do
    parts = URI.decode_query(URI.parse(link).fragment)
    {parts["token"], parts["invite"], parts["fingerprint"]}
  end

  defp machine_identity(machine) do
    dir = HalC2.Cluster.dir(:peer.call(machine.peer, HalC2.Paths, :data_dir, []))
    cert = Path.join(dir, "mc.pem") |> File.read!() |> X509.Certificate.from_pem!()
    key = Path.join(dir, "mc.key") |> File.read!() |> X509.PrivateKey.from_pem!()
    {cert, key}
  end

  defp standalone_identity(id) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=#{id}.hal-c2")
    pin = HalC2.Cluster.fingerprint(cert)

    %{
      cert: cert,
      key: key,
      entry: %{
        "id" => id,
        "fingerprint" => pin,
        "label" => id,
        "addresses" => [],
        "version" => HalC2.Upgrade.version()
      }
    }
  end

  # The fingerprint an invite names.
  defp pin(link), do: URI.decode_query(URI.parse(link).fragment)["fingerprint"]

  defp fingerprint(machine) do
    dir = HalC2.Cluster.dir(:peer.call(machine.peer, HalC2.Paths, :data_dir, []))
    cert = X509.Certificate.from_pem!(File.read!(Path.join(dir, "mc.pem")))
    HalC2.Cluster.fingerprint(cert)
  end

  defp served(context),
    do: context.tailscale_state |> File.read!() |> JSON.decode!() |> Map.fetch!("serve")

  defp origin(machine) do
    path = :peer.call(machine.peer, HalC2.RuntimeRecord, :path, [])
    JSON.decode!(File.read!(path))["origin"]
  end

  # Waits on `machine` itself for its connection to `other`. Discovery looks every 10s,
  # and a look can take a setup timeout (7s) per address that accepts and never answers,
  # such as a cluster port another program holds. While one member waits on such an
  # address for the other, Erlang refuses the other's connection to it, so members that
  # come back at once can take a look, a wait and another look to connect.
  defp await_connected(machine, other, timeout \\ 30_000) do
    await_mc(machine, :nodeup, HalC2.Cluster.mc_name(other.id), timeout)
  end

  defp await_disconnected(machine, other) do
    await_mc(machine, :nodedown, HalC2.Cluster.mc_name(other.id), 15_000)
  end

  # Waits until `machine`'s table holds `other` no member, rechecking as each table
  # cast to its cluster process arrives.
  defp await_removed(machine, other) do
    code = """
    test = self()
    hook = fn nil, {:in, {:"$gen_cast", {:merge, _}}}, _ -> send(test, :merge); nil
              nil, _event, _ -> nil end
    :ok = :sys.install(HalC2.Cluster, {hook, nil})
    removed? = fn -> not Enum.any?(HalC2.Cluster.status()["members"], &(&1["id"] == id)) end

    wait = fn wait ->
      removed?.() or
        receive do
          :merge -> wait.(wait)
        after
          15_000 -> false
        end
    end

    result = wait.(wait)
    :sys.remove(HalC2.Cluster, hook)
    result
    """

    {result, _} = :peer.call(machine.peer, Code, :eval_string, [code, [id: other.id]], 20_000)
    result
  end

  # Waits until `machine`'s table holds `other` switched off, rechecking as each table
  # cast to its cluster process arrives.
  defp await_off(machine, other) do
    code = """
    test = self()
    hook = fn nil, {:in, {:"$gen_cast", {:merge, _}}}, _ -> send(test, :merge); nil
              nil, _event, _ -> nil end
    :ok = :sys.install(HalC2.Cluster, {hook, nil})
    off? = fn ->
      Enum.any?(HalC2.Cluster.status()["members"], fn member ->
        member["id"] == id and member["off"] and not member["connected"]
      end)
    end

    wait = fn wait ->
      off?.() or
        receive do
          :merge -> wait.(wait)
        after
          15_000 -> false
        end
    end

    result = wait.(wait)
    :sys.remove(HalC2.Cluster, hook)
    result
    """

    {result, _} = :peer.call(machine.peer, Code, :eval_string, [code, [id: other.id]], 20_000)
    result
  end

  defp offline?(machine, other) do
    %{"members" => members} = status(machine)
    Enum.any?(members, &(&1["id"] == other.id and &1["offline"]))
  end

  # The `shell.mc` frame of the third telling whether the first still tries it, with the
  # client's next shell frame (the subscription's first) read on its way.
  defp await_link(context, trying) do
    mc = Atom.to_string(HalC2.Cluster.mc_name(context.machines.c.id))

    {frame, client} =
      Mc.await(
        context.shell_client,
        &(&1["t"] == "shell.mc" and &1["mc"] == mc and &1["trying"] == trying),
        15_000
      )

    assert frame["online"] == false
    Map.put(context, :shell_client, client)
  end

  # Waits until `machine`'s sidebar has rows of `other` (`listed`) or has none.
  defp await_sidebar(machine, other, listed) do
    code = """
    :ok = HalC2.Shell.subscribe(self())

    wait = fn wait ->
      Enum.any?(HalC2.Shell.rows(), &match?({{^mc, _}, _}, &1)) == listed or
        receive do
          {:hal_c2_shell, _} -> wait.(wait)
        after
          15_000 -> false
        end
    end

    wait.(wait)
    """

    binding = [mc: HalC2.Cluster.mc_name(other.id), listed: listed]
    {result, _} = :peer.call(machine.peer, Code, :eval_string, [code, binding], 20_000)
    result
  end

  defp await_mc(machine, event, mc, timeout) do
    code = """
    :ok = :net_kernel.monitor_nodes(true)

    result =
      (mc in Node.list()) == (event == :nodeup) or
        receive do
          {^event, ^mc} -> true
        after
          timeout -> false
        end

    :net_kernel.monitor_nodes(false)
    result
    """

    binding = [mc: mc, event: event, timeout: timeout]
    {result, _} = :peer.call(machine.peer, Code, :eval_string, [code, binding], timeout + 5_000)
    result
  end

  # A TLS handshake with the machine's cluster port; returns the alert that ended it.
  defp handshake(context, machine, options) do
    {:ok, ip} = :inet.parse_address(to_charlist(machine.address))
    {:ok, _} = Application.ensure_all_started(:ssl)
    options = [active: false, versions: [:"tlsv1.3"]] ++ options

    # Under TLS 1.3 the server judges the client's certificate after the client
    # finished, so a refusal can arrive on the first read.
    case :ssl.connect(ip, context.cluster_port, options, 5_000) do
      {:ok, socket} ->
        result = :ssl.recv(socket, 0, 5_000)
        :ssl.close(socket)
        with {:error, {:tls_alert, _} = alert} <- result, do: alert

      {:error, {:tls_alert, _} = alert} ->
        alert
    end
  end

  # A `tailscale` stand-in whose tailnet lists `addresses` as online peers.
  defp tailnet(context, machine, addresses) do
    state = Path.join(Mc.tmp_dir(context.mc, "tailscale"), "state.json")

    File.write!(
      state,
      JSON.encode!(%{
        "self" => %{"TailscaleIPs" => List.wrap(machine && machine.address)},
        "peers" => Map.new(addresses, &{&1, %{"Online" => true, "TailscaleIPs" => [&1]}})
      })
    )

    ["env", "FAKE_TAILSCALE_STATE=#{state}", Path.expand("test/support/fake_tailscale.py")]
  end

  # Makes this VM a named MC (as a clustered MC boots) and restarts the MC on it.
  defp distribute do
    unless :erlang.is_alive() do
      {_, 0} = System.cmd("epmd", ["-daemon"])

      {:ok, _} =
        :net_kernel.start(:"hal_c2_feature#{System.unique_integer([:positive])}@127.0.0.1", %{
          name_domain: :longnames
        })

      ExUnit.Callbacks.on_exit(fn -> :net_kernel.stop() end)
    end

    :ok
  end

  defp second_member(context, home \\ nil, env \\ [], connection \\ nil)

  defp second_member(%{second: _} = context, _home, _env, _connection), do: context

  defp second_member(context, home, env, connection) do
    distribute()
    context = %{context | mc: Mc.restart(context.mc)}
    name = :"hal_c2_member#{System.unique_integer([:positive])}"
    start_second(context, name, home || Mc.tmp_dir(context.mc, "second"), env, connection)
  end

  # The second machine: a peer running the whole MC, labelled "garden-box". Returns
  # once the connected MC knows its environment.
  defp start_second(context, name, home, env \\ [], connection \\ nil) do
    options = if connection, do: %{connection: connection}, else: %{}

    {:ok, peer, mc} =
      :peer.start_link(
        Map.merge(options, %{
          name: name,
          host: ~c"127.0.0.1",
          longnames: true,
          args: code_path_args(),
          env: [{~c"HAL_C2_LABEL", ~c"garden-box"} | env]
        })
      )

    HalC2.Test.PeerEnv.start_mc(&:erpc.call(mc, &1, &2, &3, 30_000),
      start_mc: true,
      home: home,
      port: 0
    )

    assert_receive {:hal_c2_shell, {:environment, ^mc, %{"environmentId" => environment}}},
                   10_000

    Map.put(context, :second, %{
      name: name,
      home: home,
      peer: peer,
      mc: mc,
      environment: environment
    })
  end

  defp sleep_second(context) do
    mc = context.second.mc
    :peer.stop(context.second.peer)
    assert_receive {:hal_c2_shell, {:mc, ^mc, :down}}, 5_000
    context
  end

  defp remote_project(context, title) do
    root = Mc.tmp_dir(context.mc, "garden")

    {:ok, _} =
      :erpc.call(context.second.mc, HalC2.Projects, :mutate, [
        %{
          "type" => "project.create",
          "projectId" => "garden",
          "title" => title,
          "workspaceRoot" => root
        }
      ])

    put_in(context, [Access.key(:remote, %{}), title], "garden")
  end

  defp remote_thread(context, title, project) do
    id = "th-garden-#{System.unique_integer([:positive])}"

    {:ok, _} =
      :erpc.call(context.second.mc, HalC2.Orchestration, :dispatch, [
        %{
          "type" => "thread.create",
          "threadId" => id,
          "projectId" => context.remote[project],
          "title" => title,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        }
      ])

    put_in(context, [:remote, title], id)
  end

  defp follow_remote_thread(context) do
    context =
      context
      |> second_member()
      |> remote_project("Garden")
      |> remote_thread("Garden work", "Garden")

    client = context.mc |> Mc.connect() |> Mc.sub(1, %{"type" => "shell"})
    key = {context.second.mc, context.remote["Garden work"]}
    {_, client} = shell_until(client, &Map.has_key?(&1.rows, key))
    World.put_client(context, client)
  end

  # Subscribes to the shell again (id 3) and returns its first frame, as a new window would.
  defp resubscribe(context) do
    client = Mc.unsub(World.client(context), 1)
    client = Mc.sub(client, 3, %{"type" => "shell"})
    {frame, client} = Mc.await(client, &(&1["t"] == "shell" and &1["id"] == 3), 5_000)
    {shell(frame), client}
  end

  # Reads shell frames, folding row updates in, until `done?` holds for the sidebar.
  defp shell_until(client, done?, shell \\ %{rows: %{}, mcs: %{}}) do
    {frame, client} =
      Mc.await(
        client,
        &(&1["t"] in ["shell", "shell.rows", "shell.mc", "shell.environment"]),
        5_000
      )

    shell =
      case frame do
        %{"t" => "shell"} ->
          shell(frame)

        %{"t" => "shell.rows", "mc" => mc, "rows" => rows} ->
          mc = String.to_existing_atom(mc)

          update_in(
            shell.rows,
            &Enum.into(rows, &1, fn [id, kind, row] -> {{mc, id}, {kind, row}} end)
          )

        %{"t" => "shell.mc", "mc" => mc, "online" => online} ->
          put_in(shell, [:mcs, Access.key(mc, %{}), "online"], online)

        %{"t" => "shell.environment", "mc" => mc, "environment" => environment} ->
          put_in(shell, [:mcs, Access.key(mc, %{}), "environment"], environment)
      end

    if done?.(shell), do: {shell, client}, else: shell_until(client, done?, shell)
  end

  defp shell(%{"mcs" => mcs, "rows" => rows}) do
    %{
      mcs: Map.new(mcs, &{&1["mc"], &1}),
      rows:
        Map.new(rows, fn [mc, id, kind, row] ->
          {{String.to_existing_atom(mc), id}, {kind, row}}
        end)
    }
  end

  defp png, do: <<0x89, "PNG">>

  defp upload_link(context) do
    {:ok, link} =
      :erpc.call(context.second.mc, HalC2.Attachments, :create_upload_url, [
        %{"name" => "shot.png", "mimeType" => "image/png", "sizeBytes" => byte_size(png())}
      ])

    Map.put(context, :upload, %{id: link["attachmentId"], path: link["relativeUrl"]})
  end

  defp upload(context) do
    url = to_charlist("http://127.0.0.1:#{context.mc.port}#{context.upload.path}")
    {:ok, {{_, status, _}, _, _}} = :httpc.request(:post, {url, [], ~c"image/png", png()}, [], [])
    status
  end

  # The pinned device tools, already installed, as `test/hal_c2/devices_test.exs` sets them up.
  defp install_device_tools(home) do
    support = Path.expand("test/support")

    tool = fn path, fake ->
      File.mkdir_p!(Path.dirname(path))
      File.cp!(Path.join(support, fake), path)
      File.chmod!(path, 0o755)
    end

    for {name, version, entry, fake} <- [
          {"expo-device-hub", "0.10.1", ~w(dist server cli.mjs), "fake_device_hub.mjs"},
          {"agent-device", "0.21.12", ~w(bin agent-device.mjs), "fake_agent_device.mjs"}
        ] do
      root = Path.join([home, "tools", name, version])
      tool.(Path.join([root, "node_modules", name | entry]), fake)
      File.write!(Path.join(root, ".install-complete"), version <> "\n")
    end

    sdk = Path.join(home, "sdk")
    tool.(Path.join([sdk, "platform-tools", "adb"]), "fake_adb.sh")
    tool.(Path.join([sdk, "emulator", "emulator"]), "fake_emulator.sh")
    tool.(Path.join([sdk, "cmdline-tools", "latest", "bin", "avdmanager"]), "fake_emulator.sh")
    sdk
  end

  defp member(which), do: Map.fetch!(%{"first" => :a, "second" => :b, "third" => :c}, which)

  # Reads the machine's settings and writes `change.(settings)` at the version read, as
  # a client does.
  defp write_settings(machine, change) do
    {:ok, %{"settings" => settings, "version" => version}} =
      client_call(machine, :standard, "hal-c2.readSettings", %{})

    payload = %{"settings" => change.(settings), "version" => version}
    assert {:ok, _} = client_call(machine, :standard, "hal-c2.writeSettings", payload)
  end

  # Waits until `machine`'s settings hold `value` under `key` (nil: not at all),
  # rechecking as each change reaches its watchers.
  defp await_setting(machine, key, value) do
    code = """
    :ok = HalC2.Settings.watch(self())

    wait = fn wait ->
      HalC2.Settings.settings()[key] == value or
        receive do
          {:hal_c2_settings, _, _} -> wait.(wait)
        after
          15_000 -> false
        end
    end

    result = wait.(wait)
    HalC2.Settings.unwatch(self())
    result
    """

    binding = [key: key, value: value]
    {result, _} = :peer.call(machine.peer, Code, :eval_string, [code, binding], 20_000)
    result
  end

  # Waits until `machine`'s keybindings are `rules`.
  defp await_keybindings(machine, rules) do
    code = """
    :ok = HalC2.Settings.watch(self())

    wait = fn wait ->
      HalC2.Keybindings.rules() == rules or
        receive do
          {:hal_c2_keybindings, _, _} -> wait.(wait)
        after
          15_000 -> false
        end
    end

    result = wait.(wait)
    HalC2.Settings.unwatch(self())
    result
    """

    {result, _} = :peer.call(machine.peer, Code, :eval_string, [code, [rules: rules]], 20_000)
    result
  end
end
