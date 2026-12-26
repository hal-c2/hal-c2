defmodule HalC2.SourceControl.ForgejoTest do
  use ExUnit.Case, async: false

  alias HalC2.SourceControl.Forgejo
  alias HalC2.Test.FakeHttp

  @moduletag :tmp_dir

  defp keys(hosts, aliases \\ %{}) do
    %{
      "hosts" => Map.new(hosts, &{&1, %{"type" => "Application", "token" => "t-" <> &1}}),
      "aliases" => aliases
    }
  end

  describe "logins_from_keys/2" do
    test "a server under a subpath is left to tea" do
      logins = Forgejo.logins_from_keys(keys(["codeberg.org", "git.example.com/forgejo"]))
      assert Enum.map(logins, & &1["url"]) == ["https://codeberg.org"]
    end

    test "each SSH alias fj knows is a login of its own" do
      logins =
        Forgejo.logins_from_keys(
          keys(["codeberg.org"], %{"cb" => "codeberg.org", "berg" => "codeberg.org"})
        )

      assert logins |> Enum.map(& &1["ssh_host"]) |> Enum.sort() == ["berg", "cb"]
      assert Enum.all?(logins, &(&1["name"] == "codeberg.org"))
    end

    test "only an explicit http remote on the same server makes the login http" do
      keys = keys(["git.local:3000", "codeberg.org"])

      urls =
        keys
        |> Forgejo.logins_from_keys("http://git.local:3000/acme/shop.git")
        |> Enum.map(& &1["url"])
        |> Enum.sort()

      assert urls == ["http://git.local:3000", "https://codeberg.org"]
    end
  end

  describe "match_login/4" do
    @logins [
      %{"name" => "a", "url" => "https://codeberg.org", "default" => "false"},
      %{
        "name" => "b",
        "url" => "https://git.example.com",
        "default" => "false",
        "ssh_host" => "forge"
      }
    ]

    test "an HTTP remote matches by host" do
      remote = Forgejo.parse_remote("https://codeberg.org/acme/shop.git")
      assert %{"name" => "a"} = Forgejo.match_login(@logins, remote)
      assert remote.path == "acme/shop"
    end

    test "an SSH remote matches by the login's alias" do
      remote = Forgejo.parse_remote("forge:acme/shop.git")
      assert remote.ssh
      assert %{"name" => "b"} = Forgejo.match_login(@logins, remote)
    end

    test "an IPv6 server matches by its host and port over HTTP, by its host over SSH" do
      login = %{"name" => "v6", "url" => "http://[2001:db8::1]:3000", "default" => "false"}

      for {remote, host, found} <- [
            {"http://[2001:db8::1]:3000/acme/shop.git", "[2001:db8::1]:3000", login},
            {"https://[2001:DB8::1]/acme/shop.git", "2001:db8::1", nil},
            {"git@[2001:db8::1]:acme/shop.git", "2001:db8::1", login}
          ] do
        assert %{host: ^host, hostname: "2001:db8::1", path: "acme/shop"} =
                 parsed = Forgejo.parse_remote(remote)

        assert Forgejo.match_login([login | @logins], parsed) == found
        other = %{login | "url" => "http://[2001:db8::2]:3000"}
        assert Forgejo.match_login([other | @logins], parsed) == nil
      end
    end

    test "two accounts on one server resolve to its default, else to none" do
      second = %{"name" => "c", "url" => "https://codeberg.org", "default" => "false"}
      remote = Forgejo.parse_remote("https://codeberg.org/acme/shop")
      assert Forgejo.match_login([second | @logins], remote) == nil

      default = %{second | "default" => "true"}
      assert %{"name" => "c"} = Forgejo.match_login([default | @logins], remote)
    end
  end

  # hal-c2/hal-c2#2556: discovery ran the machine's own fj and tea.
  describe "head_branch/1" do
    @pull_ref "refs/pull/7/head"

    test "names the branch of a live pull request" do
      assert Forgejo.head_branch(%{"head" => %{"ref" => "feat/x", "label" => "feat/x"}}) ==
               "feat/x"
    end

    test "recovers the branch name from the label once the branch is deleted" do
      pull = %{"flow" => 0, "head" => %{"ref" => @pull_ref, "label" => "feat/x", "repo" => %{}}}
      assert Forgejo.head_branch(pull) == "feat/x"
    end

    test "an AGit pull request keeps its pull ref" do
      pull = %{"flow" => 1, "head" => %{"ref" => @pull_ref, "label" => "topic", "repo" => %{}}}
      assert Forgejo.head_branch(pull) == @pull_ref
    end

    test "a deleted fork keeps the pull ref" do
      pull = %{"flow" => 0, "head" => %{"ref" => @pull_ref, "label" => "feat/x", "repo" => nil}}
      assert Forgejo.head_branch(pull) == @pull_ref
    end

    test "a pull request without a head names no branch" do
      assert Forgejo.head_branch(%{}) == nil
    end
  end

  describe "discover/1" do
    test "runs the fj and tea the app env names, never the ones on PATH", %{tmp_dir: tmp} do
      calls = Path.join(tmp, "calls")
      path_bin = Path.join(tmp, "path-bin")
      named_bin = Path.join(tmp, "named-bin")

      for bin <- [path_bin, named_bin], exe <- ~w(fj tea) do
        File.mkdir_p!(bin)
        script = Path.join(bin, exe)
        File.write!(script, "#!/bin/sh\necho \"$0\" >> '#{calls}'\necho '#{exe} 1.0'\n")
        File.chmod!(script, 0o755)
      end

      previous = System.get_env("PATH")
      System.put_env("PATH", path_bin <> ":" <> previous)
      on_exit(fn -> System.put_env("PATH", previous) end)
      put_app_env(:fj_command, Path.join(named_bin, "fj"))
      put_app_env(:tea_command, Path.join(named_bin, "tea"))

      Forgejo.discover(tmp)

      ran = calls |> File.read!() |> String.split("\n", trim: true) |> Enum.uniq()
      assert ran != []
      assert Enum.all?(ran, &String.starts_with?(&1, named_bin)), inspect(ran)
    end
  end

  describe "through fj" do
    setup %{tmp_dir: tmp} do
      {elsewhere, elsewhere_log} = FakeHttp.start(%{})

      {base, log} =
        FakeHttp.start(%{
          "/api/v1/user" => {200, %{"login" => "octocat"}},
          "/api/v1/repos/acme/shop" => {200, %{"full_name" => "acme/shop"}},
          "/api/v1/repos/acme/renamed" => redirect("/api/v1/repos/acme/shop"),
          "/api/v1/repos/acme/moved" => redirect(elsewhere <> "/api/v1/repos/acme/shop"),
          "/api/v1/repos/acme/signed-out" => redirect("/user/login"),
          "/api/v1/repos/acme/loop" => redirect("/api/v1/repos/acme/loop"),
          "/api/v1/repos/acme/huge" => &text(&1, String.duplicate("a", 8 * 1024 * 1024 + 1)),
          "/api/v1/repos/acme/garbled" => &text(&1, ~s({"full_name": "\xFF"})),
          "/api/v1/repos/acme/stalled" => stalled(self())
        })

      host = String.replace_prefix(base, "http://", "")
      keys = Path.join(tmp, "keys.json")
      File.write!(keys, JSON.encode!(keys([host])))

      fj = Path.join(tmp, "fj")
      File.write!(fj, "#!/bin/sh\nexit 0\n")
      File.chmod!(fj, 0o755)

      put_app_env(:fj_keys_paths, [keys])
      put_app_env(:fj_command, fj)
      %{base: base, log: log, host: host, elsewhere_log: elsewhere_log}
    end

    test "the account comes from the server with fj's token", %{base: base, log: log, host: host} do
      assert Forgejo.account(nil, base) == {:ok, "octocat"}
      assert [%{"authorization" => "token t-" <> ^host}] = FakeHttp.requests(log)
    end

    test "a repository on the server is read with fj's token", %{base: base, log: log} do
      assert {:ok, body, %{status: 200}} =
               Forgejo.api(nil, [remote_url: base <> "/acme/shop.git"], "repos/acme/shop")

      assert JSON.decode!(body) == %{"full_name" => "acme/shop"}
      assert [%{"path" => "/api/v1/repos/acme/shop"}] = FakeHttp.requests(log)
    end

    test "a missing repository is named not found", %{base: base} do
      assert {:error, {:not_found, "Forgejo repository or pull request was not found."}} =
               Forgejo.api(nil, [remote_url: base <> "/acme/gone.git"], "repos/acme/gone")
    end

    # Upstream #32629.
    test "a renamed repository's relative redirect is followed with the token", %{
      base: base,
      log: log,
      host: host
    } do
      assert {:ok, body, %{status: 200}} =
               Forgejo.api(nil, [remote_url: base <> "/acme/renamed.git"], "repos/acme/renamed")

      assert JSON.decode!(body) == %{"full_name" => "acme/shop"}

      assert [
               %{"path" => "/api/v1/repos/acme/renamed"},
               %{"path" => "/api/v1/repos/acme/shop", "authorization" => "token t-" <> ^host}
             ] = FakeHttp.requests(log)
    end

    test "a redirect to another server is not followed, so the token stays", %{
      base: base,
      elsewhere_log: elsewhere_log
    } do
      assert {:error, {:failed, "Forgejo redirected away from this server's API" <> _}} =
               Forgejo.api(nil, [remote_url: base <> "/acme/moved.git"], "repos/acme/moved")

      assert FakeHttp.requests(elsewhere_log) == []
    end

    test "a redirect out of the API on the same server is not followed", %{base: base, log: log} do
      assert {:error, {:failed, "Forgejo redirected away from this server's API" <> _}} =
               Forgejo.api(
                 nil,
                 [remote_url: base <> "/acme/signed-out.git"],
                 "repos/acme/signed-out"
               )

      assert [%{"path" => "/api/v1/repos/acme/signed-out"}] = FakeHttp.requests(log)
    end

    test "redirects are followed a bounded number of times", %{base: base, log: log} do
      assert {:error, {:failed, "Forgejo redirected too many times."}} =
               Forgejo.api(nil, [remote_url: base <> "/acme/loop.git"], "repos/acme/loop")

      assert length(FakeHttp.requests(log)) == 6
    end

    test "an answer over 8 MB or that is not text is refused", %{base: base} do
      for repo <- ~w(huge garbled) do
        assert {:error, {:failed, "Forgejo returned an oversized or invalid response."}} =
                 Forgejo.api(nil, [remote_url: base <> "/acme/#{repo}.git"], "repos/acme/#{repo}")
      end
    end

    test "a server that does not answer in time is given up", %{base: base} do
      assert Forgejo.request_timeout() == 30_000
      put_app_env(:forgejo_timeout, 100)

      assert {:error, {:failed, "Forgejo API request failed or timed out."}} =
               Forgejo.api(nil, [remote_url: base <> "/acme/stalled.git"], "repos/acme/stalled")
    end
  end

  # Upstream #32244: tea's failures keep what the server said.
  describe "through tea" do
    setup %{tmp_dir: tmp} do
      keys = Path.join(tmp, "keys.json")
      File.write!(keys, JSON.encode!(keys([])))
      put_app_env(:fj_keys_paths, [keys])
      put_app_env(:fj_command, Path.join(tmp, "no-fj"))
      %{tmp: tmp}
    end

    test "an HTTP error keeps the server's message", %{tmp: tmp} do
      tea(tmp, ~s(printf 'HTTP/1.1 422 Unprocessable Entity\\n' >&2
        echo '{"message":"Please try again later"}'))

      assert {:error, {:failed, detail}} = merge(tmp)
      assert detail == "Forgejo API request failed (HTTP 422). Please try again later"
    end

    test "a denied request keeps its advice and the server's reason", %{tmp: tmp} do
      tea(tmp, ~s{printf 'HTTP/1.1 403 Forbidden\\n' >&2
        echo 'token does not have at least one of required scope(s)'})

      assert {:error, {:forbidden, detail}} = merge(tmp)
      assert detail =~ "Check this server's `tea login` credentials"
      assert detail =~ "token does not have at least one of required scope(s)"
    end

    test "an empty answer keeps the bare HTTP failure", %{tmp: tmp} do
      tea(tmp, ~s(printf 'HTTP/1.1 500 Internal Server Error\\n' >&2))
      assert {:error, {:failed, "Forgejo API request failed (HTTP 500)."}} = merge(tmp)
    end

    test "tea failing keeps what it said", %{tmp: tmp} do
      tea(tmp, ~s(echo 'Error: dial tcp: lookup forge.example: no such host' >&2; exit 1))
      assert {:error, {_, detail}} = merge(tmp)

      assert detail ==
               "Forgejo CLI command failed. Error: dial tcp: lookup forge.example: no such host"
    end

    # A fake tea signed in to forge.example whose `tea api` runs `api`.
    defp tea(tmp, api) do
      login =
        JSON.encode!([
          %{
            "name" => "forge",
            "url" => "https://forge.example",
            "user" => "octocat",
            "default" => "true"
          }
        ])

      script = Path.join(tmp, "tea")

      File.write!(script, """
      #!/bin/sh
      if [ "$1 $2" = "login list" ]; then echo '#{login}'; exit 0; fi
      cat > /dev/null
      #{api}
      """)

      File.chmod!(script, 0o755)
      put_app_env(:tea_command, script)
    end

    defp merge(tmp),
      do:
        Forgejo.api(
          tmp,
          [remote_url: "https://forge.example/acme/shop.git"],
          "repos/acme/shop/pulls/7/merge",
          method: "POST",
          body: %{"Do" => "merge"}
        )
  end

  defp redirect(location) do
    fn conn ->
      conn |> Plug.Conn.put_resp_header("location", location) |> Plug.Conn.send_resp(301, "")
    end
  end

  # Never answers, and ends with the test so stopping the server does not wait for it.
  defp stalled(test) do
    fn conn ->
      ref = Process.monitor(test)

      receive do
        {:DOWN, ^ref, _, _, _} -> conn
      after
        60_000 -> conn
      end
    end
  end

  defp text(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json", nil)
    |> Plug.Conn.send_resp(200, body)
  end

  defp put_app_env(key, value) do
    previous = Application.get_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)
    on_exit(fn -> Application.put_env(:hal_c2, key, previous) end)
  end
end
