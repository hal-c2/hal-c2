defmodule HalC2.McpConnectorsTest do
  use ExUnit.Case, async: false

  alias HalC2.Mcp.Connectors

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    HalC2.Test.Mc.World.put_app_env(:home, dir)
    :ok
  end

  defp connector(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "c1",
        "name" => "github",
        "transport" => "stdio",
        "command" => "github-mcp",
        "args" => ["--read-only"],
        "env" => [
          %{"name" => "PLAIN", "value" => "yes"},
          %{"name" => "TOKEN", "value" => "s3cret", "sensitive" => true}
        ],
        "headers" => []
      },
      overrides
    )
  end

  defp settings(connectors, extra \\ %{}),
    do: Map.merge(%{"mcpConnectors" => connectors}, extra)

  # Seals as `HalC2.Settings` does on a save: the document, its secret changes
  # stored, and whether there were any.
  defp seal(next, current) do
    {sealed, secrets} = Connectors.seal(next, current)
    Connectors.store(secrets)
    {sealed, secrets != %{}}
  end

  defp secret_files(dir), do: Path.wildcard(Path.join([dir, "**", "secrets", "*.bin"]))

  test "sealing moves a sensitive value out of the document and reads it back for a session" do
    {sealed, true} = seal(settings([connector()]), %{})

    assert [%{"env" => [plain, token]}] = sealed["mcpConnectors"]
    assert plain == %{"name" => "PLAIN", "value" => "yes"}
    assert token["value"] == ""
    assert token["valueRedacted"] == true
    refute inspect(sealed) =~ "s3cret"

    assert [enabled] = Connectors.enabled(sealed)
    assert enabled.name == "github"
    assert enabled.transport == {:stdio, "github-mcp", ["--read-only"]}
    assert enabled.env == [{"PLAIN", "yes"}, {"TOKEN", "s3cret"}]
  end

  test "a redacted entry sent back keeps the stored secret, and dropping it forgets it" do
    {sealed, _} = seal(settings([connector()]), %{})

    {again, false} = seal(sealed, sealed)

    assert Connectors.enabled(again) |> hd() |> Map.fetch!(:env) |> List.keyfind("TOKEN", 0) ==
             {"TOKEN", "s3cret"}

    {dropped, true} = seal(settings([]), sealed)
    assert dropped["mcpConnectors"] == []
    # The secret is gone with the connector: re-adding a redacted entry under
    # the same name reads back empty rather than a secret that is not there.
    assert [enabled] = Connectors.enabled(sealed)
    assert List.keyfind(enabled.env, "TOKEN", 0) == {"TOKEN", ""}
  end

  test "a value made plain forgets its secret and is carried in the document" do
    {sealed, _} = seal(settings([connector()]), %{})

    plain =
      connector(%{
        "env" => [%{"name" => "TOKEN", "value" => "now-plain"}]
      })

    {next, true} = seal(settings([plain]), sealed)
    assert [%{"env" => [%{"name" => "TOKEN", "value" => "now-plain"}]}] = next["mcpConnectors"]
    assert [enabled] = Connectors.enabled(sealed)
    assert List.keyfind(enabled.env, "TOKEN", 0) == {"TOKEN", ""}
  end

  test "enabled skips disabled, per-project disabled, reserved, duplicate and malformed connectors" do
    connectors = [
      connector(),
      connector(%{"id" => "c2", "name" => "off", "enabled" => false}),
      connector(%{"id" => "c3", "name" => "project-off"}),
      connector(%{"id" => "c4", "name" => "hal-c2"}),
      connector(%{"id" => "c5", "name" => "github", "command" => "other"}),
      connector(%{"id" => "c6", "name" => "no command!", "command" => ""}),
      %{"id" => "c7", "name" => "incomplete"},
      "not a connector"
    ]

    {sealed, _} = seal(settings(connectors, %{"disabledMcpConnectors" => ["c3"]}), %{})

    assert [%{name: "github", transport: {:stdio, "github-mcp", _}}] =
             Connectors.enabled(sealed)
  end

  test "an HTTP connector needs an http(s) url and keeps its headers, sealed ones read back" do
    http =
      connector(%{
        "transport" => "http",
        "url" => "https://mcp.example.test/v1",
        "headers" => [
          %{"name" => "Authorization", "value" => "Bearer xyz", "sensitive" => true},
          %{"name" => "X-Plain", "value" => "1"}
        ]
      })

    {sealed, _} = seal(settings([http]), %{})
    refute inspect(sealed) =~ "xyz"

    assert [enabled] = Connectors.enabled(sealed)
    assert enabled.transport == {:http, "https://mcp.example.test/v1"}
    assert enabled.headers == [{"Authorization", "Bearer xyz"}, {"X-Plain", "1"}]

    assert [] =
             Connectors.enabled(
               settings([connector(%{"transport" => "http", "url" => "ftp://x"})])
             )
  end

  test "provider shapes carry each connector in the adapter's native form" do
    {sealed, _} =
      seal(
        settings([
          connector(),
          connector(%{
            "id" => "c2",
            "name" => "remote",
            "transport" => "http",
            "url" => "https://mcp.example.test",
            "headers" => [
              %{"name" => "Authorization", "value" => "Bearer xyz", "sensitive" => true}
            ]
          })
        ]),
        %{}
      )

    connectors = Connectors.enabled(sealed)

    assert %{
             "github" => %{
               "type" => "stdio",
               "command" => "github-mcp",
               "env" => %{"TOKEN" => "s3cret"}
             },
             "remote" => %{
               "type" => "http",
               "url" => "https://mcp.example.test",
               "headers" => %{"Authorization" => "Bearer xyz"}
             }
           } = Connectors.claude(connectors)

    assert %{
             "github" => %{"command" => "github-mcp", "env" => %{"PLAIN" => "yes"}},
             "remote" => %{
               "url" => "https://mcp.example.test",
               "http_headers" => %{"Authorization" => "Bearer xyz"}
             }
           } = Connectors.codex(connectors)

    # Muse takes only the HTTP connector, as an optional server.
    assert %{
             "remote" => %{
               "transport" => "streamableHttp",
               "mode" => "optional",
               "url" => "https://mcp.example.test"
             }
           } = Connectors.muse(connectors)

    refute Map.has_key?(Connectors.muse(connectors), "github")

    # ACP: stdio always, HTTP only for an agent that advertises it.
    assert [%{"name" => "github", "command" => "github-mcp"}] = Connectors.acp(connectors, %{})

    assert [
             %{"name" => "github"},
             %{
               "name" => "remote",
               "type" => "http",
               "headers" => [%{"name" => "Authorization", "value" => "Bearer xyz"}]
             }
           ] = Connectors.acp(connectors, %{"mcpCapabilities" => %{"http" => true}})
  end

  test "Claude's server map keeps HAL-C2's own server beside the connectors" do
    servers =
      HalC2.Claude.Protocol.mcp_servers(
        %{url: "http://127.0.0.1:1/mcp", authorization: "Bearer t"},
        Connectors.enabled(settings([connector()]))
      )

    assert servers["hal-c2"]["url"] == "http://127.0.0.1:1/mcp"
    assert servers["github"]["command"] == "github-mcp"

    assert %{"github" => _} =
             HalC2.Claude.Protocol.mcp_servers(nil, Connectors.enabled(settings([connector()])))
  end

  test "settings keep a connector's secret out of the document a client reads" do
    start_supervised!(HalC2.Settings)

    assert {:ok, _} =
             HalC2.Settings.put(
               %{"mcpConnectors" => [connector()]},
               elem(HalC2.Settings.get(), 1)
             )

    {stored, _version} = HalC2.Settings.get()
    refute inspect(stored) =~ "s3cret"
    assert [%{"env" => [_, %{"valueRedacted" => true}]}] = stored["mcpConnectors"]

    assert [enabled] = Connectors.enabled(stored)
    assert List.keyfind(enabled.env, "TOKEN", 0) == {"TOKEN", "s3cret"}
  end

  test "sealing writes nothing: the secret changes are the caller's to store and undo" do
    {sealed, secrets} = Connectors.seal(settings([connector()]), %{})

    refute inspect(sealed) =~ "s3cret"
    assert [{_name, "s3cret"}] = Map.to_list(secrets)
    assert [enabled] = Connectors.enabled(sealed)
    assert List.keyfind(enabled.env, "TOKEN", 0) == {"TOKEN", ""}

    replaced = Connectors.store(secrets)
    assert replaced == Map.new(secrets, fn {name, _} -> {name, nil} end)
    assert List.keyfind(hd(Connectors.enabled(sealed)).env, "TOKEN", 0) == {"TOKEN", "s3cret"}

    # Undoing what a change replaced puts it back: a new value and a forget alike.
    {_, changed} =
      Connectors.seal(
        settings([
          connector(%{"env" => [%{"name" => "TOKEN", "value" => "new", "sensitive" => true}]})
        ]),
        sealed
      )

    Connectors.store(changed) |> Connectors.undo()
    assert List.keyfind(hd(Connectors.enabled(sealed)).env, "TOKEN", 0) == {"TOKEN", "s3cret"}

    {_, forgot} = Connectors.seal(settings([]), sealed)
    assert Enum.all?(forgot, fn {_name, value} -> value == nil end)
    Connectors.store(forgot) |> Connectors.undo()
    assert List.keyfind(hd(Connectors.enabled(sealed)).env, "TOKEN", 0) == {"TOKEN", "s3cret"}
  end

  test "a sensitive value with nowhere to be sealed is dropped, never kept in the document",
       %{tmp_dir: dir} do
    unsealable = [
      connector(%{"id" => ""}),
      connector(%{"id" => 7, "name" => "numbered"}),
      Map.delete(connector(%{"name" => "no-id"}), "id"),
      connector(%{
        "id" => "c2",
        "name" => "unnamed",
        "env" => [
          %{"value" => "s3cret", "sensitive" => true},
          %{"name" => "", "value" => "s3cret", "sensitive" => true}
        ]
      }),
      # A lone entry where a list belongs is read as one by delivery, so it is sealed as one.
      connector(%{
        "id" => "c3",
        "name" => "lone",
        "env" => %{"name" => "TOKEN", "value" => "s3cret", "sensitive" => true}
      })
    ]

    {sealed, _} = seal(settings(unsealable), %{})

    refute inspect(sealed) =~ "s3cret"

    assert [%{"env" => [%{"name" => "TOKEN", "valueRedacted" => true}]}] =
             Enum.filter(sealed["mcpConnectors"], &(&1["id"] == "c3"))

    assert %{name: "lone", env: [{"TOKEN", "s3cret"}]} =
             Enum.find(Connectors.enabled(sealed), &(&1.name == "lone"))

    # Only the lone entry has a secret; dropped values left none behind.
    assert length(secret_files(dir)) == 1

    # A stored document holding such a connector seals again without failing.
    assert {^sealed, false} = seal(sealed, sealed)
  end

  test "a fingerprint keeps no value but still changes when one does" do
    {sealed, _} = seal(settings([connector()]), %{})
    connectors = Connectors.enabled(sealed)

    fingerprint = Connectors.fingerprint(connectors)
    refute inspect(fingerprint) =~ "s3cret"
    refute inspect(fingerprint) =~ "\"yes\""
    assert [%{name: "github", transport: {:stdio, "github-mcp", ["--read-only"]}}] = fingerprint

    assert Connectors.fingerprint(connectors) == fingerprint
    assert Connectors.fingerprint(fingerprint) == fingerprint

    {changed, _} =
      seal(
        settings([
          connector(%{"env" => [%{"name" => "TOKEN", "value" => "other", "sensitive" => true}]})
        ]),
        sealed
      )

    refute Connectors.fingerprint(Connectors.enabled(changed)) == fingerprint
    assert Connectors.fingerprint([]) == []
    assert Connectors.fingerprint(nil) == []
  end

  # A secret store held in the test process, whose `put` of a name listed as
  # broken raises.
  defmodule BrokenSecrets do
    def get(name), do: Process.get({:secret, name})

    def put(name, value) do
      if name in Process.get(:broken, []), do: raise(File.Error, reason: :eacces, action: "write")
      Process.put({:secret, name}, value)
      :ok
    end

    def delete(name) do
      Process.delete({:secret, name})
      :ok
    end
  end

  test "a change the secret store refuses undoes the ones before it and raises once" do
    Process.put({:secret, "a"}, "old a")
    Process.put({:secret, "b"}, "old b")
    Process.put(:broken, ["b"])

    # Replacing a stored secret the store refuses: the undo must not retry it.
    assert_raise File.Error, fn ->
      Connectors.store([{"a", "new a"}, {"b", "new b"}], BrokenSecrets)
    end

    assert BrokenSecrets.get("a") == "old a"
    assert BrokenSecrets.get("b") == "old b"

    # An undo the store refuses too leaves that secret and finishes.
    Process.put(:broken, [])
    replaced = Connectors.store(%{"a" => "new a", "b" => nil}, BrokenSecrets)
    Process.put(:broken, ["a"])
    assert Connectors.undo(replaced, BrokenSecrets) == :ok
    assert BrokenSecrets.get("a") == "new a"
    assert BrokenSecrets.get("b") == "old b"
  end

  test "a runtime restored from a snapshot that kept connector values keeps only their fingerprint" do
    {sealed, _} = seal(settings([connector()]), %{})
    plain = Connectors.enabled(sealed)
    assert inspect(plain, limit: :infinity) =~ "s3cret"

    launch = %{mcp: nil, mcp_connectors: plain}

    snapshot = %{
      v: 13,
      thread_id: "t1",
      last_ids: %{run: "r1"},
      requests: %{},
      launch: launch,
      turn: %{launch: launch}
    }

    {:ok, restored} = HalC2.Claude.ThreadRuntime.code_change(nil, snapshot, nil)

    refute inspect(restored, limit: :infinity) =~ "s3cret"
    assert restored.launch.mcp_connectors == Connectors.fingerprint(plain)
    assert restored.turn.launch.mcp_connectors == Connectors.fingerprint(plain)
  end

  test "a hand-written plain value that cannot be sealed is gone from the file once the MC starts" do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      JSON.encode!(%{
        "mcpConnectors" => [
          %{
            "name" => "no-id",
            "transport" => "stdio",
            "command" => "x",
            "env" => [%{"name" => "TOKEN", "value" => "s3cret", "sensitive" => true}]
          }
        ]
      })
    )

    start_supervised!(HalC2.Settings)

    refute File.read!(path) =~ "s3cret"
    refute inspect(HalC2.Settings.get(), limit: :infinity) =~ "s3cret"
  end

  test "a save whose document cannot be written keeps the secrets the old one redacts" do
    start_supervised!(HalC2.Settings)

    assert {:ok, version} =
             HalC2.Settings.put(
               %{"mcpConnectors" => [connector()]},
               elem(HalC2.Settings.get(), 1)
             )

    config = HalC2.Paths.config_dir()
    File.chmod!(config, 0o500)
    on_exit(fn -> File.chmod(config, 0o700) end)

    replaced =
      connector(%{"env" => [%{"name" => "TOKEN", "value" => "replaced", "sensitive" => true}]})

    assert {:error, _} = HalC2.Settings.put(%{"mcpConnectors" => [replaced]}, version)
    assert {:error, _} = HalC2.Settings.put(%{"mcpConnectors" => []}, version)
    File.chmod!(config, 0o700)

    {stored, ^version} = HalC2.Settings.get()
    assert [enabled] = Connectors.enabled(stored)
    assert List.keyfind(enabled.env, "TOKEN", 0) == {"TOKEN", "s3cret"}
  end

  describe "a thread's connectors" do
    setup %{tmp_dir: dir} do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(HalC2.Settings)

      assert {:ok, _} =
               HalC2.Settings.put(
                 %{
                   "mcpConnectors" => [connector()],
                   "projectSettingsOverrides" => %{"p1" => %{"disabledMcpConnectors" => ["c1"]}}
                 },
                 elem(HalC2.Settings.get(), 1)
               )

      :ok
    end

    test "follow its project, and a thread that cannot be read gets none" do
      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"thread", "t1", %{"s" => %{"id" => "t1", "projectId" => "p1"}}}
        ])

      {:ok, _} =
        HalC2.Streams.commit("t2", :thread, [
          {"thread", "t2", %{"s" => %{"id" => "t2", "projectId" => "p2"}}}
        ])

      assert Connectors.for_thread("t1") == []
      assert [%{name: "github"}] = Connectors.for_thread("t2")
      # Not the environment's list, which holds what t1's project turned off.
      assert Connectors.for_thread("missing") == []
    end

    test "a thread gets none while its stream cannot be read" do
      {:ok, _} =
        HalC2.Streams.commit("t2", :thread, [
          {"thread", "t2", %{"s" => %{"id" => "t2", "projectId" => "p2"}}}
        ])

      assert [%{name: "github"}] = Connectors.for_thread("t2")

      stop_supervised!(HalC2.Streams)
      refute Process.whereis(HalC2.Streams.Registry)
      assert Connectors.for_thread("t2") == []
    end
  end
end
