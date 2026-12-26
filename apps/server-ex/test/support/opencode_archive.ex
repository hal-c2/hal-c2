defmodule HalC2.Test.OpenCodeArchive do
  @moduledoc """
  A thread another machine ("laptop") ran on OpenCode, as the archive
  `HalC2.ThreadArchive.import_archive/2` takes, and an OpenCode here to give its session to.
  """

  alias HalC2.ThreadArchive

  @there "/home/a/code/shop"

  @doc """
  The archive of the thread `id` of `root`'s repository, with the session its OpenCode
  `version` wrote. With `worktree: true` it worked in a worktree, on the branch
  `feature-<id>`, a commit ahead of `root`; the branch is made in a clone in `dir`.
  """
  def build(dir, root, id, version, opts \\ []) do
    worktree? = Keyword.get(opts, :worktree, false)
    cwd = if worktree?, do: "#{@there}-#{id}", else: @there
    session = "ses_#{Base.encode16(:crypto.hash(:md5, id), case: :lower)}"
    thread = %{"id" => id, "title" => "Cart", "projectId" => "shop-laptop"}
    thread = if worktree?, do: Map.put(thread, "worktreePath", cwd), else: thread
    provider = %{"id" => "pt-#{id}", "appThreadId" => id, "driver" => "opencode"}

    %{
      "format" => "hal-c2-thread-export",
      "version" => 2,
      "thread" =>
        Map.merge(thread, %{
          "projectRoot" => @there,
          "repository" => ThreadArchive.repository(root),
          "machine" => "laptop"
        }),
      "updatedAt" => System.os_time(:millisecond),
      "entities" => [["thread", id, thread], ["provider-thread", provider["id"], provider]],
      "attachments" => [],
      "terminalLogs" => [],
      "checkpoints" => nil,
      "worktree" => if(worktree?, do: worktree(dir, root, id, cwd)),
      "session" => %{
        "driver" => "opencode",
        "instanceId" => "opencode",
        "providerThreadId" => provider["id"],
        "nativeId" => session,
        "cwd" => cwd,
        "realCwd" => cwd,
        "files" => [file("opencode-session.json", JSON.encode!(export(version, session, cwd)))]
      }
    }
  end

  @doc "The command of an OpenCode `version` here, which keeps its sessions in `store`."
  def agent(store, version, python \\ "python3") do
    fake = Path.expand("fake_acp.py", __DIR__)
    ["env", "FAKE_ACP_SESSIONS=#{store}", "FAKE_ACP_VERSION=#{version}", python, fake]
  end

  defp export("1." <> _, id, cwd) do
    %{
      "info" => %{"id" => id, "slug" => "calm-otter", "directory" => cwd},
      "messages" => [
        %{
          "info" => %{"id" => "msg_1", "role" => "user", "sessionID" => id},
          "parts" => [%{"type" => "text", "text" => "first"}]
        }
      ]
    }
  end

  defp export("2." <> _, id, cwd) do
    %{
      "info" => %{"id" => id, "location" => %{"directory" => cwd}},
      "messages" => [%{"id" => "msg_1", "type" => "user", "text" => "first"}]
    }
  end

  defp worktree(dir, root, id, cwd) do
    clone = Path.join(dir, "laptop-#{id}")
    bundle = clone <> ".bundle"
    branch = "feature-#{id}"
    git!(dir, ["clone", "-q", root, clone])
    git!(clone, ["checkout", "-q", "-b", branch])
    git!(clone, ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m feature))
    git!(clone, ["bundle", "create", "-q", bundle, "refs/heads/#{branch}"])
    carried = file("worktree.bundle", File.read!(bundle))
    %{"branch" => branch, "path" => cwd, "bundle" => carried}
  end

  defp file(name, data) do
    %{
      "fileName" => name,
      "sha256" => :crypto.hash(:sha256, data) |> Base.encode16(case: :lower),
      "dataBase64" => Base.encode64(data)
    }
  end

  defp git!(cwd, args) do
    env = for name <- HalC2.Subprocess.Env.repository_vars(), do: {name, nil}
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"} | env]
    {_, 0} = System.cmd("git", args, cd: cwd, env: env, stderr_to_stdout: true)
  end
end
