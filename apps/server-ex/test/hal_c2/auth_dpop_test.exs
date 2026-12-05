defmodule HalC2.AuthDpopTest do
  use ExUnit.Case, async: false

  alias HalC2.Auth
  alias HalC2.Auth.Dpop
  alias HalC2.Test.Mc

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :port, 0)
    :persistent_term.erase({HalC2.Web, :token})
    store = Path.join(dir, "hal-c2.sqlite")
    start_supervised!({HalC2.Store, path: store})
    start_supervised!(Auth)
    # An MC up a while: a fresh one refuses proofs signed in its first seconds.
    Dpop.note_boot(div(Auth.now(), 1000) - 10)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!(HalC2.Web))
    {:ok, _} = Application.ensure_all_started(:inets)
    %{mc: %{port: port, store: store}}
  end

  test "a rejected grant neither claims a proof nor prunes the replay table", %{mc: mc} do
    key = dpop_key()
    proof = dpop_proof(key, "POST", url(mc, "/oauth/token"))
    old_iat = div(Auth.now(), 1000) - 306
    :ets.insert(Dpop.table(), {{"old", "proof"}, old_iat})

    assert {400, _, %{"error" => "invalid_grant"}} = exchange(mc, "not-a-grant", proof)
    assert :ets.lookup(Dpop.table(), {"old", "proof"}) == [{{"old", "proof"}, old_iat}]
    assert :ets.info(Dpop.table(), :size) == 1

    assert %{proofs: 1} = Auth.prune()
    assert :ets.info(Dpop.table(), :size) == 0
  end

  test "empty and overlong proof identifiers are rejected without spending the grant", %{mc: mc} do
    key = dpop_key()
    pairing = Auth.create_pairing_token(mc.store)

    for jti <- ["", String.duplicate("j", 257)] do
      proof = dpop_proof(key, "POST", url(mc, "/oauth/token"), jti: jti)

      assert {401, _, %{"dpopFailureReason" => "invalid_proof"}} =
               exchange(mc, pairing, proof)
    end

    assert :ets.info(Dpop.table(), :size) == 0
    assert {200, %{"access_token" => _}} = Mc.exchange(mc, pairing)
  end

  test "one proof cannot win two concurrent valid exchanges", %{mc: mc} do
    :ok = stop_supervised(Auth)
    Application.put_env(:hal_c2, :desktop_token, "desktop-token")
    on_exit(fn -> Application.delete_env(:hal_c2, :desktop_token) end)
    start_supervised!(Auth)
    Dpop.note_boot(div(Auth.now(), 1000) - 10)
    key = dpop_key()
    proof = dpop_proof(key, "POST", url(mc, "/oauth/token"))

    responses =
      [
        Task.async(fn -> exchange(mc, "desktop-token", proof) end),
        Task.async(fn -> exchange(mc, "desktop-token", proof) end)
      ]
      |> Enum.map(&Task.await/1)
      |> Enum.sort_by(&elem(&1, 0))

    assert [{200, _, %{"token_type" => "DPoP"}}, {401, _, %{"dpopFailureReason" => "replay"}}] =
             responses

    assert {401, _, %{"dpopFailureReason" => "replay"}} =
             exchange(mc, "desktop-token", proof)

    assert :ets.info(Dpop.table(), :size) == 1
    fresh = dpop_proof(key, "POST", url(mc, "/oauth/token"))
    assert {200, _, %{"token_type" => "DPoP"}} = exchange(mc, "desktop-token", fresh)
    assert :ets.info(Dpop.table(), :size) == 2
  end

  test "DPoP exchange and authenticated requests keep replay protection", %{mc: mc} do
    key = dpop_key()
    pairing = Auth.create_pairing_token(mc.store)
    exchange_proof = dpop_proof(key, "POST", url(mc, "/oauth/token"))

    assert {200, _, %{"access_token" => access, "token_type" => "DPoP", "expires_in" => 3600}} =
             exchange(mc, pairing, exchange_proof)

    path = "/api/auth/websocket-ticket"
    request_proof = dpop_proof(key, "POST", url(mc, path), access: access)
    headers = [{"authorization", "DPoP #{access}"}, {"dpop", request_proof}]

    assert {200, _, %{"ticket" => _}} = Mc.request(mc, :post, path, headers: headers)

    assert {401, _, %{"dpopFailureReason" => "replay"}} =
             Mc.request(mc, :post, path, headers: headers)
  end

  test "a legacy ticket needs its session's DPoP proof for RPC but not media", %{mc: mc} do
    key = dpop_key()
    pairing = Auth.create_pairing_token(mc.store)
    exchange_proof = dpop_proof(key, "POST", url(mc, "/oauth/token"))

    assert {200, _, %{"access_token" => access, "token_type" => "DPoP"}} =
             exchange(mc, pairing, exchange_proof)

    path = "/api/auth/websocket-ticket"
    request_proof = dpop_proof(key, "POST", url(mc, path), access: access)

    assert {200, _, %{"ticket" => ticket}} =
             Mc.request(mc, :post, path,
               headers: [{"authorization", "DPoP #{access}"}, {"dpop", request_proof}]
             )

    assert {:ok, _} = Auth.ticket_scopes(ticket)
    assert Auth.take_ticket(ticket) == :error

    socket_url = url(mc, "/ws?wsTicket=#{ticket}")
    socket_proof = dpop_proof(key, "GET", url(mc, "/ws"), access: ticket)
    assert {:ok, id} = Auth.take_ticket(ticket, {socket_proof, "GET", socket_url})
    assert {:ok, %{id: ^id}} = Auth.session(access)
  end

  test "the DPoP scheme is read in any letter case and refusals challenge for DPoP", %{mc: mc} do
    key = dpop_key()
    pairing = Auth.create_pairing_token(mc.store)
    exchange_proof = dpop_proof(key, "POST", url(mc, "/oauth/token"))

    assert {200, _, %{"access_token" => access, "token_type" => "DPoP"}} =
             exchange(mc, pairing, exchange_proof)

    path = "/api/auth/websocket-ticket"

    for scheme <- ["DPoP", "dpop", "DPOP"] do
      proof = dpop_proof(key, "POST", url(mc, path), access: access)

      assert {200, _, %{"ticket" => _}} =
               Mc.request(mc, :post, path,
                 headers: [{"authorization", "#{scheme} #{access}"}, {"dpop", proof}]
               ),
             "scheme #{scheme} should authenticate"

      assert {401, headers, %{"reason" => "invalid_credential"}} =
               Mc.request(mc, :post, path, headers: [{"authorization", "#{scheme} #{access}"}]),
             "scheme #{scheme} without a proof should be refused"

      assert {"www-authenticate", "DPoP"} in headers,
             "scheme #{scheme} refusal should challenge for DPoP, got: #{inspect(headers)}"
    end

    # A Bearer refusal is not a DPoP challenge.
    assert {401, headers, _} = Mc.request(mc, :post, path, bearer: access)
    refute {"www-authenticate", "DPoP"} in headers
  end

  # #1034: the replay table dies with the VM, so a proof accepted before a full
  # restart must not be accepted again after it, even one dated ahead of the
  # clock by the skew allowed, while proofs made once the cutoff passed are.
  test "a proof accepted before a full restart is refused after it", %{mc: mc} do
    # A fixed clock on a whole second, so the seconds below are exact.
    t = System.os_time(:second)
    Application.put_env(:hal_c2, :auth_now, t * 1000)
    on_exit(fn -> Application.delete_env(:hal_c2, :auth_now) end)

    key = dpop_key()
    pairing = Auth.create_pairing_token(mc.store)
    ahead = dpop_proof(key, "POST", url(mc, "/oauth/token"), iat: t + 5)
    assert {200, _, %{"token_type" => "DPoP"}} = exchange(mc, pairing, ahead)

    # A full restart two seconds on, heir and all: the new table remembers no
    # claim, and the proof dated five seconds ahead is still inside its window.
    Application.put_env(:hal_c2, :auth_now, (t + 2) * 1000)
    :ok = stop_supervised(Auth)
    start_supervised!(Auth)
    assert :ets.info(Dpop.table(), :size) == 0

    pairing = Auth.create_pairing_token(mc.store)
    assert {401, _, %{"dpopFailureReason" => "time_window"}} = exchange(mc, pairing, ahead)

    # A proof signed in the new VM's first five seconds is refused too: it cannot
    # be told from one the last run accepted.
    early = dpop_proof(key, "POST", url(mc, "/oauth/token"), iat: t + 2)
    assert {401, _, %{"dpopFailureReason" => "time_window"}} = exchange(mc, pairing, early)

    Application.put_env(:hal_c2, :auth_now, (t + 8) * 1000)
    fresh = dpop_proof(key, "POST", url(mc, "/oauth/token"), iat: t + 8)
    assert {200, _, %{"token_type" => "DPoP"}} = exchange(mc, pairing, fresh)
  end

  # #1040: a bare DPoP access token, without a proof, buys no ticket; the
  # session a proof-checked request found still does.
  test "a DPoP access token alone buys no ticket", %{mc: mc} do
    key = dpop_key()
    pairing = Auth.create_pairing_token(mc.store)
    proof = dpop_proof(key, "POST", url(mc, "/oauth/token"))

    assert {200, _, %{"access_token" => access, "token_type" => "DPoP"}} =
             exchange(mc, pairing, proof)

    assert Auth.issue_ticket(access) == :error
    assert {:ok, session} = Auth.session(access)
    assert {:ok, _ticket, _} = Auth.issue_ticket(session)
  end

  # #1037: failed exchanges from one client are answered 429 past the limit,
  # other clients are untouched, a valid pairing still completes, and that
  # success starts the client clean.
  test "failed exchanges are rate-limited per client, valid pairings are not", %{mc: mc} do
    key = dpop_key()
    proof = dpop_proof(key, "POST", url(mc, "/oauth/token"))

    for _ <- 1..20 do
      assert {400, _, %{"error" => "invalid_grant"}} = exchange(mc, "not-a-grant", proof)
    end

    assert {429, headers, %{"error" => "temporarily_unavailable"}} =
             exchange(mc, "not-a-grant", proof)

    assert {"retry-after", retry} = List.keyfind(headers, "retry-after", 0)
    assert String.to_integer(retry) in 1..60
    assert HalC2.Auth.ExchangeLimit.reserve({10, 0, 0, 9}) == :ok

    # A known grant is still looked at: with a bad proof it fails as usual...
    pairing = Auth.create_pairing_token(mc.store)
    forged = dpop_proof(key, "GET", url(mc, "/oauth/token"))

    assert {401, _, %{"dpopFailureReason" => "request_mismatch"}} =
             exchange(mc, pairing, forged)

    # ...and with a good one the pairing completes inside the window.
    fresh = dpop_proof(key, "POST", url(mc, "/oauth/token"))
    assert {200, _, %{"token_type" => "DPoP"}} = exchange(mc, pairing, fresh)
    assert {400, _, %{"error" => "invalid_grant"}} = exchange(mc, "not-a-grant", proof)
  end

  # #1037: past the address limit a known grant is still verified, but only ten
  # bad proofs on it per window, however they arrive; another grant has its own
  # budget, so a valid pairing from the same address still completes. A spent
  # budget refuses even a valid proof on that grant until the window passes.
  test "bad proofs on a known grant are limited per grant", %{mc: mc} do
    key = dpop_key()
    proof = dpop_proof(key, "POST", url(mc, "/oauth/token"))
    for _ <- 1..20, do: exchange(mc, "not-a-grant", proof)
    assert {429, _, _} = exchange(mc, "not-a-grant", proof)

    bad = fn -> forge_signature(dpop_proof(key, "POST", url(mc, "/oauth/token"))) end
    pairing = Auth.create_pairing_token(mc.store)

    for _ <- 1..10 do
      assert {401, _, %{"dpopFailureReason" => "invalid_proof"}} = exchange(mc, pairing, bad.())
    end

    assert {429, headers, %{"error" => "temporarily_unavailable"}} =
             exchange(mc, pairing, bad.())

    assert {"retry-after", _} = List.keyfind(headers, "retry-after", 0)
    assert {429, _, _} = exchange(mc, pairing, dpop_proof(key, "POST", url(mc, "/oauth/token")))

    # A concurrent burst on another live grant reaches verification at most ten times.
    burst = Auth.create_pairing_token(mc.store)

    statuses =
      1..30
      |> Enum.map(fn _ -> bad.() end)
      |> Enum.map(fn proof -> Task.async(fn -> exchange(mc, burst, proof) end) end)
      |> Enum.map(&(&1 |> Task.await() |> elem(0)))
      |> Enum.frequencies()

    assert statuses == %{401 => 10, 429 => 20}

    other = Auth.create_pairing_token(mc.store)
    fresh = dpop_proof(key, "POST", url(mc, "/oauth/token"))
    assert {200, _, %{"token_type" => "DPoP"}} = exchange(mc, other, fresh)
  end

  # A proof whose signature no longer matches its header and claims.
  defp forge_signature(proof) do
    [header, claims, sig] = String.split(proof, ".")
    <<first, rest::binary>> = Base.url_decode64!(sig, padding: false)

    Enum.join(
      [
        header,
        claims,
        Base.url_encode64(<<Bitwise.bxor(first, 1), rest::binary>>, padding: false)
      ],
      "."
    )
  end

  defp exchange(mc, token, proof) do
    Mc.request(mc, :post, "/oauth/token",
      form: %{
        "grant_type" => "urn:ietf:params:oauth:grant-type:token-exchange",
        "subject_token" => token,
        "subject_token_type" => "urn:hal-c2:params:oauth:token-type:environment-bootstrap"
      },
      headers: [{"dpop", proof}]
    )
  end

  defp dpop_key do
    {<<4, x::binary-32, y::binary-32>>, private} = :crypto.generate_key(:ecdh, :secp256r1)
    b64 = &Base.url_encode64(&1, padding: false)
    {%{"kty" => "EC", "crv" => "P-256", "x" => b64.(x), "y" => b64.(y)}, private}
  end

  defp dpop_proof({jwk, private}, method, url, opts \\ []) do
    b64 = &Base.url_encode64(&1, padding: false)
    header = b64.(JSON.encode!(%{"typ" => "dpop+jwt", "alg" => "ES256", "jwk" => jwk}))

    claims =
      %{
        "htm" => method,
        "htu" => url,
        "jti" => opts[:jti] || Base.encode16(:crypto.strong_rand_bytes(8)),
        "iat" => opts[:iat] || System.os_time(:second)
      }
      |> then(&if(opts[:access], do: Map.put(&1, "ath", Dpop.ath(opts[:access])), else: &1))

    input = header <> "." <> b64.(JSON.encode!(claims))
    der = :crypto.sign(:ecdsa, :sha256, input, [private, :secp256r1])
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    input <> "." <> b64.(<<r::256, s::256>>)
  end

  defp url(mc, path), do: "http://127.0.0.1:#{mc.port}#{path}"
end
