defmodule HalC2.Cluster.Distribution do
  @moduledoc """
  How `HalC2.Cluster` reaches the other members: Erlang distribution over mutual TLS.
  It boots distribution, lists and drops connected members and sends to their
  `HalC2.Cluster`. The cluster's bookkeeping never touches distribution but through
  this module, so the `:cluster_transport` config can put a fake in its place and the
  bookkeeping runs without a network (the property tests in `prop/`).
  """

  require Logger

  alias HalC2.Cluster
  alias HalC2.Cluster.Epmd

  # No secret: the pinned certificates admit members. Members on other versions
  # connect, so one can be told what to update to and the sidebar stays whole.
  @cookie :hal_c2

  @doc """
  Starts distribution as the MC `Cluster.mc_name(id)` and reports members coming and
  going to the caller: `:ok`, or `{:off, reason}` when the VM was not booted for it.
  """
  def start(dir, id) do
    started = start_distribution(dir, id)
    forget_boot_flags()
    if started == :ok, do: :ok = :net_kernel.monitor_nodes(true)
    started
  end

  @doc "The members connected now."
  def connected, do: Node.list()

  def disconnect(mc), do: Node.disconnect(mc)

  @doc """
  Lets members `ids` connect, each only as its own MC: `net_kernel` then admits a
  connection only under a name at a host its certificate names. Hosts are listed too so
  that a hidden node a member starts for debugging, at its host, still gets in. The
  list only grows; a removed member is kept out by its pin, not by this list.
  """
  # `ids` are this cluster's members, so the atoms are bounded by its membership, as
  # `Cluster.mc_name/1`'s are.
  # sobelow_skip ["DOS.StringToAtom"]
  def allow(ids) do
    if Node.alive?(),
      do:
        :net_kernel.allow(
          Enum.flat_map(ids, &[Cluster.mc_name(&1), String.to_atom(Cluster.host(&1))])
        ),
      else: :ok
  end

  @doc "Sends `message` to the `HalC2.Cluster` of the connected member `mc`."
  def send(mc, message), do: GenServer.cast({Cluster, mc}, message)

  @doc """
  Takes up the version this MC moved to in place. Members stay connected: the cookie
  is the same on every version.
  """
  def version_changed(dir) do
    # An MC updated in place from a version that kept no port has not kept its own yet.
    keep_port(dir)
    # One from a version whose cookie named the version still has that cookie.
    Node.set_cookie(@cookie)
    :ok
  end

  defp start_distribution(dir, id) do
    name = Cluster.mc_name(id)

    cond do
      # The cluster process restarted; distribution outlives it.
      node() == name ->
        :ok

      Node.alive?() ->
        {:off, :not_booted_for_clustering}

      true ->
        with {:ok, [[~c"inet_tls"]]} <- :init.get_argument(:proto_dist),
             {:ok, [[optfile]]} <- :init.get_argument(:ssl_dist_optfile) do
          File.mkdir_p!(Path.dirname(optfile))
          File.write!(optfile, ssl_dist_conf(dir))
          Application.put_env(:kernel, :epmd_module, Epmd)

          with ip when is_binary(ip) <- listen_on(),
               {:ok, ip} <- :inet.parse_address(to_charlist(ip)),
               do: Application.put_env(:kernel, :inet_dist_use_interface, ip)

          if Enum.any?(Enum.uniq([Cluster.dist_port(), kept_port(dir), 0]), &listen(name, &1)) do
            keep_port(dir)
            Node.set_cookie(@cookie)
            :ok
          else
            {:off, :distribution_failed}
          end
        else
          _ -> {:off, :not_booted_for_clustering}
        end
    end
  end

  defp listen_on do
    if HalC2.ManagedPolicy.Limits.remote_refusal(),
      do: "127.0.0.1",
      else: Application.get_env(:hal_c2, :cluster_listen)
  end

  # The port this MC last listened on. Members reach it at the addresses it reported,
  # so one that could not have the cluster port takes the same other port every time:
  # members that all restart at once (an update) would otherwise each come back on a
  # port no other member knows.
  defp kept_port(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "port")),
         {port, ""} when port in 1..65_535 <- Integer.parse(String.trim(text)) do
      port
    else
      _ -> Cluster.dist_port()
    end
  end

  defp keep_port(dir),
    do: File.write!(Path.join(dir, "port"), Integer.to_string(Epmd.listen_port()))

  # The boot flags arrive in ELIXIR_ERL_OPTIONS, which programs the MC starts (an
  # agent's `mix test`) would inherit and boot with.
  defp forget_boot_flags do
    with options when is_binary(options) <- System.get_env("ELIXIR_ERL_OPTIONS") do
      case HalC2.Subprocess.Env.without_boot_flags(options) do
        nil -> System.delete_env("ELIXIR_ERL_OPTIONS")
        rest -> System.put_env("ELIXIR_ERL_OPTIONS", rest)
      end
    end
  end

  defp listen(name, port) do
    Epmd.put_listen_port(port)

    case :net_kernel.start(name, %{name_domain: :longnames}) do
      {:ok, _} ->
        true

      {:error, reason} ->
        Logger.warning("Cluster: could not listen on port #{port}: #{inspect(reason)}")
        false
    end
  end

  # file:consult/1 format: plain terms only, no function calls (an external fun is a term).
  # The CA file is the MC's own certificate: members' certificates are pinned instead.
  defp ssl_dist_conf(dir) do
    opts =
      [
        certfile: to_charlist(Path.join(dir, "mc.pem")),
        keyfile: to_charlist(Path.join(dir, "mc.key")),
        cacertfile: to_charlist(Path.join(dir, "mc.pem")),
        verify: :verify_peer,
        verify_fun: {&Cluster.verify_peer/3, []},
        versions: [:"tlsv1.3"]
      ]

    conf = [server: opts ++ [fail_if_no_peer_cert: true], client: opts]
    :io_lib.format(~c"~p.~n", [conf]) |> IO.iodata_to_binary()
  end
end
