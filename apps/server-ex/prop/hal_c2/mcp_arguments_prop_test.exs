defmodule HalC2.McpArgumentsPropTest do
  @moduledoc """
  The law of every advertised tool's arguments: a call with any of the arguments the tool
  names passes, and one with any other is refused by name before it does anything.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Mcp.{Schema, Tools}

  property "a call takes the arguments its tool names and no other",
    numtests: HalC2.Prop.numtests(500) do
    forall {tool, known, unknown} <- call() do
      meta = %{"_meta" => %{"progressToken" => 1}}
      {:error, message} = Schema.validate_call(tool, Map.put(known, unknown, 1))

      Schema.validate_call(tool, Map.merge(known, meta)) == :ok and
        String.starts_with?(message, "arguments.#{unknown} is not an argument")
    end
  end

  property "a refused call does nothing", numtests: HalC2.Prop.numtests(100) do
    forall {tool, known, unknown} <- call() do
      home = HalC2.Prop.scratch_home("mcp-arguments")
      path = Path.join(home, "hal-c2.sqlite")
      HalC2.Prop.start_services([{HalC2.Store, path: path}, HalC2.Streams, HalC2.Mcp])
      %{authorization: authorization} = HalC2.Mcp.server("t-a", "codex")

      body =
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => tool["name"], "arguments" => Map.put(known, unknown, 1)}
        })

      answer = HalC2.Mcp.handle_request(authorization, %{}, body)
      written = HalC2.Store.shell_entries(path)
      HalC2.Prop.stop_services()

      # The words are read from the result itself: `inspect` prints a text holding an
      # unprintable argument name as bytes.
      {200, _, %{"result" => %{"isError" => true} = result}} = answer
      JSON.encode!(result) =~ "is not an argument of this tool" and written == []
    end
  end

  # A tool, some of the arguments it names (null, which every bound takes), and a name
  # that is none of them.
  defp call do
    let tool <- elements(Tools.list()) do
      names = Map.keys(tool["inputSchema"]["properties"] || %{})

      let {known, unknown} <- {known(names), unknown(tool["name"], names)} do
        {tool, Map.new(known, &{&1, nil}), unknown}
      end
    end
  end

  defp known([]), do: []
  defp known(names), do: resize(20, list(elements(names)))

  defp unknown(tool, names) do
    # Another tool's argument is the likely mistake; any other text must be refused too.
    elsewhere =
      for %{"inputSchema" => %{"properties" => properties}} <- Tools.list(),
          name <- Map.keys(properties),
          do: name

    such_that(
      name <- oneof([elements(Enum.uniq(elsewhere)), utf8(12)]),
      when:
        name not in names and name != "" and not String.starts_with?(name, "_") and
          not (name == "timeoutMs" and String.starts_with?(tool, "preview_"))
    )
  end
end
