defmodule HalC2.SourceControl.BitbucketRedirectsTest do
  # Points Bitbucket's API at local servers through the environment, which every test reads.
  use ExUnit.Case, async: false

  alias HalC2.SourceControl
  alias HalC2.Test.FakeHttp

  setup do
    HalC2.Test.Mc.ensure(HalC2.SourceControl.BitbucketGate)
    {elsewhere, elsewhere_log} = FakeHttp.start(%{"/2.0/there" => {200, %{"stolen" => true}}})
    {:ok, target} = Agent.start_link(fn -> nil end)

    {base, log} =
      FakeHttp.start(%{
        "/2.0/diff" => &redirect(&1, Agent.get(target, fn to -> to end)),
        "/2.0/first" => &redirect(&1, "/2.0/second"),
        "/2.0/second" => &redirect(&1, "third"),
        "/2.0/third" => &redirect(&1, "/2.0/there"),
        "/2.0/there" => {200, %{"ok" => true}},
        "/2.0/loop" => &redirect(&1, "/2.0/loop"),
        "/2.0/huge" =>
          &Plug.Conn.send_resp(&1, 200, ~s("#{String.duplicate("a", 8 * 1024 * 1024)}"))
      })

    for {name, value} <- [
          {"HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-test-token"},
          {"HAL_C2_BITBUCKET_EMAIL", nil},
          {"HAL_C2_BITBUCKET_API_TOKEN", nil},
          {"HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0"}
        ],
        do: put_env(name, value)

    %{
      base: base,
      log: log,
      target: target,
      elsewhere: elsewhere,
      elsewhere_log: elsewhere_log
    }
  end

  test "redirects on the same Bitbucket are followed with the token", %{log: log} do
    assert SourceControl.bitbucket_request("/first") == {:ok, %{"ok" => true}}

    assert Enum.map(FakeHttp.requests(log), &{&1["path"], &1["authorization"]}) ==
             for(
               path <- ~w(/2.0/first /2.0/second /2.0/third /2.0/there),
               do: {path, "Bearer bitbucket-test-token"}
             )
  end

  test "a redirect to any other server is refused and gets no token", context do
    port = URI.parse(context.base).port
    elsewhere = String.replace_prefix(context.elsewhere, "http://", "")

    for to <- [
          context.elsewhere <> "/2.0/there",
          "//#{elsewhere}/2.0/there",
          # The same port under another name, another scheme, and a name before the host.
          "http://localhost:#{port}/2.0/there",
          "https://127.0.0.1:#{port}/2.0/there",
          "http://127.0.0.1:#{port}@#{elsewhere}/2.0/there",
          "http://someone@127.0.0.1:#{port}/2.0/there",
          "mailto:someone@example.com"
        ] do
      Agent.update(context.target, fn _ -> to end)

      assert {:error, {:failed, "The response pointed at " <> rest}} =
               SourceControl.bitbucket_request("/diff"),
             to

      assert rest =~ "outside the configured Bitbucket."
    end

    assert FakeHttp.requests(context.elsewhere_log) == []
    assert Enum.all?(FakeHttp.requests(context.log), &(&1["path"] == "/2.0/diff"))
  end

  test "a redirect loop ends after a few turns", %{log: log} do
    assert SourceControl.bitbucket_request("/loop") ==
             {:error, {:failed, "Bitbucket redirected too many times."}}

    assert length(FakeHttp.requests(log)) == 4
  end

  test "a create that is redirected is not sent again", %{log: log} do
    assert {:error, {:failed, _}} =
             SourceControl.bitbucket_request("/first", method: :post, body: %{"scm" => "git"})

    assert [%{"method" => "POST", "path" => "/2.0/first"}] = FakeHttp.requests(log)
  end

  test "an answer over 8 MB is refused" do
    assert SourceControl.bitbucket_request("/huge") ==
             {:error, {:failed, "Bitbucket answered with more than 8 MB."}}
  end

  defp redirect(conn, to) do
    conn |> Plug.Conn.put_resp_header("location", to) |> Plug.Conn.send_resp(302, "")
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    if value, do: System.put_env(name, value), else: System.delete_env(name)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end
end
