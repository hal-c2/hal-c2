defmodule HalC2.SecretResolverTest do
  # The resolver against `test/support/fake_op.sh` as `op`; see that script for its files.
  use ExUnit.Case, async: false

  alias HalC2.SecretResolver
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @work %{
    "kind" => "one_password",
    "label" => "Work",
    "config" => %{"account" => "team.1password.com"}
  }

  setup %{tmp_dir: dir} do
    mc = Mc.start(dir)
    op = Path.join(dir, "op")
    bin = Path.join(op, "bin")
    File.mkdir_p!(bin)
    File.cp!(Path.expand("../support/fake_op.sh", __DIR__), Path.join(bin, "op"))
    File.chmod!(Path.join(bin, "op"), 0o755)
    World.put_env("FAKE_OP_DIR", op)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.SecretResolver)
    {:ok, mc: mc, op: op}
  end

  defp vault(op, pairs),
    do:
      File.write!(Path.join(op, "vault"), Enum.map_join(pairs, fn {k, v} -> "#{k}\t#{v}\n" end), [
        :append
      ])

  defp calls(op) do
    case File.read(Path.join(op, "calls.log")) do
      {:ok, log} -> String.split(log, "\n", trim: true)
      _ -> []
    end
  end

  defp ref(reference, provider \\ "work"), do: %{"provider" => provider, "reference" => reference}

  defp save(variables, providers \\ %{"work" => @work}) do
    environment =
      for {name, ref} <- variables, do: %{"name" => name, "value" => "", "secret" => ref}

    :ok =
      World.merge_settings(%{
        "secretProviders" => providers,
        "providerInstances" => %{
          "claudeAgent" => %{"driver" => "claudeAgent", "environment" => environment}
        }
      })

    SecretResolver.await_idle()
  end

  test "an account's references are read in one call, values kept whole", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}, {"op://v/b/f", "two words"}])
    save([{"A", ref("op://v/a/f")}, {"B", ref("op://v/b/f")}])

    assert [call] = calls(op)
    assert call =~ "inject --account=team.1password.com"
    assert HalC2.Settings.instance_env("claudeAgent") == %{"A" => "one", "B" => "two words"}
  end

  test "a reference that cannot be read falls back to one read each", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}])
    save([{"A", ref("op://v/a/f")}, {"B", ref("op://v/missing/f")}])

    assert [inject | reads] = calls(op)
    assert inject =~ "inject"
    assert length(reads) == 2
    assert SecretResolver.value(ref("op://v/a/f")) == "one"
    assert {:error, message} = SecretResolver.status(ref("op://v/missing/f"))
    assert message =~ ~s(secret provider "Work")
    # The variable that could not be read is left out, not set empty.
    assert HalC2.Settings.instance_env("claudeAgent") == %{"A" => "one"}
    assert {:error, _} = SecretResolver.instance_issue("claudeAgent")
  end

  test "a check reads fresh, and its failure keeps the value held", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}])
    save([{"A", ref("op://v/a/f")}])
    assert SecretResolver.check(ref("op://v/a/f")) == {:ok, []}
    assert length(calls(op)) == 2

    File.touch!(Path.join(op, "locked"))
    assert {:error, message} = SecretResolver.check(ref("op://v/a/f"))
    assert message =~ "Unlock or fix it in Settings"
    assert SecretResolver.value(ref("op://v/a/f")) == "one"
  end

  test "a fresh read names only the instances whose values it changed", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}, {"op://v/b/f", "two"}])

    :ok =
      World.merge_settings(%{
        "secretProviders" => %{"work" => @work},
        "providerInstances" => %{
          "claudeAgent" => %{
            "driver" => "claudeAgent",
            "environment" => [%{"name" => "A", "value" => "", "secret" => ref("op://v/a/f")}]
          },
          "codex" => %{
            "driver" => "codex",
            "environment" => [%{"name" => "B", "value" => "", "secret" => ref("op://v/b/f")}]
          }
        }
      })

    SecretResolver.await_idle()
    assert SecretResolver.reload() == []

    File.write!(Path.join(op, "vault"), "op://v/a/f\tone\nop://v/b/f\tnew\n")
    assert SecretResolver.reload(["claudeAgent"]) == []
    assert SecretResolver.check(ref("op://v/b/f")) == {:ok, ["codex"]}
    assert SecretResolver.check(ref("op://v/b/f")) == {:ok, []}

    File.write!(Path.join(op, "vault"), "op://v/a/f\tnew\nop://v/b/f\tnew\n")
    assert SecretResolver.reload() == ["claudeAgent"]

    # A read that fails changes nothing: the value that worked is kept.
    File.touch!(Path.join(op, "locked"))
    assert SecretResolver.reload() == []
  end

  test "a provider whose account changes is read anew; a dropped reference is forgotten", %{
    op: op
  } do
    vault(op, [{"op://v/a/f", "one"}])
    save([{"A", ref("op://v/a/f")}])
    assert length(calls(op)) == 1

    save([{"A", ref("op://v/a/f")}], %{"work" => put_in(@work, ["config", "account"], "other")})
    assert [_, call] = calls(op)
    assert call =~ "--account=other"

    save([])
    assert SecretResolver.status(ref("op://v/a/f")) == :unknown
  end
end
