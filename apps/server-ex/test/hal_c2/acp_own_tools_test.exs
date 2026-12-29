defmodule HalC2.Acp.OwnToolsTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.OwnTools

  @tools ~w(delegate_task preview_open hal_c2_thread_read)

  defp named(call) do
    with {name, _input} <- OwnTools.named(call, &(&1 in @tools)), do: name
  end

  test "a title that names HAL-C2's server and one of its tools" do
    for title <- [
          "mcp__hal-c2__delegate_task",
          "mcp__hal_c2__delegate_task",
          "hal-c2_delegate_task",
          "hal-c2-delegate_task",
          "hal-c2.delegate_task",
          "hal-c2: delegate_task",
          "@hal-c2/delegate_task",
          "delegate_task (hal-c2 MCP Server)",
          ~s|delegate_task (hal-c2 MCP Server): {"title":"x"}|,
          "delegate_task_hal-c2",
          " HAL-C2.delegate_task "
        ],
        do: assert({title, named(%{"title" => title})} == {title, "hal-c2.delegate_task"})

    # Its own name says whose it is.
    assert named(%{"title" => "hal_c2_thread_read"}) == "hal-c2.hal_c2_thread_read"
    assert named(%{"title" => "mcp__hal-c2__hal_c2_thread_read"}) == "hal-c2.hal_c2_thread_read"
  end

  test "an agent's own tool, another server's and a made-up one are not HAL-C2's" do
    for title <- [
          "delegate_task",
          "preview_open",
          "mcp__linear__delegate_task",
          "mcp__hal-c2-docs__delegate_task",
          "mcp__my-hal-c2__delegate_task",
          "delegate_task (linear MCP Server)",
          "hal-c2.make_tea",
          "hal_c2_make_tea",
          "Read hal-c2.delegate_task",
          "hal-c2",
          "",
          nil,
          7
        ],
        do: assert({title, named(%{"title" => title})} == {title, nil})
  end

  # Upstream #29141: Hermes names a client's server `editor_<name>_<8 hex digits>`.
  test "Hermes' own name for HAL-C2's server" do
    for title <-
          ~w(mcp__editor_hal_c2_f6129534__delegate_task editor_hal_c2_f6129534.delegate_task),
        do: assert(named(%{"title" => title}) == "hal-c2.delegate_task")

    for title <- ~w(mcp__editor_github_f6129534__delegate_task
                    mcp__editor_not_hal_c2_f6129534__delegate_task
                    mcp__editor_hal_c2_docs__delegate_task
                    mcp__editor_hal_c2_f6129534__make_tea),
        do: assert({title, named(%{"title" => title})} == {title, nil})
  end

  test "the server and tool an agent names beside the title" do
    calls = [
      %{"title" => "delegate_task", "_meta" => %{"serverId" => "hal-c2"}},
      %{"title" => "Work", "_meta" => %{"serverId" => "hal-c2", "toolName" => "delegate_task"}},
      %{
        "title" => "Work",
        "_meta" => %{
          "goose" => %{
            "toolCall" => %{"extensionName" => "hal-c2", "toolName" => "delegate_task"}
          }
        }
      },
      %{
        "title" => "Work",
        "_meta" => %{"claudeCode" => %{"toolName" => "mcp__hal-c2__delegate_task"}}
      },
      %{
        "title" => "Work",
        "_meta" => %{"is_mcp_tool_call" => true},
        "rawInput" => %{"server" => "hal-c2", "tool" => "delegate_task"}
      }
    ]

    for call <- calls, do: assert(named(call) == "hal-c2.delegate_task")
  end

  test "a call that names another server beside its title is that server's" do
    title = "mcp__hal-c2__delegate_task"
    refute named(%{"title" => title, "_meta" => %{"serverId" => "linear"}})

    refute named(%{
             "title" => title,
             "_meta" => %{"is_mcp_tool_call" => true},
             "rawInput" => %{"server" => "linear", "tool" => "delegate_task"}
           })

    # The same input without the mark is only what the tool was given.
    assert named(%{"title" => title, "rawInput" => %{"server" => "linear"}})
  end

  test "malformed fields are no name" do
    for meta <- [nil, "hal-c2", [], %{"goose" => 1, "claudeCode" => [], "toolName" => %{}}],
        do: refute(named(%{"title" => "delegate_task", "_meta" => meta, "rawInput" => 3}))
  end

  test "the tool's input is what the agent wrapped" do
    call = %{"title" => "hal-c2.delegate_task"}
    input = %{"title" => "Look"}
    of = fn raw -> OwnTools.named(Map.put(call, "rawInput", raw), &(&1 in @tools)) end

    assert of.(%{"arguments" => input}) == {"hal-c2.delegate_task", input}
    assert of.(input) == {"hal-c2.delegate_task", input}
    assert of.("text") == {"hal-c2.delegate_task", nil}
  end
end
