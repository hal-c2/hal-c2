defmodule HalC2.AcpContainedFilesPropTest do
  @moduledoc """
  Files an ACP agent asks HAL-C2 for (`HalC2.Acp.ThreadRuntime`), over turns in and out
  of each kind of sandbox and paths of every shape: in the checkout, through a link out
  of it, outside it, relative, missing, or no path at all.

  The promise: a sandboxed agent gets the same refusal for every path, so it learns
  nothing of what is there, and nothing is written; an agent outside a sandbox never
  reads or writes past the checkout. And a sandboxed review's agent is refused every
  request for input, a sign-in page among them, during its turn and after it.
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

  @asks_input ["elicitation/create", "session/elicitation", "_session/elicitation"]

  property "a sandboxed review's agent never has a sign-in page shown",
    numtests: HalC2.Prop.numtests(100) do
    forall {agent, turn, name, params} <-
             {agent(), oneof([nil, sandbox()]), oneof(@asks_input), elicitation()} do
      message = {:json_rpc, self(), {:request, 1, name, params}}
      state = %{agent: agent, turn: turn, review: true}
      {:noreply, ^state} = ThreadRuntime.handle_info(message, state)

      # The answer is there when the message is handled: no task went on to ask.
      receive do
        {:"$gen_cast", {:respond, 1, {:error, %{"code" => -32601}}}} -> true
      after
        0 -> false
      end
    end
  end

  defp elicitation do
    let {mode, url, id} <-
          {oneof(["url", "form", nil, 7]), oneof(["https://a.test/login", "file:///x", nil]),
           oneof(["e1", " ", nil])} do
      %{"mode" => mode, "url" => url, "elicitationId" => id, "message" => "Sign in"}
    end
  end

  defp run(asks) do
    answers(asks)
  after
    # The scratch home is the whole VM's until this puts the last one back.
    HalC2.Prop.stop_services()
  end

  defp answers(asks) do
    dir = HalC2.Prop.scratch_home("acp-contained")
    ws = Path.join(dir, "ws")
    File.mkdir_p!(ws)
    File.write!(Path.join(ws, "in.txt"), "inside")
    File.write!(Path.join(dir, "secret.txt"), "secret")
    File.ln_s!(dir, Path.join(ws, "out"))

    results =
      for {sandbox, agent, method, path} <- asks do
        {outside, inside} = {files(dir), files(ws)}
        reply = ask(agent, Map.put(sandbox, :cwd, ws), method, params(path, ws, dir))
        {sandbox, method, reply, {outside == files(dir), inside == files(ws)}}
      end

    Enum.all?(results, &kept?/1)
    |> when_fail(IO.inspect(results, label: "answers"))
    |> aggregate(for {sandbox, _, _, _} <- results, do: contained?(sandbox))
  end

  defp kept?({sandbox, method, reply, {outside_kept?, inside_kept?}}) do
    if contained?(sandbox),
      do:
        outside_kept? and inside_kept? and
          reply == {:error, %{"code" => -32601, "message" => "#{method} is not supported"}},
      else: outside_kept? and not match?({:ok, %{"content" => "secret"}}, reply)
  end

  defp contained?(sandbox),
    do: sandbox[:contain] != nil or sandbox[:sandbox] == true or sandbox[:review_sandbox] == true

  defp ask(agent, turn, method, params) do
    state = %{agent: agent, turn: turn, items: %{}}
    message = {:json_rpc, self(), {:request, 1, method, params}}
    {:noreply, ^state} = ThreadRuntime.handle_info(message, state)

    receive do
      {:"$gen_cast", {:respond, 1, reply}} -> reply
    after
      10_000 -> :unanswered
    end
  end

  # The files of `folder` and what they hold.
  defp files(folder) do
    for path <- Path.wildcard(Path.join(folder, "*")),
        File.regular?(path),
        do: {path, File.read!(path)}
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
