defmodule HalC2.FakeAcpPromptMatchingTest do
  @moduledoc """
  The scripted fake ACP agent (`test/support/fake_acp_scripted.py`) plays its turn
  scripts by what the user asked, not by HAL-C2's injected instructions: an
  instructed prompt wraps the request in `<user_request>`, and only that text is
  matched. Otherwise a turn script whose match phrase the shipped instructions
  happen to contain (such as "in the background") hijacks every instructed
  prompt — the "Next" follow-up after an interrupted Grok turn played the
  background-shell script and answered nothing (main check run 49373550436).
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)

  test "turn scripts match the user request, not the injected instructions", %{tmp_dir: dir} do
    File.write!(
      Path.join(dir, "config.json"),
      JSON.encode!(%{
        "turns" => [
          %{"match" => "in the background", "steps" => [%{"text" => "BACKGROUND SCRIPT"}]}
        ]
      })
    )

    wrap = fn text ->
      "<hal_c2_orchestration_instructions>run it in the background</hal_c2_orchestration_instructions>\n\n<user_request>\n#{text}\n</user_request>"
    end

    input =
      Enum.map_join(
        [
          %{"id" => 1, "method" => "initialize", "params" => %{}},
          %{
            "id" => 2,
            "method" => "session/new",
            "params" => %{"cwd" => dir, "mcpServers" => []}
          },
          %{
            "id" => 3,
            "method" => "session/prompt",
            "params" => %{
              "sessionId" => "s",
              "prompt" => [%{"type" => "text", "text" => wrap.("Next")}]
            }
          },
          %{
            "id" => 4,
            "method" => "session/prompt",
            "params" => %{
              "sessionId" => "s",
              "prompt" => [%{"type" => "text", "text" => wrap.("Start it in the background")}]
            }
          }
        ],
        "\n",
        &JSON.encode!/1
      )

    # The script reads JSON-RPC lines until its stdin closes, then exits.
    feed = Path.join(dir, "feed.jsonl")
    File.write!(feed, input <> "\n")

    {out, 0} =
      System.cmd("sh", ["-c", "python3 -u \"$0\" < \"$1\"", @script, feed],
        env: [{"FAKE_DIR", dir}]
      )

    chunks =
      for line <- String.split(out, "\n", trim: true),
          %{"method" => "session/update", "params" => %{"update" => update}} <-
            [JSON.decode!(line)],
          update["sessionUpdate"] == "agent_message_chunk",
          do: update

    # Each chunk carries its prompt's message id: the greeting answers "Next",
    # the script answers the background request.
    assert [
             %{"messageId" => "msg-3", "content" => %{"text" => "Hello from the fake agent"}},
             %{"messageId" => "msg-4", "content" => %{"text" => "BACKGROUND SCRIPT"}}
           ] = chunks
  end

  # The configurable fake (`fake_acme_agent.py`, behind the registry providers) picks its
  # turn from the prompt's text the same way.
  test "the Acme fake plays the user request, not the injected instructions", %{tmp_dir: dir} do
    agent = Path.expand("../support/fake_acme_agent.py", __DIR__)

    wrap = fn text ->
      "<hal_c2_orchestration_instructions>open url boom</hal_c2_orchestration_instructions>\n\n<user_request>\n#{text}\n</user_request>"
    end

    input =
      Enum.map_join(
        [
          %{"id" => 1, "method" => "initialize", "params" => %{}},
          %{
            "id" => 2,
            "method" => "session/new",
            "params" => %{"cwd" => dir, "mcpServers" => []}
          },
          %{
            "id" => 3,
            "method" => "session/prompt",
            "params" => %{
              "sessionId" => "s",
              "prompt" => [%{"type" => "text", "text" => wrap.("Next")}]
            }
          },
          %{
            "id" => 4,
            "method" => "session/prompt",
            "params" => %{
              "sessionId" => "s",
              "prompt" => [%{"type" => "text", "text" => wrap.("open url real")}]
            }
          }
        ],
        "\n",
        &JSON.encode!/1
      )

    feed = Path.join(dir, "feed.jsonl")
    File.write!(feed, input <> "\n")

    {out, 0} =
      System.cmd(
        "sh",
        ["-c", "python3 -u \"$0\" --control \"$1\" --name acme < \"$2\"", agent, dir, feed]
      )

    urls =
      for line <- String.split(out, "\n", trim: true),
          %{"method" => "elicitation/create", "params" => %{"url" => url}} <-
            [JSON.decode!(line)],
          do: url

    # Only the user's own "open url real" asked for a sign-in, not the instructions' "open url boom".
    assert urls == ["https://acme.test/real"]
  end
end
