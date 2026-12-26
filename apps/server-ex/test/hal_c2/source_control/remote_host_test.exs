defmodule HalC2.SourceControl.RemoteHostTest do
  # Stands in for the hosting tools and gh's configuration through the environment.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.PullRequests
  alias HalC2.SourceControl.{HeldAsk, RemoteHost}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    put_env("HOME", dir)
    put_env("GH_CONFIG_DIR", dir)

    for tool <- ~w(ssh glab fj tea)a, do: put_app(:"#{tool}_command", "hal-c2-test-no-#{tool}")

    HalC2.Test.Mc.ensure(HalC2.PullRequests.Held)
    PullRequests.invalidate(%{})
    :ok
  end

  test "origin tells, else the first remote on a known host, else the first" do
    lab = {"origin", "https://gitlab.com/a/b.git"}
    hub = {"mirror", "https://github.com/a/b.git"}
    one = {"backup", "https://one.example/a/b.git"}

    assert %{"kind" => "gitlab"} = RemoteHost.of_checkout([hub, lab])
    assert %{"kind" => "github"} = RemoteHost.of_checkout([one, hub])

    assert %{"kind" => "unknown", "name" => "one.example"} =
             RemoteHost.of_checkout([one, {"two", "https://two.example/a/b.git"}])

    # A remote with no address, or a folder for one, is on no host.
    assert RemoteHost.of_checkout([{"origin", nil}, {"disk", "/srv/b.git"}]) == nil
    assert %{"kind" => "github"} = RemoteHost.of_checkout([{"origin", nil}, hub])
  end

  test "an IPv6 server's address has its brackets" do
    assert %{"baseUrl" => "https://[2001:db8::1]"} =
             RemoteHost.of_checkout([{"origin", "git@[2001:db8::1]:a/b.git"}])
  end

  test "a server on a port keeps it, and http stays http" do
    assert RemoteHost.of_checkout([{"origin", "http://localhost:8080/a/b.git"}]) ==
             %{
               "kind" => "unknown",
               "name" => "localhost:8080",
               "baseUrl" => "http://localhost:8080"
             }
  end

  test "a name with github in it is called GitHub and still trusted with nothing" do
    url = "https://github.attacker.example/a/b.git"

    assert %{"kind" => "github", "name" => "GitHub Self-Hosted"} =
             RemoteHost.of_checkout([{"origin", url}])

    assert %{kind: "unknown"} = PullRequests.parse_remote(url)
  end

  test "a server gh lists is GitHub whatever its name, and its neighbours are not", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "hosts.yml"), "ghe.example.com:\n    user: octo\n")

    assert PullRequests.host_kind("ghe.example.com") == "github"
    assert PullRequests.host_kind("evil.ghe.example.com") == "unknown"
    assert PullRequests.host_kind("ghe.example.com.evil.example") == "unknown"
  end

  test "glab is asked for every sign-in and never told the repository's host", %{tmp_dir: dir} do
    log = Path.join(dir, "glab.log")

    tool(dir, "glab", """
    echo "$@ GITLAB_HOST=$GITLAB_HOST" >> #{sh(log)}
    echo 'x gitlab.com: 401' >&2
    echo '✓ Logged in to Git.Example.com as octocat (config.yml)' >&2
    exit 1
    """)

    for {url, kind} <- [
          {"https://git.example.com/a/b.git", "gitlab"},
          {"ssh://git@git.example.com:2222/a/b.git", "gitlab"},
          {"https://git.example.com:8443/a/b.git", "unknown"},
          {"https://git.example.com.evil.example/a/b.git", "unknown"}
        ] do
      assert %{"kind" => ^kind} = RemoteHost.of_checkout([{"origin", url}]), url
    end

    # Asked once for all of them.
    assert File.read!(log) == "auth status GITLAB_HOST=\n"
  end

  test "an SSH alias is the host its configuration names", %{tmp_dir: dir} do
    tool(dir, "ssh", "echo 'hostname gitlab.com'")

    assert RemoteHost.of_checkout([{"origin", "git@work:a/b.git"}]) ==
             %{"kind" => "gitlab", "name" => "GitLab", "baseUrl" => "https://gitlab.com"}

    # Only SSH has aliases.
    assert %{"kind" => "unknown"} = RemoteHost.of_checkout([{"origin", "https://work/a/b.git"}])
  end

  test "an ask that outlasts its wait answers the next one" do
    test = self()

    read = fn ->
      send(test, {:asked, self()})

      receive do
        :answer -> "late"
      after
        5_000 -> "never"
      end
    end

    assert HeldAsk.ask("remote-host-test", "key", read, 0) == nil
    assert_receive {:asked, reader}
    monitor = Process.monitor(reader)
    # Still running, so not started again.
    assert HeldAsk.ask("remote-host-test", "key", fn -> flunk("asked twice") end, 1_000) == nil

    send(reader, :answer)
    assert_receive {:DOWN, ^monitor, _, _, :normal}
    assert HeldAsk.ask("remote-host-test", "key", fn -> flunk("not held") end, 0) == "late"
  end

  defp tool(dir, name, script) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> script)
    File.chmod!(path, 0o755)
    put_app(:"#{name}_command", path)
  end

  defp put_app(key, value) do
    previous = Application.get_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, key, previous),
        else: Application.delete_env(:hal_c2, key)
    end)
  end

  defp put_env(key, value) do
    previous = System.get_env(key)
    System.put_env(key, value)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)
  end
end
