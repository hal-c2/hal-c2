Code.require_file("../../../../plugins/cliproxyapi/mc/models.ex", __DIR__)

defmodule HalC2.CliProxyApiModelsTest do
  @moduledoc """
  How the CLIProxyAPI plugin reads the ids its proxy serves
  (`HalC2Plugins.CliProxyApi.Models`, in `plugins/cliproxyapi/mc`), in the spellings
  proxies really serve. The rest runs through `features/plugins/cliproxyapi.feature`.
  """
  use ExUnit.Case, async: true

  alias HalC2Plugins.CliProxyApi.Models

  defp rows(name, ids) do
    for %{"slug" => slug, "name" => name, "isLegacy" => legacy?} <-
          Models.served(name, ids)["models"],
        do: {slug, name, legacy?}
  end

  test "Claude models are named, newest first in each family, the older ones legacy" do
    assert rows("claude", [
             "claude-3-5-haiku-20241022",
             "claude-sonnet-4-5-20250929",
             "claude-opus-5-5-high",
             "claude-opus-5-5",
             "claude-haiku-5-5",
             "gemini-3.1-pro",
             "claude-opus-5-6",
             "claude-sonnet-5",
             "claude-3-opus-20240229",
             "gpt-6.3-astra"
           ]) == [
             {"claude-opus-5-6", "Claude Opus 5.6", false},
             {"claude-opus-5-5", "Claude Opus 5.5", true},
             {"claude-opus-5-5-high", "Claude Opus 5.5 (High)", true},
             {"claude-3-opus-20240229", "Claude Opus 3", true},
             {"claude-sonnet-5", "Claude Sonnet 5", false},
             {"claude-sonnet-4-5-20250929", "Claude Sonnet 4.5", true},
             {"claude-haiku-5-5", "Claude Haiku 5.5", false},
             {"claude-3-5-haiku-20241022", "Claude Haiku 3.5", true}
           ]
  end

  test "a model served under several spellings is listed once, by Anthropic's" do
    assert rows("claude", ["claude-opus-4.6", "claude-opus-4-6-20260205", "claude-opus-4-6"]) ==
             [{"claude-opus-4-6", "Claude Opus 4.6", false}]

    # With no undated id, the latest one.
    assert rows("claude", ["claude-3-5-sonnet-20240620", "claude-3-5-sonnet-20241022"]) ==
             [{"claude-3-5-sonnet-20241022", "Claude Sonnet 3.5", false}]
  end

  test "Claude's aliases run the newest plain version of each family" do
    # 5.10 is newer than 5.9, and a variant is never what an alias stands for.
    ids = ["claude-opus-5-9", "claude-opus-5-10", "claude-opus-6-high", "claude-haiku-5-5"]

    assert Models.served("claude", ids)["env"] == %{
             "ANTHROPIC_DEFAULT_OPUS_MODEL" => "claude-opus-5-10",
             "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME" => "Opus 5.10",
             "ANTHROPIC_DEFAULT_HAIKU_MODEL" => "claude-haiku-5-5",
             "ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME" => "Haiku 5.5"
           }
  end

  test "Codex gets the OpenAI models it can answer with, and no variables" do
    ids = ["gpt-6", "gpt-7", "gpt-6.3-astra", "gpt-image-2", "o3", "codex-auto-review"]

    assert %{"env" => env} = Models.served("codex", ["claude-opus-5-6" | ids])
    assert env == %{}

    assert Enum.sort(rows("codex", ["claude-opus-5-6" | ids])) == [
             {"gpt-6", "GPT-6", true},
             {"gpt-6.3-astra", "GPT-6.3-Astra", false},
             {"gpt-7", "GPT-7", false},
             {"o3", "o3", false}
           ]
  end

  test "an id of no known shape is listed by its own name" do
    assert rows("claude", ["claude-next"]) == [{"claude-next", "claude-next", false}]
    assert Models.served("claude", ["claude-next"])["env"] == %{}
    assert Models.served("claude", []) == %{"models" => [], "env" => %{}}
  end
end
