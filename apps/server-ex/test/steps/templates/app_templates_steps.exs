defmodule HalC2.Steps.Templates.AppTemplates do
  @moduledoc "Steps for `features/templates/app-templates.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Projects
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  step "a running mission control", context do
    assert is_map(context.mc)
    Mc.ensure(HalC2.Templates)
    context
  end

  step "the client requests the app template catalog", context do
    {%{"templates" => templates}, context} = World.call!(context, "templates.list", %{})
    Map.put(context, :templates, templates)
  end

  step "the catalog lists the bundled app templates:", %{datatable: %{maps: rows}} = context do
    templates = context.templates
    by_id = Map.new(templates, &{&1["id"], &1})

    for %{"id" => id, "category" => category} <- rows do
      entry = Map.get(by_id, id)
      assert entry != nil, "expected bundled template #{id} in catalog"
      assert entry["category"] == category
      assert entry["bundled"] == true
    end

    context
  end

  step "every bundled app template has status {string} and a readable icon",
       %{args: [expected_status]} = context do
    bundled = Enum.filter(context.templates, & &1["bundled"])
    assert bundled != []

    Enum.reduce(bundled, context, fn entry, ctx ->
      assert entry["status"] == expected_status
      assert is_binary(entry["icon"])

      {%{"contentBase64" => b64, "contentType" => "image/svg+xml"}, ctx} =
        World.call!(ctx, "templates.file", %{"id" => entry["id"], "path" => entry["icon"]})

      assert String.contains?(Base.decode64!(b64), "<svg")
      ctx
    end)
  end

  step "the user creates an app named {string} from template {string} with prompt {string} and options:",
       %{args: [name, template_id, prompt], datatable: %{maps: rows}} = context do
    options =
      Map.new(rows, fn %{"key" => k, "value" => v} -> {k, parse_option_value(v)} end)

    {created, context} =
      World.call!(context, "templates.createApp", %{
        "templateId" => template_id,
        "name" => name,
        "prompt" => prompt,
        "options" => options,
        "runBootstrap" => false
      })

    Map.put(context, :created, created)
  end

  step "the new project {string} is registered in mission control", %{args: [name]} = context do
    created = context.created
    assert created["title"] == name
    project = Enum.find(Projects.stored(), &(&1["id"] == created["projectId"]))
    assert project != nil
    assert project["title"] == name
    assert project["workspaceRoot"] == created["workspaceRoot"]
    context
  end

  step "its workspace contains a git repository, {string}, {string}, {string}, and {string}",
       %{args: [f1, f2, f3, f4]} = context do
    root = context.created["workspaceRoot"]
    assert File.dir?(Path.join(root, ".git"))

    for file <- [f1, f2, f3, f4] do
      assert File.regular?(Path.join(root, file)), "expected #{file} in #{root}"
    end

    context
  end

  step "its {string} mentions {string}, {string}, and {string}",
       %{args: [file, s1, s2, s3]} = context do
    content = File.read!(Path.join(context.created["workspaceRoot"], file))
    assert content =~ s1
    assert content =~ s2
    assert content =~ s3
    context
  end

  step "its {string} mentions {string}",
       %{args: [file, needle]} = context do
    content = File.read!(Path.join(context.created["workspaceRoot"], file))
    assert content =~ needle
    context
  end

  step "the returned initial prompt mentions {string} and {string}",
       %{args: [s1, s2]} = context do
    prompt = context.created["initialPrompt"]
    assert prompt =~ s1
    assert prompt =~ s2
    context
  end

  step "the returned initial prompt includes the stack, template guidance, chosen options, and {string}",
       %{args: [user_prompt]} = context do
    prompt = context.created["initialPrompt"]
    assert prompt =~ "## Stack"
    assert prompt =~ "## Template Guidance"
    assert prompt =~ "## Selected Template Options"
    assert prompt =~ user_prompt
    context
  end

  step "the user installs a valid template package zip for {string} version {string}",
       %{args: [id, version]} = context do
    manifest = %{
      "schemaVersion" => 1,
      "id" => id,
      "name" => "Template #{id}",
      "version" => version,
      "description" => "Custom template #{id}",
      "stack" => %{"summary" => "Elixir + Ash + Ljós"}
    }

    zip = make_zip([{"#{id}/template.json", JSON.encode!(manifest)}])

    {%{"template" => _} = res, context} =
      World.call!(context, "templates.install", %{"zipBase64" => Base.encode64(zip)})

    Map.put(context, :reply, res)
  end

  step "the app template catalog includes {string} from source {string} at version {string}",
       %{args: [id, source, version]} = context do
    {%{"templates" => templates}, context} = World.call!(context, "templates.list", %{})
    entry = Enum.find(templates, &(&1["id"] == id))
    assert entry != nil
    assert entry["source"] == source
    assert entry["version"] == version
    context
  end

  step "the user uninstalls template {string}", %{args: [id]} = context do
    {res, context} = World.call!(context, "templates.uninstall", %{"id" => id})
    assert res["removed"] == true
    context
  end

  step "the app template catalog does not include {string}", %{args: [id]} = context do
    {%{"templates" => templates}, context} = World.call!(context, "templates.list", %{})
    refute Enum.any?(templates, &(&1["id"] == id))
    context
  end

  step "template {string} remains from source {string} with a passedOver notice",
       %{args: [id, source]} = context do
    {%{"templates" => templates}, context} = World.call!(context, "templates.list", %{})
    entry = Enum.find(templates, &(&1["id"] == id))
    assert entry["source"] == source
    assert is_map(entry["passedOver"])
    context
  end

  step "template {string} is from source {string} at version {string} replacing bundled {string}",
       %{args: [id, source, version, bundled_version]} = context do
    {%{"templates" => templates}, context} = World.call!(context, "templates.list", %{})
    entry = Enum.find(templates, &(&1["id"] == id))
    assert entry["source"] == source
    assert entry["version"] == version
    assert entry["replacesBundled"] == bundled_version
    context
  end

  step "template {string} returns to source {string} at version {string}",
       %{args: [id, source, version]} = context do
    {%{"templates" => templates}, context} = World.call!(context, "templates.list", %{})
    entry = Enum.find(templates, &(&1["id"] == id))
    assert entry["source"] == source
    assert entry["version"] == version
    context
  end

  step "the user installs a template zip containing a path traversal entry", context do
    manifest = %{
      "schemaVersion" => 1,
      "id" => "valid-root",
      "name" => "Valid Root",
      "version" => "1.0.0",
      "description" => "Contains nested traversal",
      "stack" => %{"summary" => "Elixir"}
    }

    zip =
      make_zip([
        {"valid-root/template.json", JSON.encode!(manifest)},
        {"valid-root/files/../../escape.txt", "pwned"}
      ])

    {reply, context} =
      World.call(context, "templates.install", %{"zipBase64" => Base.encode64(zip)})

    Map.put(context, :install_reply, reply)
  end

  step "the template install is rejected with tag {string}", %{args: [tag]} = context do
    assert {:error, _, %{"_tag" => ^tag}} = context.install_reply
    context
  end

  step "the user attempts to uninstall bundled template {string}", %{args: [id]} = context do
    {reply, context} = World.call(context, "templates.uninstall", %{"id" => id})
    Map.put(context, :uninstall_reply, reply)
  end

  step "the template uninstall is rejected with tag {string}", %{args: [tag]} = context do
    assert {:error, _, %{"_tag" => ^tag}} = context.uninstall_reply
    context
  end

  defp parse_option_value("true"), do: true
  defp parse_option_value("false"), do: false
  defp parse_option_value(other), do: other

  defp make_zip(files) do
    entries = Enum.map(files, fn {name, bin} -> {to_charlist(name), bin} end)
    {:ok, {_name, bytes}} = :zip.create(~c"tpl.zip", entries, [:memory])
    bytes
  end
end
