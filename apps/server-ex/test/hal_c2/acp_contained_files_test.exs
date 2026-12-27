defmodule HalC2.AcpContainedFilesTest do
  @moduledoc """
  HAL-C2 runs outside an agent's sandbox, as the user: a file it reads or writes for a
  sandboxed agent is a way out of the sandbox, by a path swapped for a link once it was
  checked. So a sandboxed ACP agent is refused, whatever path it names.
  """
  use ExUnit.Case, async: true

  alias HalC2.Acp.ThreadRuntime

  @moduletag :tmp_dir

  @read "fs/read_text_file"
  @write "fs/write_text_file"

  defp ask(agent, turn, method, params) do
    state = %{agent: agent, turn: turn, items: %{}}

    assert {:noreply, ^state} =
             ThreadRuntime.handle_info({:json_rpc, self(), {:request, 7, method, params}}, state)

    assert_received {:"$gen_cast", {:respond, 7, reply}}
    reply
  end

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "a.txt")
    File.write!(path, "inside\n")
    %{cwd: dir, path: path}
  end

  for {how, turn} <- [
        {"a project's sandbox", quote(do: %{contain: %{key: "os"}})},
        {"a review's sandbox",
         quote(do: %{contain: %{key: "os", review: true}, review_sandbox: true})},
        {"a sandbox elsewhere", quote(do: %{contain: nil, sandbox: true})}
      ],
      agent <- ["antigravity", "grok"] do
    test "#{agent} in #{how} neither reads nor writes files through HAL-C2", ctx do
      turn = Map.put(unquote(turn), :cwd, ctx.cwd)

      assert {:error, %{"code" => -32601, "message" => "fs/read_text_file is not supported"}} =
               ask(unquote(agent), turn, @read, %{"path" => ctx.path})

      new = Path.join(ctx.cwd, "new.txt")

      assert {:error, %{"code" => -32601, "message" => "fs/write_text_file is not supported"}} =
               ask(unquote(agent), turn, @write, %{"path" => new, "content" => "x"})

      refute File.exists?(new)
    end
  end

  test "an agent outside a sandbox still does", ctx do
    turn = %{cwd: ctx.cwd, contain: nil}
    assert {:ok, %{"content" => "inside\n"}} = ask("grok", turn, @read, %{"path" => ctx.path})

    assert {:ok, %{"content" => "inside\n"}} =
             ask("antigravity", turn, @read, %{"path" => ctx.path})

    new = Path.join(ctx.cwd, "new.txt")
    assert {:ok, _} = ask("antigravity", turn, @write, %{"path" => new, "content" => "x"})
    assert File.read!(new) == "x"
  end
end
