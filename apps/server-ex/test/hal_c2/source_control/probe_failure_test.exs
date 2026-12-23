defmodule HalC2.SourceControl.ProbeFailureTest do
  @moduledoc "A check that failed or ran out of time is never read as signed out."
  use ExUnit.Case, async: false

  alias HalC2.SourceControl
  alias HalC2.SourceControl.Probe

  @moduletag :tmp_dir
  @tools ~w(git jj gh glab az fj tea)

  setup %{tmp_dir: dir} do
    on_exit(fn ->
      for exe <- @tools, do: Application.delete_env(:hal_c2, :"#{exe}_command")
      Application.delete_env(:hal_c2, :source_control_probe_timeout)
      Application.delete_env(:hal_c2, :fj_keys_paths)
    end)

    for exe <- @tools,
        do: Application.put_env(:hal_c2, :"#{exe}_command", Path.join(dir, "no-#{exe}"))

    Application.put_env(:hal_c2, :fj_keys_paths, [Path.join(dir, "no-keys.json")])
    :ok
  end

  # A fake `exe` that reports a version and answers `cases` (a shell `case` body).
  defp tool(dir, exe, cases) do
    path = Path.join(dir, exe)

    File.write!(path, """
    #!/bin/sh
    case "$*" in
      --version|version) echo '#{exe} 1.0' ;;
      #{cases}
    esac
    """)

    File.chmod!(path, 0o755)
    Application.put_env(:hal_c2, :"#{exe}_command", path)
  end

  defp auth(label) do
    {:ok, %{"sourceControlProviders" => providers}} = SourceControl.discover()
    Enum.find(providers, &(&1["label"] == label))["auth"]["status"]
  end

  test "a sign-in check that hangs is unknown", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :source_control_probe_timeout, 2_000)
    tool(dir, "gh", "*) exec sleep 60 ;;")
    assert auth("GitHub") == "unknown"
  end

  test "gh reporting a host it could not ask is unknown", %{tmp_dir: dir} do
    reply = ~s({"hosts":{"github.com":[{"state":"timeout","login":"octocat"}]}})
    tool(dir, "gh", "*) echo '#{reply}' ;;")
    assert auth("GitHub") == "unknown"
  end

  test "a gh answer that cannot be read is unknown, and the other tools are still listed", %{
    tmp_dir: dir
  } do
    tool(dir, "az", "*) echo 'ada@example.com' ;;")

    for reply <- [
          ~s({"hosts":["github.com"]}),
          ~s({"hosts":{"github.com":["octocat"]}}),
          "hosts:"
        ] do
      tool(dir, "gh", "*) echo '#{reply}' ;;")
      assert {reply, auth("GitHub")} == {reply, "unknown"}
      assert auth("Azure DevOps") == "authenticated"
    end
  end

  test "a gh that names no host is signed out", %{tmp_dir: dir} do
    tool(dir, "gh", ~S|*) echo '{"hosts":{}}' ;;|)
    assert auth("GitHub") == "unauthenticated"
  end

  test "a check that fails without saying signed out is unknown", %{tmp_dir: dir} do
    tool(dir, "gh", "*) echo 'unknown flag: --json' >&2; exit 1 ;;")
    tool(dir, "az", "*) echo 'ERROR: dial tcp: no such host' >&2; exit 1 ;;")
    assert auth("GitHub") == "unknown"
    assert auth("Azure DevOps") == "unknown"
  end

  test "a tool that says it is signed out is read so", %{tmp_dir: dir} do
    tool(dir, "az", ~s|*) echo "ERROR: Please run 'az login' to setup account." >&2; exit 1 ;;|)
    assert auth("Azure DevOps") == "unauthenticated"
  end

  test "an older glab that rejects --all keeps its first answer", %{tmp_dir: dir} do
    tool(dir, "glab", """
    "auth status") echo 'x gitlab.com: not logged in' >&2; exit 1 ;;
      *) echo 'Unknown flag: --all' >&2; exit 2 ;;
    """)

    assert auth("GitLab") == "unauthenticated"
  end

  test "a tea that cannot list its logins is unknown", %{tmp_dir: dir} do
    tool(dir, "tea", "*) echo 'config.yml: parse error' >&2; exit 1 ;;")
    assert auth("Forgejo / Gitea") == "unknown"
  end

  test "what a tool said is its last two lines, cleaned and bounded" do
    said =
      Probe.said([
        "first\n\e[31mhttps://ada:hunter2@host.example/x\e[0m\nbad token ghp_abc123 gho_def456\n"
      ])

    assert said == "https://[REDACTED]@host.example/x bad token [redacted] [redacted]"
    assert String.length(Probe.said([String.duplicate("x", 1000)])) == 241
    assert Probe.said(["", "  \n"]) == nil
  end
end
