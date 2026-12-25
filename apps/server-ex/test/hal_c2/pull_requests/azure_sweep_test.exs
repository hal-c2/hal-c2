defmodule HalC2.PullRequests.AzureSweepTest do
  @moduledoc """
  The Azure DevOps pull requests of one sweep (`HalC2.PullRequests.summaries/2`), read
  with a fake `az` that answers a pull request once the test lets it.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    put_app_env(:home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    root = Path.join(dir, "web")
    File.mkdir_p!(root)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: root)

    {_, 0} =
      System.cmd("git", ~w(remote add origin https://dev.azure.com/acme/shop/_git/web), cd: root)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "web",
        "workspaceRoot" => root
      })

    # The project's row, which a sweep finds its checkout by, is written behind the command.
    HalC2.Streams.flush_shell("p1")

    az = Path.join(dir, "az")

    File.write!(az, """
    #!/bin/sh
    case "$*" in *policy*) echo '[]'; exit 0;; esac
    while [ $# -gt 0 ]; do [ "$1" = --id ] && id=$2; shift; done
    : > '#{dir}'/asked-$id
    while [ ! -e '#{dir}'/go-$id ]; do sleep 0.02; done
    [ $id = 9 ] && { echo '"not a pull request"'; exit 0; }
    cat <<JSON
    {"pullRequestId": $id, "title": "Add tax", "status": "completed",
     "sourceRefName": "refs/heads/tax-$id", "targetRefName": "refs/heads/main",
     "creationDate": "2026-11-30T10:00:00Z", "closedDate": "2026-12-01T10:00:00Z",
     "repository": {"id": "r1", "name": "web",
       "webUrl": "https://dev.azure.com/acme/shop/_git/web",
       "project": {"id": "p1", "name": "shop"}}}
    JSON
    """)

    File.chmod!(az, 0o755)
    put_app_env(:az_command, az)
    :ok
  end

  # hal-c2#3226: they were read one after another, so one slow answer held up the rest.
  test "four are read at once, and a slow one holds up no other", %{tmp_dir: dir} do
    refs = for n <- [1, 2, 3, 4, 5, 9], do: ref(n)
    sweep = Task.async(fn -> HalC2.PullRequests.summaries(refs) end)

    for n <- 1..4, do: await_file(dir, "asked-#{n}")
    refute File.exists?(Path.join(dir, "asked-5"))

    # The first is still unanswered while the others are, and what waited is asked.
    for n <- 2..4, do: go(dir, n)
    for n <- [5, 9], do: await_file(dir, "asked-#{n}")
    for n <- [5, 9, 1], do: go(dir, n)

    found = Task.await(sweep, 30_000)

    for n <- 1..5 do
      branch = "tax-#{n}"
      assert %{"state" => "merged", "headBranch" => ^branch} = found[ref(n)]
    end

    assert {:error, _} = found[ref(9)]
  end

  defp ref(n),
    do: %{
      "host" => "dev.azure.com",
      "repository" => "acme/shop/_git/web",
      "number" => n,
      "projectId" => "p1"
    }

  defp go(dir, n), do: File.write!(Path.join(dir, "go-#{n}"), "")

  defp await_file(dir, name, tries \\ 1_000) do
    cond do
      File.exists?(Path.join(dir, name)) -> :ok
      tries == 0 -> flunk("#{name} never appeared")
      true -> Process.sleep(10) && await_file(dir, name, tries - 1)
    end
  end

  defp put_app_env(key, value) do
    prior = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case prior do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end
end
