defmodule HalC2.AuthPropTest do
  @moduledoc """
  `HalC2.Auth` against a model of what it promises: a pairing token redeems once and
  grants the scopes it was minted with, and `grant_known?/1` knows it until then
  while it is live; a session authenticates until it expires or is
  revoked, as a bearer or by DPoP proof (each proof accepted once, for the key and
  token it names), and renewing it while valid moves its expiry to now plus its
  lifetime, never earlier; a WebSocket ticket opens one socket for a session that is still
  there; a client connecting while a save holds the store is registered at once and what
  it reports is noted after; while a save holds the store (`during_save/3`), what is asked
  of Auth is done in turn once it is over, or refused and never done, everyone else's
  questions are answered, and a revoked session is refused at once and for good, whether or
  not Auth crashes meanwhile; a client that follows the access list while pairing links and
  sessions change has, from its snapshot and the changes after it, the list as it is; a
  session's grant decides what it does with a terminal
  (watching one takes `terminal:read`, and the attach keeps its controls only with
  `terminal:operate`, as every other change does); what expired is rejected, and
  `prune/0` drops it. Time is a fixed clock the commands advance. Restarting
  `HalC2.Auth` must keep every pairing token and session, and forgets tickets and proof
  records (they live in ETS); a restarted Auth refuses every proof it could have
  accepted before it booted (made up to five seconds past its boot second, the clock
  skew it allows), since nothing remembers claiming them.

  A handle (an integer) names each token, session, ticket and proof, so a shrunk
  counterexample reads `exchange(3, 4, nil, nil, :as_issued)`. `HalC2.Prop.Auth` maps handles to
  the real credentials.

  The second property redeems and takes concurrently: single use means exactly one
  of any number of racing callers wins.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Auth
  alias HalC2.Prop.Auth, as: Reg
  alias HalC2.Store

  @moduletag timeout: :infinity

  @pairing_ttl :timer.minutes(5)
  @session_ttl :timer.hours(24 * 30)
  @dpop_ttl :timer.hours(1)
  @ticket_ttl :timer.minutes(5)
  @standard ~w(orchestration:read orchestration:operate terminal:operate review:write relay:read)
  @admin @standard ++ ~w(access:read access:write relay:write)
  # The narrower scopes split out of a legacy parent, child => parent. A grant naming
  # none of them holds every child of its parents; one naming any of them is exact.
  @split %{
    "settings:write" => "orchestration:operate",
    "providers:manage" => "orchestration:operate",
    "environment:maintain" => "orchestration:operate",
    "source-control:write" => "orchestration:operate",
    "filesystem:write" => "orchestration:operate",
    "preview:operate" => "orchestration:operate",
    "filesystem:read" => "orchestration:read",
    "diagnostics:read" => "orchestration:read",
    "terminal:read" => "terminal:operate"
  }
  @known @admin ++ Map.keys(@split)
  # A grant that watches threads and terminals and changes nothing.
  @read_only ~w(orchestration:read terminal:read)
  # The terminal methods, the one that reads (`terminal.list`) and every one that changes one.
  @terminal_methods ~w(terminal.list terminal.open terminal.write terminal.resize
                       terminal.clear terminal.restart terminal.close)
  @url "http://www.example.com/api/x"
  @ws_url "http://www.example.com/ws"

  property "tokens, tickets, sessions and proofs keep their promises",
    numtests: HalC2.Prop.numtests(100),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("auth")
            # The clock first: Auth notes its boot second from it, and proofs made
            # up to five seconds past it are refused (#1034).
            Reg.setup()
            HalC2.Prop.start_services([{Store, path: Store.home_path()}, Auth])
            {history, state, result} = run_commands(__MODULE__, cmds)
            stop_sockets()
            Reg.teardown()
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "a pairing link delegates only a valid subset of its creator's scopes",
    numtests: HalC2.Prop.numtests(100) do
    creator = let(scopes <- resize(5, list(grant_name())), do: Enum.uniq(scopes))

    requested =
      frequency([
        {2, nil},
        {8, resize(5, list(oneof([grant_name(), "bogus:scope"])))}
      ])

    forall {creator, requested} <- {creator, requested} do
      HalC2.Prop.scratch_home("auth-delegation")
      HalC2.Prop.start_services([{Store, path: Store.home_path()}, Auth])
      effective = requested || @standard

      valid? =
        effective != [] and effective == Enum.uniq(effective) and subset?(effective, creator)

      input = if requested == nil, do: %{}, else: %{"scopes" => requested}

      outcome =
        case Auth.create_pairing_link(input, creator) do
          {:ok, %{"credential" => credential}} ->
            [listed] = Auth.pairing_links()
            {:ok, _, _, granted} = Auth.exchange(credential)

            valid? and listed["scopes"] == told(effective) and
              Enum.sort(listed["permissions"]) == may(effective) and granted == effective

          {:error, :invalid_scope} ->
            not valid? and Auth.pairing_links() == []

          _ ->
            false
        end

      HalC2.Prop.stop_services()
      outcome
    end
  end

  property "older grants keep what they could do, and delegating never widens a grant",
    numtests: HalC2.Prop.numtests(300) do
    grant = let(scopes <- resize(6, list(grant_name())), do: Enum.uniq(scopes))

    forall {a, b, c} <- {grant, grant, grant} do
      effective = &HalC2.Auth.Scopes.effective/1
      covers? = &HalC2.Auth.Scopes.covers?/2
      legacy? = Enum.all?(a, &(&1 in @admin))

      # What a grant may do is the model's, and asking again changes nothing. Older
      # clients are told only names they decode, and a token's `scope` is never empty:
      # those names, or the exact ones of a grant naming none. A grant in the legacy
      # vocabulary holds each child exactly when it holds the parent, so nothing paired
      # is locked out. A chain of delegations covers no more than its first grant. The
      # store reads a grant back as written, a legacy one in its own words, and an MC
      # from before the split (a parent covering its children, other names unknown)
      # reading what it wrote holds nothing the grant withholds.
      told = HalC2.Auth.Scopes.told(a)
      oauth = String.split(HalC2.Auth.Scopes.oauth_scope(a))
      stored = HalC2.Auth.Scopes.store(a)

      older =
        for name <- String.split(stored),
            name in @admin,
            scope <- [name | for({child, ^name} <- @split, do: child)],
            do: scope

      Enum.sort(effective.(a)) == may(a) and
        effective.(effective.(a)) == effective.(a) and
        told -- @admin == [] and
        oauth == if(told == [], do: effective.(a), else: told) and
        (a == [] or oauth != []) and
        (not legacy? or
           Enum.all?(@split, fn {child, parent} -> child in effective.(a) == parent in a end)) and
        covers?.(a, b) == subset?(b, a) and
        (not (covers?.(a, b) and covers?.(b, c)) or covers?.(a, c)) and
        effective.(HalC2.Auth.Scopes.load(stored)) == effective.(a) and
        (not legacy? or stored == Enum.join(a, " ")) and
        Enum.all?(older, &(&1 in effective.(a)))
    end
  end

  # --- model ------------------------------------------------------------------

  # links: pending pairing tokens (unexpired or not, until pruned). sessions: rows of
  # the store, expired ones until pruned. The `*_seen` lists keep dead handles so
  # commands can use a token after it was redeemed, revoked or expired.
  def initial_state do
    %{
      clock: Reg.t0(),
      # The last proof second the running Auth refuses, its boot second plus the
      # five seconds of skew: a fresh VM's replay table remembers nothing (#1034).
      refused_through: div(Reg.t0(), 1000) + 5,
      next: 1,
      links: %{},
      links_seen: [],
      sessions: %{},
      sessions_seen: [],
      tickets: %{},
      tickets_seen: [],
      proofs: %{},
      # The seconds (iat) of socket proofs a key-bound ticket's upgrade claimed.
      ticket_proofs: [],
      sockets: %{}
    }
  end

  def command(state) do
    n = state.next

    frequency(
      [
        {5, {:call, __MODULE__, :mint_link, [n, link_scopes(), link_ttl(), maybe_key()]}},
        {1, {:call, __MODULE__, :mint_static, [n, boolean()]}},
        {2, {:call, __MODULE__, :pairing_links, []}},
        {2, {:call, __MODULE__, :clients, []}},
        {1, {:call, __MODULE__, :list_static, []}},
        {1, {:call, __MODULE__, :bad_credential, [oneof([:none, :bearer, :dpop, :basic])]}},
        {1, {:call, __MODULE__, :issue_local_ticket, [n]}},
        {3, {:call, __MODULE__, :advance, [duration()]}},
        {1, {:call, __MODULE__, :prune, []}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if state.links_seen == [] do
          []
        else
          [
            {8,
             let lh <- pick(Map.keys(state.links), state.links_seen) do
               # Usually the key the token is bound to, so exchanges succeed.
               bound = get_in(state.links, [lh, :bound])
               key = frequency([{4, bound}, {1, maybe_key()}])
               {:call, __MODULE__, :exchange, [lh, n, requested_scopes(), key, typing()]}
             end},
            {2,
             {:call, __MODULE__, :revoke_link, [pick(Map.keys(state.links), state.links_seen)]}},
            {2,
             {:call, __MODULE__, :grant_known, [pick(Map.keys(state.links), state.links_seen)]}}
          ]
        end ++
        if state.sessions_seen == [] do
          []
        else
          seen = pick(Map.keys(state.sessions), state.sessions_seen)

          [
            {3, {:call, __MODULE__, :bearer_request, [seen]}},
            {3, {:call, __MODULE__, :renew, [seen]}},
            {4,
             {:call, __MODULE__, :issue_ticket,
              [n, oneof([:token, :session]), seen, frequency([{1, nil}, {3, :rpc}, {1, :media}])]}},
            {3, {:call, __MODULE__, :revoke_client, [seen]}},
            {1, {:call, __MODULE__, :revoke_others, [seen]}},
            {2, {:call, __MODULE__, :connect, [seen, report()]}},
            {1, {:call, __MODULE__, :connect_during_save, [seen, resize(3, list(report()))]}},
            {3, {:call, __MODULE__, :during_save, [n, save_steps(state), save_ending()]}},
            {3, {:call, __MODULE__, :follow, [n, requests(state), requests(state)]}},
            {4, {:call, __MODULE__, :terminal_access, [seen, terminal_action()]}},
            {4, {:call, __MODULE__, :make_proof, [n, seen, key(), variant(), offset()]}}
          ]
        end ++
        if state.tickets_seen == [] do
          []
        else
          [
            {5,
             let t <- ticket_to_take(state) do
               # Usually no proof or the bound key's, so a binding is tested both ways.
               bound = get_in(state.tickets, [t, :key])
               signer = frequency([{2, :none}, {2, bound || :none}, {1, key()}])
               {:call, __MODULE__, :take_ticket, [t, signer]}
             end},
            {3,
             {:call, __MODULE__, :ticket_scopes,
              [pick(Map.keys(state.tickets), state.tickets_seen)]}}
          ]
        end ++
        if map_size(state.proofs) == 0 or state.sessions_seen == [] do
          []
        else
          [
            {6,
             {:call, __MODULE__, :send_proof,
              [oneof(Map.keys(state.proofs)), oneof(state.sessions_seen)]}}
          ]
        end ++
        if Enum.any?(state.sockets, fn {_, c} -> c > 0 end) do
          [
            {2,
             {:call, __MODULE__, :disconnect, [oneof(for {h, c} <- state.sockets, c > 0, do: h)]}}
          ]
        else
          []
        end
    )
  end

  # What happens while a save holds the store, in order: requests, one whose caller is gone
  # right after (`:gone`), and Auth crashing (its tables survive) or the MC restarting.
  defp save_steps(state) do
    session = pick(Map.keys(state.sessions), state.sessions_seen)
    request = request(state)

    step =
      frequency([
        {8, request},
        {2, {:gone, request}},
        {2, let(h <- session, do: {:connect, h, report()})},
        {2, :crash},
        {1, :restart}
      ])

    let({first, more} <- {step, resize(5, list(step))}, do: [first | more])
  end

  defp requests(state), do: resize(3, list(request(state)))

  defp request(state) do
    session = pick(Map.keys(state.sessions), state.sessions_seen)
    link = pick(Map.keys(state.links), state.links_seen)

    frequency([
      {4, let(lh <- link, do: {:exchange, lh, get_in(state.links, [lh, :bound])})},
      {2, {:renew, session}},
      {3, {:revoke_client, session}},
      {1, {:revoke_others, session}},
      {2, {:revoke_link, link}},
      {1, :mint}
    ])
  end

  # The save is over while everyone still waits, or only after they were told it is not
  # done, with a crash of Auth in between or not.
  defp save_ending, do: frequency([{3, :in_time}, {2, :too_late}, {1, :too_late_then_crash}])

  # Mostly something still alive, sometimes anything ever made, so dead credentials get used.
  defp pick([], seen), do: oneof(seen)
  defp pick(live, seen), do: frequency([{4, oneof(live)}, {1, oneof(seen)}])

  # Mostly legacy names, so grants in the older vocabulary stay common.
  defp grant_name, do: frequency([{3, oneof(@admin)}, {1, oneof(Map.keys(@split))}])

  # What a session does with a terminal: mostly subscribe to one, or call a method.
  defp terminal_action, do: frequency([{2, :watch}, {1, oneof(@terminal_methods)}])

  defp link_scopes do
    oneof([
      nil,
      nil,
      @read_only,
      let(s <- resize(5, list(oneof([grant_name(), "bogus:scope"]))), do: Enum.uniq(s))
    ])
  end

  defp requested_scopes do
    frequency([
      {8, nil},
      {2, let(s <- resize(4, list(oneof([grant_name(), "bogus:scope"]))), do: Enum.uniq(s))},
      {2, let(s <- resize(3, list(oneof(@standard))), do: Enum.uniq(s))},
      {1, @read_only}
    ])
  end

  # How a person types a pairing code from another screen: as shown, or in lower case with
  # spaces and hyphens between characters (`k7qx-2mrp 9twd`).
  defp typing do
    frequency([
      {3, :as_issued},
      {2, {:typed, boolean(), vector(11, oneof(["", "", " ", "-", " - "]))}}
    ])
  end

  defp retype(cred, :as_issued), do: cred

  defp retype(cred, {:typed, lower?, seps}) do
    [first | rest] = String.graphemes(cred)
    typed = Enum.zip_with(rest, seps, &(&2 <> &1)) |> then(&Enum.join([first | &1]))
    if lower?, do: String.downcase(typed), else: typed
  end

  defp link_ttl, do: frequency([{6, nil}, {1, 1_000}, {1, 60_000}])
  defp maybe_key, do: frequency([{3, nil}, {2, key()}])

  # What a socket reports about its client; `nil` is a value it leaves out.
  defp report, do: {oneof([nil, "desktop", "mobile", "toaster"]), oneof([nil, "1.0.0", "1.1.0"])}
  defp key, do: integer(0, Reg.key_count() - 1)

  # Key-bound tickets are rare (a DPoP session's RPC ticket), so they are picked often.
  defp ticket_to_take(state) do
    any = pick(Map.keys(state.tickets), state.tickets_seen)

    case for({t, %{key: k}} <- state.tickets, k != nil, do: t) do
      [] -> any
      bound -> frequency([{1, any}, {3, oneof(bound)}])
    end
  end

  defp variant,
    do: frequency([{6, :ok}, {1, :wrong_method}, {1, :wrong_url}, {1, :wrong_ath}, {1, :forged}])

  defp offset, do: oneof([0, 0, -1, -299, -300, -301, 4, 5, 6, 60, -3600])

  # Seconds: inside a proof's window, past it, past a ticket, a pairing token, an hour, a month.
  defp duration do
    frequency([
      {4, 1_000},
      {3, 4_000},
      {3, 100_000},
      {2, 301_000},
      {1, 400_000},
      {1, 61 * 60_000},
      {1, 31 * 24 * 3_600_000}
    ])
  end

  def precondition(state, {:call, _, cmd, [h, _]}) when cmd in [:connect, :connect_during_save],
    do: Map.has_key?(state.sessions, h)

  def precondition(state, {:call, _, :during_save, [_, steps, _]}),
    do: Enum.all?(steps, &step?(state, &1))

  # A client paired in between keeps its session until the end, which names its handle.
  def precondition(state, {:call, _, :follow, [_, before, later]}) do
    requests = before ++ later
    since_pairing = Enum.drop_while(requests, &(not match?({:exchange, _, _}, &1)))

    Enum.all?(requests, &step?(state, &1)) and
      not Enum.any?(since_pairing, &match?({:revoke_others, _}, &1))
  end

  def precondition(state, {:call, _, :issue_ticket, [_, :session, h, _]}),
    do: valid?(state, h)

  def precondition(state, {:call, _, :make_proof, [_, h, _, _, _]}),
    do: h in state.sessions_seen

  # A proof an earlier run of Auth accepted may be sent again: the boot cutoff
  # refuses every one it could have accepted, and `proof_outcome/3` says which.
  def precondition(state, {:call, _, :send_proof, [p, h]}),
    do: state.proofs[p] != nil and h in state.sessions_seen

  def precondition(state, {:call, _, :disconnect, [h]}), do: Map.get(state.sockets, h, 0) > 0

  def precondition(state, {:call, _, name, [h | _]})
      when name in [:exchange, :revoke_link, :grant_known],
      do: h in state.links_seen

  # Shrinking may drop the exchange that made a session handle.
  def precondition(state, {:call, _, name, [h]})
      when name in [:bearer_request, :renew, :revoke_client, :revoke_others],
      do: h in state.sessions_seen

  def precondition(state, {:call, _, :terminal_access, [h, _]}), do: h in state.sessions_seen

  def precondition(state, {:call, _, :issue_ticket, [_, :token, h, _]}),
    do: h in state.sessions_seen

  def precondition(state, {:call, _, :take_ticket, [t, _]}), do: t in state.tickets_seen
  def precondition(state, {:call, _, :ticket_scopes, [t]}), do: t in state.tickets_seen
  def precondition(_state, _call), do: true

  defp step?(state, {:gone, request}), do: step?(state, request)
  defp step?(state, {:exchange, lh, _key}), do: lh in state.links_seen
  defp step?(state, {:revoke_link, lh}), do: lh in state.links_seen
  defp step?(state, {:connect, h, _report}), do: Map.has_key?(state.sessions, h)
  defp step?(state, {_request, h}), do: h in state.sessions_seen
  defp step?(_state, _step), do: true

  defp valid?(state, h) do
    case state.sessions[h] do
      %{expires: expires} -> expires > state.clock
      nil -> false
    end
  end

  # --- next_state ---

  def next_state(state, _r, {:call, _, :mint_link, [h, scopes, ttl, key]}) do
    link = %{
      scopes: Enum.filter(scopes || @standard, &(&1 in @known)),
      expires: state.clock + (ttl || @pairing_ttl),
      bound: key
    }

    %{
      state
      | next: h + 1,
        links: Map.put(state.links, h, link),
        links_seen: state.links_seen ++ [h]
    }
  end

  def next_state(state, _r, {:call, _, :mint_static, [h, admin?]}) do
    link = %{
      scopes: if(admin?, do: @admin, else: @standard),
      expires: state.clock + @pairing_ttl,
      bound: nil
    }

    %{
      state
      | next: h + 1,
        links: Map.put(state.links, h, link),
        links_seen: state.links_seen ++ [h]
    }
  end

  def next_state(state, _r, {:call, _, :revoke_link, [h]}),
    do: %{state | links: Map.delete(state.links, h)}

  # However the code is typed (`typing/0`), it is the same code: one redemption in all.
  def next_state(state, _r, {:call, _, :exchange, [lh, sh, req, key, _typing]}) do
    link = state.links[lh]

    cond do
      link == nil or (link.bound != nil and link.bound != key) ->
        state

      # Refused for asking more than it grants, a link stays unused.
      link.expires > state.clock and not subset?(req, link.scopes) ->
        state

      link.expires <= state.clock ->
        %{state | links: Map.delete(state.links, lh)}

      true ->
        state = %{state | links: Map.delete(state.links, lh)}

        session = %{
          scopes: req || link.scopes,
          expires: state.clock + if(key, do: @dpop_ttl, else: @session_ttl),
          key: key
        }

        %{
          state
          | next: sh + 1,
            sessions: Map.put(state.sessions, sh, session),
            sessions_seen: state.sessions_seen ++ [sh]
        }
    end
  end

  def next_state(state, _r, {:call, _, :revoke_client, [h]}), do: drop_sessions(state, [h])

  def next_state(state, _r, {:call, _, :renew, [h]}) do
    if valid?(state, h),
      do: put_in(state.sessions[h].expires, renewed(state, h)),
      else: state
  end

  def next_state(state, _r, {:call, _, :revoke_others, [keep]}),
    do: drop_sessions(state, Map.keys(state.sessions) -- [keep])

  # A connection records what it reports and keeps what it leaves out.
  def next_state(state, _r, {:call, _, :connect, [h, {surface, version}]}) do
    {was_surface, was_version} = Map.get(state.sessions[h], :reported, {nil, nil})
    # An unknown surface is dropped, like one left out.
    surface = if surface in ["desktop", "mobile"], do: surface
    reported = {surface || was_surface, version || was_version}

    %{
      state
      | sockets: Map.update(state.sockets, h, 1, &(&1 + 1)),
        sessions: put_in(state.sessions, [h, :reported], reported)
    }
  end

  def next_state(state, r, {:call, _, :connect_during_save, [h, reports]}),
    do: Enum.reduce(reports, state, &next_state(&2, r, {:call, __MODULE__, :connect, [h, &1]}))

  def next_state(state, _r, {:call, _, :during_save, [n, steps, ending]}) do
    {state, _judged, _answers} = saved(state, n, steps, ending)
    state
  end

  def next_state(state, _r, {:call, _, :follow, [n, before, later]}),
    do: state |> in_turn(n, before ++ later) |> elem(0)

  def next_state(state, _r, {:call, _, :disconnect, [h]}),
    do: %{state | sockets: Map.update!(state.sockets, h, &(&1 - 1))}

  def next_state(state, _r, {:call, _, :advance, [ms]}), do: %{state | clock: state.clock + ms}

  # A DPoP session's RPC or legacy ticket is bound for socket redemption; media is not.
  # The token form buys a ticket only for a valid bearer session: a DPoP-bound
  # token without its proof gets nothing (#1040).
  def next_state(state, _r, {:call, _, :issue_ticket, [t, via, h, use]}) do
    if via == :token and (not valid?(state, h) or state.sessions[h].key != nil) do
      state
    else
      expires = min(state.clock + @ticket_ttl, state.sessions[h].expires)
      issued(state, t, h, expires, use, if(use == :media, do: nil, else: state.sessions[h].key))
    end
  end

  def next_state(state, _r, {:call, _, :issue_local_ticket, [t]}),
    do: issued(state, t, :local, state.clock + @ticket_ttl, nil, nil)

  # A refused ticket stays usable by its owner.
  def next_state(state, _r, {:call, _, :take_ticket, [t, signer]}) do
    case taken(state, t, signer) do
      {:ok, _} ->
        claimed = if state.tickets[t].key, do: [div(state.clock, 1000)], else: []

        %{
          state
          | tickets: Map.delete(state.tickets, t),
            ticket_proofs: state.ticket_proofs ++ claimed
        }

      :error ->
        state
    end
  end

  def next_state(state, _r, {:call, _, :make_proof, [p, h, k, variant, offset]}) do
    proof = %{h: h, k: k, variant: variant, iat: div(state.clock, 1000) + offset, accepted: false}
    %{state | next: p + 1, proofs: Map.put(state.proofs, p, proof)}
  end

  def next_state(state, _r, {:call, _, :send_proof, [p, h]}) do
    case proof_outcome(state, p, h) do
      :ok -> put_in(state.proofs[p].accepted, true)
      _ -> state
    end
  end

  def next_state(state, _r, {:call, _, :prune, []}) do
    now = state.clock
    live = fn map -> map |> Enum.reject(fn {_, v} -> v.expires <= now end) |> Map.new() end

    # A session that ran out takes the sockets it opened with it.
    ran_out = for {h, v} <- state.sessions, v.expires <= now, do: h

    %{
      state
      | links: live.(state.links),
        sessions: live.(state.sessions),
        tickets: live.(state.tickets),
        sockets: Map.drop(state.sockets, ran_out)
    }
  end

  def next_state(state, _r, {:call, _, :restart, []}) do
    # Tickets, proof records and socket registrations lived in the process. The
    # new run refuses proofs made up to five seconds past its boot second (#1034),
    # so none the last run accepted passes again.
    proofs = Map.new(state.proofs, fn {p, proof} -> {p, %{proof | accepted: :forgotten}} end)

    %{
      state
      | tickets: %{},
        proofs: proofs,
        ticket_proofs: [],
        sockets: %{},
        refused_through: div(state.clock, 1000) + 5
    }
  end

  def next_state(state, _r, _call), do: state

  # What a save does to `steps`, `n` naming the first: the state after it, what is judged
  # after each step (`judged/3`), and the answer due to each request that waits for one. The
  # queue holds the requests that wait, each with its place, or nil when nobody waits for it.
  defp saved(state, n, steps, ending) do
    {held, queue, judged, answers} =
      steps
      |> Enum.with_index(n)
      |> Enum.reduce({state, [], [], %{}}, fn {step, i}, {held, queue, judged, answers} ->
        {held, queue, closed, now} = step(step, i, held, queue, state)
        {held, queue, judged ++ [judged(held, queue, closed)], Map.merge(answers, now)}
      end)

    {state, answers} = Enum.reduce(queue, {held, answers}, &finish(&1, &2, ending))
    {%{state | next: n + length(steps)}, judged, answers}
  end

  # The state after `requests`, made one after the other, and the answer due to each.
  defp in_turn(state, n, requests) do
    {done, answers} =
      requests
      |> Enum.with_index(n)
      |> Enum.reduce({state, %{}}, fn {op, i}, acc -> finish({i, op}, acc, :in_time) end)

    {%{done | next: n + length(requests)}, answers}
  end

  defp step(:crash, _i, held, queue, _before),
    do: {held, for({_, op} <- queue, revoke?(op), do: {nil, op}), [], lost(queue)}

  # An MC that stops forgets what waits, revokes too, which is why none was called done.
  defp step(:restart, _i, held, queue, before) do
    held = %{held | sessions: before.sessions}
    {next_state(held, nil, {:call, __MODULE__, :restart, []}), [], [], lost(queue)}
  end

  defp step({:connect, h, report}, _i, held, queue, _before) do
    if h in refused_sessions(held, queue),
      do: {held, queue, [h], %{}},
      else: {next_state(held, nil, {:call, __MODULE__, :connect, [h, report]}), queue, [], %{}}
  end

  # Nobody is told of it, so it is not done, but for a revoke.
  defp step({:gone, op}, _i, held, queue, _before) do
    if revoke?(op), do: shut_out(held, queue, {nil, op}), else: {held, queue, [], %{}}
  end

  defp step({:renew, h} = op, i, held, queue, _before) do
    if h in refused_sessions(held, queue),
      do: {held, queue, [], %{i => :error}},
      else: {held, queue ++ [{i, op}], [], %{}}
  end

  defp step(op, i, held, queue, _before) do
    if revoke?(op),
      do: shut_out(held, queue, {i, op}),
      else: {held, queue ++ [{i, op}], [], %{}}
  end

  # A revoke that waits takes tickets and sockets at once, and one of links or of everyone
  # turns away the pairings that wait before it, which would let someone in after it.
  defp shut_out(held, queue, {_, op} = asked) do
    out = refused_sessions(held, [asked])
    closed = Enum.sort(for h <- out, Map.get(held.sockets, h, 0) > 0, do: h)

    {pairings, queue} =
      Enum.split_with(
        queue,
        &(elem(op, 0) in [:revoke_link, :revoke_others] and match?({_, {:exchange, _, _}}, &1))
      )

    held = %{drop_sessions(held, out) | sessions: held.sessions}
    {held, queue ++ [asked], closed, Map.new(pairings, fn {i, _} -> {i, {:error, :busy}} end)}
  end

  defp lost(queue), do: for({i, _} <- queue, i != nil, into: %{}, do: {i, :lost})

  defp finish({i, op}, {state, answers}, ending) do
    call = {:call, __MODULE__, request_name(op), request_args(op, i)}

    {answer, done?} =
      cond do
        ending == :in_time -> {{:as, state, call}, true}
        revoke?(op) -> {{:error, :revoke_waits}, true}
        true -> {{:error, :busy}, false}
      end

    {if(done?, do: next_state(state, nil, call), else: state),
     if(i, do: Map.put(answers, i, answer), else: answers)}
  end

  defp request_name(:mint), do: :mint_link
  defp request_name(op), do: elem(op, 0)
  defp request_args(:mint, i), do: [i, nil, nil, nil]
  defp request_args({:exchange, lh, key}, i), do: [lh, i, nil, key, :as_issued]
  defp request_args({_, h}, _i), do: [h]

  defp revoke?({name, _}), do: name in [:revoke_client, :revoke_others, :revoke_link]
  defp revoke?(_op), do: false

  # The sessions refused while the revokes in `queue` wait.
  defp refused_sessions(state, queue) do
    Enum.flat_map(queue, fn
      {_, {:revoke_client, h}} -> [h]
      {_, {:revoke_others, keep}} -> Map.keys(state.sessions) -- [keep]
      _ -> []
    end)
  end

  # Which sessions authenticate, which links pair, how many tickets there are, and which
  # sessions' sockets were just told to close.
  defp judged(state, queue, closed) do
    out = refused_sessions(state, queue)

    sessions = for h <- state.sessions_seen, do: {h, valid?(state, h) and h not in out}

    links =
      for h <- state.links_seen do
        link = state.links[h]
        waits? = Enum.any?(queue, &match?({_, {:revoke_link, ^h}}, &1))
        {h, link != nil and link.expires > state.clock and not waits?}
      end

    {Enum.sort(sessions), Enum.sort(links), map_size(state.tickets), closed}
  end

  # A renewal moves the expiry to now plus the session's lifetime, never earlier.
  defp renewed(state, h) do
    session = state.sessions[h]
    max(session.expires, state.clock + if(session.key, do: @dpop_ttl, else: @session_ttl))
  end

  # A request is granted when everything it may do, the grant may too.
  defp subset?(nil, _granted), do: true

  defp subset?(req, granted),
    do: Enum.all?(req, &(&1 in @known)) and may(req) -- may(granted) == []

  # Everything a grant may do, sorted (see `@split`).
  defp may(scopes) do
    if Enum.any?(scopes, &is_map_key(@split, &1)),
      do: scopes |> Enum.filter(&(&1 in @known)) |> Enum.uniq() |> Enum.sort(),
      else: Enum.sort(Enum.uniq(scopes ++ for({c, p} <- @split, p in scopes, do: c)))
  end

  # The legacy names a grant is reported by, in its order, for clients that know no more.
  defp told(scopes), do: Enum.filter(scopes, &(&1 in @admin))

  defp issued(state, t, sess, expires, use, key) do
    ticket = %{expires: expires, sess: sess, use: use, key: key}

    %{
      state
      | next: t + 1,
        tickets: Map.put(state.tickets, t, ticket),
        tickets_seen: state.tickets_seen ++ [t]
    }
  end

  # Taking a ticket on the client socket, with a proof signed by key `signer` (or none):
  # a media ticket never opens it, a key-bound one only with that key's proof.
  # A key-bound ticket's upgrade signs a proof now, which the boot cutoff refuses.
  defp taken(state, t, signer) do
    fresh? = div(state.clock, 1000) > state.refused_through

    case state.tickets[t] do
      %{expires: expires, use: use, key: key, sess: sess}
      when expires > state.clock and use != :media and
             (is_nil(key) or (key == signer and fresh?)) ->
        {:ok, sess}

      _ ->
        :error
    end
  end

  defp drop_sessions(state, hs) do
    %{
      state
      | sessions: Map.drop(state.sessions, hs),
        tickets: state.tickets |> Enum.reject(fn {_, t} -> t.sess in hs end) |> Map.new(),
        sockets: Map.drop(state.sockets, hs)
    }
  end

  # What sending proof `p` as session `as` does: the first failing check, in the
  # order `HalC2.Auth.Dpop` makes them, or `:ok`.
  defp proof_outcome(state, p, as) do
    proof = state.proofs[p]
    session = state.sessions[as]
    now = div(state.clock, 1000)

    cond do
      not valid?(state, as) or session.key == nil ->
        :invalid_proof

      proof.k != session.key ->
        :key_mismatch

      proof.variant in [:wrong_method, :wrong_url] ->
        :request_mismatch

      proof.variant == :wrong_ath or proof.h != as ->
        :token_mismatch

      proof.variant == :forged ->
        :invalid_proof

      proof.iat > now + 5 or now - proof.iat > 300 or proof.iat <= state.refused_through ->
        :time_window

      proof.accepted == true ->
        :replay

      true ->
        :ok
    end
  end

  # --- postconditions ---

  def postcondition(_state, {:call, _, :mint_link, _}, result), do: result == :ok
  def postcondition(_state, {:call, _, :mint_static, _}, result), do: result == :ok
  def postcondition(_state, {:call, _, :advance, _}, result), do: result == :ok
  def postcondition(_state, {:call, _, :restart, _}, result), do: result == :ok

  def postcondition(state, {:call, _, :pairing_links, []}, result) do
    expected =
      for {h, l} <- state.links,
          l.expires > state.clock,
          do: {h, told(l.scopes), may(l.scopes), l.expires}

    result == Enum.sort(expected)
  end

  def postcondition(state, {:call, _, :revoke_link, [h]}, result),
    do: result == Map.has_key?(state.links, h)

  # Known while the link is live, whatever key it is bound to; read, not spent.
  def postcondition(state, {:call, _, :grant_known, [h]}, result) do
    link = state.links[h]
    result == (link != nil and link.expires > state.clock)
  end

  def postcondition(state, {:call, _, :exchange, [lh, _sh, req, key, _typing]}, result) do
    link = state.links[lh]

    cond do
      link == nil or (link.bound != nil and link.bound != key) ->
        result == :error

      link.expires <= state.clock ->
        result == :error

      not subset?(req, link.scopes) ->
        result == {:error, :scope_not_granted}

      true ->
        ttl = if key, do: @dpop_ttl, else: @session_ttl
        result == {:ok, div(ttl, 1000), req || link.scopes}
    end
  end

  # A client whose session ran out stays listed while its socket is open.
  def postcondition(state, {:call, _, :clients, []}, {result, ordered?}) do
    expected =
      for {h, s} <- state.sessions,
          s.expires > state.clock or Map.get(state.sockets, h, 0) > 0 do
        {h, told(s.scopes), may(s.scopes), s.expires,
         if(s.key, do: "dpop-access-token", else: "bearer-access-token"),
         Map.get(state.sockets, h, 0) > 0, Map.get(s, :reported, {nil, nil})}
      end

    ordered? and result == Enum.sort(expected)
  end

  def postcondition(state, {:call, _, :list_static, []}, result) do
    expected =
      for {h, s} <- state.sessions, s.expires > state.clock do
        {h, told(s.scopes), may(s.scopes), s.expires,
         if(s.key, do: "dpop-access-token", else: "bearer-access-token"), false,
         Map.get(s, :reported, {nil, nil})}
      end

    result == Enum.sort(expected)
  end

  def postcondition(state, {:call, _, :revoke_client, [h]}, {result, closed}) do
    exists = Map.has_key?(state.sessions, h)

    result == exists and
      closed == if(exists and Map.get(state.sockets, h, 0) > 0, do: [h], else: [])
  end

  def postcondition(state, {:call, _, :revoke_others, [keep]}, {count, closed}) do
    revoked = Map.keys(state.sessions) -- [keep]

    count == length(revoked) and
      closed == Enum.sort(for h <- revoked, Map.get(state.sockets, h, 0) > 0, do: h)
  end

  def postcondition(_state, {:call, _, :connect, _}, result), do: result == :ok

  # Auth answered while the save held the store, listing the session as connected.
  def postcondition(state, {:call, _, :connect_during_save, [h, reports]}, result),
    do: result == (reports != [] or Map.get(state.sockets, h, 0) > 0)

  def postcondition(state, {:call, _, :during_save, [n, steps, ending]}, {judged, answers}) do
    {_state, expected, due} = saved(state, n, steps, ending)

    judged == expected and Map.keys(answers) == Map.keys(due) and
      Enum.all?(due, fn {i, answer} -> answered?(answer, answers[i], state) end)
  end

  def postcondition(state, {:call, _, :follow, [n, before, later]}, result) do
    {held, due} = in_turn(state, n, before ++ later)
    closed = for {h, c} <- state.sockets, c > 0, not is_map_key(held.sockets, h), do: h

    Enum.all?(due, fn {i, answer} -> answered?(answer, result.answers[i], state) end) and
      result.closed == Enum.sort(closed) and result.rising? and
      postcondition(held, {:call, __MODULE__, :pairing_links, []}, result.links) and
      postcondition(held, {:call, __MODULE__, :clients, []}, {result.clients, true})
  end

  def postcondition(_state, {:call, _, :disconnect, _}, result), do: result == :ok

  def postcondition(state, {:call, _, :bearer_request, [h]}, result) do
    if valid?(state, h) and state.sessions[h].key == nil,
      do: result == {:ok, h},
      else: result == {:error, "invalid_credential", nil}
  end

  def postcondition(state, {:call, _, :renew, [h]}, result) do
    if valid?(state, h),
      do: result == {:ok, renewed(state, h)},
      else: result == :error
  end

  def postcondition(_state, {:call, _, :bad_credential, [kind]}, result) do
    case kind do
      :none -> result == {:error, "missing_credential", nil}
      :dpop -> result == {:error, "invalid_credential", :invalid_proof}
      _ -> result == {:error, "invalid_credential", nil}
    end
  end

  def postcondition(state, {:call, _, :issue_ticket, [_t, via, h, _use]}, result) do
    if via == :token and (not valid?(state, h) or state.sessions[h].key != nil),
      do: result == :error,
      else: result == {:ok, min(state.clock + @ticket_ttl, state.sessions[h].expires)}
  end

  def postcondition(state, {:call, _, :issue_local_ticket, _}, result),
    do: result == {:ok, state.clock + @ticket_ttl}

  def postcondition(state, {:call, _, :take_ticket, [t, signer]}, result),
    do: result == taken(state, t, signer)

  def postcondition(state, {:call, _, :ticket_scopes, [t]}, result) do
    case state.tickets[t] do
      %{expires: expires, use: :rpc} when expires > state.clock ->
        result == :error

      %{expires: expires, sess: sess} when expires > state.clock ->
        if sess == :local do
          result == {:ok, may(@admin)}
        else
          valid?(state, sess) and result == {:ok, may(state.sessions[sess].scopes)}
        end

      _ ->
        result == :error
    end
  end

  def postcondition(_state, {:call, _, :make_proof, _}, result), do: result == :ok

  # Watching a terminal takes `terminal:read`, and the attach keeps its controls only with
  # `terminal:operate` too; listing terminals reads, every other terminal call operates.
  def postcondition(state, {:call, _, :terminal_access, [h, action]}, result) do
    may = if valid?(state, h), do: may(state.sessions[h].scopes), else: []

    result ==
      case action do
        :watch ->
          # An exact grant may operate a terminal it may not watch.
          cond do
            "terminal:read" not in may -> {:refused, "terminal:read"}
            "terminal:operate" in may -> :controls
            true -> :watch
          end

        "terminal.list" ->
          if "terminal:read" in may, do: :allowed, else: :refused

        _ ->
          if "terminal:operate" in may, do: :allowed, else: :refused
      end
  end

  def postcondition(state, {:call, _, :send_proof, [p, as]}, result) do
    case proof_outcome(state, p, as) do
      :ok -> result == {:ok, as}
      reason -> result == {:error, "invalid_credential", reason}
    end
  end

  def postcondition(state, {:call, _, :prune, []}, {removed, remaining, closed, announced}) do
    now = state.clock

    ran_out =
      Enum.sort(
        for {h, v} <- state.sessions, v.expires <= now, Map.get(state.sockets, h, 0) > 0, do: h
      )

    count = fn map -> Enum.count(map, fn {_, v} -> v.expires <= now end) end
    threshold = div(now, 1000) - 305

    live_proofs =
      Enum.count(state.proofs, fn {_, p} -> p.accepted == true and p.iat >= threshold end) +
        Enum.count(state.ticket_proofs, &(&1 >= threshold))

    removed.pairing == count.(state.links) and removed.sessions == count.(state.sessions) and
      removed.tickets == count.(state.tickets) and
      remaining.pairing == map_size(state.links) - count.(state.links) and
      remaining.sessions == map_size(state.sessions) - count.(state.sessions) and
      remaining.tickets == map_size(state.tickets) - count.(state.tickets) and
      remaining.proofs <= live_proofs and closed == ran_out and
      announced == Enum.sort(for {h, v} <- state.sessions, v.expires <= now, do: h)
  end

  # A revoke takes the place of an earlier one nobody waits for, and is then answered for
  # both: there was something to revoke, though the model has it gone already.
  defp answered?({:as, state, {_, _, :revoke_client, [h]}}, result, _before),
    do: if(Map.has_key?(state.sessions, h), do: result == true, else: is_boolean(result))

  defp answered?({:as, state, {_, _, :revoke_link, [h]}}, result, _before),
    do: if(Map.has_key?(state.links, h), do: result == true, else: is_boolean(result))

  defp answered?({:as, state, {_, _, :revoke_others, [keep]}}, result, before) do
    is_integer(result) and result >= length(Map.keys(state.sessions) -- [keep]) and
      result <= length(Map.keys(before.sessions) -- [keep])
  end

  defp answered?({:as, state, call}, result, _before), do: postcondition(state, call, result)
  defp answered?(answer, result, _before), do: result == answer

  # --- system under test --------------------------------------------------------

  def mint_link(h, scopes, ttl, key) do
    input =
      %{}
      |> then(&if(scopes, do: Map.put(&1, "scopes", scopes), else: &1))
      |> then(&if(ttl, do: Map.put(&1, "ttlMs", ttl), else: &1))
      |> then(&if(key, do: Map.put(&1, "proofKeyThumbprint", Reg.thumbprint(key)), else: &1))

    {:ok, %{"id" => id, "credential" => cred}} = Auth.create_pairing_link(input)
    register_link(h, id, cred)
  end

  def mint_static(h, admin?) do
    before = link_ids()
    cred = Auth.create_pairing_token(Store.path(), admin: admin?)
    [id] = link_ids() -- before
    register_link(h, id, cred)
  end

  defp register_link(h, id, cred) do
    Reg.put({:link, h}, {id, cred})
    Reg.put({:id, id}, {:link, h})
    :ok
  end

  defp link_ids, do: for(l <- Auth.pairing_links(), do: l["id"])

  def pairing_links, do: summarize_links(Auth.pairing_links())

  defp summarize_links(rows) do
    rows
    |> Enum.map(fn l ->
      {:link, h} = Reg.get({:id, l["id"]})
      {h, l["scopes"], Enum.sort(l["permissions"]), ms(l["expiresAt"])}
    end)
    |> Enum.sort()
  end

  def revoke_link(h) do
    {id, _} = Reg.get({:link, h})
    Auth.revoke_pairing_link(id)
  end

  def grant_known(h) do
    {_, cred} = Reg.get({:link, h})
    Auth.grant_known?(cred)
  end

  def exchange(lh, sh, req, key, typing) do
    {_, cred} = Reg.get({:link, lh})
    paired(sh, Auth.exchange(retype(cred, typing), client(req, key)))
  end

  defp client(req, key) do
    %{label: "prop"}
    |> then(&if(req, do: Map.put(&1, :scopes, req), else: &1))
    |> then(&if(key, do: Map.put(&1, :proof_jkt, Reg.thumbprint(key)), else: &1))
  end

  defp paired(sh, {:ok, access, secs, scopes}) do
    {:ok, %{id: id}} = Auth.session(access)
    Reg.put({:session, sh}, {id, access})
    Reg.put({:id, id}, {:session, sh})
    {:ok, secs, scopes}
  end

  defp paired(_sh, refused), do: refused

  # The list sorted by `summarize/2`, and whether the MC listed it administrators first,
  # then the connected, then the newest.
  def clients do
    rows = Auth.clients()
    rank = &{"access:write" not in &1["scopes"], not &1["connected"]}

    ordered? =
      rows
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.all?(fn [a, b] ->
        rank.(a) < rank.(b) or (rank.(a) == rank.(b) and a["issuedAt"] >= b["issuedAt"])
      end)

    {summarize(rows, true), ordered?}
  end

  def list_static, do: summarize(Auth.list_sessions(Store.path()), false)

  defp summarize(rows, connected?) do
    rows
    |> Enum.map(fn row ->
      {:session, h} = Reg.get({:id, row["sessionId"]})

      {h, row["scopes"], Enum.sort(row["permissions"]), ms(row["expiresAt"]), row["method"],
       connected? and row["connected"], {row["client"]["surface"], row["client"]["appVersion"]}}
    end)
    |> Enum.sort()
  end

  defp ms(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at, :millisecond)
  end

  def revoke_client(h) do
    {id, _} = Reg.get({:session, h})
    result = Auth.revoke_client(id)
    {result, closed_sockets()}
  end

  def revoke_others(keep) do
    {id, _} = Reg.get({:session, keep})
    count = Auth.revoke_other_clients(id)
    {count, closed_sockets()}
  end

  def bearer_request(h) do
    {_, access} = Reg.get({:session, h})
    request("Bearer " <> access, nil)
  end

  # `POST /api/auth/session/renew` past authentication (modelled by `bearer_request` and
  # `send_proof`): the session row as the request found it.
  def renew(h) do
    {id, _} = Reg.get({:session, h})
    Auth.renew(%{id: id})
  end

  def bad_credential(:none), do: request(nil, nil)
  def bad_credential(:bearer), do: request("Bearer nope", nil)
  def bad_credential(:dpop), do: request("DPoP nope", nil)
  def bad_credential(:basic), do: request("Basic eDp5", nil)

  def make_proof(p, h, k, variant, offset) do
    {_, access} = Reg.get({:session, h})
    Reg.put({:proof, p}, Reg.proof(k, access, "jti-#{p}", offset, variant, "GET", @url))
    :ok
  end

  def send_proof(p, as) do
    {_, access} = Reg.get({:session, as})
    request("DPoP " <> access, Reg.get({:proof, p}))
  end

  defp request(authorization, proof) do
    conn = Plug.Test.conn(:get, @url)

    conn =
      if authorization,
        do: Plug.Conn.put_req_header(conn, "authorization", authorization),
        else: conn

    conn = if proof, do: Plug.Conn.put_req_header(conn, "dpop", proof), else: conn

    case Auth.authenticate(conn) do
      {:ok, %{id: id}} ->
        {:session, h} = Reg.get({:id, id})
        {:ok, h}

      other ->
        other
    end
  end

  def issue_ticket(t, via, h, use) do
    {_id, access} = Reg.get({:session, h})

    result =
      case via do
        :token -> Auth.issue_ticket(access, use)
        # What `request_session/1` would have found for the session.
        :session -> Auth.issue_ticket(elem(Auth.session(access), 1), use)
      end

    case result do
      {:ok, ticket, expires} ->
        Reg.put({:ticket, t}, ticket)
        {:ok, expires}

      :error ->
        :error
    end
  end

  def issue_local_ticket(t) do
    {:ok, ticket, expires} = Auth.issue_ticket(Auth.local_session())
    Reg.put({:ticket, t}, ticket)
    {:ok, expires}
  end

  # The client socket's upgrade, with a fresh proof from key `signer` naming the ticket.
  def take_ticket(t, signer) do
    ticket = Reg.get({:ticket, t})

    proof =
      if signer != :none do
        jti = "ticket-#{System.unique_integer([:positive])}"
        {Reg.proof(signer, ticket, jti, 0, :ok, "GET", @ws_url), "GET", @ws_url}
      end

    case Auth.take_ticket(ticket, proof) do
      {:ok, nil} ->
        {:ok, :local}

      {:ok, id} ->
        {:session, h} = Reg.get({:id, id})
        {:ok, h}

      :error ->
        :error
    end
  end

  def ticket_scopes(t) do
    with {:ok, scopes} <- Auth.ticket_scopes(Reg.get({:ticket, t})), do: {:ok, Enum.sort(scopes)}
  end

  # A socket on session `h` subscribing to a terminal with every control an attach takes
  # (`:watch`), or calling a terminal method: what the socket's scope check lets through.
  def terminal_access(h, action) do
    {id, _} = Reg.get({:session, h})

    scopes =
      case Auth.session_scopes(id) do
        {:ok, scopes} -> scopes
        :error -> []
      end

    terminal_access_with(scopes, action)
  end

  defp terminal_access_with(scopes, :watch) do
    attach = %{
      "threadId" => "th",
      "terminalId" => "default",
      "cwd" => "/work",
      "cols" => 80,
      "rows" => 24,
      "command" => "ls",
      "restartIfNotRunning" => true,
      "maxHistoryBytes" => 1_000
    }

    watch = Map.take(attach, ["threadId", "terminalId", "maxHistoryBytes"])

    case HalC2.Rpc.terminal_watch(attach, scopes) do
      {:ok, ^attach} -> :controls
      {:ok, ^watch} -> :watch
      {:ok, other} -> {:attached, other}
      {:error, scope} -> {:refused, scope}
    end
  end

  defp terminal_access_with(scopes, method) do
    if Enum.all?(HalC2.Rpc.required_scopes(method, %{}), &(&1 in scopes)),
      do: :allowed,
      else: :refused
  end

  def advance(ms), do: Reg.advance(ms)

  def prune do
    # Watchers are told each expired client is gone, so a live view stops listing it.
    Auth.subscribe(self())
    _ = drain_removed([])
    removed = Auth.prune()
    _ = :sys.get_state(Auth)
    gone = drain_removed([])
    Auth.unsubscribe(self())

    announced =
      for {{:session, h}, {id, _}} <- :ets.tab2list(:auth_prop_handles), id in gone, do: h

    remaining = %{
      pairing: count("auth_pairing"),
      sessions: count("auth_sessions"),
      tickets: :ets.info(Auth.Tickets, :size),
      proofs: :ets.info(Auth.Dpop.Proofs, :size)
    }

    {removed, remaining, closed_sockets(), Enum.sort(announced)}
  end

  defp drain_removed(acc) do
    receive do
      {:hal_c2_auth_access, %{"type" => "clientRemoved", "payload" => %{"sessionId" => id}}} ->
        drain_removed([id | acc])

      {:hal_c2_auth_access, _} ->
        drain_removed(acc)
    after
      0 -> acc
    end
  end

  defp count(table) do
    {:ok, db} = Exqlite.Sqlite3.open(Store.path())
    {:ok, stmt} = Exqlite.Sqlite3.prepare(db, "SELECT count(*) FROM #{table}")
    {:ok, [[n]]} = Exqlite.Sqlite3.fetch_all(db, stmt)
    Exqlite.Sqlite3.release(db, stmt)
    Exqlite.Sqlite3.close(db)
    n
  end

  def restart do
    stop_sockets()
    HalC2.Prop.restart_service(Auth)
  end

  # Sockets are processes that register with Auth, forward the revocation they are
  # sent, and answer a barrier so a test can read what they received.
  def connect(h, {surface, version}) do
    {id, _} = Reg.get({:session, h})
    parent = self()
    # Raw query values, as the socket upgrade passes them to `Auth.client_report/1`.
    query = %{"clientSurface" => surface || "", "clientAppVersion" => version || " "}

    pid =
      spawn(fn ->
        Auth.connected(id, Auth.client_report(query))
        send(parent, {:connected, self()})
        socket_loop(parent, h)
      end)

    receive do
      {:connected, ^pid} -> :ok
    end

    # `connected/2` is a cast: a round trip to Auth comes after it, so the report
    # is recorded before the next command (a restart would drop a queued cast).
    _ = :sys.get_state(Auth)

    Reg.put({:sockets, h}, Reg.get({:sockets, h}, []) ++ [pid])
    :ok
  end

  # Clients that connect while a save holds the store: whether Auth, asked during it, has
  # the session as connected. What they report is in the store once the save is done.
  def connect_during_save(h, reports) do
    {id, _} = Reg.get({:session, h})
    {:ok, save} = Exqlite.Sqlite3.open(Store.path())
    :ok = Exqlite.Sqlite3.execute(save, "BEGIN IMMEDIATE")
    for report <- reports, do: :ok = connect(h, report)
    connected = Enum.any?(Auth.clients(), &(&1["sessionId"] == id and &1["connected"]))
    :ok = Exqlite.Sqlite3.execute(save, "ROLLBACK")
    :ok = Exqlite.Sqlite3.close(save)
    work_off()
    connected
  end

  # `steps` while a save holds the store: what is judged after each, and what each request
  # was answered, by its place. Nothing here waits for the clock: those who wait do so as
  # long as the save takes, or (`:too_late`) have waited long enough all at once.
  def during_save(n, steps, ending) do
    {:ok, save} = Exqlite.Sqlite3.open(Store.path())
    :ok = Exqlite.Sqlite3.execute(save, "BEGIN IMMEDIATE")

    {judged, asked} =
      steps
      |> Enum.with_index(n)
      |> Enum.map_reduce([], fn {step, i}, asked ->
        request = take_step(step)
        waiting_until(:infinity)
        {really_judged(), if(request, do: asked ++ [{i, step, request}], else: asked)}
      end)

    if ending != :in_time do
      waiting_until(System.monotonic_time(:millisecond))
      work_off()
    end

    if ending == :too_late_then_crash, do: crash()
    :ok = Exqlite.Sqlite3.execute(save, "ROLLBACK")
    :ok = Exqlite.Sqlite3.close(save)
    work_off()
    {judged, Map.new(asked, fn {i, step, request} -> {i, answer(i, step, request)} end)}
  end

  # Follows the access list with `before` asked of Auth just before and `later` just after,
  # all of it waiting for Auth at once: the list the snapshot and the changes after it
  # make, and whether each change came after the last.
  def follow(n, before, later) do
    :ok = :sys.suspend(Auth)
    ask = fn steps -> for {op, i} <- steps, do: {i, op, take_step(op)} end
    {before, later} = (before ++ later) |> Enum.with_index(n) |> Enum.split(length(before))
    asked = ask.(before)
    snapshot = :gen_server.send_request(Auth, {:subscribe, self(), nil})
    asked = asked ++ ask.(later)
    :ok = :sys.resume(Auth)

    {:reply, {:ok, revision, listed}} = :gen_server.receive_response(snapshot, 5_000)
    answers = Map.new(asked, fn {i, op, request} -> {i, answer(i, op, request)} end)
    closed = closed_sockets()
    _ = :sys.get_state(Auth)
    Auth.unsubscribe(self())
    changes = drain_changes([])
    revisions = [revision | Enum.map(changes, & &1["revision"])]

    links = Map.new(listed["pairingLinks"], &{&1["id"], &1})
    clients = Map.new(listed["clientSessions"], &{&1["sessionId"], &1})
    {links, clients} = Enum.reduce(changes, {links, clients}, &changed/2)

    %{
      answers: answers,
      closed: closed,
      rising?: revisions == revisions |> Enum.sort() |> Enum.dedup(),
      links: links |> Map.values() |> summarize_links(),
      clients: clients |> Map.values() |> summarize(true)
    }
  end

  defp drain_changes(acc) do
    receive do
      {:hal_c2_auth_access, change} -> drain_changes([change | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp changed(%{"type" => type, "payload" => payload}, {links, clients}) do
    case type do
      "pairingLinkUpserted" -> {Map.put(links, payload["id"], payload), clients}
      "pairingLinkRemoved" -> {Map.delete(links, payload["id"]), clients}
      "clientUpserted" -> {links, Map.put(clients, payload["sessionId"], payload)}
      "clientRemoved" -> {links, Map.delete(clients, payload["sessionId"])}
    end
  end

  defp take_step(:crash), do: crash()
  defp take_step(:restart), do: if(restart() == :ok, do: nil)
  defp take_step({:connect, h, report}), do: if(connect(h, report) == :ok, do: nil)

  defp take_step({:gone, op}) do
    message = message(op)
    {pid, ref} = spawn_monitor(fn -> :gen_server.send_request(Auth, message) end)
    receive do: ({:DOWN, ^ref, _, ^pid, _} -> nil)
  end

  # Sent from here, so requests reach Auth in the order of the steps.
  defp take_step(op), do: :gen_server.send_request(Auth, message(op))

  defp message({:exchange, lh, key}),
    do: {:exchange, elem(Reg.get({:link, lh}), 1), client(nil, key)}

  defp message({:revoke_link, lh}), do: {:revoke_link, elem(Reg.get({:link, lh}), 0)}
  defp message(:mint), do: {:create_link, %{}}
  defp message({name, h}), do: {name, elem(Reg.get({:session, h}), 0)}

  defp answer(i, step, request) do
    case {step, :gen_server.receive_response(request, 5_000)} do
      {{:exchange, _, _}, {:reply, answer}} ->
        paired(i, answer)

      {:mint, {:reply, {:ok, %{"id" => id, "credential" => cred}}}} ->
        register_link(i, id, cred)

      {_, {:reply, answer}} ->
        answer

      {_, {:error, _}} ->
        :lost

      {_, :timeout} ->
        :no_answer
    end
  end

  # Auth alone goes and comes back, its heir holding its tables.
  defp crash do
    :ok = Supervisor.terminate_child(Auth.Supervisor, Auth)
    {:ok, _} = Supervisor.restart_child(Auth.Supervisor, Auth)
    nil
  end

  # Sets when those waiting have waited long enough.
  defp waiting_until(at) do
    :sys.replace_state(Auth, fn state ->
      waiting = for entry <- Map.get(state, :waiting, []), do: %{entry | until: at}
      if Map.has_key?(state, :waiting), do: %{state | waiting: waiting}, else: state
    end)
  end

  # Auth's own next try at what waits, now.
  defp work_off do
    send(Auth, :work_off)
    _ = :sys.get_state(Auth)
    :ok
  end

  defp really_judged do
    handles = :ets.tab2list(:auth_prop_handles)

    sessions =
      for {{:session, h}, {_, access}} <- handles, do: {h, match?({:ok, _}, Auth.session(access))}

    links = for {{:link, h}, {_, cred}} <- handles, do: {h, Auth.grant_known?(cred)}
    tickets = :ets.info(Auth.Tickets, :size)
    {Enum.sort(sessions), Enum.sort(links), tickets, closed_sockets()}
  end

  defp socket_loop(parent, h) do
    receive do
      {:hal_c2_session_revoked, _} -> send(parent, {:closed, h})
      {:flush, ref} -> send(parent, {:flushed, ref}) && socket_loop(parent, h)
      :stop -> :ok
    end
  end

  def disconnect(h) do
    [pid | rest] = Reg.get({:sockets, h})
    Reg.put({:sockets, h}, rest)
    ref = Process.monitor(pid)
    send(pid, :stop)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end

    # Auth sees the exit through its own monitor; a round trip to it comes after.
    _ = :sys.get_state(Auth)
    :ok
  end

  defp all_sockets,
    do: for({{:sockets, h}, pids} <- :ets.tab2list(:auth_prop_handles), pid <- pids, do: {h, pid})

  # Which sessions' sockets were told to close, once every socket has handled its mail.
  defp closed_sockets do
    sockets = all_sockets()

    for {_, pid} <- sockets do
      ref = make_ref()
      monitor = Process.monitor(pid)
      send(pid, {:flush, ref})

      receive do
        {:flushed, ^ref} -> Process.demonitor(monitor, [:flush])
        {:DOWN, ^monitor, _, _, _} -> :ok
      end
    end

    closed = drain_closed([])

    for {h, _} <- sockets do
      if h in closed, do: Reg.put({:sockets, h}, [])
    end

    Enum.sort(Enum.uniq(closed))
  end

  defp drain_closed(acc) do
    receive do
      {:closed, h} -> drain_closed([h | acc])
    after
      0 -> acc
    end
  end

  defp stop_sockets do
    for {_, pid} <- all_sockets(), do: Process.exit(pid, :kill)
    for {{:sockets, h}, _} <- :ets.tab2list(:auth_prop_handles), do: Reg.put({:sockets, h}, [])
    :ok
  end
end

defmodule HalC2.AuthConcurrentPropTest do
  @moduledoc """
  Racing callers against `HalC2.Auth`. A fixed set of pairing tokens, tickets and
  sessions is made first; the commands then redeem, take, look up and revoke them from
  two processes at once, and PropEr looks for an order of the calls that explains every
  result. A token or ticket handed to two racing callers cannot be explained.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Auth
  alias HalC2.Prop.Auth, as: Reg
  alias HalC2.Store

  @moduletag timeout: :infinity

  # Handles: pairing tokens 1-3, sessions 4-5, tickets 6-9 (6 and 7 are session 4's,
  # 8 is session 5's, 9 is the MC's own).
  @links [1, 2, 3]
  @sessions [4, 5]
  @tickets [6, 7, 8, 9]
  @owners %{6 => 4, 7 => 4, 8 => 5, 9 => :local}

  property "a device's name is the first of its label and type with words in it, trimmed",
    numtests: HalC2.Prop.numtests(100) do
    words = oneof([nil, "", " ", " \t", "Phone", " Phone ", "mobile"])

    forall {label, device_type} <- {words, words} do
      HalC2.Prop.scratch_home("auth-device-name")
      HalC2.Prop.start_services([{Store, path: Store.home_path()}, Auth])
      {:ok, %{"credential" => credential}} = Auth.create_pairing_link(%{})

      {:ok, access, _expires_in, _scopes} =
        Auth.exchange(credential, %{label: label, device_type: device_type})

      {:ok, %{id: id}} = Auth.session(access)
      name = Auth.device_name(id)
      HalC2.Prop.stop_services()

      expected =
        [label, device_type]
        |> Enum.map(&String.trim(&1 || ""))
        |> Enum.find(&(&1 != ""))

      name == expected
    end
  end

  property "a token or ticket is used once however many callers race",
    numtests: HalC2.Prop.numtests(100),
    max_size: 12 do
    forall cmds <- parallel_commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("auth-concurrent")
            # The clock first: Auth notes its boot second from it, and proofs made
            # up to five seconds past it are refused (#1034).
            Reg.setup()
            HalC2.Prop.start_services([{Store, path: Store.home_path()}, Auth])
            seed()
            {history, state, result} = run_parallel_commands(__MODULE__, cmds)
            Reg.teardown()
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp seed do
    for h <- @links do
      {:ok, %{"id" => id, "credential" => cred}} = Auth.create_pairing_link(%{})
      Reg.put({:link, h}, {id, cred})
    end

    for h <- @sessions do
      {:ok, %{"credential" => cred}} = Auth.create_pairing_link(%{})
      {:ok, access, _, _} = Auth.exchange(cred)
      {:ok, %{id: id}} = Auth.session(access)
      Reg.put({:session, h}, {id, access})
    end

    for {t, owner} <- @owners do
      {:ok, ticket, _} =
        case owner do
          :local -> Auth.issue_ticket(Auth.local_session())
          h -> Auth.issue_ticket(elem(Reg.get({:session, h}), 1))
        end

      Reg.put({:ticket, t}, ticket)
    end
  end

  def initial_state, do: %{links: @links, sessions: @sessions, tickets: @tickets}

  def command(_state) do
    frequency([
      {5, {:call, __MODULE__, :redeem, [oneof(@links)]}},
      {5, {:call, __MODULE__, :take_ticket, [oneof(@tickets)]}},
      {2, {:call, __MODULE__, :revoke, [oneof(@sessions)]}},
      {2, {:call, __MODULE__, :lookup, [oneof(@sessions)]}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _r, {:call, _, :redeem, [h]}), do: %{state | links: state.links -- [h]}

  def next_state(state, _r, {:call, _, :take_ticket, [t]}),
    do: %{state | tickets: state.tickets -- [t]}

  def next_state(state, _r, {:call, _, :revoke, [h]}) do
    %{
      state
      | sessions: state.sessions -- [h],
        tickets: Enum.reject(state.tickets, &(@owners[&1] == h))
    }
  end

  def next_state(state, _r, _call), do: state

  def postcondition(state, {:call, _, :redeem, [h]}, result),
    do: result == h in state.links

  def postcondition(state, {:call, _, :take_ticket, [t]}, result),
    do: result == t in state.tickets

  def postcondition(state, {:call, _, :revoke, [h]}, result),
    do: result == h in state.sessions

  def postcondition(state, {:call, _, :lookup, [h]}, result),
    do: result == h in state.sessions

  property "an exchange proof is claimed once however many valid exchanges race",
    numtests: HalC2.Prop.numtests(100) do
    forall callers <- integer(2, 4) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            previous = Application.fetch_env(:hal_c2, :desktop_token)
            Application.put_env(:hal_c2, :desktop_token, "desktop-token")
            HalC2.Prop.scratch_home("auth-exchange-proof")
            HalC2.Prop.start_services([{Store, path: Store.home_path()}, Auth])
            proof = %{thumbprint: "key", jti: "shared-proof", iat: div(Auth.now(), 1000)}

            tasks =
              for _ <- 1..callers do
                Task.async(fn ->
                  Auth.exchange("desktop-token", %{proof_jkt: proof.thumbprint, proof: proof})
                end)
              end

            results = Enum.map(tasks, &Task.await/1)
            HalC2.Prop.stop_services()

            if match?({:ok, _}, previous),
              do: Application.put_env(:hal_c2, :desktop_token, elem(previous, 1)),
              else: Application.delete_env(:hal_c2, :desktop_token)

            Enum.count(results, &match?({:ok, _, _, _}, &1)) == 1 and
              Enum.count(results, &(&1 == {:error, :dpop, :replay})) == callers - 1
          end,
          fn -> %{callers: callers} end
        )
      end
    end
  end

  # --- system under test ---

  def redeem(h) do
    {_, cred} = Reg.get({:link, h})
    match?({:ok, _, _, _}, Auth.exchange(cred))
  end

  def take_ticket(t), do: match?({:ok, _}, Auth.take_ticket(Reg.get({:ticket, t})))

  def revoke(h) do
    {id, _} = Reg.get({:session, h})
    Auth.revoke_client(id)
  end

  def lookup(h) do
    {_, access} = Reg.get({:session, h})
    match?({:ok, _}, Auth.session(access))
  end
end

defmodule HalC2.AuthDevTokenPropTest do
  @moduledoc """
  The configured development credential becomes the only reusable dev session when Auth
  restarts. Configuring a value alone changes nothing until that restart.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Auth
  alias HalC2.Store

  @moduletag timeout: :infinity
  @tokens ["dev-token-a", "dev-token-b"]
  @standard ~w(orchestration:read orchestration:operate terminal:operate review:write relay:read)
  @admin @standard ++ ~w(access:read access:write relay:write)

  property "only the configured dev token survives a restart",
    numtests: HalC2.Prop.numtests(100) do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            previous = Application.fetch_env(:hal_c2, :dev_auth_token)
            Application.delete_env(:hal_c2, :dev_auth_token)
            HalC2.Prop.scratch_home("auth-dev-token")
            HalC2.Prop.start_services([{Store, path: Store.home_path()}, Auth])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            restore_dev_token(previous)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  def initial_state, do: %{configured: nil, active: nil}

  def command(_state) do
    frequency([
      {2, {:call, __MODULE__, :configure, [oneof([nil | @tokens])]}},
      {2, {:call, __MODULE__, :restart, []}},
      {4, {:call, __MODULE__, :present, [oneof(@tokens)]}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :configure, [token]}),
    do: %{state | configured: token}

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{state | active: state.configured}

  def next_state(state, _result, _call), do: state

  def postcondition(_state, {:call, _, name, _}, result) when name in [:configure, :restart],
    do: result == :ok

  def postcondition(state, {:call, _, :present, [token]}, result) do
    if state.active == token,
      do: result == {:ok, Enum.sort(@admin)},
      else: result == :error
  end

  def configure(nil) do
    Application.delete_env(:hal_c2, :dev_auth_token)
    :ok
  end

  def configure(token) do
    Application.put_env(:hal_c2, :dev_auth_token, token)
    :ok
  end

  def restart, do: HalC2.Prop.restart_service(Auth)

  def present(token) do
    case Auth.session(token) do
      {:ok, session} -> {:ok, Enum.sort(session.scopes)}
      :error -> :error
    end
  end

  defp restore_dev_token({:ok, token}), do: Application.put_env(:hal_c2, :dev_auth_token, token)
  defp restore_dev_token(:error), do: Application.delete_env(:hal_c2, :dev_auth_token)
end

defmodule HalC2.AuthOlderMemberPropTest do
  @moduledoc """
  The calls whose scopes only the MC they are for can tell (`HalC2.Rpc.scoped_methods/0`),
  made over this MC's socket to a member of its cluster, against what a grant may do: a
  call is served only to a grant that covers what the call needs, whatever release the
  member runs. The member is a whole MC on a `:peer` VM, as it is today or with the scope
  rules of the last release before the scopes were split (`HalC2.Test.UnsplitMc`).

  A member of today serves every grant that covers the call. An older one does for a
  grant from before the split, for one naming everything it asks, and for the MC's own
  token; a call it cannot tell about is refused, saying that member needs updating.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Auth.Scopes
  alias HalC2.Test.PeerEnv
  alias HalC2.Web.Socket

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @legacy ~w(orchestration:read orchestration:operate terminal:operate review:write
             access:read access:write relay:read relay:write)
  @settings ~w(settings:write)
  @shell ~w(terminal:operate)
  @providers ~w(providers:manage terminal:operate)

  # What each call needs of the caller, and what a member from before the split asks for
  # it. None changes the member's settings or plugins, so every case finds it the same: a
  # write holds snooze options no MC keeps, an instance no driver, a plugin nobody's.
  @calls [
    {:settings, @settings, ~w(orchestration:operate)},
    {:usage_source, @settings ++ @shell, ~w(orchestration:operate terminal:operate)},
    {:provider, @settings ++ @providers, ~w(orchestration:operate terminal:operate)},
    {:stale_provider, @settings ++ @providers, ~w(orchestration:operate terminal:operate)},
    {:instance, @providers, ~w(orchestration:operate terminal:operate)},
    {:file, ~w(filesystem:write), ~w(orchestration:operate)},
    {:file_outside, ~w(filesystem:write terminal:operate), @shell},
    {:file_absolute, @shell, @shell},
    {:plugin_call, ~w(orchestration:operate), []},
    {:plugin_settings, ~w(orchestration:operate), []}
  ]

  setup_all do
    {owner, peer} = start_peer()
    on_exit(fn -> stop_peer(owner) end)
    %{peer: peer}
  end

  property "a scoped call is served only to a grant that covers it, whatever the member runs",
           [numtests: HalC2.Prop.numtests(120)],
           %{peer: peer} do
    forall [release, grant] <- [oneof([:current, :unsplit]), grant()] do
      HalC2.Prop.explain(
        fn ->
          HalC2.Prop.scratch_home("auth-older-member")

          HalC2.Prop.start_services([
            {HalC2.Store, path: HalC2.Store.home_path()},
            HalC2.Streams,
            HalC2.Shell
          ])

          member = member(peer)
          run(peer, release)
          {:push, _hello, socket} = Socket.init([])
          may = if grant == :all, do: Scopes.all(), else: Scopes.effective(grant)
          socket = %{socket | scopes: if(grant == :all, do: :all, else: may)}

          wrong =
            for {call, needs, asks} <- @calls,
                reply = call(socket, member, call(call, peer)),
                not right?(reply, release, grant, may, call, needs, asks),
                do: {call, reply}

          HalC2.Prop.stop_services()

          (wrong == [])
          |> when_fail(IO.inspect(wrong, label: "#{release} member, grant #{inspect(grant)}"))
          |> aggregate([release])
        end,
        fn -> %{release: release, grant: grant} end
      )
    end
  end

  # A grant of any kind: in the vocabulary from before the split, naming a few scopes, or
  # naming all but a few, which is where one scope decides; and the MC's own token.
  defp grant do
    few = &let(scopes <- resize(3, list(oneof(&1))), do: Enum.uniq(scopes))

    frequency([
      {1, :all},
      {4, let(without <- few.(@legacy), do: @legacy -- without)},
      {2, let(scopes <- resize(6, list(oneof(Scopes.all()))), do: Enum.uniq(scopes))},
      {6, let(without <- few.(Scopes.all()), do: Scopes.all() -- without)}
    ])
  end

  # What the model says of a reply: served to a grant that covers the call and to no
  # other. An older member asks its own scopes too, and is sent no settings write it
  # would have to judge for a grant without `providers:manage`; a caller who may do it
  # but is refused there is told what to update. What a settings write needs depends on
  # the settings it changes, so a member of today tells a caller who may write settings
  # that its version is stale before it judges the rest; an older one judges it all first.
  defp right?(reply, release, grant, may, call, needs, asks) do
    needs = if call == :stale_provider and release == :current, do: @settings, else: needs
    covered? = grant == :all or needs -- may == []

    decided? =
      release == :current or grant == :all or
        (asks -- may == [] and
           (call not in [:settings, :usage_source] or "providers:manage" in may))

    case refusal(reply) do
      nil -> covered? and decided?
      message -> not (covered? and decided?) and (not covered? or message =~ "Update HAL-C2 on")
    end
  end

  # The words of a refusal for want of a scope, else nil: the call got past the checks.
  defp refusal({:error, %{"_tag" => "EnvironmentScopeRequiredError", "message" => message}}),
    do: message

  defp refusal(_reply), do: nil

  # The member's reply to one call, which past the checks is the one `served` knows: a
  # member that crashed on it has not refused it.
  defp call(socket, member, {method, payload, served}) do
    id = System.unique_integer([:positive])

    frame = %{
      "t" => "rpc",
      "id" => id,
      "environment" => member,
      "method" => method,
      "payload" => payload
    }

    {:ok, _} = Socket.handle_in({JSON.encode!(frame), [opcode: :text]}, socket)

    receive do
      {:rpc_reply, ^id, reply} ->
        if refusal(reply) == nil and not served.(reply),
          do: raise("#{method} was answered #{inspect(reply)}")

        reply
    after
      30_000 -> raise "#{method} was not answered"
    end
  end

  defp call(:settings, peer), do: write(peer, & &1)

  defp call(:usage_source, peer),
    do: write(peer, &Map.put(&1, "usageLimitSources", [%{"url" => "http://127.0.0.1:1"}]))

  defp call(:provider, peer) do
    write(peer, fn settings ->
      codex = Map.put(settings["providers"]["codex"] || %{}, "binaryPath", "/elsewhere/codex")
      Map.put(settings, "providers", Map.put(settings["providers"] || %{}, "codex", codex))
    end)
  end

  # The same change over a version the member has left behind: the answer says that alone.
  defp call(:stale_provider, peer) do
    {method, %{"settings" => settings, "version" => version}, _served} = call(:provider, peer)
    settings = Map.delete(settings, "snoozeOptions")
    stale = {:error, %{"_tag" => "StaleSettings", "message" => "settings changed"}}
    {method, %{"settings" => settings, "version" => version - 1}, &(&1 == stale)}
  end

  defp call(:instance, _peer) do
    {"hal-c2.addProviderInstance", %{"label" => "Work"},
     &match?({:error, %{"_tag" => "ProviderInstanceIdError"}}, &1)}
  end

  defp call(:file, _peer), do: file(project(), "notes.txt")
  defp call(:file_outside, _peer), do: file(Path.dirname(project()), "notes.txt")
  defp call(:file_absolute, _peer), do: file(project(), Path.join(project(), "notes.txt"))

  defp call(:plugin_call, _peer) do
    {"plugins.call", %{"id" => "nobody", "method" => "x", "input" => %{}},
     &match?({:error, _}, &1)}
  end

  defp call(:plugin_settings, _peer),
    do: {"plugins.saveSettings", %{"id" => "nobody", "settings" => %{}}, &match?({:error, _}, &1)}

  # The member's settings changed by `change`, over the version it has: a stale write is
  # answered as stale before its scopes are judged. The snooze options have the member
  # refuse the write once it is past the scopes.
  defp write(peer, change) do
    {settings, version} = :erpc.call(peer, HalC2.Settings, :get, [])
    settings = settings |> change.() |> Map.put("snoozeOptions", "none")

    {"hal-c2.writeSettings", %{"settings" => settings, "version" => version},
     &match?({:error, %{"_tag" => "ServerSettingsError"}}, &1)}
  end

  defp file(cwd, path) do
    {"projects.writeFile", %{"cwd" => cwd, "relativePath" => path, "contents" => "x"},
     &match?({:ok, _}, &1)}
  end

  defp home, do: Path.expand("../../tmp/prop/auth-older-member-b-#{System.pid()}", __DIR__)
  # Beside the home, whose files no save reaches.
  defp project, do: Path.join(home() <> "-work", "project")

  # The peer's environment, once this case's shell lists it, which is when calls to it are
  # routed. Every case runs in one process, so a notice may be one an earlier case's shell
  # sent: it says to look again, never that this shell knows the member.
  defp member(peer) do
    :ok = HalC2.Shell.subscribe(self())
    listed(peer)
  end

  defp listed(peer) do
    case List.keyfind(HalC2.Shell.environments(), peer, 0) do
      {^peer, %{"environmentId" => id}} ->
        id

      nil ->
        receive do
          {:hal_c2_shell, {:environment, ^peer, _descriptor}} -> listed(peer)
        after
          30_000 -> raise "the member never said who it is"
        end
    end
  end

  # Has the member run `release`, unless the last case left it there.
  defp run(peer, release) do
    if :persistent_term.get({__MODULE__, :release}, :current) != release do
      if release == :unsplit,
        do: HalC2.Test.UnsplitMc.install(peer),
        else: HalC2.Test.UnsplitMc.upgrade(peer)

      :persistent_term.put({__MODULE__, :release}, release)
    end
  end

  # A peer stops with the process that started it, and `setup_all`'s ends before the
  # property runs, so the peer belongs to a process of its own until `stop_peer/1`.
  defp start_peer do
    unless :erlang.is_alive() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      name = :"hal_c2_prop_older#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start(name, %{name_domain: :longnames})
    end

    File.rm_rf!(home())
    File.rm_rf!(Path.dirname(project()))
    File.mkdir_p!(home())
    driver = self()

    owner =
      spawn(fn ->
        {:ok, peer, node} =
          :peer.start(%{
            name: :"hal_c2_older_b#{System.unique_integer([:positive])}",
            host: ~c"127.0.0.1",
            longnames: true,
            args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
          })

        send(driver, {:peer, self(), node})

        receive do
          :stop -> :peer.stop(peer)
        end
      end)

    node =
      receive do
        {:peer, ^owner, node} -> node
      after
        60_000 -> raise "the peer never started"
      end

    # Without PropCheck, which starts only under Mix.
    :ok = :erpc.call(node, HalC2.Prop.ThreadMoveCluster, :load_mc, [])
    PeerEnv.start_mc(&:erpc.call(node, &1, &2, &3), start_mc: true, home: home(), port: 0)
    :erpc.call(node, HalC2.Prop.ThreadMoveCluster, :create_project, ["p", project()])
    # A save by absolute path is of a file already there.
    File.write!(Path.join(project(), "notes.txt"), "")
    {owner, node}
  end

  defp stop_peer(owner) do
    ref = Process.monitor(owner)
    send(owner, :stop)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :persistent_term.erase({__MODULE__, :release})
    end
  end
end
