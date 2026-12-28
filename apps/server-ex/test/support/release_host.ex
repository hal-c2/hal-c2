defmodule HalC2.Test.ReleaseHost do
  @moduledoc """
  A release location on loopback: the archive at `archive` as the bundle `name`, with its
  checksum and its signature by a key the MC then trusts, as a published release has.

  `answer` is asked before each file is sent, in the request's own process, with the
  file's name and how often it was asked for (from 1): `:ok` sends the file, and a status
  is answered in its place. The caller hears `{:release_host, name, count}` of each request.
  """

  @behaviour Plug
  import Plug.Conn

  alias HalC2.Minisign

  @doc "Starts it for the running test and points the MC at it."
  def start(archive, name, answer \\ fn _name, _count -> :ok end) do
    key = Minisign.generate_key()
    comment = "timestamp:#{System.os_time(:second)}\tfile:#{name}"
    sum = Base.encode16(:crypto.hash(:sha256, File.read!(archive)), case: :lower)

    files = %{
      name => File.read!(archive),
      (name <> ".sha256") => sum <> "  #{name}\n",
      (name <> ".minisig") => Minisign.sign_file(archive, key, comment)
    }

    asked = :ets.new(:asked, [:public])
    plug = {__MODULE__, %{files: files, answer: answer, asked: asked, test: self()}}

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false},
        id: __MODULE__
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, _} = Application.ensure_all_started(:inets)
    put(:minisign_public_key, Minisign.public_key_file(key))
    put(:upgrade_url, "http://127.0.0.1:#{port}/hal-c2-mc-{version}-{platform}.tar.gz")
    :ok
  end

  @doc "Sets an application variable of the MC until the test is over."
  def put(key, value) do
    before = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end

  @impl true
  def init(options), do: options

  @impl true
  def call(conn, %{files: files} = options) do
    name = List.last(conn.path_info)
    count = :ets.update_counter(options.asked, name, 1, {name, 0})
    send(options.test, {:release_host, name, count})

    case files[name] && options.answer.(name, count) do
      nil -> send_resp(conn, 404, "")
      :ok -> send_resp(conn, 200, files[name])
      status -> send_resp(conn, status, "away")
    end
  end
end
