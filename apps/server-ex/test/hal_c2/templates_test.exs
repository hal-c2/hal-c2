defmodule HalC2.TemplatesTest do
  use ExUnit.Case, async: false

  alias HalC2.{Attachments, Projects, Rpc, Templates}

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:data_dir, Path.join(dir, "data"))
    HalC2.Test.Env.put_app(:home, Path.join(dir, "home"))
    HalC2.Test.Env.put_app(:bundled_templates_dir, nil)
    on_exit(fn -> :persistent_term.erase({Attachments, :secret}) end)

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
    # Unsafe nested path traversal zip inside an otherwise valid root directory
    bad_zip =
      build_zip([
        {"valid-root/template.json",
         JSON.encode!(bundled_override_manifest("valid-root", "1.0.0", "Evil"))},
        {"valid-root/files/../../escape.txt", "pwned"}
      ])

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

  @tag :tmp_dir
  test "user-installed templates skip automatic mise bootstrap even when runBootstrap is true", %{
    dir: dir
  } do
    manifest =
      "third-party-untrusted"
      |> bundled_override_manifest("1.0.0", "Third-Party Untrusted")
      |> Map.put("mise", %{"tools" => %{"elixir" => "1.18"}})

    zip = build_zip([{"third-party-untrusted/template.json", JSON.encode!(manifest)}])

    assert {:ok, _} = Rpc.handle("templates.install", %{"zipBase64" => Base.encode64(zip)})

    target = Path.join(dir, "untrusted-out")

    assert {:ok, created} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "third-party-untrusted",
               "name" => "Untrusted App",
               "directory" => target,
               "runBootstrap" => true
             })

    assert created["bootstrap"] != []
    assert Enum.all?(created["bootstrap"], &(&1["status"] == "skipped"))
    assert Enum.any?(created["bootstrap"], &String.contains?(&1["message"], "user-installed"))
  end

  @tag :tmp_dir
  test "hal-c2-plugin starter scaffolds a valid plugin manifest and Extension module", %{dir: dir} do
    target = Path.join(dir, "my-plugin-app")

    assert {:ok, _created} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "hal-c2-plugin",
               "name" => "Sample Helper",
               "directory" => target,
               "runBootstrap" => false
             })

    plugin_json = target |> Path.join("plugin.json") |> File.read!() |> JSON.decode!()
    refute Map.has_key?(plugin_json, "mc")
    refute Map.has_key?(plugin_json, "settingsSchema")
    assert is_list(plugin_json["settings"])
    assert plugin_json["id"] == "sample-helper"

    mc_plugin = File.read!(Path.join(target, "mc/plugin.ex"))
    assert mc_plugin =~ "@behaviour HalC2.Plugins.Extension"
    assert mc_plugin =~ "def call("

    mise = File.read!(Path.join(target, "mise.toml"))
    assert mise =~ "[tasks.package]"
    assert mise =~ "sample-helper/"
  end

  @tag :tmp_dir
  test "section-aware TOML patching ignores comments and keys in other sections" do
    initial = """
    # [tools]
    [settings]
    not_found_auto_install = true

    [tasks]
    flyctl = "echo deploy"
    """

    patched =
      initial
      |> HalC2.Templates.Scaffold.merge_toml_section("settings", %{"experimental" => true})
      |> HalC2.Templates.Scaffold.merge_toml_section("tools", %{"flyctl" => "latest"})

    # [settings] gets experimental = true inserted inside the existing section.
    assert patched =~ ~r/\[settings\]\nnot_found_auto_install = true\nexperimental = true/
    # Comment `# [tools]` is ignored and key `flyctl` in `[tasks]` does not block `[tools]`.
    assert patched =~ ~r/\n\[tools\]\nflyctl = "latest"\n/
  end

  @tag :tmp_dir
  test "Zip.unpack rejects both UNIX (3) and macOS (19) symlink entries and handles file/dir collisions",
       %{dir: dir} do
    for host_os <- [3, 19] do
      symlink_zip = build_symlink_zip("evil-tpl/link", host_os)
      into = Path.join(dir, "symlink-out-#{host_os}")
      assert {:error, reason} = HalC2.Templates.Zip.unpack(symlink_zip, into)
      assert reason =~ "symbolic link"
      refute File.exists?(into)
    end

    collision_manifest =
      JSON.encode!(%{
        "schemaVersion" => 1,
        "id" => "col-tpl",
        "name" => "Collision",
        "version" => "1.0.0",
        "description" => "File/dir collision fixture",
        "stack" => %{"summary" => "Elixir"}
      })

    collision_zip =
      build_zip([
        {"col-tpl/template.json", collision_manifest},
        {"col-tpl/foo", "regular file"},
        {"col-tpl/foo/bar.txt", "nested under file"}
      ])

    into = Path.join(dir, "collision-out")
    assert {:error, reason} = HalC2.Templates.Zip.unpack(collision_zip, into)
    assert reason =~ "Could not unpack col-tpl/foo/bar.txt"
    refute File.exists?(into)
  end

  @tag :tmp_dir
  test "templates.file returns TemplateFileNotFound for directory paths instead of raising" do
    assert {:error, %{"_tag" => "TemplateFileNotFound"}} =
             Templates.handle("file", %{"id" => "desktop-app", "path" => "files"})
  end

  @tag :tmp_dir
  test "broken user manifest with mismatched id stays addressable and uninstallable by directory id" do
    user_dir = Path.join(Templates.templates_dir(), "mismatched-dir")
    File.mkdir_p!(user_dir)

    File.write!(
      Path.join(user_dir, "template.json"),
      JSON.encode!(%{
        "schemaVersion" => 1,
        "id" => "wrong-id",
        "name" => "Broken",
        "version" => "1.0.0",
        "description" => "Mismatched id",
        "stack" => %{"summary" => "Elixir"}
      })
    )

    assert {:ok, %{"templates" => list}} = Templates.handle("rescan", %{})
    entry = Enum.find(list, &(&1["id"] == "mismatched-dir"))
    assert entry["status"] == "error"
    assert entry["error"] =~ "wrong-id"

    assert {:ok, %{"removed" => true}} =
             Templates.handle("uninstall", %{"id" => "mismatched-dir"})
  end

  @tag :tmp_dir
  test "quoted app names are escaped in generated JSON, QML, and Ljos files", %{dir: dir} do
    target = Path.join(dir, "quoted-plugin")

    assert {:ok, res} =
             Templates.handle("createApp", %{
               "templateId" => "hal-c2-plugin",
               "name" => ~s(Acme "Ledger" \\ Pro),
               "directory" => target,
               "runBootstrap" => false
             })

    plugin_json =
      res["workspaceRoot"]
      |> Path.join("plugin.json")
      |> File.read!()
      |> JSON.decode!()

    assert plugin_json["name"] == ~s(Acme "Ledger" \\ Pro)
    assert plugin_json["description"] == ~s(Acme "Ledger" \\ Pro plugin for HAL-C2.)

    page_qml = File.read!(Path.join(res["workspaceRoot"], "ui/Page.qml"))
    assert page_qml =~ ~s(text: "Acme \\"Ledger\\" \\\\ Pro")

    # Markdown stays unescaped for human readability
    agents = File.read!(Path.join(res["workspaceRoot"], "AGENTS.md"))
    assert agents =~ ~s(# Acme "Ledger" \\ Pro)
  end

  @tag :tmp_dir
  test "option-supplied miseTools without manifest.mise still populates effective setup commands",
       %{dir: dir} do
    manifest = %{
      "schemaVersion" => 1,
      "id" => "opt-mise-only",
      "name" => "Option Mise Only",
      "version" => "1.0.0",
      "description" => "No top-level mise block",
      "stack" => %{"summary" => "Elixir"},
      "options" => [
        %{
          "key" => "deploy",
          "label" => "Deploy",
          "type" => "choice",
          "default" => "fly",
          "choices" => [
            %{
              "value" => "fly",
              "label" => "Fly.io",
              "miseTools" => %{"flyctl" => "latest"}
            }
          ]
        }
      ]
    }

    zip = build_zip([{"opt-mise-only/template.json", JSON.encode!(manifest)}])
    assert {:ok, _} = Templates.handle("install", %{"zipBase64" => Base.encode64(zip)})

    target = Path.join(dir, "opt-mise-app")

    assert {:ok, res} =
             Templates.handle("createApp", %{
               "templateId" => "opt-mise-only",
               "name" => "Opt Mise App",
               "directory" => target,
               "runBootstrap" => true
             })

    # User-installed templates skip automatic mise execution, while still
    # listing the effective default setup commands triggered by option miseTools.
    assert length(res["bootstrap"]) == 3
    assert Enum.all?(res["bootstrap"], &(&1["status"] == "skipped"))
    assert File.read!(Path.join(target, "mise.toml")) =~ ~s(flyctl = "latest")
  end

  @tag :tmp_dir
  test "installs a template via url only when acceptUnsigned is true" do
    manifest = bundled_override_manifest("url-tpl", "1.0.0", "URL Template")
    zip = build_zip([{"url-tpl/template.json", JSON.encode!(manifest)}])
    url = start_zip_server(zip)

    # Without acceptUnsigned, or with acceptUnsigned: false, MC refuses the download
    assert {:error, %{"_tag" => "TemplateUnsigned"}} =
             Rpc.handle("templates.install", %{"url" => url})

    assert {:error, %{"_tag" => "TemplateUnsigned"}} =
             Rpc.handle("templates.install", %{"url" => url, "acceptUnsigned" => false})

    refute Enum.any?(Templates.list(), &(&1["id"] == "url-tpl"))

    # With explicit acceptUnsigned: true, MC downloads, unpacks, and installs the template
    assert {:ok, %{"template" => entry}} =
             Rpc.handle("templates.install", %{"url" => url, "acceptUnsigned" => true})

    assert entry["id"] == "url-tpl"
    assert entry["source"] == "user"
    assert entry["bundled"] == false
    assert entry["status"] == "ready"
  end

  @tag :tmp_dir
  test "installs a template via attachmentId and deletes the pending attachment" do
    manifest = bundled_override_manifest("uploaded-tpl", "1.0.0", "Uploaded Template")
    zip = build_zip([{"uploaded-tpl/template.json", JSON.encode!(manifest)}])

    {:ok,
     %{"attachmentId" => attachment_id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      Attachments.create_upload_url(%{
        "name" => "uploaded-tpl.zip",
        "mimeType" => "application/zip",
        "sizeBytes" => byte_size(zip)
      })

    assert :ok = Attachments.store(token, zip)
    assert {:ok, ^zip} = Attachments.read(%{"id" => attachment_id})

    assert {:ok, %{"template" => entry}} =
             Rpc.handle("templates.install", %{"attachmentId" => attachment_id})

    assert entry["id"] == "uploaded-tpl"
    assert entry["source"] == "user"
    assert entry["status"] == "ready"

    # Pending upload is cleaned up after install
    assert :error = Attachments.read(%{"id" => attachment_id})

    # Unknown / already-consumed attachment returns TemplateInstallError
    assert {:error, %{"_tag" => "TemplateInstallError"}} =
             Rpc.handle("templates.install", %{"attachmentId" => attachment_id})
  end

  @tag :tmp_dir
  test "rejects symlinked filesDir (default and custom) at load time and before scaffolding",
       %{dir: dir} do
    secret_dir = Path.join(dir, "secrets")
    File.mkdir_p!(secret_dir)
    File.write!(Path.join(secret_dir, "signing-key"), "TOP_SECRET")

    # 1. Default `files` is a symlink pointing outside the template package
    default_link_tpl = Path.join(Templates.templates_dir(), "symlink-default")
    File.mkdir_p!(default_link_tpl)

    File.write!(
      Path.join(default_link_tpl, "template.json"),
      JSON.encode!(bundled_override_manifest("symlink-default", "1.0.0", "Symlink Default"))
    )

    File.ln_s!(secret_dir, Path.join(default_link_tpl, "files"))
    assert {:error, _, reason, _} = HalC2.Templates.Package.read(default_link_tpl)
    assert reason =~ "Symlinks"

    # 2. Custom `filesDir` with a symlinked intermediate directory
    custom_link_tpl = Path.join(Templates.templates_dir(), "symlink-custom")
    File.mkdir_p!(custom_link_tpl)

    File.write!(
      Path.join(custom_link_tpl, "template.json"),
      JSON.encode!(
        Map.put(
          bundled_override_manifest("symlink-custom", "1.0.0", "Symlink Custom"),
          "filesDir",
          "nested/assets"
        )
      )
    )

    File.mkdir_p!(Path.join(secret_dir, "assets"))
    File.ln_s!(secret_dir, Path.join(custom_link_tpl, "nested"))
    assert {:error, _, reason, _} = HalC2.Templates.Package.read(custom_link_tpl)
    assert reason =~ "Symlinks"

    # 3. Valid package whose `files` dir is replaced with a symlink after load
    swapped_tpl = Path.join(Templates.templates_dir(), "swapped-after-load")
    files_dir = Path.join(swapped_tpl, "files")
    File.mkdir_p!(files_dir)
    File.write!(Path.join(files_dir, "hello.txt"), "safe")

    File.write!(
      Path.join(swapped_tpl, "template.json"),
      JSON.encode!(bundled_override_manifest("swapped-after-load", "1.0.0", "Swapped"))
    )

    assert {:ok, manifest, _rev} = HalC2.Templates.Package.read(swapped_tpl)
    File.rm_rf!(files_dir)
    File.ln_s!(secret_dir, files_dir)

    target = Path.join(dir, "swapped-out")

    assert {:error, reason} =
             HalC2.Templates.Scaffold.create(
               %{manifest: manifest, dir: swapped_tpl, bundled?: false},
               %{
                 "name" => "Swapped App",
                 "directory" => target,
                 "runBootstrap" => false
               }
             )

    assert reason =~ "Symlinks"
    refute File.exists?(Path.join(target, "signing-key"))
  end

  @tag :tmp_dir
  test "rejects symlinked explicit target directory and world-writable non-sticky ancestors",
       %{dir: dir} do
    real_dir = Path.join(dir, "real-empty")
    File.mkdir_p!(real_dir)
    symlink_target = Path.join(dir, "link-target")
    File.ln_s!(real_dir, symlink_target)

    assert {:error, %{"_tag" => "TemplateCreateError", "message" => msg}} =
             Templates.handle("createApp", %{
               "templateId" => "desktop-app",
               "name" => "Link Target",
               "directory" => symlink_target,
               "runBootstrap" => false
             })

    assert msg =~ "symbolic link"

    shared_dir = Path.join(dir, "shared-777")
    File.mkdir_p!(shared_dir)
    File.chmod!(shared_dir, 0o777)

    on_exit(fn -> File.chmod(shared_dir, 0o755) end)

    shared_target = Path.join(shared_dir, "app")

    assert {:error, %{"_tag" => "TemplateCreateError", "message" => msg}} =
             Templates.handle("createApp", %{
               "templateId" => "desktop-app",
               "name" => "Shared Target",
               "directory" => shared_target,
               "runBootstrap" => false
             })

    assert msg =~ "world-writable"
    refute File.exists?(shared_target)

    # An existing empty 0o777 non-sticky target directory inside a normal parent is also rejected on POSIX
    shared_leaf = Path.join(dir, "leaf-777")
    File.mkdir_p!(shared_leaf)
    File.chmod!(shared_leaf, 0o777)
    on_exit(fn -> File.chmod(shared_leaf, 0o755) end)

    assert {:error, %{"_tag" => "TemplateCreateError", "message" => msg}} =
             Templates.handle("createApp", %{
               "templateId" => "desktop-app",
               "name" => "Shared Leaf",
               "directory" => shared_leaf,
               "runBootstrap" => false
             })

    assert msg =~ "world-writable"

    # On Windows Erlang synthesizes 0o040777 for writable directories, so the POSIX mode check is skipped
    prev_os = Application.get_env(:hal_c2, :os_type)
    Application.put_env(:hal_c2, :os_type, {:win32, :nt})

    on_exit(fn ->
      if is_nil(prev_os),
        do: Application.delete_env(:hal_c2, :os_type),
        else: Application.put_env(:hal_c2, :os_type, prev_os)
    end)

    win_target = Path.join(shared_dir, "win-app")

    assert {:ok, %{"workspaceRoot" => ^win_target}} =
             Templates.handle("createApp", %{
               "templateId" => "desktop-app",
               "name" => "Win App",
               "directory" => win_target,
               "runBootstrap" => false
             })
  end

  @tag :tmp_dir
  test "enforces Projects folder path rules upfront when creating an app", %{tmp_dir: dir} do
    # 1. Existing empty directory with a trailing space is preserved verbatim
    spaced = Path.join(dir, "spaced ")
    File.mkdir_p!(spaced)

    assert {:ok, created} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "desktop-app",
               "name" => "Spaced App",
               "directory" => spaced,
               "runBootstrap" => false
             })

    assert created["workspaceRoot"] == spaced
    assert File.exists?(Path.join(spaced, "mise.toml"))
    refute File.exists?(Path.join(dir, "spaced"))

    # 2. Relative directory is refused upfront without creating anything in CWD
    assert {:error, %{"_tag" => "TemplateCreateError", "message" => rel_msg}} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "desktop-app",
               "name" => "Rel App",
               "directory" => "relative-template-app",
               "runBootstrap" => false
             })

    assert rel_msg =~ "absolute path"

    # 3. MC's own data_dir is refused upfront before creating or writing anything
    mc_dir = HalC2.Paths.data_dir()
    existed_before? = File.exists?(mc_dir)

    assert {:error, %{"_tag" => "TemplateCreateError", "message" => mc_msg}} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "desktop-app",
               "name" => "MC Own Dir App",
               "directory" => mc_dir,
               "runBootstrap" => false
             })

    assert mc_msg =~ "MC's own directories"
    assert File.exists?(mc_dir) == existed_before?

    # 4. Already-owned empty project folder is refused upfront without writing files
    owned_empty = Path.join(dir, "owned-empty")
    File.mkdir_p!(owned_empty)

    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p-owned-empty",
               "title" => "Owned Empty",
               "workspaceRoot" => owned_empty
             })

    assert {:error, %{"_tag" => "TemplateCreateError", "message" => owned_msg}} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "desktop-app",
               "name" => "Dup App",
               "directory" => owned_empty,
               "runBootstrap" => false
             })

    assert owned_msg =~ "already belongs to project"
    assert File.ls!(owned_empty) == []
  end

  @tag :tmp_dir
  test "default folder claim skips registered project roots even if deleted on disk" do
    root = HalC2.NewProjects.root()
    first = Path.join(root, "ghost-app")
    File.mkdir_p!(first)

    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p-ghost",
               "title" => "Ghost App",
               "workspaceRoot" => first
             })

    File.rm_rf!(first)
    refute File.exists?(first)

    assert {:ok, res} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "desktop-app",
               "name" => "Ghost App",
               "runBootstrap" => false
             })

    assert res["workspaceRoot"] == Path.join(root, "ghost-app-2")
    assert File.exists?(Path.join(res["workspaceRoot"], "mise.toml"))
    refute File.exists?(first)
  end

  @tag :tmp_dir
  test "rejects template files containing .git segments, escapes Elixir interpolation, and handles TOML edge cases",
       %{dir: dir} do
    # 1. Slug validation rejects trailing newline
    refute HalC2.Templates.Package.valid_slug?("my-template\n")

    # 2. Manual template containing a .GIT path is rejected before writing files
    manual_dir = Path.join(Templates.templates_dir(), "bad-git-tpl")
    File.mkdir_p!(Path.join(manual_dir, "files/.GIT"))
    File.write!(Path.join(manual_dir, "files/README.md"), "# Should not be copied\n")
    File.write!(Path.join(manual_dir, "files/.GIT/config"), "[core]\n")

    File.write!(
      Path.join(manual_dir, "template.json"),
      JSON.encode!(%{
        "schemaVersion" => 1,
        "id" => "bad-git-tpl",
        "name" => "Bad Git Template",
        "version" => "1.0.0",
        "description" => "Contains a .GIT folder.",
        "category" => "other",
        "stack" => %{"summary" => "Test"},
        "filesDir" => "files"
      })
    )

    assert {:ok, _} = Rpc.handle("templates.rescan", %{})

    target = Path.join(dir, "tpl-git-reject")
    File.mkdir_p!(target)

    assert {:error, %{"_tag" => "TemplateCreateError", "message" => git_msg}} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "bad-git-tpl",
               "name" => "Bad Git App",
               "directory" => target,
               "runBootstrap" => false
             })

    assert git_msg =~ ".git"
    assert File.ls!(target) == []

    # 3. Elixir .ex files escape backslashes, double quotes, and #{ interpolation
    ex_target = Path.join(dir, "tpl-ex-esc")
    File.mkdir_p!(ex_target)

    assert {:ok, _} =
             Rpc.handle("templates.createApp", %{
               "templateId" => "hal-c2-plugin",
               "name" => ~S[My "#{System.halt()}" \ App],
               "directory" => ex_target,
               "runBootstrap" => false
             })

    plugin_ex = File.read!(Path.join(ex_target, "mc/plugin.ex"))
    assert {:ok, _ast} = Code.string_to_quoted(plugin_ex)
    assert plugin_ex =~ ~S[\"\#{System.halt()}\" \\ App]

    # 4. TOML merge: array-table boundary, quoted vs bare key deduplication, top-level key preservation
    toml = """
    min_version = "2024.1.0"

    [tools]
    "erlang" = "29.0"
    'elixir' = "1.20.2"

    [[hooks]]
    name = "postinstall"
    """

    merged =
      toml
      |> HalC2.Templates.Scaffold.merge_toml_section("tools", %{
        "erlang" => "28.0",
        "elixir" => "1.19.0",
        "rust" => "stable"
      })
      |> HalC2.Templates.Scaffold.merge_toml_section("settings", %{"experimental" => true})

    # Top-level min_version remains before any [section] header
    assert String.starts_with?(merged, ~s(min_version = "2024.1.0"))
    # Quoted existing keys are not duplicated; new key inserted before [[hooks]]
    assert length(Regex.scan(~r/"?erlang"?\s*=/, merged)) == 1
    assert length(Regex.scan(~r/'?elixir'?\s*=/, merged)) == 1
    assert merged =~ ~r/rust = "stable"\n\n\[\[hooks\]\]/
    assert merged =~ "[settings]\nexperimental = true"
  end

  defp start_zip_server(bytes) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, listen} =
           :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}])

         {:ok, port} = :inet.port(listen)
         send(test, {:zip_server_port, port})
         serve_zip(listen, bytes)
       end},
      id: make_ref()
    )

    port =
      receive do
        {:zip_server_port, port} -> port
      after
        5_000 -> raise "zip server did not start"
      end

    "http://127.0.0.1:#{port}/template.zip"
  end

  defp serve_zip(listen, bytes) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        {:ok, _req} = :gen_tcp.recv(socket, 0, 5_000)

        response =
          "HTTP/1.1 200 OK\r\n" <>
            "content-type: application/zip\r\n" <>
            "content-length: #{byte_size(bytes)}\r\n" <>
            "connection: close\r\n\r\n" <>
            bytes

        :ok = :gen_tcp.send(socket, response)
        :gen_tcp.close(socket)
        serve_zip(listen, bytes)

      {:error, _} ->
        :ok
    end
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

  # Constructs a minimal valid stored zip with a single entry whose central-directory
  # version_made_by upper byte is `host_os` and Unix external file mode is S_IFLNK (0120777).
  defp build_symlink_zip(name, host_os) do
    target = "/etc/passwd"
    crc = :erlang.crc32(target)
    size = byte_size(target)
    name_len = byte_size(name)

    local =
      <<0x04034B50::little-32, 20::little-16, 0::little-16, 0::little-16, 0::little-16,
        0::little-16, crc::little-32, size::little-32, size::little-32, name_len::little-16,
        0::little-16, name::binary, target::binary>>

    cd_offset = byte_size(local)
    version_made_by = Bitwise.bor(Bitwise.bsl(host_os, 8), 20)
    ext_attrs = Bitwise.bsl(0o120777, 16)

    central =
      <<0x02014B50::little-32, version_made_by::little-16, 20::little-16, 0::little-16,
        0::little-16, 0::little-16, 0::little-16, crc::little-32, size::little-32,
        size::little-32, name_len::little-16, 0::little-16, 0::little-16, 0::little-16,
        0::little-16, ext_attrs::little-32, 0::little-32, name::binary>>

    eocd =
      <<0x06054B50::little-32, 0::little-16, 0::little-16, 1::little-16, 1::little-16,
        byte_size(central)::little-32, cd_offset::little-32, 0::little-16>>

    local <> central <> eocd
  end
end
