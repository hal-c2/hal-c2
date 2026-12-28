defmodule HalC2.PiExtensionTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.{Dispatcher, Env, FakeHttp, PiExtension}

  @moduletag :tmp_dir

  test "the Pi extension carries the same orchestration instructions every provider gets", %{
    tmp_dir: dir
  } do
    Application.put_env(:hal_c2, :home, dir)

    source = HalC2.Pi.extension_path() |> File.read!()

    assert source =~ JSON.encode!(HalC2.Mcp.instructions())
    refute source =~ "__HAL_C2_INSTRUCTIONS__"
  end

  # An unsandboxed code review's server (`HalC2.Mcp.kept_to/1`) has its plugin's tools
  # alone, so the extension adds no orchestration instructions for it.
  test "a Pi kept to its plugin's tools is told so, and an ordinary one is not", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    server = %{url: "http://127.0.0.1:1/mcp", authorization: "Bearer t"}

    flag = fn mcp ->
      {:ok, _argv, env} = HalC2.Pi.launch("pi", mcp: mcp)
      Map.new(env)["HAL_C2_MCP_PLUGIN_TOOLS"]
    end

    assert flag.(Map.put(server, :report, true)) == "1"
    assert flag.(server) == ""
    assert flag.(nil) == ""
    assert File.read!(HalC2.Pi.extension_path()) =~ ~s(HAL_C2_MCP_PLUGIN_TOOLS === "1")
  end

  test "an untrusted workspace disables discovered extensions and MCP but keeps HAL-C2's", %{
    tmp_dir: dir
  } do
    Application.put_env(:hal_c2, :home, dir)

    assert {:ok, argv, _env} = HalC2.Pi.launch("pi", trusted: false)
    assert "--no-extensions" in argv
    assert "--no-mcp" in argv
    assert "--no-context-files" in argv
    assert "--no-prompt-templates" in argv
    assert "--no-skills" in argv

    extension = Enum.find_index(argv, &(&1 == "--extension"))
    disabled = Enum.find_index(argv, &(&1 == "--no-extensions"))
    assert disabled < extension
    assert Enum.at(argv, extension + 1) == HalC2.Pi.extension_path()

    assert {:ok, trusted, _env} = HalC2.Pi.launch("pi")
    refute "--no-mcp" in trusted
  end

  # Pi keeps its own project trust (a folder approved before, or `defaultProjectTrust`),
  # which `--no-approve` overrides for the run; the user's `--approve` does not undo it.
  test "an untrusted workspace has Pi ignore project-local files over the user's --approve", %{
    tmp_dir: dir
  } do
    Application.put_env(:hal_c2, :home, dir)

    start_supervised!(HalC2.Settings)
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"pi" => %{"launchArgs" => "--approve --name -a"}}},
        version
      )

    assert {:ok, argv, _env} = HalC2.Pi.launch("pi", trusted: false)
    assert "--no-approve" in argv
    refute "--approve" in argv
    assert ["--name", "-a"] in Enum.chunk_every(argv, 2, 1, :discard)

    assert {:ok, trusted, _env} = HalC2.Pi.launch("pi")
    assert "--approve" in trusted
    refute "--no-approve" in trusted
  end

  # `--no-approve` arrived in Pi 0.79.0; HAL-C2's floor (0.80.5) is above it.
  test "an untrusted launch below the Pi floor is refused naming the floor, a trusted one is not",
       %{tmp_dir: dir} do
    id = "pi"
    key = {HalC2.Acp, id, :pi_checked}
    installed([pi = pi(dir, "bin/pi", "", Path.join(dir, "ran"))])

    assert {:ok, _argv, _env} = HalC2.Pi.launch(id, trusted: false)

    for {version, below?} <- [
          {"0.79.0", true},
          {"0.80.4", true},
          {"0.80.5", false},
          {"1.7.0", false}
        ] do
      HalC2.PersistentTerm.put(key, {HalC2.ProviderCli.identity(pi), version})

      assert {:ok, _, _} = HalC2.Pi.launch(id, trusted: true)

      if below? do
        assert {:error, "Pi #{version} is unsupported. Update to Pi 0.80.5 or newer."} ==
                 HalC2.Pi.launch(id, trusted: false)
      else
        assert {:ok, argv, _} = HalC2.Pi.launch(id, trusted: false)
        assert "--no-approve" in argv
      end
    end
  end

  # The version is that of the program the check ran, so it says nothing of another one.
  test "the Pi floor is that of the program being started", %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    start_supervised!(HalC2.Settings)
    HalC2.Settings.update(fn _ -> %{"providers" => %{"pi" => %{"enabled" => true}}} end)
    ran = Path.join(dir, "ran")
    untrusted = fn -> HalC2.Pi.launch("pi", trusted: false) end
    refused = {:error, "Pi 0.79.0 is unsupported. Update to Pi 0.80.5 or newer."}

    old = pi(dir, "old/pi", "0.79.0", ran)
    installed([old])
    assert :ok = HalC2.Acp.load(["pi"])
    checks = File.read!(ran)
    assert untrusted.() == refused

    # Another copy comes ahead of it, whose version nothing has read yet.
    new = pi(dir, "new/pi", "0.80.5", ran)
    installed([new, old])
    assert {:ok, [^new | _], _env} = untrusted.()

    # Read, it is allowed, which says nothing for the old one either.
    assert :ok = HalC2.Acp.load(["pi"])
    assert {:ok, [^new | _], _env} = untrusted.()

    # A file put in its place is another program too.
    pi(dir, "new/next", "0.79.0", ran)
    File.rename!(Path.join(dir, "new/next"), new)
    assert {:ok, [^new | _], _env} = untrusted.()
    assert :ok = HalC2.Acp.load(["pi"])
    before = File.read!(ran)
    assert before != checks
    assert untrusted.() == refused

    # Asking never runs it.
    for _ <- 1..3, do: untrusted.()
    assert File.read!(ran) == before

    # An instance with a PATH of its own runs, and is checked by, the one found there.
    installed([new])
    instance = %{"driver" => "pi", "enabled" => true}
    path = [%{"name" => "PATH", "value" => Dispatcher.path([Path.dirname(old)])}]

    HalC2.Settings.update(fn _ ->
      %{"providerInstances" => %{"own" => Map.put(instance, "environment", path)}}
    end)

    on_exit(fn -> HalC2.Acp.forget("own") end)
    pi(dir, "new/pi", "0.80.5", ran)
    assert :ok = HalC2.Acp.load(["own"])
    assert HalC2.Pi.launch("own", trusted: false) == refused
  end

  # HAL-C2 remembers an "always allow" by these words, so they must name one call.
  test "what the user is asked names the whole call, however long it is", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    asked = fn command -> PiExtension.asks("bash", %{"command" => command})["message"] end

    # The JSON around a command is 19 characters: 3,999 are shown whole.
    whole = String.duplicate("a", 3_980)
    assert asked.(whole) == ~s({\n  "command": "#{whole}"\n})

    long = String.duplicate("a", 3_981)
    [shown, note] = long |> asked.() |> String.split("\n\n")
    assert String.length(shown) == 3_800

    digest =
      :crypto.hash(:sha256, ~s({\n  "command": "#{long}"\n})) |> Base.encode16(case: :lower)

    assert note == "200 more characters are not shown. SHA-256 of the whole input: #{digest}"
    assert asked.(long) == asked.(long)
    refute asked.(long <> "b") == asked.(long <> "c")

    # An emoji the cut falls in is left out whole: half of one is not JSON.
    [shown, note] = asked.(String.duplicate("a", 3_782) <> "😀" <> long) |> String.split("\n\n")
    assert String.length(shown) == 3_799
    assert note =~ ~r/^\d+ more characters/
  end

  test "a tool's own claim to be read-only does not skip the approval", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    # HAL-C2's server is not there, so no name under it is known to be read-only.
    assert %{"title" => "Allow mcp__hal-c2__hal_c2_background_wait?"} =
             PiExtension.asks("mcp__hal-c2__hal_c2_background_wait", %{"readOnlyHint" => true})

    assert PiExtension.asks("read", %{"path" => "a"}) == nil
  end

  # Some models refuse a tool whose schema has no `properties`.
  test "each HAL-C2 tool lists its properties, one without any too", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    schema = %{"type" => "object", "properties" => %{"a" => %{}}, "required" => ["a"]}

    env =
      tools(%{
        "none" => {nil, %{}},
        "bare" => {%{"type" => "object"}, %{}},
        "some" => {schema, %{}}
      })

    offered = PiExtension.run("session_start", %{}, %{}, env)["tools"]

    assert Map.new(offered, &{&1["name"], &1["parameters"]}) == %{
             "mcp__hal-c2__none" => %{"type" => "object", "properties" => %{}},
             "mcp__hal-c2__bare" => %{"type" => "object", "properties" => %{}},
             "mcp__hal-c2__some" => schema
           }
  end

  # Pi 0.99 keeps a "deferred" tool from the model until `tool_search` finds it.
  test "optional tools wait to be searched for only where Pi can find them", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    env = tools(%{"delegate_task" => {nil, %{}}, "preview_open" => {nil, %{}}})
    pi = "builtin:tool-search"

    offered = fn ctx, env ->
      told = PiExtension.run("session_start", %{}, ctx, env)
      ours = for "mcp__hal-c2__" <> name <- told["active"], do: name
      {Enum.sort(ours), "tool_search" in told["active"], told["found"]}
    end

    found = {["delegate_task"], true, ["mcp__hal-c2__preview_open"]}
    direct = {["delegate_task", "preview_open"], false, []}

    for search <- [pi, "<builtin:tool-search>"],
        do: assert(offered.(%{"search" => search}, env) == found)

    # An older Pi, and one whose `tool_search` is some extension's own.
    assert offered.(%{}, env) == direct
    assert offered.(%{"search" => "/home/me/search.ts"}, env) == direct

    # The user's flags: tools that leave ours alone, one of ours, and no searching.
    flags = &%{"search" => pi, "argv" => &1}
    assert offered.(flags.(["--tools", "read,bash"]), env) == found
    assert offered.(flags.(["--tools", "read, mcp__hal-c2__preview_open"]), env) == direct
    assert offered.(flags.(["-t", "-tool_search"]), env) == direct

    # A thread kept to its plugin's tools is offered all of them.
    assert offered.(%{"search" => pi}, Map.put(env, "HAL_C2_MCP_PLUGIN_TOOLS", "1")) == direct
  end

  test "Pi is told to search only when it has tools to find", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    env = tools(%{"delegate_task" => {nil, %{}}, "preview_open" => {nil, %{}}})
    event = %{"type" => "before_agent_start", "prompt" => "hi", "systemPrompt" => "You are Pi."}

    prompt = fn ctx ->
      ctx = Map.put(ctx, "started", true)
      PiExtension.run("before_agent_start", event, ctx, env)["result"]["systemPrompt"]
    end

    assert prompt.(%{"search" => "builtin:tool-search"}) =~ "not listed with `tool_search`"
    refute prompt.(%{}) =~ "tool_search"
  end

  test "a tool's answer reaches Pi once, and one that failed is thrown", %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    text = &%{"type" => "text", "text" => &1}
    twice = %{"structuredContent" => %{"ok" => true}}

    env =
      tools(%{
        "same" => {nil, Map.put(twice, "content", [text.(~s({ "ok": true }))])},
        "more" => {nil, Map.put(twice, "content", [text.("All good.")])},
        "failed" => {nil, %{"content" => [text.("No such thread")], "isError" => true}}
      })

    answer = fn name ->
      call = %{"name" => "mcp__hal-c2__" <> name, "params" => %{}}
      PiExtension.run("run_tool", call, %{}, env)["result"]
    end

    assert answer.("same")["content"] == [text.(~s({ "ok": true }))]
    assert answer.("more")["content"] == [text.(~s(All good.\n{"ok":true}))]
    # Pi marks a call failed only when the tool throws.
    assert answer.("failed") == %{"threw" => "No such thread"}
  end

  # What Pi has to reach a HAL-C2 server with `tools`, each a name with its input schema
  # and what a call of it answers.
  defp tools(tools) do
    {url, _log} =
      FakeHttp.start(%{
        "/mcp" => fn conn ->
          case JSON.decode!(conn.assigns.fake_http_body) do
            %{"method" => "initialize", "id" => id} ->
              {200, %{"id" => id, "result" => %{}}}

            %{"method" => "tools/list", "id" => id} ->
              listed =
                for {name, {schema, _answer}} <- tools do
                  if schema,
                    do: %{"name" => name, "inputSchema" => schema},
                    else: %{"name" => name}
                end

              {200, %{"id" => id, "result" => %{"tools" => listed}}}

            %{"method" => "tools/call", "id" => id, "params" => %{"name" => name}} ->
              {200, %{"id" => id, "result" => elem(tools[name], 1)}}

            _notification ->
              {202, %{}}
          end
        end
      })

    %{"HAL_C2_MCP_URL" => url <> "/mcp", "HAL_C2_MCP_BEARER_TOKEN" => "a-test-token"}
  end

  # The copies of Pi there are, in the order they are found, and none of mise's.
  defp installed(files) do
    Env.put_app(:provider_cli_mise, "/nonexistent/mise")
    Env.put_system("PATH", Dispatcher.path(Enum.map(files, &Path.dirname/1)))
    HalC2.ProviderCli.forget()

    on_exit(fn ->
      HalC2.Acp.forget("pi")
      HalC2.ProviderCli.forget()
    end)
  end

  # Setting the level of a Pi before 0.84.3 changes the user's own setting, so one that
  # nothing says the version of is not taken for a newer one.
  test "a thinking level is for a Pi known to keep it to the session", %{tmp_dir: dir} do
    Env.put_app(:home, dir)
    start_supervised!(HalC2.Settings)
    HalC2.Settings.update(fn _ -> %{"providers" => %{"pi" => %{"enabled" => true}}} end)
    ran = Path.join(dir, "ran")

    replace = fn version ->
      next = pi(dir, "bin/next", version, ran)
      File.rename!(next, Path.join(dir, "bin/pi"))
    end

    installed([pi(dir, "bin/pi", "0.84.3", ran)])
    # Not checked yet.
    assert HalC2.Acp.pi_thinking_floor("pi") == :ok
    assert :ok = HalC2.Acp.load(["pi"])
    assert HalC2.Acp.pi_thinking_floor("pi") == :ok

    # Another Pi was put in its place since the check.
    replace.("0.84.2")
    assert {:error, "Pi 0.84.2" <> _} = HalC2.Acp.pi_thinking_floor("pi")
    replace.("0.85.0")
    assert HalC2.Acp.pi_thinking_floor("pi") == :ok
    replace.("")
    assert HalC2.Acp.pi_thinking_floor("pi") == :unknown
  end

  # A Pi that only says its version, and notes in `ran` that it was asked by a launch.
  defp pi(dir, name, version, ran) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      "#!/bin/sh\necho x >> '#{ran}'\n[ \"$1\" = --version ] && echo #{version}\n"
    )

    File.chmod!(path, 0o755)
    path
  end
end
