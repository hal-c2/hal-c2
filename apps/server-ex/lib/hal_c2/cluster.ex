defmodule HalC2.Cluster do
  @moduledoc """
  One person's machines as one cluster: Erlang distribution over mutual TLS 1.3, with no
  MC names, cookies or port mapper for the user to know about.

  Each MC has its own self-signed certificate (`<data>/cluster/mc.pem`), made on
  first start and never changed, for `<environment id>.hal-c2`; the MC is
  `hal_c2@<environment id>.hal-c2`. A handshake succeeds only when the peer's
  certificate is a member's and names that member (`verify_peer/3` checks its
  fingerprint against the pins taken from `members.json`, each bound to its member's
  id), so no CA is needed and a change of membership applies
  from the next handshake.

  Members on different HAL-C2 versions connect and join like any others: the cookie is
  one constant, and each lists the version the other last reported. What they send each
  other is not kept compatible between versions, so a receiver ignores a message it
  does not know rather than crash on it.

  The VM boots with `-proto_dist inet_tls -ssl_dist_optfile PATH -setcookie hal_c2`
  (rel/env.sh.eex, `mise run mc`) but unnamed. This process writes the TLS options to
  that path and starts distribution before anything reads `node()`, on the cluster
  port (4370, or 4380 in a release so that one runs beside an MC from a checkout) or,
  when that is taken, on the port it had last time or else any free one.
  `HalC2.Cluster.Distribution` does all of that and is the only way this process
  reaches members, `HalC2.Cluster.Epmd` stands in for EPMD and
  `HalC2.Cluster.Discovery` finds where members are.

  A machine joins with an invite from any member (`invite/1`, `join/1`). It first
  authenticates the inviter's signed challenge against the invite's fingerprint, then
  sends its certificate and entry encrypted to that key. The inviter checks the joiner's
  signature and consumes the cluster-only invite proof before admission. The secret and
  the joiner's description never cross the network in readable form.
  Members exchange the list whenever they connect, whenever it changes and every half
  minute, entry by entry by timestamp (`merge/3`), so the new machine learns the other
  members from the inviter over the cluster connection, a machine that joins one member
  is admitted by all of them, and a removal (`remove/1`) reaches members that were away. The half
  minute is for a member whose cluster process restarted: its connections outlived it,
  so no member connects anew to tell it what it missed. Timestamps come from
  `stamp/1`, so they order changes even when the members' clocks disagree.

  The settings that follow the person (`HalC2.Settings.Shared`) travel the same way: a
  member's records go to the others whenever they connect, every half minute and
  whenever they change here (`share_settings/0`). Only members are told them and only
  a member's are taken up, so a removed machine stops sharing with the rest at once.

  A member's clients act here with no session of their own, so where the machine's policy
  lets no other device connect the cluster is off: distribution starts, as the MC's name
  comes with it, but on loopback, where no certificate is admitted. The members are kept
  for when the policy goes.
  """

  require Logger

  use GenServer

  alias HalC2.Cluster.{Epmd, Join}

  @table __MODULE__
  @dist_port 4370
  @domain "hal-c2"
  # The certificate is pinned, not chained: it must outlive the machine.
  @valid_days 36_500
  @backdate_seconds 300
  @join_timeout 15_000
  @gossip_every 30_000
  @fingerprint ~r/^[0-9a-f]{64}$/
  # What an invite's link carries besides the address.
  @invite_parts ~w(token invite fingerprint)
  # What a machine says of itself in its entry.
  @says ~w(fingerprint label addresses version)
  # Files of the CA-based cluster this replaced.
  @obsolete ~w(ca.pem ca.key vm.args address revoked ssl_dist.conf)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The port an MC listens on for members when it is free."
  def dist_port, do: Application.get_env(:hal_c2, :cluster_port, @dist_port)

  @spec dir(String.t()) :: String.t()
  def dir(data_dir), do: Path.join(data_dir, "cluster")

  @doc "The host a member's MC is named after; `HalC2.Cluster.Epmd` maps it to an address."
  def host(id), do: "#{id}.#{@domain}"

  @doc "The MC name of the member with environment id `id`."
  def mc_name(id), do: :"hal_c2@#{host(id)}"

  @doc """
  This machine and the other members: `%{"clustered" => true, "id", "mc", "addresses",
  "version", "members" => [%{"id", "label", "addresses", "version", "connected", "off",
  "offline"}]}`, or `%{"clustered" => false, "reason"}` when the MC was not started for
  clustering. A member's `version` is the one it last reported, nil before it reported
  any; `off` when it is switched off (`switch/2`), `offline` when discovery stopped
  trying it often (`HalC2.Cluster.Discovery`).
  """
  def status do
    case GenServer.call(__MODULE__, :status) do
      %{"members" => members} = status ->
        offline = HalC2.Cluster.Discovery.offline()
        members = for m <- members, do: Map.put(m, "offline", m["id"] in offline)
        %{status | "members" => members}

      status ->
        status
    end
  end

  @doc """
  Asks discovery to try the member `id` again at once and often, after it stopped
  (`HalC2.Cluster.Discovery.reconnect/1`). Refused for a machine switched off, which is
  switched on instead, or one that is not a member.
  """
  def reconnect(id) do
    case status() do
      %{"clustered" => false, "reason" => reason} ->
        {:error, reason}

      %{"members" => members} ->
        case Enum.find(members, &(&1["id"] == id)) do
          nil -> {:error, :not_a_member}
          %{"off" => true} -> {:error, :switched_off}
          _member -> HalC2.Cluster.Discovery.reconnect(id)
        end
    end
  end

  @doc """
  Takes up the version this MC moved to in place (`HalC2.Upgrade`) and tells the
  connected members which one it runs now.
  """
  def version_changed, do: GenServer.cast(__MODULE__, :version_changed)

  @doc "The other members, `{id, addresses}`, for `HalC2.Cluster.Discovery`."
  def peers, do: GenServer.call(__MODULE__, :peers)

  @doc """
  Admits a trusted, already authenticated `entry`. Remote joins go through
  `join_admit/1`; the old bearer route is not an admission path.
  """
  def admit(entry), do: GenServer.call(__MODULE__, {:admit, entry})

  @doc """
  Answers the first, non-identifying message of a cluster join. Anyone on the network
  can send one, so the invite is checked and the handshake worked here, in the caller,
  before this MC's process is asked for anything.
  """
  def join_challenge(request) do
    with :ok <- live_invite(request),
         {:ok, {cert, key}} <- GenServer.call(__MODULE__, :identity) do
      Join.answer(request, cert, key)
    end
  end

  @doc """
  Authenticates and consumes an invite, then admits its encrypted join entry. As with
  `join_challenge/1`, only an opened request for a live invite reaches this MC's process.
  """
  def join_admit(request) do
    with :ok <- live_invite(request),
         {:ok, {cert, key}} <- GenServer.call(__MODULE__, :identity),
         {:ok, package} <- Join.open(request, cert, key) do
      GenServer.call(__MODULE__, {:join_admit, package})
    end
  end

  defp live_invite(%{"invite" => id}) when is_binary(id) do
    if HalC2.Auth.cluster_invite?(id), do: :ok, else: {:error, :link_invalid}
  end

  defp live_invite(_request), do: {:error, :invalid_link}

  @doc "Tells the connected members this MC's shared settings, which changed here."
  def share_settings, do: GenServer.cast(__MODULE__, :share_settings)

  @doc "Stops admitting the member `id`, here and on every member, and disconnects it."
  def remove(id), do: GenServer.call(__MODULE__, {:remove, id})

  @doc """
  Whether `id` was a member and was removed (`remove/1`), as this MC's member table has
  it: not one that is only switched off, which can come back. False while this MC's
  cluster is off, which knows no member.
  """
  def removed?(id) when is_binary(id) do
    Process.whereis(__MODULE__) != nil and GenServer.call(__MODULE__, {:removed?, id}) == true
  end

  @doc """
  Switches the member `id` off (`on` false) or back on. Off, it is kept in the table
  and listed in `status/0` but treated as removed everywhere: unpinned, disconnected,
  its threads gone from the sidebar. Every member applies it, as with `remove/1`:
  one MC alone could not stay apart from a member the others connect it to. On, it
  is admitted again from what was kept, and discovery looks for it at once.
  """
  def switch(id, on), do: GenServer.call(__MODULE__, {:switch, id, on})

  @doc """
  Joins the cluster of the machine an invite (`invite/1`) is from. A pairing link that
  names no fingerprint is refused whatever it grants: nothing in it says whose
  certificate to trust. The link itself goes nowhere: only its address is asked, and
  the token stays here. Waits up to 15 s to connect and returns `status/0`.
  """
  def join(link) do
    with {:ok, entry} <- GenServer.call(__MODULE__, :entry),
         {:ok, base, invite, token, pin} <- read_invite(link),
         {:ok, challenge, private} <- Join.challenge(invite),
         {:ok, answer} <- ask_challenge(base, challenge),
         {:ok, {cert, key}} <- GenServer.call(__MODULE__, :identity),
         {:ok, admission} <- Join.seal(challenge, answer, token, pin, entry, cert, key, private),
         {:ok, %{"id" => inviter, "port" => port, "members" => members}}
         when is_binary(inviter) and is_map(members) <- ask_admission(base, admission),
         {:ok, members} <- trusted(members, inviter, pin) do
      :ok = :net_kernel.monitor_nodes(true)
      address = "#{URI.parse(base).host}:#{port}"
      :ok = GenServer.call(__MODULE__, {:joined, inviter, members, address})
      HalC2.Cluster.Discovery.poll()
      await_nodeup(mc_name(inviter))
      :net_kernel.monitor_nodes(false)
      flush_node_events()
      {:ok, status()}
    else
      {:ok, _unexpected} -> {:error, :unexpected_answer}
      error -> error
    end
  end

  @doc """
  A cluster-only one-time invite, good for another machine to `join/1` with within five
  minutes. Its token, its id and this MC's fingerprint are in the fragment, which a
  browser never sends, so opening the link leaves them in no server's or proxy's log.
  Its address comes from `HalC2.Web.address/1`, so LAN, Tailscale and explicit `baseUrl`
  invites all use the same authenticated, encrypted join protocol. A `baseUrl` no link
  can be built on is `{:error, :invalid_address}`, and no invite is made.
  """
  def invite(input \\ %{}) do
    with :ok <- check_invite_address(input["baseUrl"]),
         {:ok, %{"address" => base, "localOnly" => local_only}} <- HalC2.Web.address(input),
         {:ok, %{"id" => id, "credential" => token, "expiresAt" => expires}} <-
           HalC2.Auth.create_cluster_invite() do
      fingerprint = GenServer.call(__MODULE__, :fingerprint)

      {:ok,
       %{
         "link" => "#{base}/#token=#{token}&invite=#{id}&fingerprint=#{fingerprint}",
         "expiresAt" => expires,
         "localOnly" => local_only
       }}
    end
  end

  # The joining machine keeps only the scheme, host and port of the link.
  # "" names no address, as for `HalC2.Web.address/1`.
  defp check_invite_address(base) when base in [nil, ""], do: :ok

  defp check_invite_address(base) do
    if is_binary(base) and HalC2.Web.link_base?(base, path: :root),
      do: :ok,
      else: {:error, :invalid_address}
  end

  @doc """
  The parts of an invite's link: `{:ok, base, invite, token, fingerprint}`. An MC from
  before the token and id moved to the fragment puts those two in the query, which is
  read as well. A link that gives one of the three two values is refused: nothing says
  which of them the inviting machine wrote. The quotes the printed command has around
  the link may be pasted with it.
  """
  def read_invite(link) do
    uri = link |> String.trim() |> String.trim("'") |> URI.parse()
    pairs = Enum.flat_map([uri.query, uri.fragment], &Enum.to_list(URI.query_decoder(&1 || "")))
    params = Map.new(pairs)

    with false <- Enum.any?(pairs, fn {k, v} -> k in @invite_parts and params[k] != v end),
         %{"token" => token, "fingerprint" => pin} <- params,
         true <- uri.scheme in ["http", "https"] and is_binary(uri.host),
         true <- Regex.match?(@fingerprint, pin) do
      case params["invite"] do
        nil -> {:error, :link_lacks_access}
        "" -> {:error, :invalid_link}
        invite -> {:ok, "#{uri.scheme}://#{uri.authority}", invite, token, pin}
      end
    else
      true ->
        {:error, :conflicting_link}

      params when is_map(params) and not is_map_key(params, "fingerprint") ->
        {:error, :not_an_invite}

      _ ->
        {:error, :invalid_link}
    end
  end

  @doc "What went wrong with a cluster request, in words for the user."
  def describe(:not_booted_for_clustering),
    do: "The MC was not started for clustering; start it as the app or service does."

  # A command beside the MC has not read the policy (`HalC2.Cluster.Command`).
  def describe(:managed_policy),
    do:
      HalC2.ManagedPolicy.Limits.remote_refusal() ||
        "The machine's managed policy does not allow connecting to other machines."

  def describe({:policy, message}), do: message

  def describe(:link_lacks_access),
    do: "The pairing link cannot add machines to a cluster; make a cluster invite instead."

  def describe(:link_invalid), do: "The pairing link was used already or has expired."
  def describe(:busy), do: HalC2.Auth.describe(:busy)
  def describe(:invalid_link), do: "That is not a pairing link."

  def describe(:invalid_address),
    do:
      "The invite's address must be http or https with a host, a port from 1 to 65535 if any, " <>
        "and no user name, spaces, path, query or #, such as http://192.168.1.20:3780."

  def describe(:conflicting_link),
    do: "That link holds two different invites; copy it again from the other machine."

  def describe(:not_an_invite),
    do: "That pairing link is not a cluster invite; make a cluster invite on the other machine."

  def describe(:cannot_remove_self), do: "A machine cannot remove itself from its cluster."
  def describe(:not_a_member), do: "That machine is not a member of this cluster."
  def describe(:cannot_switch_off_self), do: "A machine cannot switch itself off."
  def describe(:not_switched_off), do: "That machine is not switched off."
  def describe(:switched_off), do: "That machine is switched off. Switch it on first."
  def describe(:invalid_member), do: "The joining machine sent an invalid description."

  def describe(:other_version),
    do: "The two machines run different HAL-C2 versions; update both to the same one."

  # A join an inviting machine from before members on other versions could join refused:
  # both versions, so the user sees which to update. An MC from before that sends none.
  def describe({:other_version, joining, inviting}) do
    joining = joining || "a version too old to say (update it first)"

    "The two machines run different HAL-C2 versions: the joining machine runs #{joining}, " <>
      "the inviting one runs #{inviting}. Update both to the same one."
  end

  def describe(:not_a_release),
    do: "This machine runs HAL-C2 from a checkout, so it has no release to send."

  def describe(:wrong_machine),
    do: "The machine that answered is not the one the invite is from."

  def describe({:refused, reason}), do: "The other machine refused: #{describe(reason)}"

  def describe({:unreachable, _}),
    do: "The machine the link is from cannot be reached from this one."

  def describe({:tailscale, message}), do: message
  def describe(reason) when is_binary(reason), do: describe_string(reason)
  def describe(reason), do: to_string(reason)

  # Reasons that crossed the wire as strings.
  @reasons ~w(managed_policy cannot_switch_off_self not_switched_off switched_off not_booted_for_clustering link_lacks_access link_invalid invalid_link
    cannot_remove_self not_a_member invalid_member wrong_machine not_an_invite
    other_version busy)a
  defp describe_string(reason) do
    case Enum.find(@reasons, &(Atom.to_string(&1) == reason)) do
      nil -> reason
      atom -> describe(atom)
    end
  end

  @doc "A cluster error's reason as the `ClusterError` contract carries it."
  def reason({:refused, reason}), do: reason(reason)
  def reason({:other_version, _joining, _inviting}), do: "other_version"
  def reason({:unreachable, _}), do: "unreachable"
  def reason({:tailscale, _}), do: "tailscale"
  def reason({:policy, _}), do: "managed_policy"
  def reason(reason), do: to_string(reason)

  @doc "What a refusal says beyond its reason, for the machine that asked."
  def detail({:other_version, joining, inviting}),
    do: %{"versions" => %{"joining" => joining, "inviting" => inviting}}

  def detail(_reason), do: %{}

  @doc """
  Merges member tables: for each id, the latest removal and the latest admission from
  entries that carry that removal, plus the fingerprint, label and addresses of the
  entry updated last. Only this machine speaks for itself: an entry for `own_id` in
  `incoming` changes nothing in its own, but one that says something else and was
  updated no earlier (an admission stamped by a member whose clock runs ahead) has its
  own entry stamped after it, or that copy would outrank every change this machine
  makes until its clock catches up. One that says the same and was updated later lends
  its own entry that time, so the next change (`stamp/1`) is stamped after the copy too.
  """
  def merge(local, incoming, own_id) do
    Enum.reduce(incoming, local, fn
      {^own_id, copy}, acc ->
        case {acc[own_id], sanitize(copy)} do
          {%{"updatedAt" => ours} = own, %{"updatedAt" => theirs} = copy}
          when theirs >= ours ->
            same? = Map.take(copy, @says) == Map.take(sanitize(own) || own, @says)
            put_in(acc[own_id]["updatedAt"], if(same?, do: theirs, else: theirs + 1))

          _ ->
            acc
        end

      {id, entry}, acc ->
        case sanitize(entry) do
          nil -> acc
          entry -> Map.update(acc, id, entry, &merge_entry(&1, entry))
        end
    end)
  end

  defp merge_entry(ours, theirs) do
    # Same-millisecond updates fall back to comparing the entries, so both sides pick one.
    # Ours is given the same fields first: an entry kept from before a field existed would
    # otherwise compare by its size, and each side would pick the other's. The times
    # merged below are left out: each merge raises them, so comparing them would make
    # the pick depend on the order the updates arrive in.
    ours = sanitize(ours) || ours

    newer =
      if {theirs["updatedAt"], ties(theirs)} > {ours["updatedAt"], ties(ours)},
        do: theirs,
        else: ours

    removed = max_time(ours["removedAt"], theirs["removedAt"])

    # An admission from before the newest removal was seen cannot undo it. A fresh local
    # admission carries that removal (`put_admission/2`), so a deliberate rejoin does.
    admitted =
      [ours, theirs]
      |> Enum.filter(&(removal_time(&1["removedAt"]) == removal_time(removed)))
      |> Enum.map(& &1["admittedAt"])
      |> Enum.max()

    Map.merge(newer, %{
      "admittedAt" => admitted,
      "removedAt" => removed,
      "offAt" => max_time(ours["offAt"], theirs["offAt"])
    })
  end

  defp ties(entry), do: Map.drop(entry, ["admittedAt", "removedAt", "offAt"])

  defp max_time(nil, b), do: b
  defp max_time(a, nil), do: a
  defp max_time(a, b), do: max(a, b)

  defp removal_time(nil), do: 0
  defp removal_time(time), do: time

  defp sanitize(%{"fingerprint" => fp, "admittedAt" => admitted, "updatedAt" => updated} = entry)
       when is_binary(fp) and is_integer(admitted) and is_integer(updated) do
    removed = entry["removedAt"]
    off = entry["offAt"]
    addresses = entry["addresses"]

    if (is_integer(removed) or is_nil(removed)) and (is_integer(off) or is_nil(off)) do
      %{
        "fingerprint" => fp,
        "label" => if(is_binary(entry["label"]), do: entry["label"]),
        "addresses" =>
          if(is_list(addresses),
            do: addresses |> Enum.filter(&is_binary/1) |> Enum.uniq(),
            else: []
          ),
        "version" => if(is_binary(entry["version"]), do: entry["version"]),
        "admittedAt" => admitted,
        "removedAt" => removed,
        "offAt" => off,
        "updatedAt" => updated
      }
    end
  end

  defp sanitize(_entry), do: nil

  @doc """
  The time to record a change to `members` at: now, or just after the latest time the
  table holds when a member's clock ran ahead. A removal made after seeing an admission
  then always outranks it, however far apart the members' clocks are.
  """
  def stamp(members) do
    seen =
      for {_id, entry} <- members,
          time <- [entry["admittedAt"], entry["removedAt"], entry["offAt"], entry["updatedAt"]],
          is_integer(time),
          reduce: 0,
          do: (latest -> max(latest, time))

    max(System.os_time(:millisecond), seen + 1)
  end

  @doc "Whether a member table entry is a current member."
  def member?(%{"admittedAt" => admitted, "removedAt" => removed}),
    do: removed == nil or admitted > removed

  def member?(_entry), do: false

  @doc """
  Whether a member table entry is switched off (`switch/2`): its last removal is the
  switch-off `offAt` records, so a later `remove/1` removes it for good.
  """
  def off?(%{"offAt" => off, "removedAt" => off} = entry) when is_integer(off),
    do: not member?(entry)

  def off?(_entry), do: false

  @doc false
  # The distribution handshake's `verify_fun` (see `ssl_dist_conf/1`): a certificate
  # passes only if it names exactly the member whose fingerprint is pinned for it, so a
  # member's key cannot stand in for another member. Which MC name a connection may
  # then claim is narrowed to the certificate's host by `net_kernel`'s allowed list
  # (`Distribution.allow/1`). Members' certificates are self-signed, so the path check
  # reports them as a self-signed or unknown issuer.
  def verify_peer(cert, {:bad_cert, reason}, state)
      when reason in [:selfsigned_peer, :unknown_ca],
      do: check_pin(cert, state)

  def verify_peer(cert, {:bad_cert, :hostname_check_failed}, _state) do
    Logger.warning(
      "cluster: refused a certificate pinned for #{inspect(pinned_ids(cert))} " <>
        "presented in place of another member"
    )

    {:fail, :hostname_check_failed}
  end

  def verify_peer(_cert, {:bad_cert, reason}, _state), do: {:fail, reason}
  def verify_peer(_cert, {:extension, _}, state), do: {:unknown, state}
  def verify_peer(_cert, :valid, state), do: {:valid, state}
  def verify_peer(cert, :valid_peer, state), do: check_pin(cert, state)

  defp check_pin(cert, state) do
    case pinned_ids(cert) do
      [] ->
        {:fail, :not_a_member}

      ids ->
        if Enum.any?(ids, &(cert_hosts(cert) == [host(&1)])) do
          {:valid, state}
        else
          Logger.warning(
            "cluster: refused a certificate naming #{inspect(cert_hosts(cert))}: " <>
              "its key is pinned for #{inspect(ids)}"
          )

          {:fail, :not_its_member}
        end
    end
  rescue
    ArgumentError -> {:fail, :not_a_member}
  end

  defp pinned_ids(cert) do
    for {{:pin, _fp, id}, true} <- :ets.match_object(@table, {{:pin, fingerprint(cert), :_}, :_}),
        do: id
  rescue
    ArgumentError -> []
  end

  # The hosts a certificate is issued to: its DNS names, or its common name without any.
  defp cert_hosts(cert) do
    case X509.Certificate.extension(cert, :subject_alt_name) do
      {:Extension, _, _, names} ->
        for {:dNSName, name} <- names, do: to_string(name)

      nil ->
        cert |> X509.Certificate.subject() |> X509.RDNSequence.get_attr(:commonName)
    end
  end

  @doc "The SHA-256 of a certificate's DER, as members record it."
  def fingerprint(cert),
    do: Base.encode16(:crypto.hash(:sha256, X509.Certificate.to_der(cert)), case: :lower)

  # --- server ------------------------------------------------------------------

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    dir = dir(HalC2.Paths.data_dir())
    id = HalC2.Environment.id()
    fingerprint = identity!(dir, id)
    transport = transport()

    state = %{
      dir: dir,
      id: id,
      fingerprint: fingerprint,
      members: load(dir),
      off: nil,
      gossip: nil,
      transport: transport
    }

    closed? = HalC2.ManagedPolicy.Limits.remote_refusal() != nil

    case transport.start(dir, id) do
      _started when closed? ->
        {:ok, %{state | off: :managed_policy}}

      :ok ->
        {:ok, %{state | gossip: schedule_gossip()} |> refresh_own() |> commit()}

      {:off, reason} ->
        {:ok, %{state | off: reason}}
    end
  end

  @impl true
  def handle_call(:status, _from, %{off: reason} = state) when reason != nil,
    do: {:reply, %{"clustered" => false, "reason" => to_string(reason)}, state}

  def handle_call(:status, _from, state) do
    connected = state.transport.connected()

    members =
      for {id, entry} <- state.members, id != state.id, member?(entry) or off?(entry) do
        %{
          "id" => id,
          "label" => entry["label"] || id,
          "addresses" => entry["addresses"] || [],
          "version" => entry["version"],
          "connected" => member?(entry) and mc_name(id) in connected,
          "off" => off?(entry)
        }
      end

    {:reply,
     %{
       "clustered" => true,
       "id" => state.id,
       "label" => state.members[state.id]["label"],
       "mc" => Atom.to_string(mc_name(state.id)),
       "addresses" => state.members[state.id]["addresses"],
       "version" => HalC2.Upgrade.version(),
       "members" => Enum.sort_by(members, &{&1["label"], &1["id"]})
     }, state}
  end

  def handle_call(:peers, _from, %{off: reason} = state) when reason != nil,
    do: {:reply, [], state}

  def handle_call(:peers, _from, state) do
    {:reply,
     for(
       {id, entry} <- state.members,
       id != state.id,
       member?(entry),
       do: {id, entry["addresses"]}
     ), state}
  end

  def handle_call(:fingerprint, _from, state), do: {:reply, state.fingerprint, state}

  def handle_call(_request, _from, %{off: reason} = state) when reason != nil,
    do: {:reply, {:error, reason}, state}

  def handle_call(:entry, _from, state) do
    own = state.members[state.id]

    {:reply,
     {:ok,
      %{
        "id" => state.id,
        "fingerprint" => own["fingerprint"],
        "label" => own["label"],
        "addresses" => own["addresses"],
        "version" => own["version"]
      }}, state}
  end

  def handle_call(:identity, _from, state), do: {:reply, {:ok, identity(state.dir)}, state}

  def handle_call({:join_admit, package}, _from, state) do
    with :ok <- validate_entry(state, package.entry),
         :ok <-
           HalC2.Auth.consume_cluster_invite(package.invite, package.proof, package.proof_message),
         {:ok, answer, state} <- put_admission(state, package.entry) do
      {:reply, {:ok, answer}, state}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:admit, entry}, _from, state) do
    with :ok <- validate_entry(state, entry),
         {:ok, answer, state} <- put_admission(state, entry) do
      {:reply, {:ok, answer}, state}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:joined, inviter, members, address}, _from, state) do
    # The link's host reached the inviter, so its cluster port there is worth a try first.
    members =
      Map.update(members, inviter, %{}, fn
        %{"addresses" => addresses} = entry when is_list(addresses) ->
          %{entry | "addresses" => Enum.uniq([address | addresses])}

        entry ->
          entry
      end)

    {:reply, :ok, merge_in(state, members)}
  end

  def handle_call({:removed?, id}, _from, state),
    do: {:reply, gone?(state.members[id]), state}

  def handle_call({:remove, id}, _from, state) do
    entry = state.members[id]

    cond do
      id == state.id ->
        {:reply, {:error, :cannot_remove_self}, state}

      not member?(entry) and not off?(entry) ->
        {:reply, {:error, :not_a_member}, state}

      true ->
        now = stamp(state.members)
        removed = Map.merge(entry, %{"removedAt" => now, "updatedAt" => now})
        {:reply, :ok, merge_in(state, %{id => removed})}
    end
  end

  def handle_call({:switch, id, on}, _from, state) do
    entry = state.members[id]
    now = stamp(state.members)

    cond do
      id == state.id ->
        {:reply, {:error, :cannot_switch_off_self}, state}

      not member?(entry) and not off?(entry) ->
        {:reply, {:error, :not_a_member}, state}

      on and off?(entry) ->
        admitted = Map.merge(entry, %{"admittedAt" => now, "updatedAt" => now})
        state = merge_in(state, %{id => admitted})
        HalC2.Cluster.Discovery.poll()
        {:reply, :ok, state}

      on ->
        {:reply, {:error, :not_switched_off}, state}

      member?(entry) ->
        off = Map.merge(entry, %{"removedAt" => now, "offAt" => now, "updatedAt" => now})
        {:reply, :ok, merge_in(state, %{id => off})}

      true ->
        {:reply, {:error, :not_a_member}, state}
    end
  end

  @impl true
  def handle_cast({:merge, incoming}, %{off: nil} = state) when is_map(incoming),
    do: {:noreply, merge_in(state, incoming)}

  def handle_cast(:version_changed, %{off: nil} = state) do
    :ok = state.transport.version_changed(state.dir)
    state = state |> refresh_own() |> commit()
    tell_members(state)
    {:noreply, state}
  end

  def handle_cast(:share_settings, %{off: nil} = state) do
    tell_settings(state, connected_members(state))
    {:noreply, state}
  end

  def handle_cast({:settings, from, records}, %{off: nil} = state)
      when is_binary(from) and is_map(records) do
    if from != state.id and member?(state.members[from]),
      do: HalC2.Settings.merge_shared(records)

    {:noreply, state}
  end

  def handle_cast(_request, state), do: {:noreply, state}

  @impl true
  def handle_info({:nodeup, mc}, state) do
    state = refresh_own(state) |> commit()
    # A machine that is no member any more was cut off by `commit/1`: it is not told
    # the members, and a send would only connect to it again.
    if member?(state.members[id_of(mc)]) do
      state.transport.send(mc, {:merge, state.members})
      tell_settings(state, [mc])
    end

    {:noreply, state}
  end

  def handle_info({:nodedown, _mc}, state), do: {:noreply, state}

  def handle_info(:gossip, state) do
    tell_members(state)
    {:noreply, %{state | gossip: schedule_gossip()}}
  end

  defp tell_members(state) do
    members = connected_members(state)
    for mc <- members, do: state.transport.send(mc, {:merge, state.members})
    tell_settings(state, members)
  end

  defp connected_members(state),
    do: for(mc <- state.transport.connected(), member?(state.members[id_of(mc)]), do: mc)

  # An MC with nothing to share (no settings server, as in tests) sends nothing.
  defp tell_settings(state, mcs) do
    case HalC2.Settings.shared_records() do
      records when records == %{} -> :ok
      records -> for mc <- mcs, do: state.transport.send(mc, {:settings, state.id, records})
    end
  end

  defp schedule_gossip,
    do:
      Process.send_after(
        self(),
        :gossip,
        Application.get_env(:hal_c2, :cluster_gossip, @gossip_every)
      )

  # A cluster process updated in place by a release upgrade does not run `init/1` again. One
  # from before the port outlived it keeps it in the table, where `Epmd` no longer
  # looks (distribution names it only once), and has no gossip going.
  @impl true
  def code_change(_old, state, _extra) do
    with [{_, port}] <- :ets.take(@table, :listen_port), do: Epmd.put_listen_port(port)
    state = Map.put_new(state, :gossip, nil)

    if state.off == nil and state.gossip == nil,
      do: {:ok, %{state | gossip: schedule_gossip()}},
      else: {:ok, state}
  end

  # --- members -----------------------------------------------------------------

  defp validate_entry(state, entry) do
    with %{"id" => id, "fingerprint" => fp} when is_binary(id) and is_binary(fp) <- entry,
         true <- id != state.id and Regex.match?(~r/^[0-9a-z][0-9a-z-]{0,62}$/, id),
         true <- Regex.match?(@fingerprint, fp) do
      :ok
    else
      _ -> {:error, :invalid_member}
    end
  end

  defp put_admission(state, entry) do
    %{"id" => id, "fingerprint" => fp} = entry
    now = stamp(state.members)

    admitted = %{
      "fingerprint" => fp,
      "label" => entry["label"],
      "addresses" => entry["addresses"],
      "version" => entry["version"],
      "admittedAt" => now,
      # This authorized admission has seen the removal it answers. Carrying the tombstone
      # lets the other members tell it from a partitioned copy that has not.
      "removedAt" => get_in(state.members, [id, "removedAt"]),
      "updatedAt" => now
    }

    state = merge_in(state, %{id => admitted})
    answer = %{"id" => state.id, "port" => Epmd.listen_port(), "members" => state.members}
    {:ok, answer, state}
  end

  defp transport,
    do: Application.get_env(:hal_c2, :cluster_transport, HalC2.Cluster.Distribution)

  defp merge_in(state, incoming) do
    merged = merge(state.members, incoming, state.id)

    if merged == state.members do
      state
    else
      before = state.members
      state = commit(%{state | members: merged})
      for mc <- state.transport.connected(), do: state.transport.send(mc, {:merge, merged})

      # A member removed for good does not come back to finish a move to it.
      for {id, entry} <- merged,
          gone?(entry),
          not gone?(before[id]),
          do: HalC2.ThreadMove.removed(id)

      state
    end
  end

  defp gone?(entry), do: entry != nil and not member?(entry) and not off?(entry)

  # Saves the table, pins its members and cuts off anyone no longer one.
  defp commit(state) do
    save(state.dir, state.members)
    members = for {id, entry} <- state.members, member?(entry), into: %{}, do: {id, entry}
    # Each pin is bound to the member it was issued to. The member table already pairs
    # every id with its fingerprint, so pins stored before they were bound migrate here
    # on the first commit after an upgrade, with no change to how MCs join.
    pins = for {id, entry} <- members, do: {{:pin, entry["fingerprint"], id}, true}

    stale =
      :ets.match_object(@table, {{:pin, :_}, :_}) ++
        :ets.match_object(@table, {{:pin, :_, :_}, :_})

    stale = stale -- pins
    :ets.insert(@table, pins)
    for pin <- stale, do: :ets.delete_object(@table, pin)

    for mc <- state.transport.connected(),
        not Map.has_key?(members, id_of(mc)),
        do: state.transport.disconnect(mc)

    # Its projects and threads leave the sidebar with it.
    for {id, entry} <- state.members, not member?(entry), do: HalC2.Shell.forget(id)

    if state.off == nil, do: state.transport.allow(Map.keys(members))
    state
  end

  defp id_of(mc) do
    case mc |> Atom.to_string() |> String.split("@") do
      ["hal_c2", host] -> String.replace_suffix(host, ".#{@domain}", "")
      _ -> nil
    end
  end

  # This machine's entry, updated only when something in it changed, so gossip settles.
  defp refresh_own(state) do
    now = stamp(state.members)
    current = state.members[state.id]

    fresh = %{
      "fingerprint" => state.fingerprint,
      "label" => HalC2.Environment.label(),
      "addresses" => own_addresses(),
      "version" => HalC2.Upgrade.version()
    }

    own =
      cond do
        current == nil ->
          Map.merge(fresh, %{"admittedAt" => now, "removedAt" => nil, "updatedAt" => now})

        Map.take(current, Map.keys(fresh)) == fresh ->
          current

        true ->
          Map.merge(current, fresh) |> Map.put("updatedAt", now)
      end

    %{state | members: Map.put(state.members, state.id, own)}
  end

  # Where members can reach this MC: the IPv4 address of every interface that is up,
  # loopback last, or only the one it listens on.
  defp own_addresses do
    port = Epmd.listen_port()

    ips =
      case Application.get_env(:hal_c2, :cluster_listen) do
        nil ->
          {:ok, interfaces} = :inet.getifaddrs()

          ips =
            for {_name, opts} <- interfaces,
                :up in Keyword.get(opts, :flags, []),
                {:addr, {a, b, _, _} = ip} <- opts,
                {a, b} != {169, 254},
                uniq: true,
                do: ip

          {loopback, other} = Enum.split_with(ips, &match?({127, _, _, _}, &1))
          Enum.map(other ++ loopback, &List.to_string(:inet.ntoa(&1)))

        ip ->
          [ip]
      end

    for ip <- ips, do: "#{ip}:#{port}"
  end

  defp load(dir) do
    with {:ok, json} <- File.read(Path.join(dir, "members.json")),
         {:ok, %{} = members} <- JSON.decode(json) do
      for {id, entry} <- members, entry = sanitize(entry), into: %{}, do: {id, entry}
    else
      _ -> %{}
    end
  end

  defp save(dir, members) do
    path = Path.join(dir, "members.json")
    tmp = path <> ".tmp"
    File.write!(tmp, JSON.encode!(members))
    File.rename!(tmp, path)
  end

  # --- identity and distribution -----------------------------------------------

  # Only the two fixed identity names below the MC-owned cluster directory are read.
  # sobelow_skip ["Traversal.FileModule"]
  defp identity(dir) do
    cert = Path.join(dir, "mc.pem") |> File.read!() |> X509.Certificate.from_pem!()
    key = Path.join(dir, "mc.key") |> File.read!() |> X509.PrivateKey.from_pem!()
    {cert, key}
  end

  # This machine's certificate, made on first start. One from the CA-based cluster
  # (issued by a CA, named after an address) is replaced along with that cluster's files.
  defp identity!(dir, id) do
    File.mkdir_p!(dir)
    host = host(id)

    cert =
      with {:ok, pem} <- File.read(Path.join(dir, "mc.pem")),
           {:ok, cert} <- X509.Certificate.from_pem(pem),
           true <- X509.Certificate.subject(cert, "CN") == [host],
           true <- X509.Certificate.issuer(cert) == X509.Certificate.subject(cert),
           true <- File.exists?(Path.join(dir, "mc.key")) do
        cert
      else
        _ -> create_identity(dir, host)
      end

    fingerprint(cert)
  end

  defp create_identity(dir, host) do
    for name <- @obsolete, do: File.rm(Path.join(dir, name))
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{host}",
        template: :server,
        validity: X509.Certificate.Validity.days_from_now(@valid_days, @backdate_seconds),
        extensions: [subject_alt_name: X509.Certificate.Extension.subject_alt_name([host])]
      )

    write(dir, "mc.key", X509.PrivateKey.to_pem(key), 0o600)
    write(dir, "mc.pem", X509.Certificate.to_pem(cert), 0o644)
    cert
  end

  defp write(dir, name, contents, mode) do
    path = Path.join(dir, name)
    File.write!(path, contents)
    File.chmod!(path, mode)
  end

  # --- joining -----------------------------------------------------------------

  # What a joining machine takes from the inviter's answer. An invite names the
  # inviter's fingerprint, so only the inviter is pinned, with that fingerprint, and
  # the other members come from it over the cluster connection the pin authenticates.
  defp trusted(members, inviter, pin) do
    case members do
      %{^inviter => %{"fingerprint" => ^pin} = entry} -> {:ok, %{inviter => entry}}
      _ -> {:error, :wrong_machine}
    end
  end

  defp ask_challenge(base, challenge) do
    case request(base <> "/api/cluster/join/challenge", challenge) do
      {:ok, 200, answer} -> {:ok, answer}
      {:ok, 409, %{"reason" => reason}} -> {:error, {:refused, reason}}
      {:ok, status, _} -> {:error, {:refused, status}}
      error -> error
    end
  end

  defp ask_admission(base, admission) do
    case request(base <> "/api/cluster/join/admit", admission) do
      {:ok, 200, answer} ->
        {:ok, answer}

      {:ok, 409,
       %{"reason" => "other_version", "versions" => %{"inviting" => inviting} = versions}} ->
        {:error, {:refused, {:other_version, versions["joining"], inviting}}}

      {:ok, 409, %{"reason" => reason}} ->
        {:error, {:refused, reason}}

      {:ok, status, _} ->
        {:error, {:refused, status}}

      error ->
        error
    end
  end

  defp request(url, body) do
    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    request =
      {to_charlist(url), [], ~c"application/json", JSON.encode!(body)}

    case :httpc.request(
           :post,
           request,
           [timeout: 15_000, ssl: ssl],
           body_format: :binary
         ) do
      {:ok, {{_, status, _}, _, body}} ->
        case JSON.decode(body) do
          {:ok, decoded} -> {:ok, status, decoded}
          {:error, _} -> {:ok, status, nil}
        end

      {:error, reason} ->
        {:error, {:unreachable, reason}}
    end
  end

  defp await_nodeup(mc) do
    mc in Node.list() or
      receive do
        {:nodeup, ^mc} -> true
      after
        @join_timeout -> mc in Node.list()
      end
  end

  defp flush_node_events do
    receive do
      {event, _mc} when event in [:nodeup, :nodedown] -> flush_node_events()
    after
      0 -> :ok
    end
  end
end
