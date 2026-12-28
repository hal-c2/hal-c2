defmodule HalC2.Test.PushPhone do
  @moduledoc """
  A phone's UnifiedPush endpoint, standing in for a distributor such as ntfy:
  `start/1` gives the phone a P-256 key and auth secret and serves its endpoint;
  `messages/1` decrypts what the web-push plugin POSTed there, as the phone would
  (the decryption is this module's own, as a phone's would be). The registration
  is a public HTTPS URL whose port `post/3` maps to the loopback server.

  The endpoint answers 201, or the statuses queued with `answer/2` first. `clock/0`
  is the time `HalC2.Push` and the plugin read in tests, moved with `set_clock/1`
  and `stay_done/0`;
  `post/3` is the plugin's transport, stood in for through its `:web_push`
  application setting by `stand_in_delivery/0`, that also notes every URL it was
  given (`posted_urls/0`).
  """
  @behaviour Plug

  import Plug.Conn

  @doc "Serves a phone's endpoint at `path` under the test supervisor."
  def start(path \\ "/up") do
    {public, private} = :crypto.generate_key(:ecdh, :prime256v1)
    auth = :crypto.strong_rand_bytes(16)
    {:ok, log} = Agent.start_link(fn -> %{requests: [], answers: []} end)

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {__MODULE__, log}, port: 0, ip: :loopback},
        id: make_ref()
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    %{
      endpoint: "https://push.example:#{port}#{path}?up=1",
      path: path,
      public: public,
      private: private,
      auth: auth,
      log: log
    }
  end

  @doc "The `hal-c2.registerPush` input for `phone`, with `fields` over the defaults."
  def registration(phone, fields \\ %{}) do
    Map.merge(
      %{
        "endpoint" => phone.endpoint,
        "keys" => %{
          "p256dh" => Base.url_encode64(phone.public, padding: false),
          "auth" => Base.url_encode64(phone.auth, padding: false)
        },
        "distributor" => "io.heckel.ntfy",
        "liveActivity" => false,
        "mutedThreads" => [],
        "quietHours" => nil
      },
      fields
    )
  end

  @doc "Makes the next requests get `statuses`, in order, before 201 again."
  def answer(phone, statuses),
    do: Agent.update(phone.log, &%{&1 | answers: &1.answers ++ statuses})

  @doc "Every request served: `%{path, headers, body, status}`, oldest first."
  def requests(phone), do: Agent.get(phone.log, &Enum.reverse(&1.requests))

  @doc "The decrypted messages of the requests the endpoint accepted, oldest first."
  def messages(phone) do
    for %{status: status, body: body} <- requests(phone), status in 200..299 do
      {:ok, json} = decrypt(body, phone.private, phone.auth)
      JSON.decode!(json)
    end
  end

  @doc "The alerts among `messages/1`."
  def alerts(phone), do: for(%{"alert" => alert} <- messages(phone), do: alert)

  @doc "Decrypts one request `body` as this phone would: `{:ok, json}`."
  def decrypt(phone, body), do: decrypt(body, phone.private, phone.auth)

  @impl true
  def init(log), do: log

  @impl true
  def call(conn, log) do
    {:ok, body, conn} = read_body(conn)

    status =
      Agent.get_and_update(log, fn state ->
        {status, answers} =
          case state.answers do
            [status | rest] -> {status, rest}
            [] -> {201, []}
          end

        request = %{
          path: conn.request_path,
          headers: conn.req_headers,
          body: body,
          status: status
        }

        {status, %{state | answers: answers, requests: [request | state.requests]}}
      end)

    send_resp(conn, status, "")
  end

  # --- the service's clock and its outgoing requests --------------------------------

  use Agent

  def start_link(_opts),
    do: Agent.start_link(fn -> %{clock: nil, passed: 0, urls: []} end, name: __MODULE__)

  @doc "The test clock: the time set with `set_clock/1`, else the system's, and what passed since."
  def clock do
    %{clock: clock, passed: passed} = Agent.get(__MODULE__, & &1)
    (clock || System.os_time(:millisecond)) + passed
  end

  def set_clock(ms), do: Agent.update(__MODULE__, &%{&1 | clock: ms, passed: 0})

  @doc "Lets `ms` pass on the test clock."
  def pass(ms), do: Agent.update(__MODULE__, &%{&1 | passed: &1.passed + ms})

  @doc """
  What `HalC2.Push` has to say now is said: the alert event handed out, and the plugin's
  deliveries of it landed.
  """
  def drain do
    :ok = HalC2.Push.drain()
    if Code.ensure_loaded?(HalC2Plugins.WebPush), do: apply(HalC2Plugins.WebPush, :drain, [])
    :ok
  end

  @doc "`drain/0`, and again once the five seconds a finished turn waits have passed."
  def stay_done do
    :ok = drain()
    pass(5_000)
    drain()
  end

  def post(url, body, urgency) do
    Agent.update(__MODULE__, &%{&1 | urls: [url | &1.urls]})
    # The registration names a public HTTPS host; the phone serving it is
    # the loopback server on the same port, which its name resolves to here.
    # The plugin's own post, named at runtime: its module is only loaded where
    # the plugin is installed.
    local = url |> URI.parse() |> Map.put(:scheme, "http") |> URI.to_string()

    apply(HalC2Plugins.WebPush.Crypto, :post, [
      local,
      body,
      urgency,
      fn "push.example" -> {:ok, {127, 0, 0, 1}} end
    ])
  end

  @doc """
  Stands in for the web-push plugin's outside — this clock, `post/3`, retries
  without waiting — through its `:web_push` application setting. Answers what
  the setting was, for putting back.
  """
  def stand_in_delivery do
    previous = Application.get_env(:hal_c2, :web_push)

    Application.put_env(:hal_c2, :web_push,
      clock: &__MODULE__.clock/0,
      post: &__MODULE__.post/3,
      sleep: fn _ -> :ok end
    )

    previous
  end

  # What the phone does with a push body: the other end of RFC 8291, written out
  # here so a test reads a message as a phone would, not with the sender's code.
  defp decrypt(body, ua_private, auth_secret) do
    <<salt::binary-16, _rs::32, id_len::8, as_public::binary-size(id_len), rest::binary>> = body
    {ua_public, _} = :crypto.generate_key(:ecdh, :prime256v1, ua_private)
    secret = :crypto.compute_key(:ecdh, as_public, ua_private, :prime256v1)
    prk_key = :crypto.mac(:hmac, :sha256, auth_secret, secret)

    ikm =
      :crypto.mac(
        :hmac,
        :sha256,
        prk_key,
        "WebPush: info" <> <<0>> <> ua_public <> as_public <> <<1>>
      )

    prk = :crypto.mac(:hmac, :sha256, salt, ikm)

    <<cek::binary-16, _::binary>> =
      :crypto.mac(:hmac, :sha256, prk, "Content-Encoding: aes128gcm" <> <<0, 1>>)

    <<nonce::binary-12, _::binary>> =
      :crypto.mac(:hmac, :sha256, prk, "Content-Encoding: nonce" <> <<0, 1>>)

    size = byte_size(rest) - 16
    <<cipher::binary-size(^size), tag::binary-16>> = rest

    case :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, cipher, "", tag, false) do
      :error -> :error
      padded -> {:ok, unpad(padded)}
    end
  end

  defp unpad(padded) do
    case :binary.last(padded) do
      0 -> unpad(binary_part(padded, 0, byte_size(padded) - 1))
      _delimiter -> binary_part(padded, 0, byte_size(padded) - 1)
    end
  end

  def posted_urls, do: Agent.get(__MODULE__, &Enum.reverse(&1.urls))

  @doc "`HalC2.Push` as tests run it: on this clock. Delivery is the plugin's; see `stand_in_delivery/0`."
  def service, do: {HalC2.Push, clock: &__MODULE__.clock/0}
end
