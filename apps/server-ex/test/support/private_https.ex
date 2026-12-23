defmodule HalC2.Test.PrivateHttps do
  @moduledoc """
  HTTPS servers on loopback whose certificates come from an authority this machine does
  not trust, as a company's own does. Each lives for the test that started it.
  """

  @key {:namedCurve, :secp256r1}

  @doc "A new authority, its certificate in `ca_file` under `dir`."
  def authority(dir) do
    root = :public_key.pkix_test_root_cert(~c"a private CA", key: @key, digest: :sha256)
    ca_file = pem(dir, "ca.crt", {:Certificate, root.cert, :not_encrypted})
    %{root: root, dir: dir, ca_file: ca_file}
  end

  @doc "Serves `plug` with a certificate from `authority` for `host`, and answers its port."
  def serve(%{root: root, dir: dir}, host, plug) do
    names = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, to_charlist(host)}]}

    chain = %{
      root: root,
      intermediates: [],
      peer: [key: @key, digest: :sha256, extensions: [names]]
    }

    %{server_config: config} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    {type, der} = config[:key]
    id = "https-#{System.unique_integer([:positive])}"

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit,
         plug: plug,
         port: 0,
         ip: :loopback,
         scheme: :https,
         certfile: pem(dir, "#{id}.crt", {:Certificate, config[:cert], :not_encrypted}),
         keyfile: pem(dir, "#{id}.key", {type, der, :not_encrypted})},
        id: id
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp pem(dir, name, entry) do
    path = Path.join(dir, name)
    File.write!(path, :public_key.pem_encode([entry]))
    path
  end
end
