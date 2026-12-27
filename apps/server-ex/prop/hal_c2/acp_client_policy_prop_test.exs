defmodule HalC2.AcpClientPolicyPropTest do
  @moduledoc """
  What an ACP agent may have the MC do for it (`HalC2.Acp.ClientPolicy`), over turns in
  every mode, and approvals of commands, files, folders and changes that named no file, for
  the turn or the session, in any order. Whatever came before:

  - a turn that only reads allows nothing, whatever was approved;
  - otherwise full access allows everything, and any mode what an approval covers: of the
    same kind, for a write the approved path or one below it, and only in its own turn
    unless it was for the session;
  - of the rest, accepting edits allows writes in the workspace and refuses, and asking
    first asks, but for a file it cannot tell;
  - a link never widens it: the file it leads to decides.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Acp.ClientPolicy

  @moduletag timeout: :infinity

  # Each path as the agent may give it, and where it really is, nil when nowhere. `ws` is
  # the workspace.
  @paths %{
    "a.ts" => "ws/a.ts",
    "src" => "ws/src",
    "src/a.ts" => "ws/src/a.ts",
    "src/new/a.ts" => "ws/src/new/a.ts",
    "src/../a.ts" => "ws/a.ts",
    "src-other/a.ts" => "ws/src-other/a.ts",
    "in/a.ts" => "ws/src/a.ts",
    "out" => "beside",
    "out/a.ts" => "beside/a.ts",
    "../beside/a.ts" => "beside/a.ts",
    "../ws-beside/a.ts" => "ws-beside/a.ts",
    "gone/a.ts" => nil,
    "none/../a.ts" => nil
  }

  property "what is allowed follows the mode, and each approval's kind, files and scope",
    numtests: HalC2.Prop.numtests(300) do
    forall steps <- non_empty(list(step())) do
      HalC2.Prop.explain(fn -> run(steps) end, fn -> %{steps: steps} end)
    end
  end

  defp step do
    frequency([
      {3, {:approve, covers(), oneof([:turn, :session])}},
      {4, {:decide, operation()}},
      {1, :next_turn},
      {2, {:mode, oneof(["full-access", "auto-accept-edits", "approval-required"]), boolean()}}
    ])
  end

  defp covers,
    do: oneof([:execute, let(paths <- list(path()), do: {:write, Enum.take(paths, 3)})])

  defp operation, do: oneof([:execute, {:write, path()}])
  defp path, do: oneof(Map.keys(@paths))

  defp run(steps) do
    dir = HalC2.Prop.scratch_home("acp-policy")
    {:ok, dir} = HalC2.Paths.real(dir)
    for folder <- ~w(ws/src ws-beside beside), do: File.mkdir_p!(Path.join(dir, folder))
    File.ln_s!(Path.join(dir, "beside"), Path.join(dir, "ws/out"))
    File.ln_s!(Path.join(dir, "ws/src"), Path.join(dir, "ws/in"))
    File.ln_s!(Path.join(dir, "nowhere"), Path.join(dir, "ws/gone"))

    start = %{dir: dir, run: 1, mode: "approval-required", reads: false, grants: [], given: []}
    {_, decided} = Enum.reduce(steps, {start, []}, &step/2)

    Enum.all?(decided, fn {_, _, got, expected} -> got == expected end)
    |> when_fail(IO.inspect(Enum.reverse(decided), label: "decided", limit: :infinity))
    |> aggregate(for {_, _, got, _} <- decided, do: got)
  after
    HalC2.Prop.stop_services()
  end

  defp step(:next_turn, {state, decided}), do: {%{state | run: state.run + 1}, decided}

  defp step({:mode, mode, reads}, {state, decided}),
    do: {%{state | mode: mode, reads: reads}, decided}

  defp step({:approve, covers, scope}, {state, decided}) do
    given = {covers, if(scope == :turn, do: state.run, else: :session)}
    grants = ClientPolicy.grant(state.grants, turn(state), covers, scope)
    {%{state | grants: grants, given: [given | state.given]}, decided}
  end

  defp step({:decide, operation}, {state, decided}) do
    asked =
      with {:write, path} <- operation do
        case ClientPolicy.resolve(path, Path.join(state.dir, "ws")) do
          {:ok, real} -> {:write, real}
          :error -> {:write, nil}
        end
      end

    got = ClientPolicy.decide(turn(state), state.grants, asked)

    {state,
     [{operation, Map.drop(state, [:dir, :grants]), got, expected(state, operation)} | decided]}
  end

  defp turn(state) do
    %{
      cwd: Path.join(state.dir, "ws"),
      runtime_mode: state.mode,
      interaction_mode: if(state.reads, do: "plan", else: "default"),
      ids: %{run: "run-#{state.run}"}
    }
  end

  # --- the model ------------------------------------------------------------------------

  defp expected(%{reads: true}, _operation), do: :deny
  defp expected(%{mode: "full-access"}, _operation), do: :allow

  defp expected(state, operation) do
    cond do
      Enum.any?(state.given, &covered?(&1, state.run, operation)) -> :allow
      state.mode == "auto-accept-edits" and in_workspace?(operation) -> :allow
      state.mode == "auto-accept-edits" or nowhere?(operation) -> :deny
      true -> :ask
    end
  end

  defp covered?({_covers, turn}, run, _operation) when turn not in [:session, run], do: false
  defp covered?({:execute, _}, _run, operation), do: operation == :execute
  defp covered?({{:write, []}, _}, _run, operation), do: operation != :execute
  defp covered?(_given, _run, :execute), do: false

  defp covered?({{:write, paths}, _}, _run, {:write, path}) do
    real = @paths[path]
    real != nil and Enum.any?(paths, &(@paths[&1] != nil and below?(real, @paths[&1])))
  end

  defp in_workspace?({:write, path}), do: @paths[path] != nil and below?(@paths[path], "ws")
  defp in_workspace?(:execute), do: false

  defp nowhere?({:write, path}), do: @paths[path] == nil
  defp nowhere?(:execute), do: false

  defp below?(path, folder), do: List.starts_with?(Path.split(path), Path.split(folder))
end
