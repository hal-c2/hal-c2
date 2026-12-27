defmodule HalC2.AcpAuthMethodsTest do
  @moduledoc """
  What a registry agent's sign-in methods say about signing in by hand, and when asking
  for them is given up. The registry is an index in memory.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Acp.{Auth, Discovery, SignIn}
  alias HalC2.Test.Wait

  @moduletag :tmp_dir
  @key "sk-acme-0123456789abcdef"
  @fake Path.expand("../support/fake_acme_agent.py", __DIR__)

  setup %{tmp_dir: dir} do
    python = System.find_executable("python3")
    HalC2.Test.Mc.Host.home(%{mc: %{home: dir}})
    # A fixed reading of the registry, which has none of these agents.
    index = {System.system_time(:millisecond), []}
    HalC2.PersistentTerm.put({HalC2.Acp.Catalog, :index}, index)

    fake = [python, "-u", @fake, "--control", dir, "--name", "acme"]

    env = [
      home: dir,
      acp_registry_url: "http://127.0.0.1:1/registry.json",
      acp_commands: Map.new(~w(work home other), &{&1, fake})
    ]

    for {key, value} <- env, do: Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      for id <- ~w(work home other), do: SignIn.forget_methods(id)
      for id <- ~w(work home other), do: HalC2.Acp.forget(id)
      :persistent_term.erase({HalC2.Acp.Catalog, :index})
      for {key, _} <- env, key != :home, do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!(HalC2.Settings)
    start_supervised!({Registry, keys: :unique, name: HalC2.ProviderAuth.Registry})

    instance = fn agent ->
      %{
        "driver" => "acpRegistry",
        "config" => %{"agentId" => agent},
        "environment" => [%{"name" => "ACME_API_KEY", "value" => @key, "sensitive" => true}]
      }
    end

    instances = %{
      "work" => instance.("acme"),
      "home" => instance.("acme"),
      "other" => instance.("beta")
    }

    {:ok, _} =
      HalC2.Settings.put(%{"providerInstances" => instances}, elem(HalC2.Settings.get(), 1))

    %{dir: dir, command: fake}
  end

  defp methods(dir, methods) do
    File.write!(
      Path.join(dir, "control.json"),
      JSON.encode!(%{"acme" => %{"methods" => methods}})
    )

    assert {:ok, methods} = Auth.methods("work")
    Map.new(methods, &{&1["id"], &1})
  end

  test "a login command reads back as it runs, and is left out when it holds a key", %{
    dir: dir,
    command: command
  } do
    terminal = %{"name" => "T", "type" => "terminal"}
    words = ["it's", "", "$HOME `x`", "a;b", "é", 7]

    methods =
      methods(dir, [
        Map.merge(terminal, %{"id" => "odd", "args" => words}),
        Map.merge(terminal, %{"id" => "key", "args" => ["--token=" <> @key]}),
        Map.merge(terminal, %{"id" => "env", "env" => %{"TOKEN" => @key}}),
        Map.merge(terminal, %{"id" => "plain", "args" => %{"a" => "login"}, "env" => ["X"]})
      ])

    {said, 0} = System.cmd("sh", ["-c", "printf '%s\\n' " <> methods["odd"]["command"]])
    assert String.split(said, "\n") == command ++ Enum.filter(words, &is_binary/1) ++ [""]
    for id <- ~w(key env), do: refute(Map.has_key?(methods[id], "command"))
    refute inspect(methods) =~ @key
    assert methods["plain"]["command"] =~ ~r/ --name acme$/
  end

  test "only the variables a client can name are listed", %{dir: dir} do
    keys = %{"name" => "K", "type" => "env_var"}
    vars = [%{"name" => " "}, %{"name" => String.duplicate("A", 257)}, "B", %{"name" => "C"}]

    methods =
      methods(dir, [
        Map.merge(keys, %{"id" => "some", "vars" => vars, "link" => 7}),
        Map.merge(keys, %{"id" => "none", "vars" => "C", "link" => "https:///keys"})
      ])

    assert %{"envVarNames" => ["C"]} = methods["some"]

    for {id, field} <- [{"some", "link"}, {"none", "link"}, {"none", "envVarNames"}],
        do: refute(Map.has_key?(methods[id], field))
  end

  # The `fun` that asks: it says it runs, then never answers.
  defp hanging(instance) do
    test = self()

    ask = fn ->
      send(test, {:asked, self()})
      refute_receive _, Wait.ms()
    end

    task = Task.async(fn -> Discovery.run(instance, ask) end)
    assert_receive {:asked, asking}, Wait.ms()
    {task, Process.monitor(asking)}
  end

  test "a thread stops the reads of its own agent, whichever instance they are for" do
    {work, work_ref} = hanging("work")
    {other, other_ref} = hanging("other")

    :ok = Discovery.interrupt("home")
    assert Task.await(work, Wait.ms()) == {:error, :interrupted}
    assert_receive {:DOWN, ^work_ref, _, _, :killed}, Wait.ms()
    refute_received {:DOWN, ^other_ref, _, _, _}

    :ok = Discovery.interrupt("other")
    assert Task.await(other, Wait.ms()) == {:error, :interrupted}
    assert_receive {:DOWN, ^other_ref, _, _, :killed}, Wait.ms()
    # Nothing is left of it for a later read.
    assert Registry.keys(HalC2.ProviderAuth.Registry, self()) == []
    assert Discovery.run("other", fn -> {:ok, []} end) == {:ok, []}
  end

  test "an agent that never answers is stopped, and says so" do
    Application.put_env(:hal_c2, :acp_initialize_timeout, 50)
    on_exit(fn -> Application.delete_env(:hal_c2, :acp_initialize_timeout) end)
    {work, ref} = hanging("work")
    assert Task.await(work, Wait.ms()) == {:error, :timeout}
    assert_receive {:DOWN, ^ref, _, _, :killed}, Wait.ms()
  end

  test "a method that is gone says so, and the methods are read again", %{dir: dir} do
    assert %{"a" => _} = methods(dir, [%{"id" => "a", "name" => "A"}])
    control = %{"acme" => %{"methods" => [%{"id" => "b", "name" => "B"}]}}
    File.write!(Path.join(dir, "control.json"), JSON.encode!(control))

    test = self()
    {worker, ref} = spawn_monitor(fn -> Auth.login("work", "a", test, "flow") end)

    capture_log(fn ->
      assert_receive {:DOWN, ^ref, _, ^worker, {:shutdown, {:failed, message}}}, Wait.ms()
      assert message == "The agent no longer advertises this sign-in method."
    end)

    assert_received :refresh
    assert {:ok, [%{"id" => "b"}]} = Auth.methods("work")
  end
end
