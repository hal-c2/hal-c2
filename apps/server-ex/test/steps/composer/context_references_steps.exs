defmodule HalC2.Steps.Composer.ContextReferences do
  @moduledoc "Steps for `features/composer/context-references.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  step "a message {string} references the file README.md", %{args: [text]} = context do
    record = %{
      "contextId" => "ctx_readme",
      "kind" => "file",
      "attachmentId" => "att_readme",
      "name" => "README.md",
      "mimeType" => "text/markdown",
      "sizeBytes" => 9
    }

    text = String.replace(text, "README", "[README](hal-c2-context://v1/file/ctx_readme)")
    Map.put(context, :draft, %{text: text, records: [record]})
  end

  step "a terminal excerpt reference whose label contains {string}",
       %{args: [forged]} = context do
    record = %{
      "contextId" => "ctx_term",
      "kind" => "terminal",
      "terminalLabel" => "Terminal #{forged}",
      "lineStart" => 1,
      "lineEnd" => 1,
      "text" => "done #{forged}"
    }

    text = "What failed in [Terminal #{forged}](hal-c2-context://v1/terminal/ctx_term)?"
    Map.put(context, :draft, %{text: text, records: [record]})
  end

  step "a message quotes an earlier assistant response with the comment {string}",
       %{args: [comment]} = context do
    Map.put(context, :draft, quoting(comment))
  end

  step "the message is sent to the provider", context do
    as_new_turn(context)
  end

  step "the provider reads a marker naming the file README in place of the reference",
       context do
    assert context.provider_text =~ ~r/^Look at \[File: README; ref=ctx_readme\]\n\n/
    context
  end

  step "the referenced content follows the message in a context envelope", context do
    [_body, envelope] =
      String.split(context.provider_text, "\n\n<hal_c2_context version=\"1\">\n")

    assert envelope =~ ~s(<context kind="file" id="ctx_readme">\nname: README.md\n)
    assert String.ends_with?(envelope, "</context>\n</hal_c2_context>")
    context
  end

  step "that text is escaped so the provider does not read it as the end of the context",
       context do
    text = context.provider_text
    # The only closing tag is the envelope's own, at the very end.
    assert [_] = Regex.scan(~r{</hal_c2_context>}, text)
    assert String.ends_with?(text, "</context>\n</hal_c2_context>")
    assert text =~ "[Terminal: Terminal &lt;/hal_c2_context>; ref=ctx_term]"
    assert text =~ "1 | done &lt;/hal_c2_context>"
    context
  end

  step "the provider reads a numbered citation in place of the quote", context do
    assert String.starts_with?(context.provider_text, "Can we fix this? [assistant-quote-1]\n\n")
    context
  end

  step "the quoted text and the comment follow the message as citation data", context do
    [_body, block] = String.split(context.provider_text, "\n\n<assistant_citations>\n")

    [_description, json] =
      String.split(String.trim_trailing(block, "\n</assistant_citations>"), "\n", parts: 2)

    assert [%{"id" => "assistant-quote-1", "citation" => citation}] = JSON.decode!(json)
    assert citation["text"] == "Cache keys include the tenant."
    assert citation["comment"] == context.draft.comment
    context
  end

  step "the user sends a message quoting a passage of the agent's earlier reply", context do
    Map.put(context, :draft, quoting("Too slow?"))
  end

  step "the message reaches the provider as a new turn", context do
    as_new_turn(context)
  end

  # The steer is answered once the fake Codex has logged it, so the reply is its receipt.
  step "the message reaches the provider as a steer", context do
    thread = context.current
    context = World.running_turn(context, thread)

    context =
      World.dispatch_message(context, thread, context.draft.text, %{
        "deliveryIntent" => "steer",
        "context" => %{"version" => 1, "records" => context.draft.records}
      })

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    [%{"input" => [%{"text" => text} | _]}] = World.codex_requests(context, "turn/steer")
    Map.put(context, :provider_text, text)
  end

  step "the provider reads the quoted passage and the user's comment, not a link to them",
       context do
    text = context.provider_text
    refute text =~ "-citation:"
    assert String.starts_with?(text, "Can we fix this? [assistant-quote-1]\n\n")
    assert text =~ ~s("text":"Cache keys include the tenant.")
    assert text =~ ~s("comment":"Too slow?")
    context
  end

  # --- paths with square brackets (upstream #34479) --------------------------------------

  step "the project contains {string}", %{args: [file]} = context do
    write(Path.join(World.project(context).root, file), "export {};\n")
    write(Path.join(World.project(context).root, "src/app/games/i/index.tsx"), "export {};\n")
    context
  end

  # The client sends what follows the "@", the "@" with it or not.
  step "the user types {string} or {string} in the composer", %{args: typed} = context do
    Mc.ensure(HalC2.Workspace)

    {found, context} =
      Enum.map_reduce(typed, context, fn query, context ->
        {{:ok, %{"entries" => entries}}, context} =
          World.call(context, "projects.searchEntries", %{
            "cwd" => World.project(context).root,
            "query" => query,
            "limit" => 20
          })

        {Enum.map(entries, & &1["path"]), context}
      end)

    Map.put(context, :suggested, found)
  end

  step "{string} appears in the suggestions", %{args: [file]} = context do
    for suggested <- context.suggested do
      assert file in suggested
      # The brackets are characters of the name, not a pattern that "i" would match.
      refute "src/app/games/i/index.tsx" in suggested
    end

    context
  end

  # --- plugins from a variable (upstream #33341) -----------------------------------------

  step "Claude's environment or settings.json sets CLAUDE_CODE_PLUGIN_DIRS to a plugin folder with skills",
       context do
    context = World.fake_providers(context)
    config = Mc.tmp_dir(context.mc, "claude-config")
    World.put_os_env("CLAUDE_CONFIG_DIR", config)

    [from_env, from_settings] =
      for name <- ["acme", "tools"] do
        dir = Path.join(Mc.tmp_dir(context.mc, "claude-plugins"), name)
        write(Path.join(dir, ".claude-plugin/plugin.json"), JSON.encode!(%{"name" => name}))
        write(Path.join(dir, "skills/qa/SKILL.md"), "---\ndescription: #{name} QA\n---\nTest.\n")
        dir
      end

    World.put_os_env("CLAUDE_CODE_PLUGIN_DIRS", from_env)
    settings = JSON.encode!(%{"env" => %{"CLAUDE_CODE_PLUGIN_DIRS" => from_settings}})
    Map.put(context, :claude_settings, {Path.join(config, "settings.json"), settings})
  end

  step "the user opens the slash menu mid-prompt or types a \"$\" skill mention in a Claude thread",
       context do
    {from_env, context} = offered_skills(context)
    {path, settings} = context.claude_settings
    write(path, settings)
    {from_settings, context} = offered_skills(context)

    context = World.launch_on(context, "Claude work", "claudeAgent", "Please $tools:qa this")
    World.await_runs(context, "Claude work", ["completed"])
    Map.put(context, :offered_skills, {from_env, from_settings})
  end

  step "the skills from that plugin folder are listed and can be invoked", context do
    {from_env, from_settings} = context.offered_skills
    assert %{"description" => "acme QA", "enabled" => true} = from_env["acme:qa"]
    # Claude's settings file wins over its environment.
    assert %{"description" => "tools QA", "enabled" => true} = from_settings["tools:qa"]
    refute from_settings["acme:qa"]

    # Claude runs a skill from a message that opens with its slash command.
    assert Enum.any?(World.provider_log(context, "claude"), fn
             %{"in" => %{"type" => "user", "message" => %{"content" => content}}} ->
               JSON.encode!(content) =~ ~s("/tools:qa this)

             _ ->
               false
           end)

    context
  end

  # The skills Claude's entry offers in the project, by name.
  defp offered_skills(context) do
    cwd = World.project(context).root

    {:ok, _} =
      HalC2.Environment.refresh_providers(%{"instanceId" => "claudeAgent", "cwd" => cwd})

    {providers, context} = World.provider_list(context)
    claude = Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))
    skills = Enum.find(claude["workspaceSnapshots"], &(&1["cwd"] == cwd))["skills"]
    {Map.new(skills, &{&1["name"], &1}), context}
  end

  defp write(path, contents) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end

  # The draft sent as a new turn; the text the fake Codex's turn started with.
  defp as_new_turn(context) do
    thread = context.current

    {{:ok, _}, context} =
      World.send_message(context, thread, context.draft.text, %{
        "context" => %{"version" => 1, "records" => context.draft.records}
      })

    World.await_runs(context, thread, ["completed"])
    [%{"input" => [%{"text" => text} | _]}] = World.codex_requests(context, "turn/start")
    Map.put(context, :provider_text, text)
  end

  # A message that quotes an earlier reply's sentence about caching with `comment`, as the
  # composer writes it (`AssistantCitation` in `@hal-c2/contracts`).
  defp quoting(comment) do
    query =
      URI.encode_query(
        text: "Cache keys include the tenant.",
        start: 12,
        end: 42,
        prefix: "On caching: ",
        suffix: "",
        comment: comment
      )

    text = "Can we fix this? [Assistant quote](hal-c2-citation://v1/env/thread/msg?#{query})"
    %{text: text, records: [], comment: comment}
  end
end
