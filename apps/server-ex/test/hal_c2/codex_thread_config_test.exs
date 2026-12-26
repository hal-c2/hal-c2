defmodule HalC2.CodexThreadConfigTest do
  # What HAL-C2 names in the configuration it opens each native Codex thread with. The
  # fake (`fake_codex.py`) logs each request it gets.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Config"
  @id "shell_environment_policy.set.HAL_C2_THREAD_ID"
  @beside "concurrent_reasoning_summaries"

  defp world(dir) do
    %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
    |> World.create_project("shop")
    |> then(&World.put_client(&1, World.client(&1)))
    |> World.fake_providers()
  end

  # `{method, config}` of each request that opened a native thread.
  defp opened(context) do
    for %{"in" => %{"method" => "thread/" <> method, "params" => %{"config" => config}}} <-
          World.provider_log(context, "codex"),
        do: {method, config}
  end

  # The app-server ends with the MC, so the roll back resumes the thread in a new one.
  test "each native thread is opened with its own thread's id", %{tmp_dir: dir} do
    context = dir |> world() |> World.run_turns(@thread, "codex", ["hello", "hello again"])
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context = World.fork(context, @thread, 1, "fork")
    assert {:ok, _} = context.reply
    context = World.post_message(context, "fork", "where are we")
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "thread/fork"))

    thread = World.thread_id(context, @thread)
    fork = World.thread_id(context, "fork")
    ids = for {method, config} <- opened(context), do: {method, config[@id]}
    assert Enum.uniq(ids) == [{"start", thread}, {"resume", thread}, {"fork", fork}]
  end

  test "Codex goes on beside its reasoning summaries unless the user chose", %{tmp_dir: dir} do
    context = world(dir)

    for {title, arguments, named} <- [
          {"none", "", %{@beside => true}},
          {"other", "--enable memories", %{@beside => true}},
          {"off", "--disable #{@beside}", nil},
          {"on", "-c features.#{@beside}=true", nil}
        ] do
      World.put_settings(context, %{"providers" => %{"codex" => %{"launchArgs" => arguments}}})
      before = length(opened(context))
      context = World.launch_on(context, title, "codex", "hello")
      World.await_runs(context, title, ["completed"])
      assert [{"start", config}] = Enum.drop(opened(context), before)

      feature = for {"features." <> name, on} <- config, into: %{}, do: {name, on}
      feature = Map.merge(config["features"] || %{}, feature)
      assert feature == (named || %{}), title
    end
  end

  test "a configuration Codex cannot read leaves its features alone", %{tmp_dir: dir} do
    World.put_os_env("FAKE_CODEX_CONFIG", "error")
    context = dir |> world() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    assert [{"start", config}] = opened(context)
    refute is_map_key(config, "features")
    refute is_map_key(config, "mcp_optional_startup_grace_ms")
  end

  # One that names the report tools' server and no other has no waiting tools to set apart.
  test "HAL-C2's instructions come from one of the two servers Codex is given", %{tmp_dir: dir} do
    context = world(dir)
    Mc.ensure(HalC2.Mcp)
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    assert [{"start", %{"mcp_servers" => servers}}] = opened(context)
    assert %{"hal-c2" => usual, "hal-c2-direct" => direct} = servers
    assert usual["url"] == direct["url"]
    assert usual["disabled_tools"] == direct["enabled_tools"]

    assert instructions(usual, "initialize") =~ "delegate_task"
    assert instructions(direct, "initialize") == nil
    assert instructions(usual, "server/discover") =~ "delegate_task"
    assert instructions(direct, "server/discover") == nil
  end

  # Over HTTP, as Codex asks: the header has to get past the endpoint's own list.
  defp instructions(server, method) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    params =
      if method == "initialize",
        do: %{"protocolVersion" => "2025-06-18"},
        else: %{"_meta" => meta}

    headers =
      Map.merge(server["http_headers"], %{
        "content-type" => "application/json",
        "accept" => "application/json, text/event-stream",
        "mcp-protocol-version" => params["protocolVersion"] || "2026-07-28",
        "mcp-method" => method
      })

    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
    assert %{status: 200, body: answer} = Req.post!(server["url"], json: body, headers: headers)
    assert %{"result" => result} = if(is_binary(answer), do: JSON.decode!(answer), else: answer)
    result["instructions"]
  end
end
