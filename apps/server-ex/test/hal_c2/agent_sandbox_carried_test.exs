defmodule HalC2.AgentSandbox.CarriedTest do
  use ExUnit.Case, async: true

  alias HalC2.AgentSandbox.Carried

  test "a variable travels under a name nothing reads, and gets its own back" do
    env = [{"PATH", "/shop/bin"}, {"LD_LIBRARY_PATH", "/shop/lib"}]
    hidden = Carried.hide(env)

    assert Enum.all?(hidden, fn {name, _} -> String.starts_with?(name, "HAL_C2_CARRIED_") end)
    assert Carried.reveal([{"A", "1"}, {"PATH", "/usr/bin"} | hidden]) == [{"A", "1"} | env]
  end

  test "one a shell would end over, or could not name, is left out" do
    assert Carried.hide([{"PPID", "1"}, {"IFS", "x"}, {"a;b", "1"}, {"A\n", "1"}, {"é", "1"}]) ==
             []
  end

  test "what the launch sets wins, save for PATH and a temp folder the agent can write" do
    env =
      [{"A", "launch"}, {"PATH", "/usr/bin"}, {"TMPDIR", "/thread"}, {"TMP", "/thread"}] ++
        Carried.hide([
          {"A", "project"},
          {"PATH", "/shop/bin"},
          {"TMPDIR", "/shop/tmp"},
          {"TMP", "/elsewhere"},
          {"B", "project"}
        ])

    assert env |> Carried.settle(&(&1 == "/shop/tmp")) |> Carried.reveal() |> Enum.sort() == [
             {"A", "launch"},
             {"B", "project"},
             {"PATH", "/shop/bin"},
             {"TMP", "/thread"},
             {"TMPDIR", "/shop/tmp"}
           ]
  end

  test "the shell gives each value back whole and starts the program with it" do
    value = "a 'b' \"c\" $HOME `id`\n\\ é"
    env = Carried.hide([{"SOME_URL", value}, {"EMPTY", ""}])

    [shell | args] =
      Carried.revealing(
        ["/bin/sh", "-c", ~S(printf '%s|%s|%s' "$SOME_URL" "${EMPTY-unset}" "$1"), "sh", "x y"],
        env
      )

    assert System.cmd(shell, args, env: env) == {"#{value}||x y", 0}
    refute Enum.any?(args, &String.contains?(&1, "`id`"))
  end

  test "a launch that carries nothing runs as it is" do
    assert Carried.revealing(["codex", "app-server"], [{"A", "1"}]) == ["codex", "app-server"]
  end
end
