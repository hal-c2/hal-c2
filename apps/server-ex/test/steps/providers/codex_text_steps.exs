defmodule HalC2.Steps.Providers.CodexText do
  @moduledoc """
  Steps for the launch arguments Codex writes titles and commit messages with, in
  `features/providers/codex.feature`. `codex` is `fake_text_cli.py`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.World
  alias HalC2.TextGeneration

  defp launched(context, args) do
    context = World.text_writers(context, [:codex])
    writer = %{"instanceId" => "codex", "model" => "gpt-text"}

    World.merge_settings(%{
      "providers" => %{"codex" => %{"launchArgs" => args}},
      "textGenerationModelSelection" => writer,
      "sourceControlWriterModelSelection" => writer
    })

    context
  end

  defp write(context) do
    root = World.project(context).root

    Map.put(context, :written, [
      TextGeneration.thread_title(root, "Fix the login page"),
      TextGeneration.commit_message(root, "main", "M login.ex", "diff", false)
    ])
  end

  step "Codex is set to launch with {string}", %{args: [args]} = context do
    context |> launched(args) |> Map.put(:launch_args, OptionParser.split(args))
  end

  step "the MC asks Codex for a thread title or a commit message", context do
    write(context)
  end

  step "Codex runs with those arguments", context do
    assert [{:ok, %{"title" => _}}, {:ok, %{"subject" => _}}] = context.written
    assert [%{"argv" => title}, %{"argv" => commit}] = World.text_calls(context)

    for ["exec" | argv] <- [title, commit],
        do: assert(Enum.take(argv, length(context.launch_args)) == context.launch_args)

    context
  end

  # Beside the servers of the user's config.toml, one of which has a dot in its name. The
  # fake refuses what Codex refuses: a server no setting describes, and one left on.
  step "the Codex provider instance has launch arguments that configure an MCP server",
       context do
    World.put_env("FAKE_CODEX_MCP", ~s([{"name":"docs"},{"name":"my.server"}]))
    World.put_env("FAKE_CODEX_MCP_CHECK", ~s(["docs","my.server"]))

    launched(
      context,
      ~s(-c 'mcp_servers.search.command="npx"' -c mcp_servers.search.enabled=true) <>
        ~s( -c model_verbosity="low")
    )
  end

  step "the MC runs Codex text generation for a title or commit message", context do
    write(context)
  end

  step "text generation completes without failing on the MCP server launch arguments",
       context do
    assert [{:ok, %{"title" => _}}, {:ok, %{"subject" => _}}] = context.written
    # The other launch arguments still apply.
    for %{"argv" => argv} <- World.text_calls(context), do: assert("model_verbosity=low" in argv)
    context
  end
end
