defmodule HalC2.ProviderRoutesTest do
  use ExUnit.Case, async: false

  alias HalC2.Acp
  alias HalC2.Claude.Provider, as: ClaudeProvider
  alias HalC2.Codex.Home, as: CodexHome
  alias HalC2.Codex.Provider, as: CodexProvider
  alias HalC2.Environment
  alias HalC2.OpenShell.Review
  alias HalC2.Plugins
  alias HalC2.Plugins.Host
  alias HalC2.Plugins.ProviderRoutes
  alias HalC2.Settings

  @moduletag :tmp_dir
  @moduletag capture_log: true

  setup %{tmp_dir: tmp} do
    saved_env =
      for key <- [
            :home,
            :bundled_plugins,
            :bundled_packages,
            :settings_check_ms,
            :claude_command,
            :codex_command,
            :acp_commands
          ],
          do: {key, Application.fetch_env(:hal_c2, key)}

    saved_sys_codex_args = System.get_env("HAL_C2_CODEX_LAUNCH_ARGS")
    System.delete_env("HAL_C2_CODEX_LAUNCH_ARGS")
    # The checks here record the fake Codex's models, which outlive this file's processes.
    saved_codex_models = CodexProvider.listed_models("codex")

    Application.put_env(:hal_c2, :home, tmp)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, [])

    File.mkdir_p!(plugins_dir())

    start_supervised!(HalC2.Heir)
    start_supervised!(Settings)
    start_supervised!(ProviderRoutes)
    start_supervised!(Plugins)
    sync_plugins()

    on_exit(fn ->
      CodexProvider.record_models("codex", saved_codex_models)
      CodexProvider.record_check("codex", nil)

      if saved_sys_codex_args != nil,
        do: System.put_env("HAL_C2_CODEX_LAUNCH_ARGS", saved_sys_codex_args),
        else: System.delete_env("HAL_C2_CODEX_LAUNCH_ARGS")

      for {key, val} <- saved_env do
        case val do
          {:ok, v} -> Application.put_env(:hal_c2, key, v)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    %{tmp: tmp}
  end

  defp plugins_dir, do: Path.join(HalC2.Paths.data_dir(), "plugins")
  defp settings_path, do: Path.join(HalC2.Paths.config_dir(), "settings.json")

  defp install_plugin(id, opts \\ []) do
    version = Keyword.get(opts, :version, "1.0.0")
    permissions = Keyword.get(opts, :permissions, ["providers:configure"])
    dir = Path.join(plugins_dir(), id)
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "mc"))

    manifest = %{
      "id" => id,
      "name" => "Plugin #{id}",
      "version" => version,
      "apiVersion" => 1,
      "description" => "Test plugin #{id}",
      "permissions" => for(p <- permissions, do: %{"id" => p, "reason" => "Test."})
    }

    File.write!(Path.join(dir, "plugin.json"), JSON.encode!(manifest))

    File.write!(Path.join(dir, "mc/mod.ex"), """
    defmodule HalC2PluginTest.ProviderRoutes#{Macro.camelize(id)} do
      @behaviour HalC2.Plugins.Extension
      @impl true
      def call(_method, _input, _context), do: {:ok, %{}}
    end
    """)

    Plugins.rescan()
    sync_plugins()
  end

  defp enable_plugin(id, consent \\ ["providers:configure"]) do
    assert {:ok, _} = Plugins.handle("enable", %{"id" => id, "acceptPermissions" => consent})
    sync_plugins()
  end

  defp disable_plugin(id) do
    assert {:ok, _} = Plugins.handle("disable", %{"id" => id})
    sync_plugins()
  end

  defp claude, do: %{"driver" => "claudeAgent", "enabled" => true}

  defp under(dir, limits) do
    # The policy names providers this MC ships.
    Application.delete_env(:hal_c2, :bundled_plugins)
    HalC2.Test.Policy.deploy(dir, HalC2.Test.Policy.document(%{}, %{"limits" => limits}))
    :ok = HalC2.ManagedPolicy.load()
  end

  defp sync_plugins do
    _ = :sys.get_state(Plugins)
    :ok
  end

  describe "ProviderRoutes ETS store" do
    test "put, list, get, routed_by?, all, atomic replace, conflict preservation, and clear" do
      assert :ok = ProviderRoutes.mark_active("alpha")
      assert :ok = ProviderRoutes.mark_active("beta")
      assert ProviderRoutes.all() == %{}
      assert ProviderRoutes.get("claudeAgent") == nil
      refute ProviderRoutes.routed_by?("claudeAgent", "alpha")

      route_claude = %{
        "env" => %{
          "ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317",
          "ANTHROPIC_AUTH_TOKEN" => "tok-1",
          "ANTHROPIC_API_KEY" => ""
        },
        "label" => "CLIProxyAPI",
        "proxyBase" => "http://127.0.0.1:8317"
      }

      route_codex = %{
        "env" => %{"CLIPROXYAPI_KEY" => "tok-1"},
        "prependLaunchArgs" => ["-c", "model_provider=cliproxyapi"],
        "appendLaunchArgs" => ["--extra"],
        "label" => "CLIProxyAPI"
      }

      assert {:ok, %{"routed" => ["claudeAgent", "codex"], "conflicts" => %{}},
              ["claudeAgent", "codex"]} =
               ProviderRoutes.put("alpha", %{
                 "claudeAgent" => route_claude,
                 "codex" => route_codex
               })

      assert ProviderRoutes.routed_by?("claudeAgent", "alpha")
      assert %{plugin_id: "alpha", route: stored} = ProviderRoutes.get("claudeAgent")
      assert stored["env"]["ANTHROPIC_API_KEY"] == ""
      assert stored["prependLaunchArgs"] == []
      assert stored["appendLaunchArgs"] == []
      assert stored["label"] == "CLIProxyAPI"
      assert stored["proxyBase"] == "http://127.0.0.1:8317"

      # Conflict: beta tries to take claudeAgent (owned by alpha) + opencode (free)
      assert {:ok,
              %{
                "routed" => ["opencode"],
                "conflicts" => %{"claudeAgent" => "already routed by plugin alpha"}
              }, ["opencode"]} =
               ProviderRoutes.put("beta", %{
                 "claudeAgent" => %{"env" => %{"ANTHROPIC_BASE_URL" => "http://other"}},
                 "opencode" => %{"env" => %{"OPENAI_BASE_URL" => "http://other"}}
               })

      assert ProviderRoutes.routed_by?("claudeAgent", "alpha")
      assert ProviderRoutes.routed_by?("opencode", "beta")

      # Atomic replace: alpha drops codex and keeps claudeAgent unchanged
      assert {:ok, %{"routed" => ["claudeAgent"], "conflicts" => %{}}, ["codex"]} =
               ProviderRoutes.put("alpha", %{"claudeAgent" => route_claude})

      assert ProviderRoutes.get("codex") == nil
      assert Map.keys(ProviderRoutes.list("alpha")) == ["claudeAgent"]

      # Clear alpha only removes alpha's routes
      assert {:ok, %{"cleared" => ["claudeAgent"]}} = ProviderRoutes.clear("alpha")
      assert ProviderRoutes.get("claudeAgent") == nil
      assert ProviderRoutes.routed_by?("opencode", "beta")
    end

    @tag :tmp_dir
    test "a provider whose start the machine's policy decides has no route", %{tmp_dir: dir} do
      route = %{"env" => %{"ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317"}}
      {:ok, _} = HalC2.Settings.update(&put_in(&1, ["providerInstances"], %{"work" => claude()}))
      sync_plugins()
      assert :ok = ProviderRoutes.mark_active("alpha")
      routes = %{"claudeAgent" => route, "work" => route, "codex" => route}
      assert {:ok, _, _} = ProviderRoutes.put("alpha", routes)
      assert routes |> Map.keys() |> Enum.all?(&ProviderRoutes.get/1)

      lock = %{"instances" => %{"claudeAgent" => %{"locked" => true, "binaryPath" => "/c"}}}
      under(dir, %{"providers" => lock})
      assert ProviderRoutes.get("claudeAgent") == nil
      assert ProviderRoutes.get("work") == nil
      assert ProviderRoutes.models("work") == nil
      assert Map.keys(ProviderRoutes.all()) == ["codex"]

      under(dir, %{"maxRuntimeMode" => "auto"})
      assert ProviderRoutes.all() == %{}
    end

    test "validates inputs strictly while preserving empty string env values" do
      assert :ok = ProviderRoutes.mark_active("alpha")
      assert {:error, _} = ProviderRoutes.put("alpha", %{"" => %{"env" => %{}}})

      assert {:error, _} =
               ProviderRoutes.put("alpha", %{"codex" => %{"env" => %{"FOO=BAR" => "1"}}})

      assert {:error, _} = ProviderRoutes.put("alpha", %{"codex" => %{"env" => %{" BAD" => "1"}}})

      assert {:error, _} =
               ProviderRoutes.put("alpha", %{
                 "codex" => %{"env" => %{String.duplicate("A", 129) => "1"}}
               })

      assert {:error, _} =
               ProviderRoutes.put("alpha", %{"codex" => %{"env" => %{"GOOD" => "bad\0val"}}})

      assert {:error, _} =
               ProviderRoutes.put("alpha", %{
                 "codex" => %{"prependLaunchArgs" => ["ok", "bad\0arg"]}
               })

      assert {:error, _} =
               ProviderRoutes.put("alpha", %{"codex" => %{"appendLaunchArgs" => ["bad\0arg"]}})

      assert {:error, _} = ProviderRoutes.put("alpha", %{"plugin_foo_bar" => %{"env" => %{}}})
      assert {:error, _} = ProviderRoutes.put("alpha", %{"codex" => "not-a-map"})
      assert {:error, _} = ProviderRoutes.put("alpha", %{"codex" => %{"env" => %{"K" => 123}}})
      assert {:error, _} = ProviderRoutes.put("alpha", %{"codex" => %{"env" => %{"" => "v"}}})

      assert {:error, _} =
               ProviderRoutes.put("alpha", %{"codex" => %{"prependLaunchArgs" => [1]}})

      assert {:error, _} = ProviderRoutes.put("alpha", %{"codex" => %{"appendLaunchArgs" => "x"}})
      assert {:error, _} = ProviderRoutes.put("alpha", %{"codex" => %{"label" => 42}})
      assert {:error, _} = ProviderRoutes.put("alpha", %{"codex" => %{"proxyBase" => 42}})

      assert {:ok, %{"routed" => ["claudeAgent"], "conflicts" => %{}}, ["claudeAgent"]} =
               ProviderRoutes.put("alpha", %{
                 "claudeAgent" => %{"env" => %{"ANTHROPIC_API_KEY" => ""}}
               })
    end

    test "rejects inactive plugins atomically inside GenServer.call and fails closed across restarts" do
      assert {:error, msg} =
               ProviderRoutes.put("inactive", %{
                 "claudeAgent" => %{"env" => %{"ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317"}}
               })

      assert msg =~ "not active"
      assert ProviderRoutes.get("claudeAgent") == nil

      install_plugin("alpha")
      enable_plugin("alpha")

      assert {:ok, %{"routed" => ["claudeAgent"], "conflicts" => %{}}} =
               Host.provider_routes("alpha", "put", %{
                 "routes" => %{
                   "claudeAgent" => %{"env" => %{"ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317"}}
                 }
               })

      stop_supervised!(ProviderRoutes)
      start_supervised!(ProviderRoutes)
      sync_plugins()

      assert {:error, _} =
               ProviderRoutes.put("inactive", %{
                 "claudeAgent" => %{"env" => %{"ANTHROPIC_BASE_URL" => "http://127.0.0.1:9999"}}
               })

      assert {:ok, %{"routed" => ["claudeAgent"], "conflicts" => %{}}} =
               Host.provider_routes("alpha", "put", %{
                 "routes" => %{
                   "claudeAgent" => %{"env" => %{"ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317"}}
                 }
               })
    end

    test "gracefully handles unstarted ProviderRoutes server without :noproc" do
      stop_supervised!(ProviderRoutes)
      assert ProviderRoutes.get("claudeAgent") == nil
      assert ProviderRoutes.list("alpha") == %{}
      assert ProviderRoutes.all() == %{}
      refute ProviderRoutes.routed_by?("claudeAgent", "alpha")
      assert {:ok, %{"cleared" => []}} = ProviderRoutes.clear("alpha")
      assert {:error, _} = ProviderRoutes.put("alpha", %{"claudeAgent" => %{}})
    end
  end

  describe "Host.provider_routes/3 permissions, validation, targets, and zero settings persistence" do
    test "gates all methods by providers:configure and never writes routes to settings.json" do
      install_plugin("ungranted", permissions: ["threads:read"])
      enable_plugin("ungranted", ["threads:read"])

      assert {:error, _} = Host.provider_routes("ungranted", "list")
      assert {:error, _} = Host.provider_routes("ungranted", "targets")
      assert {:error, _} = Host.provider_routes("ungranted", "clear")
      assert {:error, _} = Host.provider_routes("ungranted", "put", %{"routes" => %{}})

      install_plugin("alpha")
      enable_plugin("alpha")

      # Add a user instance + an acpRegistry user instance + a plugin-added instance
      assert {:ok, _} =
               Settings.update(fn s ->
                 Map.put(s, "providerInstances", %{
                   "claude-work" => %{
                     "driver" => "claudeAgent",
                     "displayName" => "Claude Work",
                     "enabled" => true,
                     "environment" => [
                       %{"name" => "ANTHROPIC_API_KEY", "value" => "sk-user-key"}
                     ]
                   },
                   "gemini-local" => %{
                     "driver" => "acpRegistry",
                     "displayName" => "Gemini CLI",
                     "enabled" => true,
                     "config" => %{"agentId" => "gemini"}
                   }
                 })
               end)

      assert {:ok, %{"instanceId" => plugin_inst}} =
               Host.provider_instances("alpha", "put", %{
                 "name" => "claude",
                 "instance" => %{
                   "driver" => "claudeAgent",
                   "displayName" => "Alpha Claude",
                   "enabled" => true
                 }
               })

      disk_before = File.read!(settings_path())
      mem_before = Settings.settings()

      # Targets lists built-ins + user instances (including acpRegistry agentId) and excludes plugin instances
      assert {:ok, %{"targets" => targets}} = Host.provider_routes("alpha", "targets")
      target_ids = Enum.map(targets, & &1["instanceId"])

      assert "claudeAgent" in target_ids
      assert "codex" in target_ids
      assert "opencode" in target_ids
      assert "pi" in target_ids
      assert "claude-work" in target_ids
      assert "gemini-local" in target_ids
      refute plugin_inst in target_ids

      gemini = Enum.find(targets, &(&1["instanceId"] == "gemini-local"))
      assert gemini["driver"] == "acpRegistry"
      assert gemini["agentId"] == "gemini"
      assert gemini["displayName"] == "Gemini CLI"
      assert is_boolean(gemini["installed"])
      assert is_boolean(gemini["enabled"])

      # Plugin-added target is rejected
      assert {:error, _} =
               Host.provider_routes("alpha", "put", %{
                 "routes" => %{plugin_inst => %{"env" => %{"FOO" => "bar"}}}
               })

      # Put routes for local instances
      assert {:ok, %{"routed" => ["claude-work", "claudeAgent"], "conflicts" => %{}}} =
               Host.provider_routes("alpha", "put", %{
                 "routes" => %{
                   "claudeAgent" => %{
                     "env" => %{
                       "ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317",
                       "ANTHROPIC_API_KEY" => ""
                     },
                     "label" => "CLIProxyAPI",
                     "proxyBase" => "http://127.0.0.1:8317"
                   },
                   "claude-work" => %{
                     "env" => %{
                       "ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317",
                       "ANTHROPIC_API_KEY" => ""
                     },
                     "label" => "CLIProxyAPI"
                   }
                 }
               })

      # settings.json and in-memory Settings are untouched!
      assert File.read!(settings_path()) == disk_before
      assert Settings.settings() == mem_before

      assert {:ok, %{"routes" => routes}} = Host.provider_routes("alpha", "list")
      assert Enum.sort(Map.keys(routes)) == ["claude-work", "claudeAgent"]

      # Clear removes them cleanly
      assert {:ok, %{"cleared" => ["claude-work", "claudeAgent"]}} =
               Host.provider_routes("alpha", "clear")

      assert {:ok, %{"routes" => %{}}} = Host.provider_routes("alpha", "list")
    end
  end

  describe "auto-cleanup on plugin lifecycle" do
    test "clears routes when plugin is disabled, uninstalled, or updated without providers:configure" do
      install_plugin("alpha")
      enable_plugin("alpha")

      assert {:ok, %{"routed" => ["claudeAgent"], "conflicts" => %{}}} =
               Host.provider_routes("alpha", "put", %{
                 "routes" => %{
                   "claudeAgent" => %{"env" => %{"ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317"}}
                 }
               })

      assert ProviderRoutes.routed_by?("claudeAgent", "alpha")

      # 1. Disable clears routes and refuses new puts from disabled plugin
      disable_plugin("alpha")
      assert ProviderRoutes.get("claudeAgent") == nil

      assert {:error, _} =
               Host.provider_routes("alpha", "put", %{
                 "routes" => %{
                   "claudeAgent" => %{"env" => %{"ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317"}}
                 }
               })

      # Re-enable and re-route
      enable_plugin("alpha")

      assert {:ok, %{"routed" => ["codex"], "conflicts" => %{}}} =
               Host.provider_routes("alpha", "put", %{
                 "routes" => %{
                   "codex" => %{"prependLaunchArgs" => ["-c", "model_provider=proxy"]}
                 }
               })

      assert ProviderRoutes.routed_by?("codex", "alpha")

      # 2. Reload dropping providers:configure clears routes
      install_plugin("alpha", version: "2.0.0", permissions: ["threads:read"])
      assert ProviderRoutes.get("codex") == nil

      # Re-install with permission, re-enable, re-route
      install_plugin("alpha", version: "3.0.0", permissions: ["providers:configure"])
      enable_plugin("alpha")

      assert {:ok, %{"routed" => ["opencode"], "conflicts" => %{}}} =
               Host.provider_routes("alpha", "put", %{
                 "routes" => %{
                   "opencode" => %{"env" => %{"OPENAI_BASE_URL" => "http://127.0.0.1:8317"}}
                 }
               })

      assert ProviderRoutes.routed_by?("opencode", "alpha")

      # 3. Uninstall clears routes
      File.rm_rf!(Path.join(plugins_dir(), "alpha"))
      Plugins.rescan()
      sync_plugins()
      assert ProviderRoutes.get("opencode") == nil
    end
  end

  describe "runtime resolution and transparency hooks" do
    test "Settings.instance_env, CodexHome.instance_env, Acp.instance_env, and launch_args overlay routes cleanly" do
      assert {:ok, _} =
               Settings.update(fn s ->
                 s
                 |> put_in(["providers"], %{
                   "claudeAgent" => %{"launchArgs" => "--verbose"},
                   "codex" => %{"launchArgs" => "--profile base"}
                 })
                 |> Map.put("providerInstances", %{
                   "claude-work" => %{
                     "driver" => "claudeAgent",
                     "enabled" => true,
                     "environment" => [
                       %{"name" => "ANTHROPIC_API_KEY", "value" => "sk-original"},
                       %{"name" => "CUSTOM_KEEP", "value" => "keep-me"}
                     ],
                     "config" => %{
                       "launchArgs" => "--max-turns 5"
                     }
                   },
                   "opencode-work" => %{
                     "driver" => "opencode",
                     "enabled" => true,
                     "environment" => [
                       %{"name" => "OPENAI_API_KEY", "value" => "sk-open-orig"},
                       %{"name" => "OPENCODE_KEEP", "value" => "yes"}
                     ]
                   }
                 })
               end)

      # A settings save makes HalC2.Plugins re-sync the active set; let that land first
      # so it cannot take back the mark below.
      sync_plugins()
      assert :ok = ProviderRoutes.mark_active("cliproxyapi")

      assert {:ok, _, _} =
               ProviderRoutes.put("cliproxyapi", %{
                 "claude-work" => %{
                   "env" => %{
                     "ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317",
                     "ANTHROPIC_AUTH_TOKEN" => "proxy-tok",
                     "ANTHROPIC_API_KEY" => ""
                   },
                   "prependLaunchArgs" => ["--prepend-flag"],
                   "appendLaunchArgs" => ["--append-flag"],
                   "label" => "CLIProxyAPI"
                 },
                 "codex" => %{
                   "env" => %{"CLIPROXYAPI_KEY" => "proxy-tok"},
                   "prependLaunchArgs" => ["-c", "model_provider=cliproxyapi"],
                   "appendLaunchArgs" => ["-c", "foo=bar"],
                   "label" => "CLIProxyAPI"
                 },
                 "opencode-work" => %{
                   "env" => %{
                     "OPENAI_BASE_URL" => "http://127.0.0.1:8317/v1",
                     "OPENAI_API_KEY" => ""
                   }
                 }
               })

      # Settings.instance_env merges and preserves ""
      claude_env = Settings.instance_env("claude-work")
      assert claude_env["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:8317"
      assert claude_env["ANTHROPIC_AUTH_TOKEN"] == "proxy-tok"
      assert claude_env["ANTHROPIC_API_KEY"] == ""
      assert claude_env["CUSTOM_KEEP"] == "keep-me"

      # Claude home_path stays untouched
      assert ClaudeProvider.home_path("claude-work") == nil

      # Claude launch_args prepends and appends without touching settings
      assert {:ok, ["--prepend-flag", "--max-turns", "5", "--append-flag"]} =
               ClaudeProvider.launch_args("claude-work")

      # Codex env and launch_args
      codex_env = Map.new(CodexHome.instance_env("codex"))
      assert codex_env["CLIPROXYAPI_KEY"] == "proxy-tok"

      assert {:ok, ["-c", "model_provider=cliproxyapi", "--profile", "base", "-c", "foo=bar"]} =
               CodexProvider.launch_args("codex")

      # ACP instance_env merges and preserves ""
      acp_env = Map.new(Acp.instance_env("opencode-work"))
      assert acp_env["OPENAI_BASE_URL"] == "http://127.0.0.1:8317/v1"
      assert acp_env["OPENAI_API_KEY"] == ""
      assert acp_env["OPENCODE_KEEP"] == "yes"

      # Clearing restores original settings immediately
      assert {:ok, _} = ProviderRoutes.clear("cliproxyapi")
      assert Settings.instance_env("claude-work")["ANTHROPIC_API_KEY"] == "sk-original"
      refute Map.has_key?(Settings.instance_env("claude-work"), "ANTHROPIC_BASE_URL")
      assert {:ok, ["--max-turns", "5"]} = ClaudeProvider.launch_args("claude-work")
      assert {:ok, ["--profile", "base"]} = CodexProvider.launch_args("codex")
      assert Map.new(Acp.instance_env("opencode-work"))["OPENAI_API_KEY"] == "sk-open-orig"
    end

    test "a route's launch arguments stay options beside the user's plain words" do
      {:ok, _} =
        Settings.update(
          &Map.put(&1, "providers", %{"claudeAgent" => %{"launchArgs" => "--max-turns 5 -- hi"}})
        )

      sync_plugins()
      assert :ok = ProviderRoutes.mark_active("cliproxyapi")

      assert {:ok, _, _} =
               ProviderRoutes.put("cliproxyapi", %{
                 "claudeAgent" => %{
                   "prependLaunchArgs" => ["--first"],
                   "appendLaunchArgs" => ["--last"]
                 }
               })

      assert {:ok, ["--first", "--max-turns", "5", "--last", "--", "hi"]} =
               ClaudeProvider.launch_args("claudeAgent")
    end

    test "a route's GROK_HOME in the user's home reaches Grok as a folder" do
      assert :ok = ProviderRoutes.mark_active("cliproxyapi")
      route = %{"env" => %{"GROK_HOME" => "~/.grok-work"}}

      assert {:ok, _, _} =
               ProviderRoutes.put("cliproxyapi", %{"grok" => route, "opencode" => route})

      home = Path.join(HalC2.Paths.user_home(), ".grok-work")
      assert Map.new(Acp.instance_env("grok"))["GROK_HOME"] == home
      assert Map.new(Acp.instance_env("opencode"))["GROK_HOME"] == "~/.grok-work"
    end

    test "Environment.providers/0 exposes non-sensitive routedBy metadata and Claude custom model capabilities",
         %{tmp: tmp} do
      fake_claude = Path.join(tmp, "fake-claude")
      File.write!(fake_claude, "#!/bin/sh\necho 2.1.77\n")
      File.chmod!(fake_claude, 0o755)
      Application.put_env(:hal_c2, :claude_command, [fake_claude])
      Application.put_env(:hal_c2, :bundled_plugins, [HalC2.Plugins.Bundled.Claude])
      install_plugin("cliproxyapi")
      enable_plugin("cliproxyapi")

      assert {:ok, _} =
               Settings.update(fn s ->
                 put_in(s, ["providers"], %{
                   "claudeAgent" => %{
                     "enabled" => true,
                     "customModels" => [
                       "claude-opus-4-6-proxy",
                       "claude-opus-4-6-proxy[1m]",
                       "custom-router-model"
                     ]
                   }
                 })
               end)

      sync_plugins()

      assert {:ok, %{"routed" => ["claudeAgent"], "conflicts" => %{}}} =
               Host.provider_routes("cliproxyapi", "put", %{
                 "routes" => %{
                   "claudeAgent" => %{
                     "env" => %{
                       "ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317",
                       "ANTHROPIC_AUTH_TOKEN" => "super-secret-token"
                     },
                     "prependLaunchArgs" => ["--secret-arg"],
                     "label" => "CLIProxyAPI",
                     "proxyBase" => "http://127.0.0.1:8317"
                   }
                 }
               })

      providers = Environment.providers()
      claude = Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))
      assert claude != nil

      assert claude["routedBy"] == %{
               "pluginId" => "cliproxyapi",
               "label" => "CLIProxyAPI",
               "proxyBase" => "http://127.0.0.1:8317"
             }

      # Ensure secrets and launchArgs are NOT leaked in routedBy
      refute Map.has_key?(claude["routedBy"], "env")
      refute Map.has_key?(claude["routedBy"], "prependLaunchArgs")
      refute inspect(claude["routedBy"]) =~ "super-secret-token"

      # Custom models on claudeAgent get capabilities (manifest prefix match + effort fallback)
      opus_custom = Enum.find(claude["models"], &(&1["slug"] == "claude-opus-4-6-proxy"))
      assert opus_custom["isCustom"] == true
      opus_ids = Enum.map(opus_custom["capabilities"]["optionDescriptors"], & &1["id"])
      assert "effort" in opus_ids

      # Already-suffixed prefix custom model drops contextWindow and does not double-suffix on launch
      suffixed_custom = Enum.find(claude["models"], &(&1["slug"] == "claude-opus-4-6-proxy[1m]"))
      assert suffixed_custom["isCustom"] == true
      suffixed_ids = Enum.map(suffixed_custom["capabilities"]["optionDescriptors"], & &1["id"])
      assert "effort" in suffixed_ids
      refute "contextWindow" in suffixed_ids

      assert %{model: "claude-opus-4-6-proxy[1m]", effort: "high"} =
               ClaudeProvider.launch(
                 "claude-opus-4-6-proxy[1m]",
                 %{"effort" => "high", "contextWindow" => "1m"},
                 "claudeAgent"
               )

      # Unmatched custom model only advertises what launch/3 actually honors: the CLI effort
      # levels, and the thinking switch, which it passes on as `alwaysThinkingEnabled`.
      generic_custom = Enum.find(claude["models"], &(&1["slug"] == "custom-router-model"))
      assert generic_custom["isCustom"] == true
      generic_descriptors = generic_custom["capabilities"]["optionDescriptors"]
      assert Enum.map(generic_descriptors, & &1["id"]) == ["effort", "thinking"]
      effort_desc = hd(generic_descriptors)
      assert Enum.map(effort_desc["options"], & &1["id"]) == ~w(low medium high xhigh max)

      # Clearing route removes routedBy
      assert {:ok, _} = ProviderRoutes.clear("cliproxyapi")
      claude_after = Enum.find(Environment.providers(), &(&1["instanceId"] == "claudeAgent"))
      refute Map.has_key?(claude_after, "routedBy")
    end

    test "OpenShell.Review recognizes a cliproxyapi-routed local instance as proxied" do
      saved_key = System.get_env("ANTHROPIC_API_KEY")
      System.delete_env("ANTHROPIC_API_KEY")

      on_exit(fn ->
        if saved_key != nil,
          do: System.put_env("ANTHROPIC_API_KEY", saved_key),
          else: System.delete_env("ANTHROPIC_API_KEY")
      end)

      # Unrouted without API key fails closed
      assert {:error, _} = Review.route("claudeAgent")

      # A settings save makes HalC2.Plugins re-sync the active set; let that land first
      # so it cannot take back the mark below.
      sync_plugins()
      assert :ok = ProviderRoutes.mark_active("cliproxyapi")

      assert {:ok, _, _} =
               ProviderRoutes.put("cliproxyapi", %{
                 "claudeAgent" => %{
                   "env" => %{
                     "ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317",
                     "ANTHROPIC_AUTH_TOKEN" => "proxy-review-key",
                     "ANTHROPIC_API_KEY" => ""
                   },
                   "label" => "CLIProxyAPI",
                   "proxyBase" => "http://127.0.0.1:8317"
                 }
               })

      assert :ok = Review.route("claudeAgent")
    end

    test "Acp.command, Pi.launch, and Muse.launch honor route prependLaunchArgs and appendLaunchArgs" do
      # A settings save makes HalC2.Plugins re-sync the active set; let that land first
      # so it cannot take back the mark below.
      sync_plugins()
      assert :ok = ProviderRoutes.mark_active("cliproxyapi")

      assert {:ok, _, _} =
               ProviderRoutes.put("cliproxyapi", %{
                 "opencode" => %{
                   "env" => %{"OPENAI_BASE_URL" => "http://127.0.0.1:8317/v1"},
                   "prependLaunchArgs" => ["--pre-flag"],
                   "appendLaunchArgs" => ["--post-flag"]
                 },
                 "pi" => %{
                   "env" => %{"OPENAI_BASE_URL" => "http://127.0.0.1:8317/v1"},
                   "prependLaunchArgs" => ["--provider", "openai"],
                   "appendLaunchArgs" => ["--no-extensions"]
                 },
                 "muse" => %{
                   "env" => %{"OPENAI_BASE_URL" => "http://127.0.0.1:8317/v1"},
                   "prependLaunchArgs" => ["--pre-muse"],
                   "appendLaunchArgs" => ["--post-muse"]
                 }
               })

      assert {:ok, oc_argv, oc_env} = Acp.command("opencode")
      assert "--pre-flag" in oc_argv
      assert List.last(oc_argv) == "--post-flag"
      assert {"OPENAI_BASE_URL", "http://127.0.0.1:8317/v1"} in oc_env

      assert {:ok, pi_argv, pi_env} = HalC2.Pi.launch("pi")
      assert "--provider" in pi_argv
      assert "openai" in pi_argv
      assert "--no-extensions" in pi_argv
      assert {"OPENAI_BASE_URL", "http://127.0.0.1:8317/v1"} in pi_env

      assert {:ok, muse_argv, muse_env} = HalC2.Muse.launch("muse")
      assert "--pre-muse" in muse_argv
      assert List.last(muse_argv) == "--post-muse"
      assert {"OPENAI_BASE_URL", "http://127.0.0.1:8317/v1"} in muse_env
    end
  end

  describe "the models a plugin's proxy serves" do
    @opus %{"slug" => "claude-opus-5-6", "name" => "Claude Opus 5.6", "isLegacy" => false}
    @alias_env %{
      "ANTHROPIC_DEFAULT_OPUS_MODEL" => "claude-opus-5-6",
      "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME" => "Opus 5.6"
    }

    setup do
      sync_plugins()
      :ok = ProviderRoutes.mark_active("cliproxyapi")
    end

    test "are replaced as a set, say what changed, and leave with their plugin" do
      served = %{"models" => [@opus], "env" => @alias_env}

      assert {:ok, %{models: ["claude-work"], env: ["claude-work"]}} =
               ProviderRoutes.put_models("cliproxyapi", %{"claude-work" => served})

      assert ProviderRoutes.models("claude-work") == served

      assert {:ok, %{models: [], env: []}} =
               ProviderRoutes.put_models("cliproxyapi", %{"claude-work" => served})

      assert {:ok, %{models: ["claude-work", "codex"], env: ["claude-work"]}} =
               ProviderRoutes.put_models("cliproxyapi", %{"codex" => %{"models" => [@opus]}})

      assert ProviderRoutes.models("claude-work") == nil

      # Models are not routes.
      assert ProviderRoutes.all() == %{}
      assert ProviderRoutes.list("cliproxyapi") == %{}

      assert {:ok, _} = ProviderRoutes.deactivate("cliproxyapi")
      assert ProviderRoutes.models("codex") == nil
      assert {:error, _} = ProviderRoutes.put_models("cliproxyapi", %{"claude-work" => served})
    end

    test "are refused when malformed, with the set before kept" do
      served = %{"models" => [@opus], "env" => %{}}
      assert {:ok, _} = ProviderRoutes.put_models("cliproxyapi", %{"codex" => served})

      for bad <- [
            %{"codex" => %{}},
            %{"codex" => %{"models" => [%{"slug" => "x"}]}},
            %{"codex" => %{"models" => [%{"slug" => " ", "name" => "X"}]}},
            %{"codex" => %{"models" => [@opus], "env" => %{"A" => 1}}}
          ] do
        assert {:error, message} = ProviderRoutes.put_models("cliproxyapi", bad)
        assert is_binary(message)
      end

      assert ProviderRoutes.models("codex") == served
    end

    test "are listed only for an instance the plugin routes, and go with the route" do
      install_plugin("cliproxyapi")
      enable_plugin("cliproxyapi")
      route = %{"env" => %{"ANTHROPIC_BASE_URL" => "http://127.0.0.1:8317"}}

      assert {:ok, %{"routed" => ["claudeAgent"]}} =
               Host.provider_routes("cliproxyapi", "put", %{"routes" => %{"claudeAgent" => route}})

      served = %{"models" => [@opus], "env" => @alias_env}
      models = %{"claudeAgent" => served, "codex" => served}

      assert {:ok, %{"listed" => ["claudeAgent"]}} =
               Host.provider_routes("cliproxyapi", "putModels", %{"models" => models})

      assert ProviderRoutes.models("codex") == nil
      env = Settings.instance_env("claudeAgent")
      assert env["ANTHROPIC_DEFAULT_OPUS_MODEL"] == "claude-opus-5-6"
      assert env["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:8317"

      assert {:ok, _} = Host.provider_routes("cliproxyapi", "clear")
      assert ProviderRoutes.models("claudeAgent") == nil
      refute Map.has_key?(Settings.instance_env("claudeAgent"), "ANTHROPIC_DEFAULT_OPUS_MODEL")
    end

    test "give their variables to an instance under the user's own" do
      own = [%{"name" => "ANTHROPIC_DEFAULT_OPUS_MODEL", "value" => "claude-opus-5-5"}]

      assert {:ok, _} =
               Settings.update(
                 &Map.put(&1, "providerInstances", %{
                   "claude-work" => %{"driver" => "claudeAgent", "environment" => own}
                 })
               )

      sync_plugins()
      :ok = ProviderRoutes.mark_active("cliproxyapi")
      env = Map.put(@alias_env, "ANTHROPIC_DEFAULT_HAIKU_MODEL", "claude-haiku-5-5")

      assert {:ok, _} =
               ProviderRoutes.put_models("cliproxyapi", %{
                 "claude-work" => %{"models" => [@opus], "env" => env}
               })

      # Nor does the proxy's name label the model the user chose.
      assert Settings.instance_env("claude-work") == %{
               "ANTHROPIC_DEFAULT_OPUS_MODEL" => "claude-opus-5-5",
               "ANTHROPIC_DEFAULT_HAIKU_MODEL" => "claude-haiku-5-5"
             }
    end

    test "follow the ones Codex lists, each once", %{tmp_dir: tmp} do
      path =
        write_fake_codex(tmp, "fake-codex-served", [
          %{"id" => "gpt-6-codex", "displayName" => "GPT-6 Codex", "isDefault" => true}
        ])

      assert {:ok, _} =
               Settings.update(
                 &Map.put(&1, "providerInstances", %{
                   "codex-served" => %{
                     "driver" => "codex",
                     "enabled" => true,
                     "config" => %{"binaryPath" => path}
                   }
                 })
               )

      sync_plugins()
      :ok = ProviderRoutes.mark_active("cliproxyapi")
      assert :ok = CodexProvider.load("codex-served")
      assert [%{"slug" => slug, "name" => name}] = CodexProvider.entry("codex-served")["models"]

      known = %{"slug" => slug, "name" => "The proxy's name", "isLegacy" => false}
      newer = %{"slug" => "gpt-9", "name" => "GPT-9", "isLegacy" => false}

      assert {:ok, _} =
               ProviderRoutes.put_models("cliproxyapi", %{
                 "codex-served" => %{"models" => [known, newer]}
               })

      assert [%{"slug" => ^slug, "name" => ^name}, %{"slug" => "gpt-9", "name" => "GPT-9"}] =
               CodexProvider.entry("codex-served")["models"]
    end

    # What the login of the machine's own Codex may use says nothing of the proxy's.
    test "borrow no cyber access programs from the machine's own Codex", %{tmp_dir: tmp} do
      own =
        write_fake_codex(tmp, "fake-codex-own", [
          %{
            "model" => "gpt-6-luna",
            "supportedReasoningEfforts" => [%{"reasoningEffort" => "high"}],
            "availableAccessPrograms" => %{"cyber" => ["standard", "daybreakBlue"]}
          }
        ])

      bare = write_fake_codex(tmp, "fake-codex-bare", [%{"model" => "gpt-5.5"}])
      Application.put_env(:hal_c2, :codex_command, [own, "app-server"])

      served = %{
        "codex-served" => %{"driver" => "codex", "config" => %{"binaryPath" => bare}}
      }

      assert {:ok, _} = Settings.update(&Map.put(&1, "providerInstances", served))
      sync_plugins()
      :ok = ProviderRoutes.mark_active("cliproxyapi")
      assert :ok = CodexProvider.load("codex")
      assert :ok = CodexProvider.load("codex-served")
      luna = %{"slug" => "gpt-6-luna", "name" => "Luna", "isLegacy" => false}

      assert {:ok, _} =
               ProviderRoutes.put_models("cliproxyapi", %{
                 "codex-served" => %{"models" => [luna]}
               })

      assert CodexProvider.cyber_access_program("codex", "gpt-6-luna", nil) == "standard"

      assert %{"capabilities" => %{"optionDescriptors" => [%{"id" => "reasoningEffort"}]}} =
               Enum.find(
                 CodexProvider.entry("codex-served")["models"],
                 &(&1["slug"] == "gpt-6-luna")
               )
    end

    # Its models came from the machine's own login before a plugin sent it to a proxy.
    test "offer no cyber access programs its own check listed once a plugin routes it", %{
      tmp_dir: tmp
    } do
      own =
        write_fake_codex(tmp, "fake-codex-own", [
          %{
            "model" => "gpt-6-luna",
            "supportedReasoningEfforts" => [%{"reasoningEffort" => "high"}],
            "serviceTiers" => [%{"id" => "priority", "name" => "Fast", "description" => ""}],
            "availableAccessPrograms" => %{"cyber" => ["standard", "daybreakBlue"]}
          }
        ])

      Application.put_env(:hal_c2, :codex_command, [own, "app-server"])
      assert :ok = CodexProvider.load("codex")

      offered = fn ->
        [%{"capabilities" => %{"optionDescriptors" => descriptors}}] =
          CodexProvider.entry("codex")["models"]

        Enum.map(descriptors, & &1["id"])
      end

      assert offered.() == ~w(reasoningEffort serviceTier cyberAccessProgram)
      assert CodexProvider.cyber_access_program("codex", "gpt-6-luna", "daybreakBlue") != nil

      sync_plugins()
      :ok = ProviderRoutes.mark_active("cliproxyapi")
      route = %{"env" => %{"OPENAI_BASE_URL" => "http://127.0.0.1:9/v1"}}
      assert {:ok, _, ["codex"]} = ProviderRoutes.put("cliproxyapi", %{"codex" => route})
      assert offered.() == ~w(reasoningEffort serviceTier)
      assert CodexProvider.cyber_access_program("codex", "gpt-6-luna", "daybreakBlue") == nil

      assert {:ok, _} = ProviderRoutes.clear("cliproxyapi")
      assert offered.() == ~w(reasoningEffort serviceTier cyberAccessProgram)
    end
  end

  describe "Codex single-instance load/1 and proxied capabilities fallback" do
    @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

    test "load/1 probes a single proxied Codex instance and falls back to local codex reasoning/serviceTier descriptors",
         %{tmp: tmp} do
      # Seed local codex catalog with full reasoningEffort + serviceTier descriptors
      local_codex =
        write_fake_codex(tmp, "fake-codex-local", [
          %{
            "id" => "gpt-5.4",
            "model" => "gpt-5.4",
            "displayName" => "GPT-5.4",
            "isDefault" => true,
            "supportedReasoningEfforts" => [
              %{"reasoningEffort" => "low", "description" => "Low"},
              %{"reasoningEffort" => "high", "description" => "High"}
            ],
            "defaultReasoningEffort" => "high",
            "serviceTiers" => [%{"id" => "fast", "name" => "Fast"}]
          },
          %{
            "id" => "o3",
            "model" => "o3",
            "displayName" => "o3",
            "supportedReasoningEfforts" => [
              %{"reasoningEffort" => "low", "description" => "Low"},
              %{"reasoningEffort" => "high", "description" => "High"}
            ],
            "defaultReasoningEffort" => "high"
          }
        ])

      # Proxied codex omits supportedReasoningEfforts and serviceTiers
      proxied_codex =
        write_fake_codex(tmp, "fake-codex-proxied", [
          %{
            "id" => "gpt-5.4",
            "model" => "gpt-5.4",
            "displayName" => "GPT-5.4",
            "isDefault" => true
          },
          %{
            "id" => "o3",
            "model" => "o3",
            "displayName" => "o3"
          }
        ])

      Application.put_env(:hal_c2, :codex_command, [local_codex, "app-server"])

      assert {:ok, _} =
               Settings.update(fn s ->
                 Map.put(s, "providerInstances", %{
                   "codex-proxied" => %{
                     "driver" => "codex",
                     "displayName" => "Codex Proxied",
                     "enabled" => true,
                     "environment" => [
                       %{"name" => "OPENAI_BASE_URL", "value" => "http://127.0.0.1:8317/v1"}
                     ],
                     "config" => %{"binaryPath" => proxied_codex}
                   },
                   "codex-eq-arg" => %{
                     "driver" => "codex",
                     "displayName" => "Codex Eq Arg",
                     "enabled" => true,
                     "config" => %{
                       "binaryPath" => proxied_codex,
                       "launchArgs" => "-c=model_provider=proxy"
                     }
                   },
                   "codex-direct" => %{
                     "driver" => "codex",
                     "displayName" => "Codex Direct",
                     "enabled" => true,
                     "config" => %{"binaryPath" => proxied_codex}
                   }
                 })
               end)

      assert CodexProvider.installed?("codex")
      assert CodexProvider.installed?("codex-proxied")
      assert CodexProvider.installed?("codex-direct")

      # Boot-routed primary "codex" before any unproxied local cache exists still gets fallback descriptors
      # A settings save makes HalC2.Plugins re-sync the active set; let that land first
      # so it cannot take back the mark below.
      sync_plugins()
      assert :ok = ProviderRoutes.mark_active("cliproxyapi")
      Application.put_env(:hal_c2, :codex_command, [proxied_codex, "app-server"])

      assert {:ok, _, _} =
               ProviderRoutes.put("cliproxyapi", %{
                 "codex" => %{
                   "env" => %{"CLIPROXYAPI_KEY" => "tok"},
                   "prependLaunchArgs" => ["-c", "model_provider=cliproxyapi"]
                 }
               })

      assert :ok = CodexProvider.load("codex")
      routed_primary = CodexProvider.entry("codex")
      primary_model = Enum.find(routed_primary["models"], &(&1["slug"] == "gpt-5.4"))

      assert Enum.map(primary_model["capabilities"]["optionDescriptors"], & &1["id"]) == [
               "reasoningEffort",
               "serviceTier"
             ]

      # Unroute primary codex, seed local catalog, and check proxied vs non-proxied secondary accounts
      assert {:ok, _} = ProviderRoutes.clear("cliproxyapi")
      Application.put_env(:hal_c2, :codex_command, [local_codex, "app-server"])
      assert :ok = CodexProvider.load("codex")
      assert :ok = CodexProvider.load("codex-proxied")
      assert :ok = CodexProvider.load("codex-eq-arg")
      assert :ok = CodexProvider.load("codex-direct")

      proxied_entry = CodexProvider.entry("codex-proxied")
      model = Enum.find(proxied_entry["models"], &(&1["slug"] == "gpt-5.4"))
      assert model != nil
      descriptors = model["capabilities"]["optionDescriptors"]
      assert Enum.map(descriptors, & &1["id"]) == ["reasoningEffort", "serviceTier"]

      # Local-matched model without serviceTier must NOT get static serviceTier injected
      o3 = Enum.find(proxied_entry["models"], &(&1["slug"] == "o3"))
      assert o3 != nil
      assert Enum.map(o3["capabilities"]["optionDescriptors"], & &1["id"]) == ["reasoningEffort"]

      # `-c=model_provider=...` joined with `=` is also recognized as proxied
      eq_entry = CodexProvider.entry("codex-eq-arg")
      eq_model = Enum.find(eq_entry["models"], &(&1["slug"] == "gpt-5.4"))

      assert Enum.map(eq_model["capabilities"]["optionDescriptors"], & &1["id"]) == [
               "reasoningEffort",
               "serviceTier"
             ]

      # Non-proxied secondary account must NOT inherit local codex descriptors
      direct_entry = CodexProvider.entry("codex-direct")
      direct_model = Enum.find(direct_entry["models"], &(&1["slug"] == "gpt-5.4"))
      assert direct_model != nil
      assert direct_model["capabilities"] == nil
    end
  end

  defp write_fake_codex(dir, name, models) do
    path = Path.join(dir, name)
    models_file = Path.join(dir, "#{name}-models.json")
    File.write!(models_file, JSON.encode!(models))

    script = """
    #!/bin/sh
    export FAKE_CODEX_MODELS="$(cat "#{models_file}")"
    exec python3 "#{@fake_codex}" "$@"
    """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end
end
