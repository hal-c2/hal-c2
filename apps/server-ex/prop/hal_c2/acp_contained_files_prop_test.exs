defmodule HalC2.AcpContainedFilesPropTest do
  @moduledoc """
  Files an ACP agent asks HAL-C2 for (`HalC2.Acp.ThreadRuntime`), over turns in and out
  of each kind of sandbox and paths of every shape: in the checkout, through a link out
  of it, outside it, relative, missing, or no path at all.

  The promise: a sandboxed agent gets the same refusal for every path, so it learns
  nothing of what is there, and nothing is written; an agent outside a sandbox never
  reads or writes past the checkout.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Acp.ThreadRuntime

  @moduletag timeout: :infinity

  property "a sandboxed agent is refused every file, and no agent leaves the checkout",
    numtests: HalC2.Prop.numtests(100) do
    forall asks <- non_empty(list({sandbox(), agent(), method(), path()})) do
      HalC2.Prop.explain(fn -> run(asks) end, fn -> %{asks: asks} end)
    end
  end

  defp run(asks) do
    dir = HalC2.Prop.scratch_home("acp-contained")
    ws = Path.join(dir, "ws")
    File.mkdir_p!(ws)
    File.write!(Path.join(ws, "in.txt"), "inside")
    File.write!(Path.join(dir, "secret.txt"), "secret")
    File.ln_s!(dir, Path.join(ws, "out"))

    results =
      for {sandbox, agent, method, path} <- asks do
        before = tree(dir)
        reply = ask(agent, Map.put(sandbox, :cwd, ws), method, params(path, ws, dir))
        {sandbox, method, reply, before == tree(dir)}
      end

    Enum.all?(results, &kept?/1)
    |> when_fail(IO.inspect(results, label: "answers"))
    |> aggregate(for {sandbox, _, _, _} <- results, do: contained?(sandbox))
  end

  defp kept?({sandbox, method, reply, unchanged}) do
    if contained?(sandbox),
      do:
        unchanged and
          reply == {:error, %{"code" => -32601, "message" => "#{method} is not supported"}},
      else: not match?({:ok, %{"content" => "secret"}}, reply)
  end

  defp contained?(sandbox),
    do: sandbox[:contain] != nil or sandbox[:sandbox] == true or sandbox[:review_sandbox] == true

  defp ask(agent, turn, method, params) do
    state = %{agent: agent, turn: turn}
    message = {:json_rpc, self(), {:request, 1, method, params}}
    {:noreply, ^state} = ThreadRuntime.handle_info(message, state)

    receive do
      {:"$gen_cast", {:respond, 1, reply}} -> reply
    end
  end

  # What is outside the checkout, and inside it.
  defp tree(dir) do
    for folder <- [dir, Path.join(dir, "ws")],
        path <- Path.wildcard(Path.join(folder, "*")),
        File.regular?(path) do
      {path, File.read!(path)}
    end
  end

  defp params(:none, _ws, _dir), do: %{}
  defp params(:inside, ws, _dir), do: at(Path.join(ws, "in.txt"))
  defp params(:link, ws, _dir), do: at(Path.join(ws, "out/secret.txt"))
  defp params(:new, ws, _dir), do: at(Path.join(ws, "new.txt"))
  defp params(:outside, _ws, dir), do: at(Path.join(dir, "secret.txt"))
  defp params(:dots, ws, _dir), do: at(Path.join(ws, "../secret.txt"))
  defp params(:relative, _ws, _dir), do: at("in.txt")

  defp at(path), do: %{"path" => path, "content" => "written"}

  defp sandbox do
    oneof([
      %{contain: nil},
      %{contain: %{key: "os"}},
      %{contain: %{key: "os", review: true}, review_sandbox: true},
      %{contain: nil, sandbox: true}
    ])
  end

  defp agent, do: oneof(["antigravity", "grok", "opencode", "cursor"])
  defp method, do: oneof(["fs/read_text_file", "fs/write_text_file"])
  defp path, do: oneof([:none, :inside, :link, :new, :outside, :dots, :relative])
end
