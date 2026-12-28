Code.require_file("../../../../plugins/opencode/mc/usage.ex", __DIR__)

defmodule HalC2.OpencodeUsageTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.Env
  alias HalC2.Test.OpencodeHistory
  alias HalC2Plugins.Opencode.Usage

  # The folder is named after the test, and a comma parts `OPENCODE_DATA_DIR`: no test
  # here has one in its name.
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # The default folder is the MC's own variable's, never this machine's OpenCode.
    default = Path.join(dir, "default")
    Env.put_system("OPENCODE_DATA_DIR", default)
    Env.put_system("XDG_DATA_HOME", Path.join(dir, "xdg"))
    %{default: default, now: System.system_time(:millisecond)}
  end

  # A reply as OpenCode keeps it in `message`.
  defp reply(at, opts \\ []) do
    %{
      "role" => opts[:role] || "assistant",
      "providerID" => opts[:provider] || "anthropic",
      "modelID" => opts[:model] || "orbit-1",
      "cost" => Keyword.get(opts, :cost, 0),
      "time" => %{"created" => at},
      "tokens" => %{
        "input" => 10,
        "output" => opts[:output] || 5,
        "reasoning" => 2,
        "cache" => %{"read" => 3, "write" => 4}
      }
    }
  end

  defp instance(variables),
    do: %{
      "driver" => "opencode",
      "environment" => for({name, value} <- variables, do: %{"name" => name, "value" => value})
    }

  defp settings(instances),
    do: %{
      "providerInstances" =>
        instances |> Enum.with_index() |> Map.new(fn {i, n} -> {"opencode-#{n}", i} end)
    }

  defp records(sources), do: Enum.flat_map(sources, & &1["records"])

  test "a reply is read with its tokens and session and time and cost", ctx do
    OpencodeHistory.write(ctx.default, [
      {"message", "a", nil, ctx.now, reply(ctx.now - 1000, cost: 0.25)},
      {"message", "b", nil, ctx.now, reply(ctx.now, role: "user")},
      {"message", "c", nil, ctx.now, "not json"},
      # Older than any window the usage page asks for.
      {"message", "d", nil, ctx.now - 91 * 86_400_000, reply(ctx.now - 91 * 86_400_000)}
    ])

    assert [%{"label" => "OpenCode", "records" => [record]} = source] = Usage.sources(%{})
    assert source["id"] == HalC2.Paths.canonical(ctx.default)
    refute source["error"]

    assert record == %{
             "at" =>
               (ctx.now - 1000)
               |> DateTime.from_unix!(:millisecond)
               |> DateTime.to_iso8601(),
             "session" => "ses_1",
             "model" => "orbit-1",
             "rateModel" => nil,
             "costUsd" => 0.25,
             "inputTokens" => 10,
             "cachedInputTokens" => 3,
             "cacheCreationTokens" => 4,
             "outputTokens" => 7,
             "reasoningTokens" => 2
           }
  end

  test "OpenCode Go names its own rates and only a free model's zero is a cost", ctx do
    OpencodeHistory.write(ctx.default, [
      {"message", "a", nil, 1 + ctx.now, reply(1, provider: "opencode-go", model: "glm-5.3")},
      {"message", "b", nil, 2 + ctx.now, reply(2, provider: "opencode-go", model: "z/glm-5.3")},
      {"message", "c", nil, 3 + ctx.now, reply(3, provider: "opencode", model: "kimi-free")},
      {"message", "d", nil, 4 + ctx.now, reply(4, provider: "zai", model: "glm-5.3")},
      {"message", "e", nil, 5 + ctx.now, reply(5, provider: "zai", model: "glm-free")}
    ])

    assert for(r <- records(Usage.sources(%{})), do: {r["model"], r["rateModel"], r["costUsd"]}) ==
             [
               {"glm-5.3", "opencode_go/glm-5.3", nil},
               {"z/glm-5.3", nil, nil},
               {"kimi-free", nil, 0},
               {"glm-5.3", nil, nil},
               {"glm-free", nil, nil}
             ]
  end

  test "OpenCode 2's replies and compactions count but no other messages", ctx do
    spent = fn output ->
      %{
        "model" => %{"id" => "orbit-1", "providerID" => "anthropic"},
        "cost" => 0.1,
        "tokens" => %{"input" => 1, "output" => output, "cache" => %{"read" => 0, "write" => 0}}
      }
    end

    OpencodeHistory.write(ctx.default, [
      {"session_message", "a", "assistant", ctx.now, spent.(5)},
      {"session_message", "b", "compaction", ctx.now, spent.(7)},
      # One that failed before it asked a model.
      {"session_message", "c", "compaction", ctx.now, %{"status" => "failed"}},
      {"session_message", "d", "user", ctx.now, spent.(11)}
    ])

    assert Usage.sources(%{}) |> records() |> Enum.map(& &1["outputTokens"]) == [5, 7]
  end

  test "a copied reply counts once in one database or across folders", ctx do
    other = Path.join(ctx.tmp_dir, "other")
    first = {"message", "a", nil, ctx.now, reply(ctx.now)}
    fork = {"message", "fork", nil, ctx.now + 9, reply(ctx.now)}
    OpencodeHistory.write(ctx.default, [first, fork])
    # The same id in a release channel's database, and in another folder.
    OpencodeHistory.write(ctx.default, [first], "opencode-beta.db")

    OpencodeHistory.write(other, [
      first,
      {"message", "b", nil, ctx.now, reply(ctx.now, output: 9)}
    ])

    assert [one, two] = Usage.sources(settings([instance([{"OPENCODE_DATA_DIR", other}])]))
    assert [%{"outputTokens" => 7}] = one["records"]
    assert [%{"outputTokens" => 11}] = two["records"]
  end

  test "each instance's folder is a source once however it is named", ctx do
    row = fn id, output -> {"message", id, nil, ctx.now, reply(ctx.now, output: output)} end
    work = Path.join([ctx.tmp_dir, "work", "opencode"])
    OpencodeHistory.write(work, [row.("w", 1)])
    OpencodeHistory.write(ctx.default, [row.("d", 2)])
    link = Path.join(ctx.tmp_dir, "link")
    File.ln_s!(work, link)

    sources =
      Usage.sources(
        settings([
          instance([{"XDG_DATA_HOME", Path.dirname(work)}]),
          instance([{"OPENCODE_DATA_DIR", "#{link}, #{ctx.default}/"}]),
          # A relative XDG folder is none, as the specification says.
          instance([{"XDG_DATA_HOME", "work"}]),
          instance([]),
          %{"driver" => "codex", "environment" => []}
        ])
      )

    assert sources |> records() |> Enum.map(& &1["outputTokens"]) |> Enum.sort() == [3, 4]
    assert length(sources) == 2
  end

  test "a database that cannot be read is named while the others still count", ctx do
    OpencodeHistory.write(ctx.default, [{"message", "a", nil, ctx.now, reply(ctx.now)}])
    File.write!(Path.join(ctx.default, "opencode-beta.db"), String.duplicate("not sqlite ", 200))
    File.write!(Path.join(ctx.default, "opencode.db.bak"), "not one of OpenCode's")

    assert [%{"records" => [_], "error" => error}] = Usage.sources(%{})
    assert error == "opencode-beta.db could not be read; usage is incomplete."
  end

  test "no history is no source", ctx do
    assert Usage.sources(%{}) == []
    File.mkdir_p!(ctx.default)
    assert Usage.sources(%{}) == []
  end
end
