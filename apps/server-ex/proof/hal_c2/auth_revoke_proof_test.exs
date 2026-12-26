defmodule HalC2.AuthRevokeProofTest do
  # Revoking a client while its tickets are being issued and its sockets are opening, with
  # messages in any order. prop/hal_c2/auth_prop_test.exs runs the code on sequences of
  # calls; this explores every interleaving of the Auth process and the callers' and
  # sockets' steps for two sessions, three tickets and two sockets.
  @outside "a store write or read that no socket or ticket race depends on"
  @socket_traffic "the socket's other messages, which neither read nor change its session's scopes"

  use HalC2.Proof,
    model: "auth_revoke.maude",
    module: "AUTH-REVOKE",
    check: "AUTH-REVOKE-PROPS",
    code: [
      {:exports, HalC2.Auth},
      {:messages, HalC2.Auth},
      {:messages, HalC2.Web.Socket}
    ],
    covers: %{
      "HalC2.Auth.issue_ticket/2" => ~w(issueInsert issueOk issueWithdraw issueWithdrawTaken),
      "HalC2.Auth.take_ticket/2" => "take",
      "HalC2.Auth.connected/2" => "connect",
      "HalC2.Auth.session_scopes/1" => ~w(readFull readNone),
      "HalC2.Auth.revoke_client/1" =>
        ~w(revokeStart revokeRows revokeRowsNone revokeTicket revokeTicketsDone revokeClose revokeDone),
      "HalC2.Auth.revoke_session/2" => "revokeRows",
      "HalC2.Auth handle_cast {:connected, _, _, _}" => ~w(registerLive registerGone),
      "HalC2.Auth handle_call {:revoke_client, _}" =>
        ~w(revokeStart revokeRows revokeRowsNone revokeTicket revokeTicketsDone revokeClose revokeDone),
      "HalC2.Web.Socket handle_info {:hal_c2_session_revoked, _}" => "socketCloses",
      # The socket's own re-read of a session revoked outside the MC (the auth CLI).
      "HalC2.Web.Socket handle_info :recheck_session" => ~w(readFull readNone)
    },
    abstracts: %{
      "HalC2.Auth.session_subject/1" =>
        "reads who a session was granted to; takes no part in tickets or revoking",
      "HalC2.Auth.device_name/1" =>
        "reads what a session's device is called; takes no part in tickets or revoking",
      "HalC2.Auth.credential/1" =>
        "splits an Authorization header into scheme and credential; reads no state",
      "HalC2.Auth.client_report/1" =>
        "reads the surface and version a socket's query reports; reads no state",
      "HalC2.Web.Socket handle_info _" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_stream, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_stream, {_, _}, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_shell, {:rows, _, _, _}}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_shell, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_terminal, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_terminal_attach, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_terminal_down, _, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:nodeup, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_mc_ready, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_service_back, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info :hal_c2_code_installed" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:nodedown, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_followed, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_server_update, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_desktop_update_control, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_watched, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_watch_answer, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_watch_late, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_git_action, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_preview_automation, _, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:hal_c2_slack, _, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:rpc_reply, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info :flush" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:release_progress, _, _}" => @socket_traffic,
      "HalC2.Web.Socket handle_info {:DOWN, _, :process, _, _}" => @socket_traffic,
      "HalC2.Auth.create_pairing_token/2" => @outside,
      "HalC2.Auth.mint_pairing_link/2" => @outside,
      "HalC2.Auth.issue_session/3" => @outside,
      "HalC2.Auth.pairing_links/1" => @outside,
      "HalC2.Auth.revoke_pairing_link/2" => @outside,
      "HalC2.Auth.exchange/2" => @outside,
      "HalC2.Auth.session/1" => @outside,
      "HalC2.Auth.authenticate/1" => @outside,
      "HalC2.Auth.local_session/0" => @outside,
      "HalC2.Auth.request_session/1" => @outside,
      "HalC2.Auth.list_sessions/1" => @outside,
      "HalC2.Auth.ticket_scopes/1" => @outside,
      "HalC2.Auth.standard_scopes/0" => @outside,
      "HalC2.Auth.granted/1" =>
        "names a grant's scopes and permissions for clients; reads no state",
      "HalC2.Auth.create_pairing_link/1" => @outside,
      "HalC2.Auth.create_pairing_link/2" => @outside,
      "HalC2.Auth.create_cluster_invite/0" => @outside,
      "HalC2.Auth.cluster_invite?/1" => @outside,
      "HalC2.Auth.grant_known?/1" => @outside,
      "HalC2.Auth.consume_cluster_invite/3" => @outside,
      "HalC2.Auth.pairing_links/0" => @outside,
      "HalC2.Auth.revoke_pairing_link/1" => @outside,
      "HalC2.Auth.clients/0" => @outside,
      "HalC2.Auth.renew/1" =>
        "extends a session's row only while it exists, in the Auth process; a revoke deletes the row first or after, so a revoked session is never renewed",
      "HalC2.Auth handle_call {:renew, _}" =>
        "extends a session's row only while it exists, in the Auth process; a revoke deletes the row first or after, so a revoked session is never renewed",
      "HalC2.Auth.revoke_other_clients/1" =>
        "the same revoke as revoke_client/1, for every other session",
      "HalC2.Auth.prune/0" => @outside,
      "HalC2.Auth.subscribe/2" => @outside,
      "HalC2.Auth.unsubscribe/2" => @outside,
      "HalC2.Auth.start_link/1" => @outside,
      "HalC2.Auth.ensure_schema/1" => @outside,
      "HalC2.Auth.now/0" => @outside,
      "HalC2.Auth.session_method/1" => @outside,
      "HalC2.Auth handle_call {:exchange, _, _}" => @outside,
      "HalC2.Auth handle_call {:create_link, _}" => @outside,
      "HalC2.Auth handle_call {:create_link, _, _}" => @outside,
      "HalC2.Auth handle_call :create_cluster_invite" => @outside,
      "HalC2.Auth handle_call {:cluster_invite, _}" => @outside,
      "HalC2.Auth handle_call {:grant_known, _}" => @outside,
      "HalC2.Auth handle_call {:consume_cluster_invite, _, _, _}" => @outside,
      "HalC2.Auth handle_call :prune" => @outside,
      "HalC2.Auth handle_call :links" => @outside,
      "HalC2.Auth handle_call {:revoke_link, _}" => @outside,
      "HalC2.Auth handle_call :clients" => @outside,
      "HalC2.Auth handle_call {:revoke_others, _}" => "as revoke_client/1",
      "HalC2.Auth handle_call {:subscribe, _, _}" => @outside,
      "HalC2.Auth handle_cast {:unsubscribe, _, _}" => @outside,
      "HalC2.Auth handle_info :prune" => @outside,
      "HalC2.Auth handle_info :save_connections" =>
        "notes when a session connected on its row if that still exists; the socket was registered, or closed, when it connected",
      "HalC2.Auth handle_info {:DOWN, _, :process, _, _}" => @outside,
      "HalC2.Auth handle_info {:\"ETS-TRANSFER\", _, _, _}" => @outside
    },
    environment: %{},
    scenarios: %{
      "mc/platform/auth-and-scopes.feature" => [
        "A session buys a single-use socket ticket",
        "A ticket request without a valid session is refused",
        "Revoking a client closes the sockets it has open"
      ]
    }

  test "no ticket is handed out for a revoked session", %{proof: proof} do
    refute_reachable(proof, "initial", "badTicket", [])
  end

  test "no socket of a revoked session is registered", %{proof: proof} do
    refute_reachable(proof, "initial", "badLive", [])
  end

  test "a socket of a revoked session never stays open with its scopes", %{proof: proof} do
    refute_reachable(proof, "initial", "badOpen", [])
  end

  test "a ticket opens at most one socket", %{proof: proof} do
    refute_reachable(proof, "initial", "badReuse", [])
  end

  test "@live only holds sockets of existing sessions between messages", %{proof: proof} do
    refute_reachable(proof, "initial", "badLiveGone", [])
  end
end
