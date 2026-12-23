defmodule HalC2.ClusterJoinTest do
  use ExUnit.Case, async: false

  alias HalC2.Cluster.Join
  alias HalC2.Test.Mc

  @moduletag :tmp_dir

  defmodule Transport do
    @moduledoc false
    def start(_dir, _id), do: :ok
    def connected, do: []
    def allow(_ids), do: :ok
    def disconnect(_mc), do: :ok
    def send(_mc, _message), do: :ok
    def version_changed(_dir), do: :ok
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :cluster_transport, Transport)
    Application.put_env(:hal_c2, :cluster_listen, "127.0.0.1")

    on_exit(fn ->
      for key <- [:cluster_transport, :cluster_listen, :auth_now],
          do: Application.delete_env(:hal_c2, key)
    end)

    mc = Mc.start(dir)
    Mc.ensure(HalC2.Cluster)
    {:ok, _} = Application.ensure_all_started(:inets)
    %{mc: mc}
  end

  test "a stand-in inviter learns no secret or joiner description" do
    inviter = identity("inviter")
    stand_in = identity("stand-in")
    joiner = identity("joining")
    token = random_token()
    {:ok, request, private} = Join.challenge("pairing-public-id")
    {:ok, answer} = Join.answer(request, stand_in.cert, stand_in.key)

    assert {:error, :wrong_machine} =
             Join.seal(
               request,
               answer,
               token,
               inviter.pin,
               joiner.entry,
               joiner.cert,
               joiner.key,
               private
             )

    refute JSON.encode!(request) =~ token
    refute JSON.encode!(request) =~ joiner.entry["id"]
    refute JSON.encode!(request) =~ joiner.entry["fingerprint"]

    {:ok, answer} = Join.answer(request, inviter.cert, inviter.key)

    {:ok, admission} =
      Join.seal(
        request,
        answer,
        token,
        inviter.pin,
        joiner.entry,
        joiner.cert,
        joiner.key,
        private
      )

    wire = JSON.encode!(admission)
    refute wire =~ token
    refute wire =~ joiner.entry["id"]
    refute wire =~ joiner.entry["label"]
    refute wire =~ joiner.entry["fingerprint"]
    refute wire =~ Base.encode64(X509.Certificate.to_der(joiner.cert))
    assert {:ok, package} = Join.open(admission, inviter.cert, inviter.key)
    assert package.entry == joiner.entry
  end

  test "a swapped certificate or mismatched entry is refused and admits nobody", %{mc: mc} do
    {:ok, %{"link" => link}} = HalC2.Cluster.invite(%{"baseUrl" => base(mc)})
    joiner = identity("joining")
    other = identity("other")
    {request, answer, private, token, pin} = challenge(mc, link)

    wrong_entry = %{joiner.entry | "fingerprint" => other.pin}

    {:ok, mismatched} =
      Join.seal(request, answer, token, pin, wrong_entry, joiner.cert, joiner.key, private)

    assert {409, %{"reason" => "invalid_member"}} =
             Mc.http(mc, :post, "/api/cluster/join/admit", json: mismatched)

    assert HalC2.Cluster.status()["members"] == []

    {:ok, valid} =
      Join.seal(request, answer, token, pin, joiner.entry, joiner.cert, joiner.key, private)

    tampered = Map.put(valid, "ciphertext", flip_base64(valid["ciphertext"]))

    assert {409, %{"reason" => "invalid_member"}} =
             Mc.http(mc, :post, "/api/cluster/join/admit", json: tampered)

    assert HalC2.Cluster.status()["members"] == []
    assert {200, %{"members" => members}} = admit(mc, valid)
    assert Map.has_key?(members, joiner.entry["id"])
  end

  # Anyone on the network can send these, so one that names no live invite is turned
  # away before it reaches the Cluster process, which gossip and membership share.
  test "a join that names no live invite is refused without waiting on the cluster",
       %{mc: mc} do
    {:ok, request, _private} = Join.challenge("no-such-invite")
    cluster = Process.whereis(HalC2.Cluster)
    :ok = :sys.suspend(cluster)

    try do
      assert {409, %{"reason" => "link_invalid"}} =
               Mc.http(mc, :post, "/api/cluster/join/challenge", json: request)

      assert {409, %{"reason" => "link_invalid"}} =
               Mc.http(mc, :post, "/api/cluster/join/admit", json: request)
    after
      :sys.resume(cluster)
    end
  end

  test "a replayed invite cannot admit a second time", %{mc: mc} do
    {:ok, %{"link" => link}} = HalC2.Cluster.invite(%{"baseUrl" => base(mc)})
    joiner = identity("joining")
    {request, answer, private, token, pin} = challenge(mc, link)

    {:ok, admission} =
      Join.seal(request, answer, token, pin, joiner.entry, joiner.cert, joiner.key, private)

    assert {200, _} = admit(mc, admission)

    assert {409, %{"reason" => "link_invalid"}} =
             Mc.http(mc, :post, "/api/cluster/join/admit", json: admission)

    assert [%{"id" => id}] = HalC2.Cluster.status()["members"]
    assert id == joiner.entry["id"]
  end

  test "an expired invite cannot get a challenge or admit", %{mc: mc} do
    {:ok, %{"link" => link}} = HalC2.Cluster.invite(%{"baseUrl" => base(mc)})
    joiner = identity("joining")
    {request, answer, private, token, pin} = challenge(mc, link)

    {:ok, admission} =
      Join.seal(request, answer, token, pin, joiner.entry, joiner.cert, joiner.key, private)

    Application.put_env(:hal_c2, :auth_now, HalC2.Auth.now() + :timer.minutes(6))

    assert {409, %{"reason" => "link_invalid"}} =
             Mc.http(mc, :post, "/api/cluster/join/challenge", json: request)

    assert {409, %{"reason" => "link_invalid"}} =
             Mc.http(mc, :post, "/api/cluster/join/admit", json: admission)

    assert HalC2.Cluster.status()["members"] == []
  end

  test "the old bearer path and OAuth exchange cannot spend a cluster invite", %{mc: mc} do
    access = Mc.pair(Mc.admin_scopes(), "Old cluster client")
    joiner = identity("joining")

    assert {409, %{"reason" => "not_an_invite"}} =
             Mc.http(mc, :post, "/api/cluster/members", bearer: access, json: joiner.entry)

    {:ok, %{"link" => link}} = HalC2.Cluster.invite(%{"baseUrl" => base(mc)})
    parts = fragment(link)
    assert {400, %{"error" => "invalid_grant"}} = Mc.pair_http(mc, parts["token"], "Intercepted")
    assert HalC2.Auth.cluster_invite?(parts["invite"])
    assert HalC2.Cluster.status()["members"] == []

    {request, answer, private, token, pin} = challenge(mc, link)

    {:ok, admission} =
      Join.seal(request, answer, token, pin, joiner.entry, joiner.cert, joiner.key, private)

    assert {200, %{"members" => members}} = admit(mc, admission)
    assert Map.has_key?(members, joiner.entry["id"])
  end

  test "an invite carries its token, id and fingerprint in the fragment only", %{mc: mc} do
    {:ok, %{"link" => link}} = HalC2.Cluster.invite(%{"baseUrl" => base(mc)})
    %{"token" => token, "invite" => invite, "fingerprint" => pin} = fragment(link)

    # All a server or a proxy is told when the link is opened.
    assert [sent, _] = String.split(link, "#")
    assert sent == base(mc) <> "/"
    assert HalC2.Auth.cluster_invite?(invite)
    assert HalC2.Cluster.read_invite(link) == {:ok, base(mc), invite, token, pin}
  end

  test "an invite with its token and id in the query, as MCs made them before, still reads" do
    pin = identity("inviter").pin
    link = "https://box.example:3780/?token=secret&invite=public#fingerprint=#{pin}"

    assert HalC2.Cluster.read_invite(link) ==
             {:ok, "https://box.example:3780", "public", "secret", pin}
  end

  test "an invite pasted with the quotes of its printed command reads the same" do
    link = "http://box/#token=secret&invite=public&fingerprint=#{identity("inviter").pin}"
    assert {:ok, "http://box", "public", "secret", _} = parts = HalC2.Cluster.read_invite(link)
    assert HalC2.Cluster.read_invite(" '#{link}'\n") == parts
  end

  test "a link that says the same in both halves is read, and one that disagrees is refused" do
    pin = identity("inviter").pin
    other = identity("other").pin
    whole = "token=secret&invite=public&fingerprint=#{pin}"

    assert {:ok, "http://box", "public", "secret", ^pin} =
             HalC2.Cluster.read_invite("http://box/?#{whole}##{whole}")

    for {query, fragment} <- [
          {"token=other", whole},
          {"invite=other", whole},
          {"fingerprint=#{other}", whole},
          {"token=", whole},
          {"", "token=other&" <> whole},
          {"token=other&token=secret&invite=public", "fingerprint=#{pin}"}
        ] do
      assert HalC2.Cluster.read_invite("http://box/?#{query}##{fragment}") ==
               {:error, :conflicting_link}
    end

    assert HalC2.Cluster.describe(:conflicting_link) =~ "two different invites"
  end

  test "joining puts the token in no address, error or log line, and asks nobody when refused" do
    pin = identity("inviter").pin
    refusal = {409, %{"reason" => "link_invalid"}}
    {base, log} = HalC2.Test.FakeHttp.start(%{"/api/cluster/join/challenge" => refusal})

    links = [
      {"/#token=s3cret&invite=public&fingerprint=#{pin}", {:refused, "link_invalid"}},
      {"/?token=s3cret&invite=public#fingerprint=#{pin}", {:refused, "link_invalid"}},
      {"/?token=s3cret#token=other&invite=public&fingerprint=#{pin}", :conflicting_link}
    ]

    logged =
      ExUnit.CaptureLog.capture_log(fn ->
        for {link, reason} <- links do
          assert HalC2.Cluster.join(base <> link) == {:error, reason}
          refute HalC2.Cluster.describe(reason) =~ "s3cret"
        end
      end)

    refute logged =~ "s3cret"

    # The two whole invites were asked about, the one that disagrees was not.
    assert [_, _] = requests = HalC2.Test.FakeHttp.requests(log)

    for request <- requests do
      assert %{"path" => "/api/cluster/join/challenge", "query" => ""} = request
      refute inspect(request) =~ "s3cret"
    end
  end

  defp challenge(mc, link) do
    %{"token" => token, "invite" => invite, "fingerprint" => pin} = fragment(link)
    {:ok, request, private} = Join.challenge(invite)

    assert {200, answer} = Mc.http(mc, :post, "/api/cluster/join/challenge", json: request)
    {request, answer, private, token, pin}
  end

  defp fragment(link), do: URI.decode_query(URI.parse(link).fragment)

  defp admit(mc, admission), do: Mc.http(mc, :post, "/api/cluster/join/admit", json: admission)

  defp base(mc), do: "http://127.0.0.1:#{mc.port}"

  defp identity(id) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=#{id}.hal-c2")
    pin = HalC2.Cluster.fingerprint(cert)

    %{
      cert: cert,
      key: key,
      pin: pin,
      entry: %{
        "id" => id,
        "fingerprint" => pin,
        "label" => "Machine #{id}",
        "addresses" => ["127.0.0.1:4370"],
        "version" => HalC2.Upgrade.version()
      }
    }
  end

  defp random_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp flip_base64(encoded) do
    binary = Base.decode64!(encoded)
    flipped = :crypto.exor(binary, :binary.copy(<<1>>, byte_size(binary)))
    Base.encode64(flipped)
  end
end
