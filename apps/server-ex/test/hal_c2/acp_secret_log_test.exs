defmodule HalC2.AcpSecretLogTest do
  @moduledoc """
  An agent can quote a key its instance gave it: neither the MC's log nor a client is
  given it. The fake agents here quote the variable `ACME_KEY`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  # No pattern knows it for a key: only the instance's settings do.
  @key "plum$orchard 7731"

  setup %{tmp_dir: dir} do
    HalC2.Test.Mc.Host.home(%{mc: %{home: dir}})
    Application.put_env(:hal_c2, :home, dir)
    # The registry is a cached index of one agent; nothing reaches the real one.
    Application.put_env(:hal_c2, :acp_registry_url, "http://127.0.0.1:1/registry.json")
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    File.mkdir_p!(Path.dirname(HalC2.Acp.Catalog.cache_path()))

    File.write!(
      HalC2.Acp.Catalog.cache_path(),
      JSON.encode!(%{
        "version" => "1.0.0",
        "agents" => [
          %{
            "id" => "acme",
            "name" => "Acme",
            "version" => "2.0.0",
            "description" => "A test agent",
            "distribution" => %{"npx" => %{"package" => "acme@2.0.0"}}
          }
        ]
      })
    )

    start_supervised!(HalC2.Settings)

    on_exit(fn ->
      for id <- ~w(opencode acme), do: HalC2.Acp.forget(id)
      :persistent_term.erase({HalC2.Acp.Catalog, :index})
      Application.delete_env(:hal_c2, :acp_registry_url)
    end)

    :ok
  end

  # An agent that answers `initialize` with `init`, or refuses everything (nil). Python in
  # `extra` runs first; one that sets `dies` ends as a session is asked for.
  defp instance(dir, driver, init, extra \\ "") do
    path = Path.join(dir, "#{driver}-agent")

    File.write!(path, """
    #!/usr/bin/env python3
    import json, os, sys
    key = os.environ.get("ACME_KEY")
    if sys.argv[1:] == ["--version"]:
        print("agent 9.9.9")
        sys.exit(0)
    init = json.loads('''#{JSON.encode!(init)}''')
    dies = False
    #{extra}
    for line in sys.stdin:
        request = json.loads(line)
        if dies and request.get("method") == "session/new":
            sys.stderr.write("panic: " + key + " is no key\\n")
            sys.exit(3)
        reply = {"jsonrpc": "2.0", "id": request.get("id")}
        if request.get("method") == "initialize" and init:
            reply["result"] = init
        else:
            reply["error"] = {"code": -32603, "message": "the key " + key + " was refused"}
        if request.get("id") is not None:
            print(json.dumps(reply), flush=True)
    """)

    File.chmod!(path, 0o755)
    id = if driver == "acpRegistry", do: "acme", else: driver

    config =
      if driver == "acpRegistry",
        do: %{"agentId" => "acme", "commandPath" => path},
        else: %{"binaryPath" => path}

    {:ok, _} =
      HalC2.Settings.put(
        %{
          "textGenerationModelSelection" => %{"instanceId" => id, "model" => "acme/one"},
          "providerInstances" => %{
            id => %{
              "driver" => driver,
              "enabled" => true,
              "config" => config,
              "environment" => [%{"name" => "ACME_KEY", "value" => @key, "sensitive" => true}]
            }
          }
        },
        elem(HalC2.Settings.get(), 1)
      )

    id
  end

  for driver <- ~w(opencode acpRegistry) do
    test "a failed read of a #{driver} agent logs its words without the key", %{tmp_dir: dir} do
      id = instance(dir, unquote(driver), nil)
      log = capture_log(fn -> HalC2.Acp.reload(id) end)

      assert log =~ "(#{id}) failed: "
      assert log =~ "the key [REDACTED] was refused"
      refute log =~ @key
    end
  end

  test "sign-in methods that cannot be read say why without the key", %{tmp_dir: dir} do
    id =
      instance(dir, "acpRegistry", nil, """
      sys.stderr.write("panic: " + key + " is no key\\n")
      sys.exit(3)
      """)

    {{:error, message}, log} = with_log(fn -> HalC2.Acp.Auth.methods(id) end)
    assert message =~ "panic: [REDACTED] is no key"
    assert log =~ "sign-in methods: "
    refute message <> log =~ @key
  end

  test "a refused sign-in and sign-out say why without the key", %{tmp_dir: dir} do
    id =
      instance(dir, "acpRegistry", %{
        "protocolVersion" => 1,
        "agentCapabilities" => %{"auth" => %{"logout" => %{}}},
        "authMethods" => [%{"id" => "acme-login", "name" => "Acme"}]
      })

    {{:shutdown, {:failed, message}}, log} =
      with_log(fn -> catch_exit(HalC2.Acp.Auth.login(id, "acme-login", self(), 1)) end)

    assert message =~ "The ACP agent could not complete sign-in. the key [REDACTED] was refused."
    assert log =~ "the key [REDACTED] was refused"
    refute message <> log =~ @key

    {{:error, message}, log} = with_log(fn -> HalC2.Acp.Auth.logout(id, nil) end)
    assert log =~ "sign-out failed: "
    assert log =~ "[REDACTED]"
    refute message <> log =~ @key
  end

  test "what an agent asked for once answers comes without the key", %{tmp_dir: dir} do
    id = instance(dir, "acpRegistry", %{"protocolVersion" => 1, "agentCapabilities" => %{}})
    ask = &HalC2.JsonRpc.Connection.call(&1, "session/new", %{}, 10_000)

    assert {:error, %{"code" => -32603, "message" => "the key [REDACTED] was refused"}} =
             HalC2.Acp.with_agent(id, dir, fn conn, _init -> ask.(conn) end)
  end

  test "an agent that does not start is said to have failed without the key", %{tmp_dir: dir} do
    id = instance(dir, "acpRegistry", nil)

    assert {:error, %{"message" => "the key [REDACTED] was refused"}} =
             HalC2.Acp.with_agent(id, dir, fn _conn, _init -> :ok end)
  end

  test "an agent that dies as it is to write a title says why without the key",
       %{tmp_dir: dir} do
    init = %{"protocolVersion" => 1, "agentCapabilities" => %{}}
    instance(dir, "opencode", init, "dies = True")

    {{:error, message}, log} =
      with_log(fn -> HalC2.TextGeneration.thread_title(dir, "Fix the login") end)

    assert message =~ "panic: [REDACTED] is no key"
    refute message <> log =~ @key
  end

  test "a key is found wherever an error holds it, before a quote in it is escaped" do
    key = ~s(plum"orchard)

    settings = %{
      "providerInstances" => %{
        "mine" => %{
          "driver" => "grok",
          "environment" => [%{"name" => "ACME_KEY", "value" => key, "sensitive" => true}]
        }
      }
    }

    error = {:shutdown, %{"code" => 1, "data" => [%{"why" => "no #{key}"}, nil | key]}}

    hidden =
      {:shutdown, %{"code" => 1, "data" => [%{"why" => "no [REDACTED]"}, nil | "[REDACTED]"]}}

    assert HalC2.ProviderSecrets.hide(error, "mine", settings) == hidden

    raised = %RuntimeError{message: "no #{key}"}

    assert %RuntimeError{message: "no [REDACTED]"} =
             HalC2.ProviderSecrets.hide(raised, "mine", settings)
  end

  test "a key saved as a provider's setting is hidden as a variable is" do
    {:ok, _} =
      HalC2.Settings.put(
        %{
          "providers" => %{"antigravity" => %{"apiKey" => "from the provider"}},
          "providerInstances" => %{
            "mine" => %{"driver" => "antigravity", "config" => %{"apiKey" => "of its own"}},
            "other" => %{"driver" => "grok"}
          }
        },
        elem(HalC2.Settings.get(), 1)
      )

    said = "neither of its own nor from the provider"
    assert HalC2.ProviderSecrets.hide(said, "mine") == "neither [REDACTED] nor [REDACTED]"
    assert HalC2.ProviderSecrets.hide(said, "other") == said
    assert HalC2.ProviderSecrets.hide(said, "gone") == said

    # Typed into the settings file, and not sealed yet.
    typed = %{
      "providerInstances" => %{
        "mine" => %{"driver" => "antigravity", "config" => %{"apiKey" => "of its own"}}
      }
    }

    assert HalC2.ProviderSecrets.hide(said, "mine", typed) ==
             "neither [REDACTED] nor from the provider"
  end
end
