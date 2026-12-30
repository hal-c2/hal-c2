defmodule HalC2.TemplatesTest do
  use ExUnit.Case, async: false

  alias HalC2.{Projects, Rpc, Templates}

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:data_dir, Path.join(dir, "data"))
    HalC2.Test.Env.put_app(:home, Path.join(dir, "home"))
    HalC2.Test.Env.put_app(:bundled_templates_dir, nil)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Templates)

    {:ok, dir: dir}
  end

  @tag :tmp_dir
  test "lists all 7 bundled app templates with ready status and readable icons" do
    assert {:ok, %{"templates" => templates}} = Rpc.handle("templates.list", %{})
    ids = Enum.map(templates, & &1["id"])

    for expected <-
          ~w(desktop-app web-app hal-c2-plugin business-intelligence finance communications video-chat) do
      assert expected in ids
      entry = Enum.find(templates, &(&1["id"] == expected))
      assert entry["status"] == "ready"
      assert entry["source"] == "bundled"
      assert entry["bundled"] == true
      assert is_binary(entry["stack"]["summary"])
      assert is_binary(entry["revision"])

      assert {:ok, %{"contentBase64" => b64, "contentType" => "image/svg+xml"}} =
               Rpc.handle("templates.file", %{"id" => expected, "path" => entry["icon"]})

      assert String.contains?(Base.decode64!(b64), "<svg")
    end
  end

  @tag :tmp_dir
  test "refuses path traversal when reading template files" do
    assert {:error, %{"_tag" => "TemplateFileNotFound"}} =
             Rpc.handle("templates.file", %{
               "id" => "desktop-app",
               "path" => "../web-app/template.json"
             })
  end

  @tag :tmp_dir
  test "creates a new app project from a bundled template with variable interpolation, git init, and composed prompt" do
    assert {:ok, result} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "finance",
               "name" => "Acme Ledger",
               "prompt" => "Track small business invoices, bank CSV imports, and monthly P&L.",
               "options" => %{"surface" => "web", "include-office" => true},
               "runBootstrap" => false
             })

    root = result["workspaceRoot"]
    assert File.dir?(root)
    assert File.dir?(Path.join(root, ".git"))
    assert result["title"] == "Acme Ledger"
    assert result["templateId"] == "finance"
    assert String.ends_with?(root, "/projects/acme-ledger")

    # Interpolated starter files
    agents_md = File.read!(Path.join(root, "AGENTS.md"))
    assert agents_md =~ "Acme Ledger"
    assert agents_md =~ "AcmeLedger"
    assert agents_md =~ "UI Target**: `web`"
    assert agents_md =~ "enabled = `true`"

    mise_toml = File.read!(Path.join(root, "mise.toml"))
    assert mise_toml =~ "github:olafura/skills"
    assert mise_toml =~ "github:hal-c2/ljos-ui"

    assert File.regular?(Path.join(root, "CLAUDE.md"))
    assert File.regular?(Path.join(root, "README.md"))
    assert File.regular?(Path.join(root, "hal-c2.json"))

    # Project registered in MC Projects store
    project = Enum.find(Projects.stored(), &(&1["id"] == result["projectId"]))
    assert project != nil
    assert project["workspaceRoot"] == root
    assert project["title"] == "Acme Ledger"

    # Initial prompt carries template stack + guidance + chosen options + user instructions
    prompt = result["initialPrompt"]
    assert prompt =~ "# Build Acme Ledger"
    assert prompt =~ "Elixir + Ash + ljos-office + ljos-charts"
    assert prompt =~ "web"
    assert prompt =~ "Track small business invoices, bank CSV imports, and monthly P&L."

    # Bootstrap steps skipped cleanly
    assert Enum.all?(result["bootstrap"], &(&1["status"] == "skipped"))
  end

  @tag :tmp_dir
  test "installs a manifest-only third-party template via zipBase64, generates mise.toml & AGENTS.md, and uninstalls it" do
    manifest = %{
      "schemaVersion" => 1,
      "id" => "custom-crm",
      "name" => "Custom CRM",
      "version" => "0.2.0",
      "description" => "Lightweight customer relationship manager.",
      "category" => "business",
      "stack" => %{"summary" => "Elixir + Ash + ljos-web"},
      "mise" => %{
        "tools" => %{"elixir" => "1.20.2-otp-29"},
        "skills" => %{"phased-delivery" => "github:olafura/skills"},
        "tasks" => %{"check" => "mix test"}
      },
      "instructions" => %{
        "system" => "Focus on fast contact search and deal pipelines."
      }
    }

    zip_bytes = build_zip([{"custom-crm/template.json", JSON.encode!(manifest)}])

    assert {:ok, %{"template" => installed}} =
             Rpc.handle("templates.install", %{"zipBase64" => Base.encode64(zip_bytes)})

    assert installed["id"] == "custom-crm"
    assert installed["source"] == "user"
    assert installed["bundled"] == false
    assert installed["status"] == "ready"

    assert {:ok, created} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "custom-crm",
               "name" => "Northstar CRM",
               "prompt" => "Manage B2B leads and follow-up reminders.",
               "runBootstrap" => false
             })

    mise = File.read!(Path.join(created["workspaceRoot"], "mise.toml"))
    assert mise =~ "experimental = true"
    assert mise =~ ~s(elixir = "1.20.2-otp-29")
    assert mise =~ ~s(phased-delivery = "github:olafura/skills")
    assert mise =~ ~s(check = "mix test")

    agents = File.read!(Path.join(created["workspaceRoot"], "AGENTS.md"))
    assert agents =~ "Northstar CRM"
    assert agents =~ "Elixir + Ash + ljos-web"

    assert {:ok, %{"removed" => true, "restoredBundled" => false}} =
             Rpc.handle("templates.uninstall", %{"id" => "custom-crm"})

    refute Enum.any?(Templates.list(), &(&1["id"] == "custom-crm"))
  end

  @tag :tmp_dir
  test "user template overrides bundled template only when strictly newer, and uninstall restores bundled" do
    older = bundled_override_manifest("desktop-app", "1.0.0", "Same version override")
    zip_same = build_zip([{"desktop-app/template.json", JSON.encode!(older)}])

    assert {:ok, %{"template" => entry}} =
             Rpc.handle("templates.install", %{"zipBase64" => Base.encode64(zip_same)})

    assert entry["source"] == "bundled"
    assert entry["passedOver"]["version"] == "1.0.0"

    newer = bundled_override_manifest("desktop-app", "2.0.0", "Newer custom desktop")
    zip_newer = build_zip([{"desktop-app/template.json", JSON.encode!(newer)}])

    assert {:ok, %{"template" => overridden}} =
             Rpc.handle("templates.install", %{"zipBase64" => Base.encode64(zip_newer)})

    assert overridden["source"] == "user"
    assert overridden["version"] == "2.0.0"
    assert overridden["replacesBundled"] == "1.0.0"

    assert {:ok, %{"removed" => true, "restoredBundled" => true}} =
             Rpc.handle("templates.uninstall", %{"id" => "desktop-app"})

    restored = Enum.find(Templates.list(), &(&1["id"] == "desktop-app"))
    assert restored["source"] == "bundled"
    assert restored["version"] == "1.0.0"

    assert {:error, %{"_tag" => "TemplateBundled"}} =
             Rpc.handle("templates.uninstall", %{"id" => "desktop-app"})
  end

  @tag :tmp_dir
  test "refuses unsafe zips, unsigned URLs without consent, invalid options, and non-empty directories",
       %{
         tmp_dir: dir
       } do
    # Unsafe path traversal zip
    bad_zip = build_zip([{"../evil/template.json", "{}"}])

    assert {:error, %{"_tag" => "TemplateInstallError"}} =
             Rpc.handle("templates.install", %{"zipBase64" => Base.encode64(bad_zip)})

    # Unsigned URL without explicit consent
    assert {:error, %{"_tag" => "TemplateUnsigned"}} =
             Rpc.handle("templates.install", %{"url" => "https://example.com/tpl.zip"})

    # Invalid choice option
    assert {:error, %{"_tag" => "TemplateCreateError"}} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "desktop-app",
               "name" => "Bad Opt App",
               "options" => %{"database" => "oracle"},
               "runBootstrap" => false
             })

    # Non-empty target directory
    occupied = Path.join(dir, "occupied")
    File.mkdir_p!(occupied)
    File.write!(Path.join(occupied, "keep.txt"), "important")

    assert {:error, %{"_tag" => "TemplateCreateError"}} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "desktop-app",
               "name" => "Occupied App",
               "directory" => occupied,
               "runBootstrap" => false
             })

    assert File.read!(Path.join(occupied, "keep.txt")) == "important"
  end

  @tag :tmp_dir
  test "injects cloud provider instructions and miseTools into AGENTS.md, mise.toml, and initialPrompt",
       %{tmp_dir: dir} do
    fly_target = Path.join(dir, "fly-web-app")

    assert {:ok, fly_created} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "web-app",
               "name" => "Cloud SaaS",
               "directory" => fly_target,
               "prompt" => "Build a booking portal",
               "options" => %{"cloud-provider" => "fly", "include-ash" => true},
               "runBootstrap" => false
             })

    fly_agents = File.read!(Path.join(fly_target, "AGENTS.md"))
    fly_mise = File.read!(Path.join(fly_target, "mise.toml"))
    fly_prompt = fly_created["initialPrompt"]

    assert fly_agents =~ "## Selected Configuration & Provider Instructions"
    assert fly_agents =~ "Fly.io"
    assert fly_agents =~ "fly.toml"
    assert fly_mise =~ ~s(flyctl = "latest")
    assert fly_prompt =~ "## Configuration & Provider Instructions"
    assert fly_prompt =~ "Fly.io"
    assert fly_prompt =~ "fly.toml"
    assert fly_prompt =~ "flyctl"

    local_target = Path.join(dir, "local-web-app")

    assert {:ok, local_created} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "web-app",
               "name" => "Local Portal",
               "directory" => local_target,
               "options" => %{"cloud-provider" => "none", "include-ash" => false},
               "runBootstrap" => false
             })

    local_agents = File.read!(Path.join(local_target, "AGENTS.md"))
    local_mise = File.read!(Path.join(local_target, "mise.toml"))

    assert local_agents =~ "runnable locally with zero cloud account prerequisites"
    assert local_agents =~ "plain Elixir contexts"
    refute local_mise =~ "flyctl"
    assert local_created["initialPrompt"] =~ "None (run locally first)"
  end

  @tag :tmp_dir
  test "supports option skills merging and text option {{value}} interpolation", %{tmp_dir: dir} do
    manifest = %{
      "schemaVersion" => 1,
      "id" => "custom-cloud-tpl",
      "name" => "Custom Cloud",
      "version" => "1.0.0",
      "description" => "Tests option skills and text interpolation",
      "stack" => %{"summary" => "Elixir + ljos-web"},
      "options" => [
        %{
          "key" => "provider",
          "label" => "Cloud provider",
          "type" => "choice",
          "default" => "aws",
          "choices" => [
            %{
              "value" => "aws",
              "label" => "AWS",
              "instructions" => "Deploy to AWS ECS Fargate.",
              "miseTools" => %{"awscli" => "latest"},
              "skills" => %{"aws-deploy" => "github:example/aws-deploy"}
            }
          ]
        },
        %{
          "key" => "region",
          "label" => "Primary region",
          "type" => "text",
          "default" => "eu-west-1",
          "instructions" => "Pin all infrastructure resources to region {{value}}."
        }
      ]
    }

    zip = build_zip([{"custom-cloud-tpl/template.json", JSON.encode!(manifest)}])

    assert {:ok, _} =
             Rpc.handle("templates.install", %{"zipBase64" => Base.encode64(zip)})

    target = Path.join(dir, "custom-cloud-out")

    assert {:ok, created} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "custom-cloud-tpl",
               "name" => "Region App",
               "directory" => target,
               "options" => %{"provider" => "aws", "region" => "eu-north-1"},
               "runBootstrap" => false
             })

    mise = File.read!(Path.join(target, "mise.toml"))
    agents = File.read!(Path.join(target, "AGENTS.md"))

    assert mise =~ ~s(awscli = "latest")
    assert mise =~ ~s(aws-deploy = "github:example/aws-deploy")
    assert agents =~ "Deploy to AWS ECS Fargate."
    assert agents =~ "Pin all infrastructure resources to region eu-north-1."
    assert created["initialPrompt"] =~ "Pin all infrastructure resources to region eu-north-1."
    assert created["initialPrompt"] =~ "aws-deploy"
  end

  defp bundled_override_manifest(id, version, name) do
    %{
      "schemaVersion" => 1,
      "id" => id,
      "name" => name,
      "version" => version,
      "description" => "Custom override",
      "stack" => %{"summary" => "Elixir + Ash + Ljós UI"}
    }
  end

  defp build_zip(files) do
    entries = Enum.map(files, fn {name, bin} -> {to_charlist(name), bin} end)
    {:ok, {_name, bytes}} = :zip.create(~c"template.zip", entries, [:memory])
    bytes
  end
end
