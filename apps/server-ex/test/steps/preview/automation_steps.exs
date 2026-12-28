defmodule HalC2.Steps.Preview.Automation do
  @moduledoc """
  Steps for `features/preview/automation.feature`: agents' `preview_*` MCP tools,
  routed by `HalC2.PreviewAutomation` to desktops' browsers.

  A desktop is a socket subscribed to the `previewAutomation` shape
  (`context.desktops`, by name; its client id is the name). The agent's tool call
  runs in a task while this process answers the requests the desktops receive with
  `previewAutomation.respond`, as a desktop's browser panel would, and logs each
  `{desktop, request}` in `context.log`. `context.answers` overrides the browser's
  answer per operation; a scenario that names no desktop gets `desktop-1`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.WsClient

  @host_sub 81
  @watch 82
  @page "http://localhost:5173/"
  @recording "recorded preview video"
  # What a current desktop advertises (`PREVIEW_AUTOMATION_OPERATIONS`).
  @all_operations ~w(status open navigate snapshot click type press scroll evaluate waitFor
                     recordingStart recordingStop resize setColorScheme)

  # The agent's phrasing of an action: {tool, arguments, operation}.
  @actions %{
    "read the tab's status" => {"preview_status", %{}, "status"},
    "navigate" => {"preview_navigate", %{"url" => "http://localhost:5173/about"}, "navigate"},
    "navigate to another address" =>
      {"preview_navigate", %{"url" => "http://localhost:5173/about"}, "navigate"},
    "resize the page" =>
      {"preview_resize", %{"mode" => "custom", "width" => 375, "height" => 667}, "resize"},
    "switch the page between light and dark" =>
      {"preview_set_appearance", %{"colorScheme" => "dark"}, "setColorScheme"},
    "click a button" => {"preview_click", %{"selector" => "button"}, "click"},
    "type text into a field" =>
      {"preview_type", %{"selector" => "#email", "text" => "sam@example.com"}, "type"},
    "scroll the page" => {"preview_scroll", %{"deltaY" => 600}, "scroll"},
    "wait for text to appear" => {"preview_wait_for", %{"text" => "Saved"}, "waitFor"},
    "evaluate a script in the page" =>
      {"preview_evaluate", %{"expression" => "document.title"}, "evaluate"},
    "take a snapshot" => {"preview_snapshot", %{}, "snapshot"},
    "start a recording" => {"preview_recording_start", %{}, "recordingStart"}
  }

  @operations %{
    "a status read" => "status",
    "a navigation" => "navigate",
    "a resize" => "resize",
    "a color scheme change" => "setColorScheme",
    "typing" => "type",
    "a scroll" => "scroll",
    "a wait" => "waitFor",
    "an evaluation" => "evaluate",
    "a recording start" => "recordingStart"
  }

  # --- hosts and routing -------------------------------------------------------------------

  step "a desktop offers its browser to the MC", context do
    connect_desktop(context, "desktop-1")
  end

  step "the MC confirms the connection", context do
    %{connection_id: connection_id} = context.desktops["desktop-1"]
    assert is_binary(connection_id) and connection_id != ""
    assert %{connection_id: ^connection_id} = broker().clients["desktop-1"]
    context
  end

  step "the desktop receives the agent's browser actions from then on", context do
    context = act(context, "click a button", %{"tabId" => "tab-1"})
    assert {:ok, %{"done" => "click"}} = context.result
    assert [{"desktop-1", _}] = requests(context, "click")
    context
  end

  step "an agent has already acted in the browser of one desktop", context do
    context = context |> connect_desktop("desktop-1") |> act("read the tab's status")
    assert [{"desktop-1", _}] = requests(context, "status")
    context
  end

  # The newer desktop is focused too, so a fresh choice would pick it.
  step "a second desktop is also available", context do
    context |> connect_desktop("desktop-2") |> focus("desktop-2")
  end

  step "the agent takes another browser action", context do
    act(context, "click a button")
  end

  step "the action goes to the same desktop as before", context do
    assert [{"desktop-1", _}] = requests(context, "click")
    context
  end

  step "two desktops offer their browsers", context do
    context |> connect_desktop("desktop-1") |> connect_desktop("desktop-2")
  end

  # The first, so focus rather than registering last is what decides.
  step "only one of them has its window focused", context do
    focus(context, "desktop-1")
  end

  step "an agent takes its first browser action", context do
    act(context, "click a button", %{"tabId" => "tab-1"})
  end

  # Both desktops, the first focused, so only what the second reports about
  # the asked-about tab can send a new session to it.
  step "the first desktop has its window focused", context do
    context |> connect_desktop("desktop-1") |> connect_desktop("desktop-2") |> focus("desktop-1")
  end

  step "the second desktop is showing the tab the agent is asked about", context do
    report_tabs(context, "desktop-2", %{"visibleTabIds" => ["tab-asked"]})
  end

  step "the second desktop has a live copy of the tab the agent is asked about", context do
    report_tabs(context, "desktop-2", %{"liveTabIds" => ["tab-asked"]})
  end

  step "the second desktop has only a snapshot of its browser", context do
    report_tabs(context, "desktop-2", %{"snapshotOnly" => true})
  end

  step "an agent takes its first browser action on that tab", context do
    act(context, "click a button", %{"tabId" => "tab-asked"})
  end

  step "the action goes to the first desktop", context do
    assert [{"desktop-1", _}] = requests(context, "click")
    context
  end

  step "the action goes to the second desktop", context do
    assert [{"desktop-2", _}] = requests(context, "click")
    context
  end

  # What its browser holds, reported the way focus is, keeping its focus.
  defp report_tabs(context, name, fields) do
    desktop = context.desktops[name]
    focused = broker().clients[desktop.client_id].focused

    payload =
      Map.merge(fields, %{
        "clientId" => desktop.client_id,
        "connectionId" => desktop.connection_id,
        "focused" => focused
      })

    {nil, client} =
      Mc.call!(desktop.client, context.mc.environment, "previewAutomation.focusHost", payload)

    put_in(context, [:desktops, name, :client], client)
  end

  step "the action goes to the desktop that can do the most, preferring the focused one",
       context do
    assert [{"desktop-1", _}] = requests(context, "click")
    clients = broker().clients
    most = clients |> Map.values() |> Enum.map(&MapSet.size(&1.operations)) |> Enum.max()
    assert MapSet.size(clients["desktop-1"].operations) == most
    assert clients["desktop-1"].focused and not clients["desktop-2"].focused
    context
  end

  step "no desktop is offering its browser", context do
    services()
    assert broker().clients == %{}
    Map.put(context, :no_desktop, true)
  end

  step "an agent asks to take a snapshot", context do
    tool(context, "preview_snapshot", %{})
  end

  step "the tool fails with {string}", %{args: [message]} = context do
    assert {:error, _tag, ^message} = context.result
    context
  end

  # A second desktop that can record is available, so a swap would be possible.
  step "an agent is working in a desktop browser that cannot record", context do
    operations = @all_operations -- ~w(recordingStart recordingStop)

    context
    |> connect_desktop("desktop-1", operations)
    |> act("read the tab's status")
    |> connect_desktop("desktop-2")
  end

  step "the tool fails saying no host is available for that action", context do
    assert {:error, "PreviewAutomationNoAvailableHostError", message} = context.result
    assert message =~ "No preview automation host is available for recordingStart."
    context
  end

  step "the agent's later actions still go to the same browser", context do
    context = act(context, "click a button")
    assert [{"desktop-1", _}] = requests(context, "click")
    assert requests(context, "recordingStart") == []
    context
  end

  step "an agent is working in a desktop browser", context do
    context |> connect_desktop("desktop-1") |> act("read the tab's status")
  end

  # The broker's own timer message, sent now rather than after 15 seconds; the
  # status check it then sends is answered as any status read is.
  step "the desktop does not answer an action within its time limit but answers a status check",
       context do
    context
    |> answer("click", fn _request, _context -> :timeout end)
    |> act("click a button")
    # Only that click was slow; the page answers the next one.
    |> Map.update!(:answers, &Map.delete(&1, "click"))
  end

  # The status check's timer runs out now too, rather than after 5 seconds.
  step "the desktop answers neither an action nor a status check within their time limits",
       context do
    context
    |> answer("click", fn _request, _context -> :timeout end)
    |> answer("status", fn _request, _context -> :probe_timeout end)
    |> act("click a button")
  end

  step "the tool fails saying the click timed out while the desktop is still answering",
       context do
    assert {:error, "PreviewAutomationTimeoutError", message} = context.result
    assert message =~ "Preview automation click timed out after 15000ms."
    assert message =~ "The desktop is still answering, so its connection is fine"
    context
  end

  step "the tool fails saying the click timed out and the desktop was dropped", context do
    assert {:error, "PreviewAutomationTimeoutError", message} = context.result
    assert message =~ "Preview automation click timed out after 15000ms."
    assert message =~ "did not answer a status check either, so its connection was dropped"
    context
  end

  step "the same desktop takes the agent's next action", context do
    assert Map.has_key?(broker().clients, "desktop-1")
    context = act(context, "click a button")
    assert {:ok, _} = context.result
    assert [{"desktop-1", _}, {"desktop-1", _}] = requests(context, "click")
    context
  end

  step "the agent presses a key allowing 30 seconds", context do
    tool(context, "preview_press", %{"key" => "Enter", "timeoutMs" => 30_000})
  end

  step "the tool fails saying preview_press does not take a time limit", context do
    assert {:error, "PreviewAutomationInvalidInputError", message} = context.result
    assert message =~ "preview_press does not take timeoutMs"
    context
  end

  step "no key press reaches the desktop browser", context do
    assert requests(context, "press") == []
    context
  end

  step "the MC drops that desktop so it has to register again", context do
    %{client: client} = context.desktops["desktop-1"]
    ended? = &(&1["t"] == "end" and &1["id"] == @host_sub)

    # The broker answers the agent before it ends the stream, but the end can still
    # reach the socket first, while the tool's answer was being waited on.
    unless Enum.any?(context[:passed] || [], fn {name, frame} ->
             name == "desktop-1" and ended?.(frame)
           end),
           do: Mc.await(client, ended?)

    refute Map.has_key?(broker().clients, "desktop-1")
    context
  end

  step "the action is not tried a second time", context do
    assert [{"desktop-1", %{"timeoutMs" => 15_000}}] = requests(context, "click")
    assert broker().pending == %{}
    context
  end

  # The desktop answers with its own page timeout just inside the MC's limit
  # (its host leaves itself an answer margin), as a timed-out wait does.
  step "an agent is waiting for a page in a desktop browser", context do
    context
    |> connect_desktop("desktop-1")
    |> answer("waitFor", fn _request, _context ->
      {:error,
       %{
         "_tag" => "PreviewAutomationTimeoutError",
         "message" => "Preview automation waitFor timed out after 15000ms."
       }}
    end)
  end

  step "the page wait times out and the browser says so within a second of the time limit",
       context do
    act(context, "wait for text to appear")
  end

  step "the tool fails with the browser's timeout", context do
    assert {:error, "PreviewAutomationTimeoutError",
            "Preview automation waitFor timed out after 15000ms." <> cause} = context.result

    assert cause =~ "The desktop is still answering"

    context
  end

  step "the agent's next action goes to the same browser", context do
    assert Map.has_key?(broker().clients, "desktop-1")
    context = act(context, "click a button", %{"tabId" => "tab-1"})
    assert {:ok, _} = context.result
    assert [{"desktop-1", _}] = requests(context, "click")
    context
  end

  # The browser's timeout answer says whether the click's target is on the page.
  step ~r/^the agent clicks (?<target>.+) and the click times out$/,
       %{args: [target]} = context do
    {args, named, matched} =
      case target do
        "the selector \".definitely-no-such-target\"" ->
          {%{"selector" => ".definitely-no-such-target"}, ".definitely-no-such-target", false}

        "a locator for a button behind an open dialog" ->
          {%{"locator" => "role=button[name='Behind the dialog']"},
           "role=button[name='Behind the dialog']", true}
      end

    timed_out = %{
      "_tag" => "PreviewAutomationTimeoutError",
      "message" => "Preview automation click timed out after 15000ms.",
      "detail" => %{"matched" => matched}
    }

    context
    |> Map.put(:click_target, named)
    |> answer("click", fn _request, _context -> {:error, timed_out} end)
    |> tool("preview_click", args)
  end

  step ~r/^the tool fails naming that target and saying it (?<matches>.+)$/,
       %{args: [matches]} = context do
    assert {:error, "PreviewAutomationTimeoutError", message} = context.result
    assert message =~ "timed out after 15000ms"
    assert message =~ context.click_target
    assert message =~ matches
    context
  end

  step "it warns that the click may still have happened", context do
    assert {:error, _tag, message} = context.result
    assert message =~ "The click may still have happened."
    context
  end

  step "the page an agent opens takes 20 seconds to answer", context do
    answer(context, "open", fn _request, _context ->
      {:error,
       %{
         "_tag" => "PreviewAutomationNavigationTimeoutError",
         "message" => "Preview navigation did not reach load readiness in time."
       }}
    end)
  end

  step "the agent opens it with preview_open", context do
    tool(context, "preview_open", %{"url" => @page})
  end

  step "the tool fails saying the navigation timed out after 15000ms", context do
    assert {:error, "PreviewAutomationNavigationTimeoutError",
            "Preview automation navigation timed out after 15000ms."} = context.result

    context
  end

  step "an agent is waiting on an action in a desktop browser", context do
    context |> connect_desktop("desktop-1") |> hold("click a button", %{"tabId" => "tab-1"})
  end

  step "that desktop disconnects", context do
    {desktop, desktops} = Map.pop(context.desktops, "desktop-1")
    Mint.HTTP.close(desktop.client.conn)
    finish(%{Map.delete(context, :held) | desktops: desktops})
  end

  step "the tool fails saying the client disconnected during the action", context do
    assert {:error, "PreviewAutomationClientDisconnectedError",
            "Preview automation client desktop-1 disconnected during click."} = context.result

    context
  end

  step "a desktop is registered as a browser host", context do
    connect_desktop(context, "desktop-1")
  end

  # With an action waiting on the old connection, so its fate can be checked.
  step "the same desktop registers again", context do
    context = hold(context, "click a button", %{"tabId" => "tab-1"})
    {old, desktops} = Map.pop(context.desktops, "desktop-1")

    %{context | desktops: Map.put(desktops, "old desktop-1", old)}
    |> Map.put(:old_task, context.task)
    |> Map.drop([:task, :held])
    |> connect_desktop("desktop-1")
  end

  step "only the new connection receives actions", context do
    context = act(context, "scroll the page", %{"tabId" => "tab-1"})
    assert {:ok, _} = context.result
    assert [{"desktop-1", _}] = requests(context, "scroll")
    new = context.desktops["desktop-1"].connection_id
    assert new != context.desktops["old desktop-1"].connection_id
    assert %{connection_id: ^new} = broker().clients["desktop-1"]
    context
  end

  step "actions pending on the old connection fail as disconnected", context do
    assert {:error, "PreviewAutomationClientDisconnectedError",
            "Preview automation client desktop-1 disconnected during click."} =
             Task.await(context.old_task, 2_000)

    context
  end

  step "an agent navigated a specific browser tab", context do
    context = tool(context, "preview_navigate", %{"tabId" => "tab-2", "url" => @page})
    assert {:ok, %{"tabId" => "tab-2"}} = context.result
    context
  end

  step "the agent takes a snapshot without naming a tab", context do
    tool(context, "preview_snapshot", %{})
  end

  step "the snapshot is of the tab the agent last touched", context do
    assert {:ok, %{"tabId" => "tab-2"}, _content} = context.result
    assert [{_, %{"tabId" => "tab-2", "tabIdExplicit" => false}}] = requests(context, "snapshot")
    context
  end

  step "an agent's current tab is its first browser tab", context do
    context = tool(context, "preview_navigate", %{"tabId" => "tab-1", "url" => @page})
    assert {:ok, %{"tabId" => "tab-1"}} = context.result
    context
  end

  # As the tools do when they look up the page an action left a tab on.
  step "the MC checks another tab's page for a tool result", context do
    scope = caller(context)
    opts = [tab_id: "tab-2", update_current_tab: false]
    context = serve(context, fn -> HalC2.PreviewAutomation.invoke(scope, "status", %{}, opts) end)
    assert {:ok, %{"tabId" => "tab-2"}} = context.result
    context
  end

  step "the agent's current tab stays the first one", context do
    context = act(context, "click a button")
    assert [{_, %{"tabId" => "tab-1", "tabIdExplicit" => false}}] = requests(context, "click")
    context
  end

  step ~r/^the desktop browser answers the agent's action with (?<failure>.+)$/,
       %{args: [failure]} = context do
    {action, args, error} =
      case failure do
        "an unsupported action" ->
          {"scroll the page", %{"tabId" => "tab-1"},
           %{"_tag" => "PreviewAutomationUnsupportedClientError"}}

        "a missing named tab" ->
          {"click a button", %{"tabId" => "tab-9"},
           %{"_tag" => "PreviewAutomationTabNotFoundError"}}

        "no active tab" ->
          {"click a button", %{}, %{"_tag" => "PreviewAutomationTabNotFoundError"}}

        "a failure without any details" ->
          {"click a button", %{"tabId" => "tab-1"}, nil}
      end

    {_tool, _args, operation} = @actions[action]

    context
    |> answer(operation, fn _request, _context -> {:error, error} end)
    |> act(action, args)
  end

  # --- tools ---------------------------------------------------------------------------------

  step "an agent opens a preview without saying whether to show it", context do
    context |> current_tab(@page) |> tool("preview_open", %{"url" => @page})
  end

  step "whether the browser comes to the front follows the user's desktop preference",
       context do
    assert [{_, %{"input" => input}}] = requests(context, "open")
    refute Map.has_key?(input, "open")
    refute Map.has_key?(input, "show")
    context
  end

  step "an existing tab for the same page is reused", context do
    assert [{_, %{"tabId" => "tab-1", "input" => %{"url" => @page, "reuseExistingTab" => true}}}] =
             requests(context, "open")

    context
  end

  step "an agent opens a preview and asks to show it", context do
    tool(context, "preview_open", %{"url" => @page, "show" => true})
  end

  step "the browser comes to the front with the page", context do
    assert [{_, %{"input" => %{"url" => @page, "open" => true}}}] = requests(context, "open")
    assert {:ok, _} = context.result
    context
  end

  step "an agent opens a preview of port {int} in its environment",
       %{args: [port]} = context do
    tool(context, "preview_open", %{
      "target" => %{"kind" => "environment-port", "port" => port}
    })
  end

  step "an agent opens a preview of port {int} in its environment and also gives the address {string}",
       %{args: [port, address]} = context do
    tool(context, "preview_open", %{
      "target" => %{"kind" => "environment-port", "port" => port},
      "url" => address
    })
  end

  step "the tab opens on that environment's port {int}", %{args: [port]} = context do
    assert {:ok, %{"done" => "open"}} = context.result
    assert [{_, %{"input" => input}}] = requests(context, "open")
    assert input["target"] == %{"kind" => "environment-port", "port" => port}
    refute Map.has_key?(input, "url")
    context
  end

  step "the agent did not have to navigate the tab afterwards", context do
    assert requests(context, "navigate") == []
    context
  end

  step ~r/^an agent opens a preview with (?:the address "(?<address>[^"]*)"|no address)$/,
       %{args: [address]} = context do
    if address in [nil, ""],
      do: tool(context, "preview_open", %{}),
      else: tool(context, "preview_open", %{"url" => address})
  end

  step ~r/^the open fails saying the protocol "(?<protocol>[^"]*)" is unsupported$/,
       %{args: [protocol]} = context do
    assert {:error, "PreviewAutomationInvalidInputError", message} = context.result
    assert message =~ "protocol \"#{protocol}\" is unsupported"
    assert requests(context, "open") == []
    context
  end

  step "the tab opens on {string}", %{args: [url]} = context do
    assert {:ok, %{"done" => "open"}} = context.result
    assert [{_, %{"input" => %{"url" => ^url}}}] = requests(context, "open")
    context
  end

  step "a blank tab opens", context do
    assert {:ok, %{"done" => "open"}} = context.result
    assert [{_, %{"input" => input}}] = requests(context, "open")
    refute Map.has_key?(input, "url")
    refute Map.has_key?(input, "target")
    context
  end

  step ~r/^an agent sends (?<sent>preview_.+)$/, %{args: [sent]} = context do
    invalid = %{
      "_tag" => "PreviewAutomationInvalidSelectorError",
      "message" => "Preview automation click rejected the target in tab tab-1: unexpected token"
    }

    case sent do
      "preview_open with the address \"about:blank\"" ->
        tool(context, "preview_open", %{"url" => "about:blank"})

      "preview_click with a locator it cannot parse" ->
        context
        |> answer("click", fn _request, _context -> {:error, invalid} end)
        |> tool("preview_click", %{"locator" => "role==[[", "tabId" => "tab-1"})

      "preview_click with an invalid CSS selector" ->
        context
        |> answer("click", fn _request, _context -> {:error, invalid} end)
        |> tool("preview_click", %{"selector" => "button[", "tabId" => "tab-1"})
    end
  end

  step ~r/^the tool fails explaining (?<guidance>.+)$/, %{args: [guidance]} = context do
    assert {:error, _tag, message} = context.result

    case guidance do
      "the address forms it accepts, and that a blank tab comes from preview_open with no address" ->
        assert message =~ "absolute http(s) URL or a schemeless host"
        assert message =~ "Omit the address to open a blank tab"

      "the locator forms it accepts" ->
        assert message =~ "Locators look like role=button[name='Send'] or text=Continue"

      "how to write a CSS selector or use a locator instead" ->
        assert message =~ "CSS selector such as button[type='submit']"
        assert message =~ "or a locator like role=button[name='Send'] instead"
    end

    context
  end

  # The browser host knows its own tabs, and refuses an open that names one it
  # has not got; the MC forwards that tab as explicit and never substitutes.
  step "the thread has no browser tab {string}", %{args: [_tab]} = context do
    answer(context, "open", fn _request, _context ->
      {:error, %{"_tag" => "PreviewAutomationTabNotFoundError"}}
    end)
  end

  step "an agent opens a preview naming the tab {string}", %{args: [tab]} = context do
    tool(context, "preview_open", %{"tabId" => tab})
  end

  step "the agent is told the tab is not open", context do
    assert {:error, "PreviewAutomationTabNotFoundError",
            "Preview tab tab-9 was not found for open."} = context.result

    context
  end

  step "no new tab is opened", context do
    assert [{_, %{"tabId" => "tab-9", "tabIdExplicit" => true}}] = requests(context, "open")
    context
  end

  # Both threads' agents run as the one provider instance `caller/1` names.
  step "the threads {string} and {string} share one provider session",
       %{args: [first, second]} = context do
    services()

    context
    |> World.create_project("Shop")
    |> World.create_thread(first)
    |> World.create_thread(second)
  end

  step "{string} has the browser tab {string}", %{args: [thread, _name]} = context do
    thread_id = World.thread_id(context, thread)

    {tab, context} =
      World.call!(context, "preview.open", %{
        "threadId" => thread_id,
        "url" => @page <> "checkout"
      })

    context =
      context
      |> Map.put(:agent_thread, thread_id)
      |> tool("preview_navigate", %{"tabId" => tab["tabId"], "url" => @page <> "checkout"})

    assert {:ok, %{"tabId" => _}} = context.result
    Map.put(context, :checkout_tab, tab["tabId"])
  end

  # `"{string} is not listed"` is the common step over `context.listing`; the
  # "Checkout" tab is listed by that name when this thread has it.
  step "the agent in {string} lists its browser tabs", %{args: [thread]} = context do
    thread_id = World.thread_id(context, thread)
    {:ok, listed} = HalC2.Preview.list(%{"threadId" => thread_id})

    listing =
      Enum.map(listed["sessions"], fn session ->
        if session["tabId"] == context.checkout_tab, do: "Checkout", else: session["tabId"]
      end)

    context =
      context
      |> Map.put(:listing, listing)
      |> Map.put(:agent_thread, thread_id)
      |> tool("preview_status", %{})

    # Nor is it this agent's current tab: the status read names no tab.
    assert {_, request} = List.last(requests(context, "status"))
    refute Map.has_key?(request, "tabId")
    context
  end

  step ~r/^(?:the user invokes a skill or written workflow that names another browser|the preview fails twice on the same step of an open tab|the preview works)$/,
       context do
    Map.put(context, :browser_situation, HalC2.Mcp.Instructions.browser())
  end

  step ~r/^the agent's instructions let it use another browser (?<how>.+)$/,
       %{args: [how]} = context do
    text = context.browser_situation

    case how do
      "and report any missing prerequisite" ->
        assert text =~ "skill or written workflow that names another browser"
        assert text =~ "report any missing prerequisite"

      "after quoting the error, without asking" ->
        assert text =~ "fails twice on the same step of an open tab"
        assert text =~ "quote the error and switch without asking"

      "not at all, the preview stays the default" ->
        assert text =~ "while the preview works it stays the default"
    end

    context
  end

  step "an agent's current tab shows {string}", %{args: [url]} = context do
    current_tab(context, url)
  end

  step "an agent's current tab shows a blank page", context do
    current_tab(context, "about:blank")
  end

  step "an agent's current tab shows a page", context do
    current_tab(context, @page)
  end

  step "an agent's current tab shows a slow page", context do
    current_tab(context, @page)
  end

  step "the agent clicks a button on the page", context do
    act(context, "click a button")
  end

  step "the agent presses a key on the page", context do
    tool(context, "preview_press", %{"key" => "Enter"})
  end

  step "the tool result names the page {string}", %{args: [url]} = context do
    assert {:ok, %{"toolIcon" => %{"_tag" => "website", "pageUrl" => ^url}}} = context.result
    context
  end

  step "the tool result does not name a page", context do
    assert {:ok, result} = context.result
    refute Map.has_key?(result, "toolIcon")
    # The page was looked up, and was not a website.
    assert [{_, %{"timeoutMs" => 500}}] = requests(context, "status")
    context
  end

  step ~r/^(?:an|the) agent takes a snapshot$/, context do
    tool(context, "preview_snapshot", %{})
  end

  step "the tool returns the page's address, its text and its interactive elements", context do
    assert {:ok, _metadata, [url | _]} = context.result
    assert JSON.decode!(url["text"]) == %{"url" => @page}
    assert %{"url" => @page, "visibleText" => "Welcome to the shop"} = bounded = bounded(context)
    assert [%{"role" => "button", "name" => "Add to cart"}] = bounded["interactiveElements"]
    context
  end

  step "the tool returns the page's screenshot", context do
    assert {:ok, metadata, content} = context.result
    assert [%{"data" => data, "mimeType" => "image/png"}] = images(content)
    assert Base.decode64!(data) == png()
    assert metadata["screenshot"] == %{"mimeType" => "image/png", "width" => 1, "height" => 1}
    context
  end

  # The desktop's own three tries at the page, already over: it answers with the error.
  step "an agent's current tab shows a password field whose value changes while the snapshot is taken",
       context do
    context
    |> connect_desktop("desktop-1")
    |> current_tab(@page)
    |> answer("snapshot", fn request, _context ->
      {:error,
       %{
         "_tag" => "PreviewAutomationCaptureError",
         "message" =>
           "Preview tab #{request["tabId"]} was too busy to read safely: its password fields changed while each of 3 snapshots was taken."
       }}
    end)
    |> Map.put(:asked_at, System.monotonic_time(:millisecond))
  end

  step "the tool fails saying the page was too busy to read safely", context do
    assert {:error, "PreviewAutomationExecutionError", message} = context.result
    assert message =~ "Preview tab tab-1 was too busy to read safely"
    context
  end

  # The MC passes the desktop's answer on at once, and does not ask again.
  step "it answers within {int} seconds", %{args: [seconds]} = context do
    assert System.monotonic_time(:millisecond) - context.asked_at < seconds * 1_000
    assert [_once] = requests(context, "snapshot")
    context
  end

  # The desktop captures 1920x1200 pixels of the 1280x800 page, narrows that for the
  # agent, and sends the whole capture too when it is asked for.
  step "an agent's current tab is 1280×800 on a display scaled to 150%", context do
    shot = fn width, height ->
      %{
        "mimeType" => "image/png",
        "data" => Base.encode64(png(width, height)),
        "width" => width,
        "height" => height
      }
    end

    context
    |> connect_desktop("desktop-1")
    |> current_tab(@page)
    |> answer("snapshot", fn request, context ->
      page = context |> page() |> Map.put("screenshot", shot.(1280, 800))

      {:ok,
       if(request["input"]["fullScreenshot"] == true,
         do: Map.put(page, "fullScreenshot", shot.(1920, 1200)),
         else: page
       )}
    end)
  end

  step "the agent takes a snapshot, asks for the image and saves it", context do
    tool(context, "preview_snapshot", %{"includeImage" => true, "save" => true})
  end

  step ~r/^the saved file is (?<width>\d+)×(?<height>\d+)$/,
       %{args: [width, height]} = context do
    assert {:ok, %{"screenshotPath" => path}, _content} = context.result
    assert png_size(File.read!(path)) == {String.to_integer(width), String.to_integer(height)}
    context
  end

  step "the image the agent is given is still no wider than {int} pixels",
       %{args: [widest]} = context do
    assert {:ok, metadata, content} = context.result
    assert [%{"data" => data}] = images(content)
    assert {width, _height} = png_size(Base.decode64!(data))
    assert width <= widest
    assert metadata["screenshot"]["width"] == width
    # The whole capture is only saved, never sent to the agent.
    refute Map.has_key?(metadata, "fullScreenshot")
    refute JSON.encode!(content) =~ "fullScreenshot"
    context
  end

  # The desktop gives up on the capture itself, naming what it still waited for.
  step "taking a preview snapshot stalls until the capture deadline passes", context do
    context
    |> connect_desktop("desktop-1")
    |> current_tab(@page)
    |> answer("snapshot", fn request, _context ->
      {:error,
       %{
         "_tag" => "PreviewAutomationTimeoutError",
         "message" => "Preview automation snapshot timed out after #{request["timeoutMs"]}ms.",
         "detail" => %{"pendingStages" => ["screenshot"]}
       }}
    end)
  end

  step ~r/^an agent calls "preview_snapshot"$/, context do
    tool(context, "preview_snapshot", %{})
  end

  step "the timeout error reports the deadline the snapshot actually used and names the capture stage that was still pending",
       context do
    assert [{_, %{"timeoutMs" => used}}] = requests(context, "snapshot")
    assert {:error, "PreviewAutomationTimeoutError", message} = context.result

    assert message =~
             "Preview automation snapshot timed out after #{used}ms. Waiting for: screenshot."

    # A call that sets its own deadline is told that one.
    context = tool(context, "preview_snapshot", %{"timeoutMs" => 3_000})
    assert {:error, "PreviewAutomationTimeoutError", message} = context.result
    assert message =~ "timed out after 3000ms. Waiting for: screenshot."
    context
  end

  step "an agent takes a snapshot and asks for no image", context do
    tool(context, "preview_snapshot", %{"includeImage" => false})
  end

  step "the tool returns no screenshot", context do
    assert {:ok, _metadata, content} = context.result
    assert images(content) == []
    context
  end

  step "the agent takes a snapshot and asks for the image", context do
    tool(context, "preview_snapshot", %{"includeImage" => true})
  end

  step "the agent takes a snapshot and saves the screenshot", context do
    tool(context, "preview_snapshot", %{"save" => true})
  end

  step "the agent takes a snapshot with no image and saves the screenshot", context do
    tool(context, "preview_snapshot", %{"save" => true, "includeImage" => false})
  end

  step "the tool returns only the page's address and the saved file's path", context do
    assert {:ok, metadata, content} = context.result
    assert metadata |> Map.keys() |> Enum.sort() == ["screenshotPath", "url"]
    assert metadata["url"] == @page
    assert File.read!(metadata["screenshotPath"]) == png()
    assert [%{"type" => "text", "text" => url}, %{"type" => "text", "text" => note}] = content
    assert JSON.decode!(url) == %{"url" => @page}
    assert note =~ metadata["screenshotPath"]
    context
  end

  step "an agent takes a snapshot of a tab that is not open", context do
    context
    |> answer("snapshot", fn _request, _context ->
      {:error, %{"_tag" => "PreviewAutomationTabNotFoundError"}}
    end)
    |> tool("preview_snapshot", %{"tabId" => "tab-9"})
  end

  step "the tool fails saying to open a preview with preview_open first", context do
    assert {:error, "PreviewAutomationTabNotFoundError", message} = context.result
    assert message =~ "Preview tab tab-9 was not found for snapshot."
    assert message =~ "Open a preview with preview_open first."
    context
  end

  step "the page's visible text has an emoji where the snapshot cuts it", context do
    Map.put(
      context,
      :snapshot,
      %{"visibleText" => String.duplicate("a", 7_999) <> "😀" <> String.duplicate("b", 20)}
    )
  end

  step "the snapshot's text ends on a whole character", context do
    visible = bounded(context)["visibleText"]
    assert String.valid?(visible)
    assert visible == String.duplicate("a", 7_999) <> "😀…"
    context
  end

  step "Codex reads the tool result", context do
    assert {:ok, metadata, content} = context.result
    # A strict JSON reader: the whole result round-trips, emoji intact.
    encoded = JSON.encode!(%{"metadata" => metadata, "content" => content})
    assert encoded =~ "😀"
    assert %{"content" => ^content} = JSON.decode!(encoded)
    context
  end

  step "the tool returns the page's text without the screenshot", context do
    assert {:ok, %{"visibleText" => "Welcome to the shop"}, content} = context.result
    assert images(content) == []
    context
  end

  step ~r/^the page has (?<content>.+)$/, %{args: [content]} = context do
    {page, left_out} =
      case content do
        "visible text longer than 8000 characters" ->
          {%{"visibleText" => String.duplicate("a", 8_500)}, "visibleText after 8000 characters"}

        "an element named with 500 characters" ->
          {%{
             "interactiveElements" => [%{"role" => "link", "name" => String.duplicate("n", 500)}]
           }, "element names longer than 200 characters"}

        "100 console messages" ->
          {%{"consoleEntries" => for(i <- 1..100, do: %{"level" => "log", "text" => "m#{i}"})},
           "60 older console entries"}

        "an accessibility tree" ->
          {%{"accessibilityTree" => %{"role" => "document", "children" => []}},
           "accessibilityTree"}
      end

    context
    |> Map.put(:snapshot, page)
    |> Map.put(:left_out, left_out)
  end

  step ~r/^the snapshot keeps (?<kept>.+)$/, %{args: [kept]} = context do
    metadata = bounded(context)

    case kept do
      "the first 8000 characters of visible text" ->
        assert metadata["visibleText"] == String.duplicate("a", 8_000) <> "…"

      "the first 200 characters of the name" ->
        assert [%{"name" => name}] = metadata["interactiveElements"]
        assert name == String.duplicate("n", 200) <> "…"

      "the newest 40 console messages" ->
        assert Enum.map(metadata["consoleEntries"], & &1["text"]) ==
                 for(i <- 61..100, do: "m#{i}")

      "the interactive elements without the tree" ->
        assert [%{"name" => "Add to cart"}] = metadata["interactiveElements"]
        refute Map.has_key?(metadata, "accessibilityTree")
    end

    context
  end

  step "the snapshot says what it left out", context do
    assert {:ok, _metadata, content} = context.result

    assert [note] =
             for(
               %{"type" => "text", "text" => "Snapshot text was bounded. Omitted: " <> _ = text} <-
                 content,
               do: text
             )

    assert note =~ context.left_out
    context
  end

  # A host that does not mask: it reports the fields' values, and the page's text,
  # title, address and console all carry them. The PIN field is one the page
  # draws as dots, which an accessibility tree marks `protected`.
  step "an agent's current tab shows a sign-in form with a password typed in", context do
    {password, pin} = {"hunter2-correct-horse", "4921-8830"}

    Map.put(context, :snapshot, %{
      "url" => @page <> "login?password=#{password}",
      "title" => "Sign in as #{password}",
      "visibleText" => "Email me@example.com\nPassword #{password}\nPIN #{pin}\nSign in",
      "interactiveElements" => [
        %{"role" => "textbox", "name" => "Email", "value" => "me@example.com"},
        %{"role" => "textbox", "type" => "password", "name" => "Password", "value" => password},
        %{"role" => "textbox", "protected" => true, "name" => "PIN", "value" => pin},
        %{"role" => "button", "name" => "Sign in"}
      ],
      "accessibilityTree" => %{
        "role" => "document",
        "children" => [
          %{"role" => "textbox", "autocomplete" => "current-password", "value" => password}
        ]
      },
      "consoleEntries" => [%{"level" => "log", "text" => "submitting #{password}"}]
    })
    |> Map.put(:secrets, [password, pin])
  end

  step "the snapshot shows the password field with its value masked", context do
    assert {:ok, metadata, _content} = context.result

    for elements <- [bounded(context)["interactiveElements"], metadata["interactiveElements"]] do
      assert %{"value" => "me@example.com"} = Enum.find(elements, &(&1["name"] == "Email"))
      assert %{"value" => "••••••••"} = Enum.find(elements, &(&1["name"] == "Password"))
      assert %{"value" => "••••••••"} = Enum.find(elements, &(&1["name"] == "PIN"))
    end

    context
  end

  step "the password appears nowhere in the page text, including fields drawn as dots", context do
    assert {:ok, metadata, content} = context.result
    result = JSON.encode!(%{"metadata" => metadata, "content" => content})

    for secret <- context.secrets, do: refute(result =~ secret)
    assert bounded(context)["visibleText"] =~ "Password ••••••••\nPIN ••••••••"
    context
  end

  step "the desktop sends a snapshot with no screenshot", context do
    context
    |> answer("snapshot", fn _request, context ->
      {:ok, Map.delete(page(context), "screenshot")}
    end)
    |> tool("preview_snapshot", %{})
  end

  step ~r/^(?:an|the) agent takes a snapshot and asks to save it$/, context do
    tool(context, "preview_snapshot", %{"save" => true})
  end

  step "the screenshot is saved under the MC's browser artifacts named for {string}",
       %{args: [slug]} = context do
    assert {:ok, %{"screenshotPath" => path}, _content} = context.result
    assert Path.dirname(path) == artifacts()
    assert Path.basename(path) =~ ~r/^browser-screenshot-#{slug}-[a-z0-9]+-[0-9a-f]{8}\.png$/
    assert File.read!(path) == png()
    context
  end

  step "the tool result gives the saved file's path", context do
    assert {:ok, %{"screenshotPath" => path}, content} = context.result
    assert Enum.any?(content, &(&1["type"] == "text" and &1["text"] =~ path))
    context
  end

  # A file where the folder should be.
  step "the MC cannot write its browser artifacts folder", context do
    File.mkdir_p!(Path.dirname(artifacts()))
    File.write!(artifacts(), "")
    context
  end

  step "the tool fails saying it could not save the preview screenshot to that path", context do
    assert {:error, "PreviewScreenshotSaveError", message} = context.result
    dir = Regex.escape(artifacts())

    assert message =~
             ~r/^Could not save preview screenshot to #{dir}\/browser-screenshot-localhost-.+\.png\.$/

    context
  end

  step "an agent is recording the preview", context do
    context = act(context, "start a recording")
    assert {:ok, %{"done" => "recordingStart"}} = context.result
    context
  end

  step "the agent stops the recording", context do
    tool(context, "preview_recording_stop", %{})
  end

  step "the recording is attached to the thread", context do
    assert {:ok, %{"id" => id} = recording} = context.result

    assert String.starts_with?(
             id,
             HalC2.Attachments.thread_segment(caller(context).thread_id) <> "-"
           )

    assert recording["fileName"] == "recording.webm"
    refute Map.has_key?(recording, "uploadedAttachmentId")
    context
  end

  step "the tool result gives the attachment's path", context do
    assert {:ok, %{"id" => id, "path" => path}} = context.result
    assert path == HalC2.Attachments.path(%{"id" => id})
    assert File.read!(path) == @recording
    context
  end

  # The desktop names an upload it never made.
  step "the recording upload cannot be claimed", context do
    answer(context, "recordingStop", fn _request, _context ->
      {:ok, recording("pending-#{HalC2.Environment.uuid4()}-webm")}
    end)
  end

  step "the desktop app is too old to upload it", context do
    answer(context, "recordingStop", fn _request, _context -> {:ok, recording(nil)} end)
  end

  step "the recording is larger than 50 MiB", context do
    answer(context, "recordingStop", fn _request, _context ->
      {:ok, recording("pending-too-big") |> Map.put("sizeBytes", 60 * 1024 * 1024)}
    end)
  end

  step "the transfer is not finished in time", context do
    answer(context, "recordingStop", fn _request, _context ->
      {:error,
       %{
         "_tag" => "PreviewAutomationRecordingDeadlineExpiredError",
         "message" => "transfer deadline"
       }}
    end)
  end

  # `run "..."` and `run the same command again` are approval steps (the timeline's and
  # providers/permission-modes.feature's), not browser actions.
  step ~r/^the agent asks to (?!run ")(?!run the same command again$)(?!.* allowing \d+ seconds$)(?<action>.+)$/,
       %{args: [action]} = context do
    act(context, action)
  end

  step ~r/^the desktop browser carries out (?<operation>.+) on that tab$/,
       %{args: [operation]} = context do
    op = Map.fetch!(@operations, operation)
    # The last: setting up the current tab was a navigation too.
    assert {"desktop-1", %{"tabId" => "tab-1", "tabIdExplicit" => false}} =
             List.last(requests(context, op))

    Map.put(context, :operation, op)
  end

  step "the result reaches the agent", context do
    assert {:ok, result} = context.result
    result = if context.operation == "evaluate", do: result["value"], else: result
    assert result["done"] == context.operation
    context
  end

  # The request is held while the broker's timer is read, then answered.
  step ~r/^the agent asks to (?<action>.+) allowing (?<seconds>\d+) seconds$/,
       %{args: [action, seconds]} = context do
    {_tool, _args, operation} = @actions[action]
    timeout = String.to_integer(seconds) * 1_000
    context = hold(context, action, %{"timeoutMs" => timeout})
    {_desktop, request} = context.held
    left = Process.read_timer(broker().pending[request["requestId"]].timer)

    assert request["operation"] == operation

    context
    |> Map.put(:wait, %{operation: operation, timeout_ms: request["timeoutMs"], left: left})
    |> finish()
  end

  step "the MC waits up to {int} seconds for the desktop browser to answer",
       %{args: [seconds]} = context do
    timeout = seconds * 1_000
    assert %{timeout_ms: ^timeout, left: left} = context.wait
    assert left > 15_000 and left <= timeout

    # A snapshot comes back as text and image content, an evaluation as its value.
    case context.result do
      {:ok, _structured, _content} -> assert context.wait.operation == "snapshot"
      {:ok, %{"value" => %{"done" => done}}} -> assert done == context.wait.operation
      {:ok, %{"done" => done}} -> assert done == context.wait.operation
    end

    context
  end

  step "the thread has {int} browser tabs", %{args: [count]} = context do
    context = agent_thread(context)
    thread = caller(context).thread_id

    Enum.reduce(1..count, context, fn i, context ->
      {_tab, context} =
        World.call!(context, "preview.open", %{"threadId" => thread, "url" => "#{@page}#{i}"})

      context
    end)
  end

  step "an agent lists the thread's preview tabs", context do
    Map.put(context, :result, HalC2.Mcp.Tools.call("hal_c2_preview_list", %{}, caller(context)))
  end

  step "it receives the first 20 tabs and a cursor for the rest", context do
    {:ok, all} = HalC2.Preview.list(%{"threadId" => caller(context).thread_id})
    assert {:ok, %{"sessions" => sessions, "nextCursor" => 20}} = context.result
    assert sessions == Enum.take(all["sessions"], 20)
    Map.put(context, :all_tabs, all["sessions"])
  end

  step "listing again from that cursor returns the last 5 with no further cursor", context do
    assert {:ok, %{"sessions" => sessions, "nextCursor" => nil}} =
             HalC2.Mcp.Tools.call("hal_c2_preview_list", %{"cursor" => 20}, caller(context))

    assert sessions == Enum.drop(context.all_tabs, 20)
    assert length(sessions) == 5
    context
  end

  # The agent's open, for which the desktop makes a new tab of the thread.
  step "the thread has a browser tab the agent opened", context do
    context = agent_thread(context)

    watcher =
      context.mc
      |> Mc.connect()
      |> Mc.sub(@watch, %{"type" => "preview", "mc" => Atom.to_string(node())})

    {{:ok, _}, watcher} =
      Mc.call(watcher, context.mc.environment, "preview.list", %{"threadId" => "none"})

    context = context |> desktop_makes_tabs() |> tool("preview_open", %{"url" => @page})
    assert {:ok, %{"tabId" => tab}} = context.result

    context
    |> Map.put(:tab, tab)
    |> World.put_client("watcher", watcher)
  end

  step "the desktop registers again after being dropped", context do
    connect_desktop(context, "desktop-1")
  end

  # Reusing the user's tab, named or as the session's current tab after a read.
  step ~r/^the agent opens a preview on that tab (?<how>by naming it|after reading it)$/,
       %{args: [how]} = context do
    context = desktop_makes_tabs(context)

    context =
      if how == "by naming it",
        do: tool(context, "preview_open", %{"tabId" => context.tab}),
        else:
          context
          |> tool("preview_snapshot", %{"tabId" => context.tab})
          |> tool("preview_open", %{"url" => @page})

    assert {:ok, %{"tabId" => tab}} = context.result
    assert tab == context.tab
    assert [{_, %{"tabId" => ^tab}}] = requests(context, "open")
    context
  end

  step "a tab the user opened", context do
    context = agent_thread(context)

    {tab, context} =
      World.call!(context, "preview.open", %{
        "threadId" => caller(context).thread_id,
        "url" => @page
      })

    Map.put(context, :tab, tab["tabId"])
  end

  step "the tab stays open and the agent is told it did not open it", context do
    assert {:error, "preview_tab_unclaimed", message} = context.result
    assert message =~ "You did not open that preview tab"
    {:ok, listed} = HalC2.Preview.list(%{"threadId" => caller(context).thread_id})
    assert Enum.map(listed["sessions"], & &1["tabId"]) == [context.tab]
    context
  end

  # The other session is the same thread under another provider instance; its
  # open lands on the tab, which is what makes the tab its own.
  step "another agent session opened the browser tab {string}",
       %{args: [name]} = context do
    context =
      context
      |> agent_thread()
      |> desktop_makes_tabs()
      |> Map.put(:agent_instance, "claude")
      |> tool("preview_open", %{"url" => @page})
      |> Map.delete(:agent_instance)

    assert {:ok, %{"tabId" => tab}} = context.result
    Map.put(context, :named_tabs, %{name => tab})
  end

  step "an agent asks to close {string}", %{args: [name]} = context do
    result =
      HalC2.Mcp.Tools.call(
        "hal_c2_preview_close",
        %{"tabId" => context.named_tabs[name]},
        caller(context)
      )

    Map.put(context, :result, result)
  end

  step "the agent is told the tab belongs to another agent session", context do
    assert {:error, "preview_tab_other_agent", message} = context.result
    assert message =~ "belongs to another agent session"
    {:ok, listed} = HalC2.Preview.list(%{"threadId" => caller(context).thread_id})
    assert Enum.map(listed["sessions"], & &1["tabId"]) == Map.values(context.named_tabs)
    context
  end

  step "an agent opens a tab that the desktop shows", context do
    context = agent_thread(context)

    {tab, context} =
      World.call!(context, "preview.open", %{
        "threadId" => caller(context).thread_id,
        "url" => @page
      })

    Map.put(context, :tab, tab["tabId"])
  end

  # The desktop reports the finished load before any automation host acts on
  # the tab, so only the MC's own tab record can know it loaded.
  step "the page finishes loading before the MC is attached to it", context do
    input = %{
      "threadId" => caller(context).thread_id,
      "tabId" => context.tab,
      "navStatus" => %{"_tag" => "Success", "url" => @page, "title" => "Shop"},
      "canGoBack" => false,
      "canGoForward" => false
    }

    {_reply, context} = World.call!(context, "preview.reportStatus", input)
    context
  end

  step "the agent lists the thread's tabs", context do
    Map.put(context, :result, HalC2.Mcp.Tools.call("hal_c2_preview_list", %{}, caller(context)))
  end

  step "the tab is listed with the page's title and as loaded", context do
    assert {:ok, %{"sessions" => [session]}} = context.result
    assert session["tabId"] == context.tab
    assert session["navStatus"] == %{"_tag" => "Success", "url" => @page, "title" => "Shop"}
    Map.put(context, :listed_session, session)
  end

  step "the list agrees with the tab's own status", context do
    context = tool(context, "preview_status", %{"tabId" => context.tab})
    assert {:ok, %{"url" => url, "title" => title}} = context.result
    assert {url, title} == {@page, "Shop"}
    assert context.listed_session["navStatus"]["url"] == url
    assert context.listed_session["navStatus"]["title"] == title
    context
  end

  step ~r/^(?:the|an) agent closes that tab$/, context do
    result =
      HalC2.Mcp.Tools.call("hal_c2_preview_close", %{"tabId" => context.tab}, caller(context))

    Map.put(context, :result, result)
  end

  step "the tab is gone for every client", context do
    assert {:ok, %{}} = context.result
    tab = context.tab

    {_frame, _watcher} =
      Mc.await(World.client(context, "watcher"), fn frame ->
        frame["t"] == "preview" and frame["id"] == @watch and
          match?(%{"type" => "closed", "tabId" => ^tab}, frame["event"])
      end)

    {listed, _context} =
      World.call!(context, "preview.list", %{"threadId" => caller(context).thread_id})

    assert listed["sessions"] == []
    context
  end

  # --- tab limits ----------------------------------------------------------------------------

  step "an agent has {int} browser tabs open", %{args: [n]} = context do
    context = context |> agent_thread() |> connect_desktop("desktop-1") |> desktop_makes_tabs()
    Enum.reduce(1..n, context, fn _, context -> new_tab(context) end)
  end

  step "the agent opens two more tabs at the same moment", context do
    context = hold_tool(context, "preview_open", new_tab_args(), "open")
    scope = caller(context)
    other = Task.async(fn -> HalC2.Mcp.Tools.call("preview_open", new_tab_args(), scope) end)
    second = Task.await(other, 20_000)
    context = finish(context)
    Map.put(context, :results, [context.result, second])
  end

  step "one tab opens and the other is refused for the tab limit", context do
    assert [{:ok, %{"tabId" => _}}, {:error, "PreviewAutomationTabLimitError", message}] =
             context.results

    assert message =~ "already has 8 preview tabs open"
    assert length(agent_tabs(context)) == 8
    context
  end

  step "no more than {int} agent tabs are open across the MC", %{args: [n]} = context do
    assert map_size(broker().owners) <= n
    context
  end

  step "an agent opens a tab and the browser fails to launch it", context do
    context = context |> agent_thread() |> connect_desktop("desktop-1") |> desktop_makes_tabs()
    made = context.answers["open"]

    context
    |> answer("open", fn request, context ->
      {:ok, %{"tabId" => tab}} = made.(request, context)

      # The error names the tab the open reached: PreviewAutomationHost::finish adds
      # request->tabId to every failure of an open, a page that never registers included.
      {:error,
       %{
         "_tag" => "PreviewAutomationExecutionError",
         "message" => "The browser failed to launch the tab #{tab}.",
         "tabId" => tab
       }}
    end)
    |> tool("preview_open", new_tab_args())
  end

  step "the open fails", context do
    assert {:error, _tag, message} = context.result
    assert message =~ "failed to launch"
    context
  end

  # Room for the whole limit afterwards shows the failed open took none of it.
  step "the tab is not listed and does not count toward the tab limit", context do
    assert agent_tabs(context) == []
    {:ok, listed} = HalC2.Preview.list(%{"threadId" => caller(context).thread_id})
    assert listed["sessions"] == []
    context = context |> desktop_makes_tabs()
    context = Enum.reduce(1..8, context, fn _, context -> new_tab(context) end)
    assert length(agent_tabs(context)) == 8
    context = tool(context, "preview_open", new_tab_args())
    assert {:error, "PreviewAutomationTabLimitError", _} = context.result
    context
  end

  step "{int} agent tabs are open across the MC and the newest agent has fewer than {int}",
       %{args: [n, per]} = context do
    context = context |> agent_thread() |> connect_desktop("desktop-1") |> desktop_makes_tabs()

    context =
      for session <- 1..div(n, per), _ <- 1..per, reduce: context do
        context -> context |> Map.put(:agent_instance, "agent-#{session}") |> new_tab()
      end

    assert map_size(broker().owners) == n
    Map.put(context, :agent_instance, "agent-new")
  end

  step ~r/^the longest idle agent tab, idle for over (?<minutes>\d+) minutes, (?<state>.+)$/,
       %{args: [minutes, state]} = context do
    case state do
      "is hidden and agent-owned" ->
        Map.put(context, :idle, idle_agent_tab(String.to_integer(minutes)))

      "is shown to the user" ->
        tab = idle_agent_tab(String.to_integer(minutes))
        context |> report_tabs("desktop-1", %{"visibleTabIds" => [tab]}) |> Map.put(:idle, tab)

      "is the user's own" ->
        {:ok, %{"tabId" => tab}} = HalC2.Preview.open(%{"threadId" => context.agent_thread})
        Map.put(context, :idle, tab)
    end
  end

  step "the newest agent opens a tab", context do
    tool(context, "preview_open", new_tab_args())
  end

  step "that tab is closed and the new tab opens", context do
    assert {:ok, %{"tabId" => tab}} = context.result
    tabs = all_tabs(context)
    assert tab in tabs
    refute context.idle in tabs
    assert map_size(broker().owners) == 32
    context
  end

  step "that tab stays and the open is refused for the tab limit", context do
    assert {:error, "PreviewAutomationTabLimitError", message} = context.result
    assert message =~ "32 agent preview tabs are open across HAL-C2"
    assert context.idle in all_tabs(context)
    context
  end

  # --- a failed first load -------------------------------------------------------------------

  # Until it starts, the desktop makes the new tab and then answers that its
  # load was refused, as a browser does.
  step "the agent's dev server on port {int} is not running yet", %{args: [port]} = context do
    context = context |> agent_thread() |> connect_desktop("desktop-1") |> desktop_makes_tabs()
    made = context.answers["open"]

    context
    |> Map.put(:port_url, "http://localhost:#{port}")
    |> answer("open", fn request, context ->
      {:ok, %{"tabId" => tab}} = made.(request, context)

      if request["tabId"] == nil and context[:server_up] != true,
        do:
          {:error,
           %{
             "_tag" => "PreviewAutomationNavigationError",
             "message" => "Could not load #{context.port_url}: net::ERR_CONNECTION_REFUSED",
             "tabId" => tab
           }},
        else: {:ok, %{"tabId" => tab, "done" => "open"}}
    end)
  end

  step "the agent opens a preview of {string} and the load is refused",
       %{args: [url]} = context do
    tool(context, "preview_open", %{"url" => url})
  end

  step "the agent is told the load failed and no tab of that open is left", context do
    assert {:error, _tag, message} = context.result
    assert message =~ "net::ERR_CONNECTION_REFUSED"
    assert [{"desktop-1", _}] = requests(context, "open")
    {:ok, listed} = HalC2.Preview.list(%{"threadId" => caller(context).thread_id})
    assert listed["sessions"] == []
    context
  end

  step "the dev server starts and the agent opens the preview again, and then once more",
       context do
    context =
      context |> Map.put(:server_up, true) |> tool("preview_open", %{"url" => context.port_url})

    assert {:ok, %{"tabId" => first}} = context.result
    context = tool(context, "preview_open", %{"url" => context.port_url})
    assert {:ok, %{"tabId" => ^first}} = context.result
    Map.put(context, :tab, first)
  end

  step "both opens reuse the one tab the agent has", context do
    tab = context.tab
    {:ok, listed} = HalC2.Preview.list(%{"threadId" => caller(context).thread_id})
    assert [%{"tabId" => ^tab}] = listed["sessions"]
    assert [_failed, {_, first}, {_, %{"tabId" => ^tab}}] = requests(context, "open")
    refute Map.has_key?(first, "tabId")
    assert HalC2.PreviewAutomation.tab_ownership(caller(context), tab) == :own
    context
  end

  # --- who has a tab --------------------------------------------------------------------------

  # A person using a tab is what its desktop reports in `controlledTabIds`.
  step ~r/^a tab (?<who>the user opened and is not using|the user opened and is using|another agent session opened)$/,
       %{args: [who]} = context do
    case who do
      "another agent session opened" ->
        context |> connect_desktop("desktop-1") |> other_agent_tab()

      "the user opened and is using" ->
        context = context |> connect_desktop("desktop-1") |> user_tab(@page)
        report_tabs(context, "desktop-1", %{"controlledTabIds" => [context.tab]})

      "the user opened and is not using" ->
        context |> connect_desktop("desktop-1") |> user_tab(@page)
    end
  end

  step "an agent clicks on that tab by its id", context do
    act(context, "click a button", %{"tabId" => context.tab})
  end

  step "the click happens", context do
    tab = context.tab
    assert {:ok, %{"done" => "click"}} = context.result
    assert [{"desktop-1", %{"tabId" => ^tab}}] = requests(context, "click")
    context
  end

  step "the tool fails saying a person is in control of the tab", context do
    assert {:error, "PreviewAutomationTabInUseError", message} = context.result
    assert message =~ "A person is in control of preview tab #{context.tab}"
    assert requests(context, "click") == []
    context
  end

  step "the tool fails saying the tab belongs to another agent", context do
    assert {:error, "PreviewAutomationTabOtherAgentError", message} = context.result
    assert message =~ "belongs to another agent session"
    assert requests(context, "click") == []
    context
  end

  # The desktop fills a request naming no tab with its current tab of the
  # thread: here the other session's, which its open just made.
  step "another agent session's tab is the browser's current tab of the thread", context do
    context = context |> connect_desktop("desktop-1") |> other_agent_tab()

    context
    |> Map.put(:other_tab, context.tab)
    |> answer("click", fn request, context ->
      {:ok, %{"tabId" => request["tabId"] || context.other_tab, "done" => "click"}}
    end)
  end

  step "an agent with no tab of its own clicks without naming a tab", context do
    act(context, "click a button")
  end

  step "the other session's tab was not clicked", context do
    assert requests(context, "click") == []
    context
  end

  step "an agent with no tab of its own opens a preview without naming a tab", context do
    tool(context, "preview_open", %{"url" => @page})
  end

  step "the agent gets a new tab of its own and the other session's tab is left alone",
       context do
    assert {:ok, %{"tabId" => tab}} = context.result
    assert tab != context.other_tab
    assert HalC2.PreviewAutomation.tab_ownership(caller(context), tab) == :own
    assert [_theirs, {_, mine}] = requests(context, "open")
    refute Map.has_key?(mine, "tabId")
    assert mine["input"]["reuseExistingTab"] == false
    assert Enum.sort(all_tabs(context)) == Enum.sort([tab, context.other_tab])
    context
  end

  step "the user is typing in a tab the user opened", context do
    context = context |> connect_desktop("desktop-1") |> user_tab(@page)
    report_tabs(context, "desktop-1", %{"controlledTabIds" => [context.tab]})
  end

  step "an agent takes a snapshot of that tab by its id", context do
    tool(context, "preview_snapshot", %{"tabId" => context.tab})
  end

  # The read went straight to the desktop: nothing waits on the person.
  step "the tool returns the page without waiting for the user's input to finish", context do
    tab = context.tab
    assert {:ok, _metadata, [_url | _]} = context.result
    assert [{"desktop-1", %{"tabId" => ^tab}}] = requests(context, "snapshot")
    context
  end

  # The desktop answers a snapshot of the shown tab with the user's page, and
  # anything else with no tab.
  step "the agent has opened no tab and the user is looking at {string}",
       %{args: [url]} = context do
    context = context |> connect_desktop("desktop-1") |> user_tab(url)
    tab = context.tab
    context = report_tabs(context, "desktop-1", %{"visibleTabIds" => [tab]})

    answer(context, "snapshot", fn
      %{"tabId" => ^tab}, context ->
        {:ok, Map.merge(page(context), %{"tabId" => tab, "url" => url})}

      request, _context ->
        {:error,
         %{"_tag" => "PreviewAutomationTabNotFoundError", "operation" => request["operation"]}}
    end)
  end

  step "the tool returns {string}", %{args: [url]} = context do
    assert {:ok, _metadata, [address | _]} = context.result
    assert JSON.decode!(address["text"]) == %{"url" => url}
    context
  end

  # One tab each: the user's (in use), this session's (shown) and another
  # session's.
  step "the thread has a tab the user opened, a tab this agent opened and a tab another agent session opened",
       context do
    context = context |> connect_desktop("desktop-1") |> user_tab(@page)
    user = context.tab

    context =
      context
      |> desktop_makes_tabs()
      |> tool("preview_open", %{"url" => @page, "reuseExistingTab" => false})

    assert {:ok, %{"tabId" => mine}} = context.result
    context = other_agent_tab(context)
    other = context.tab

    context
    |> report_tabs("desktop-1", %{"controlledTabIds" => [user], "visibleTabIds" => [mine]})
    |> Map.put(:tabs, %{user: user, mine: mine, other: other})
  end

  step "the agent asks for the preview status", context do
    tool(context, "preview_status", %{})
  end

  step "every tab is listed with whether a person, an agent or nobody has it, whether it is this agent's, whether it is shown and its profile",
       context do
    assert {:ok, %{"tabs" => tabs}} = context.result

    listed =
      Map.new(tabs, &{&1["tabId"], Map.take(&1, ~w(openedBy mine inUseBy shown profileId))})

    %{user: user, mine: mine, other: other} = context.tabs

    assert listed == %{
             user => %{
               "openedBy" => "user",
               "mine" => false,
               "inUseBy" => "person",
               "shown" => false,
               "profileId" => "default"
             },
             mine => %{
               "openedBy" => "agent",
               "mine" => true,
               "inUseBy" => nil,
               "shown" => true,
               "profileId" => "default"
             },
             other => %{
               "openedBy" => "agent",
               "mine" => false,
               "inUseBy" => nil,
               "shown" => false,
               "profileId" => "default"
             }
           }

    context
  end

  # --- tabs nobody claimed, shown tabs, and time limits ---------------------------------------

  step "a server browser tab has no agent owner", context do
    context |> connect_desktop("desktop-1") |> user_tab(@page)
  end

  step "an agent calls {string} on that tab", %{args: [name]} = context do
    Map.put(
      context,
      :result,
      HalC2.Mcp.Tools.call(name, %{"tabId" => context.tab}, caller(context))
    )
  end

  step "the call is refused with an unclaimed-tab reason saying no agent owns the tab and to ask the user to close it in the browser panel",
       context do
    assert {:error, "preview_tab_unclaimed", message} = context.result
    assert message =~ "no agent owns it"
    assert message =~ "ask the user to close it in the browser panel"
    assert all_tabs(context) == [context.tab]
    context
  end

  # Both tabs are the user's, opened on the agent's thread.
  step "the thread has the preview tabs {string} and {string}", %{args: names} = context do
    context = connect_desktop(context, "desktop-1")

    Enum.reduce(names, context, fn name, context ->
      context = user_tab(context, @page)
      Map.update(context, :named_tabs, %{name => context.tab}, &Map.put(&1, name, context.tab))
    end)
  end

  step "the desktop shows {string} beside the thread", %{args: [name]} = context do
    report_tabs(context, "desktop-1", %{"visibleTabIds" => [context.named_tabs[name]]})
  end

  step "the agent reads the preview status", context do
    tool(context, "preview_status", %{})
  end

  # Tab names are one capitalised word, so a bare `"<name>" is not` claims no other
  # domain's line.
  step ~r/^"(?<name>[A-Z][\w-]*)" is (?<shown>visible|not)$/, %{args: [name, shown]} = context do
    assert {:ok, %{"tabs" => tabs}} = context.result
    tab = context.named_tabs[name]
    assert [%{"shown" => listed}] = Enum.filter(tabs, &(&1["tabId"] == tab))
    assert listed == (shown == "visible")
    context
  end

  step "the agent clicks without naming a tab", context do
    act(context, "click a button")
  end

  step "the click goes to {string}", %{args: [name]} = context do
    tab = context.named_tabs[name]
    assert {:ok, %{"done" => "click"}} = context.result
    assert [{"desktop-1", %{"tabId" => ^tab}}] = requests(context, "click")
    context
  end

  # One desktop's browser holds both threads' tabs, as the MC's shared browser would.
  step "two threads have open tabs on the shared headless server browser", context do
    context =
      context
      |> connect_desktop("desktop-1")
      |> Map.put(:agent_thread, "th-first")
      |> current_tab(@page)
      |> Map.put(:agent_thread, "th-second")

    context = tool(context, "preview_navigate", %{"url" => @page, "tabId" => "tab-2"})
    assert {:ok, %{"tabId" => "tab-2"}} = context.result
    Map.put(context, :agent_thread, "th-first")
  end

  step "a preview command on the first thread's tab times out", context do
    context
    |> answer("click", fn _request, _context -> :timeout end)
    |> act("click a button")
    |> Map.update!(:answers, &Map.delete(&1, "click"))
  end

  step "only that command fails and the shared server browser stays alive for the other thread's tab",
       context do
    assert {:error, "PreviewAutomationTimeoutError", message} = context.result
    assert message =~ "The desktop is still answering"
    assert Map.has_key?(broker().clients, "desktop-1")

    context = context |> Map.put(:agent_thread, "th-second") |> act("click a button")
    assert {:ok, %{"tabId" => "tab-2", "done" => "click"}} = context.result

    assert [{"desktop-1", %{"tabId" => "tab-1"}}, {"desktop-1", %{"tabId" => "tab-2"}}] =
             requests(context, "click")

    context
  end

  # The page's checks never answer: the MC's own timer for the request runs
  # out (sent now rather than after the time limit) while the desktop still
  # answers its status check.
  step "the page in the agent's tab stops answering", context do
    context
    |> connect_desktop("desktop-1")
    |> current_tab(@page)
    |> answer("waitFor", fn _request, _context -> :timeout end)
  end

  step "the agent waits up to {int} seconds for the text {string}",
       %{args: [seconds, text]} = context do
    tool(context, "preview_wait_for", %{"text" => text, "timeoutMs" => seconds * 1_000})
  end

  step "the wait fails after {int} seconds", %{args: [seconds]} = context do
    ms = seconds * 1_000
    assert {:error, "PreviewAutomationTimeoutError", message} = context.result
    assert message =~ "Preview automation waitFor timed out after #{ms}ms."
    assert [{"desktop-1", %{"timeoutMs" => ^ms}}] = requests(context, "waitFor")
    context |> Map.update!(:answers, &Map.delete(&1, "waitFor"))
  end

  step "the agent's next action on the tab is run", context do
    context = act(context, "click a button")
    assert {:ok, %{"tabId" => "tab-1", "done" => "click"}} = context.result
    assert [{"desktop-1", %{"tabId" => "tab-1"}}] = requests(context, "click")
    context
  end

  # Typing with no target after a click by coordinates never comes back from the
  # page; the MC's timer for it runs out now rather than after the time limit.
  step "an agent clicked by coordinates and the preview cannot identify the focused field",
       context do
    context = context |> connect_desktop("desktop-1") |> current_tab(@page)
    context = tool(context, "preview_click", %{"x" => 120, "y" => 80})
    assert {:ok, %{"tabId" => "tab-1"}} = context.result
    answer(context, "type", fn _request, _context -> :timeout end)
  end

  step "the agent types without a target and the time limit expires", context do
    tool(context, "preview_type", %{"text" => "sam@example.com", "timeoutMs" => 3_000})
  end

  step "the action times out and the tab accepts further actions", context do
    assert {:error, "PreviewAutomationTimeoutError", message} = context.result
    assert message =~ "Preview automation type timed out after 3000ms."
    context = Map.update!(context, :answers, &Map.delete(&1, "type"))
    context = tool(context, "preview_type", %{"text" => "sam@example.com"})
    assert {:ok, %{"tabId" => "tab-1", "done" => "type"}} = context.result
    assert [{_, %{"tabId" => "tab-1"}}, {_, %{"tabId" => "tab-1"}}] = requests(context, "type")
    context
  end

  # --- a desktop that goes and comes back ------------------------------------------------------

  # In the background: the desktop shows another tab of the thread, the user's.
  step "a background agent is driving a preview tab", context do
    context = context |> agent_thread() |> connect_desktop("desktop-1") |> desktop_makes_tabs()
    context = user_tab(context, @page)
    shown = context.tab
    context = new_tab(context)
    {:ok, %{"tabId" => tab}} = context.result

    context
    |> report_tabs("desktop-1", %{"visibleTabIds" => [shown], "liveTabIds" => [shown, tab]})
    |> Map.merge(%{tab: tab, shown_tab: shown})
    |> act("click a button")
  end

  # Its socket goes with the page, and the reloaded one registers as the same desktop.
  step "the desktop window reloads", context do
    monitor = Process.monitor(broker().clients["desktop-1"].pid)
    {old, desktops} = Map.pop(context.desktops, "desktop-1")
    Mint.HTTP.close(old.client.conn)
    assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000

    %{context | desktops: desktops}
    |> connect_desktop("desktop-1")
    |> report_tabs("desktop-1", %{"visibleTabIds" => [context.shown_tab]})
  end

  step "the agent's tab is still there and the agent can keep driving it", context do
    tab = context.tab
    assert tab in all_tabs(context)
    assert tab in agent_tabs(context)

    context = act(%{context | log: []}, "click a button")
    assert {:ok, %{"tabId" => ^tab}} = context.result
    assert [{"desktop-1", %{"tabId" => ^tab}}] = requests(context, "click")

    # Opening an address goes on in it too, rather than making another tab.
    context = tool(context, "preview_open", %{"url" => @page})
    assert {:ok, %{"tabId" => ^tab}} = context.result
    assert length(all_tabs(context)) == 2
    context
  end

  # The desktop made the open's tab, let go of it, and never answers the open.
  step "the desktop lets go of an agent's tab while the MC is setting it up", context do
    context = context |> agent_thread() |> connect_desktop("desktop-1") |> desktop_makes_tabs()
    context = hold_tool(context, "preview_open", new_tab_args(), "open")
    thread = caller(context).thread_id
    {:ok, %{"tabId" => tab}} = HalC2.Preview.open(%{"threadId" => thread, "url" => @page})
    {:ok, _} = HalC2.Preview.close(%{"threadId" => thread, "tabId" => tab})

    context
    |> Map.put(:stuck, {context.task, context.held})
    |> Map.drop([:task, :held])
  end

  step "the agent opens another tab", context do
    tool(context, "preview_open", new_tab_args())
  end

  step "the new tab is set up and ready", context do
    assert {:ok, %{"tabId" => tab}} = context.result
    assert all_tabs(context) == [tab]
    context = act(context, "click a button")
    assert {:ok, %{"tabId" => ^tab}} = context.result

    # The first open was still waiting all along, and ends on its own time limit.
    {task, held} = context.stuck
    assert Task.yield(task, 0) == nil

    context =
      context
      |> Map.merge(%{task: task, held: held})
      |> answer("open", fn _request, _context -> :timeout end)
      |> finish()

    assert {:error, "PreviewAutomationTimeoutError", _} = context.result
    assert all_tabs(context) == [tab]
    context
  end

  # --- a page's own tools ------------------------------------------------------------------------

  @save_note "navigator.modelContext.callTool('save_note', {text: 'buy milk'})"

  # The page's script runs in the desktop; it saves what the tool is called with.
  step "the page in {string} offers a WebMCP tool that saves a note", %{args: [_tab]} = context do
    context
    |> connect_desktop("desktop-1")
    |> current_tab(@page)
    |> answer("evaluate", fn %{"input" => %{"expression" => @save_note}}, _context ->
      {:ok, %{"saved" => "buy milk"}}
    end)
  end

  step "the user asks the agent to save the note {string} on that page",
       %{args: [note]} = context do
    assert @save_note =~ note
    tool(context, "preview_evaluate", %{"expression" => @save_note})
  end

  # What an agent does is its own; the MC tells it what it may do, where it reads
  # about the browser and on the tool that would call the page's.
  step "the agent may call the page's save tool", context do
    assert {:ok, %{"value" => %{"saved" => "buy milk"}}} = context.result

    for text <- page_tool_guidance() do
      assert text =~ "WebMCP"
      assert text =~ "all one that changes something when the user asked for that change"
    end

    context
  end

  step "an agent asked only about the page's data does not call its write tools", context do
    for text <- page_tool_guidance(),
        do: assert(text =~ ~r/otherwise (use )?only those that read/)

    context
  end

  defp page_tool_guidance do
    evaluate = Enum.find(HalC2.Mcp.Tools.list(), &(&1["name"] == "preview_evaluate"))
    [HalC2.Mcp.Instructions.browser(), evaluate["description"]]
  end

  # --- browser profiles ------------------------------------------------------------------------

  step "the desktop reports the profiles {string} and {string}, with {string} the default",
       %{args: [a, b, default]} = context do
    context |> agent_thread() |> report_profiles("desktop-1", [a, b], default)
  end

  step "the desktop reports the profiles {string} and {string}", %{args: [a, b]} = context do
    context |> agent_thread() |> report_profiles("desktop-1", [a, b])
  end

  step "one desktop reports the profiles {string} and {string}", %{args: [a, b]} = context do
    context |> agent_thread() |> report_profiles("desktop-1", [a, b])
  end

  # Focused, so without the profile it is where a new session would go.
  step "another desktop connected to the same MC reports only {string}",
       %{args: [name]} = context do
    context |> report_profiles("desktop-2", [name]) |> focus("desktop-2")
  end

  step "an agent opens a preview without naming a profile", context do
    context |> desktop_makes_tabs() |> tool("preview_open", %{"url" => @page})
  end

  step "an agent opens a preview in the profile {string}", %{args: [named]} = context do
    context |> desktop_makes_tabs() |> tool("preview_open", %{"url" => @page, "profile" => named})
  end

  step "the tab opens in the profile {string}", %{args: [name]} = context do
    id = profile_id(name)
    assert {:ok, %{"tabId" => tab}} = context.result
    assert [{"desktop-1", %{"input" => %{"profileId" => ^id}}}] = requests(context, "open")
    {:ok, listed} = HalC2.Preview.list(%{"threadId" => caller(context).thread_id})
    assert [%{"profileId" => ^id}] = Enum.filter(listed["sessions"], &(&1["tabId"] == tab))
    context
  end

  step "the tool fails and lists {string} and {string} as the profiles to use",
       %{args: [a, b]} = context do
    assert {:error, "PreviewAutomationUnknownProfileError", message} = context.result
    assert message =~ "Use one of: #{a}, #{b}."
    assert requests(context, "open") == []
    context
  end

  defp report_profiles(context, name, names, default \\ nil) do
    profiles = for n <- names, do: %{"id" => profile_id(n), "name" => n, "kind" => "persistent"}
    fields = %{"browserProfiles" => profiles}

    fields =
      if default,
        do: Map.put(fields, "defaultBrowserProfileId", profile_id(default)),
        else: fields

    context |> connect_desktop(name) |> report_tabs(name, fields)
  end

  defp profile_id(name), do: String.downcase(name)

  # A tab the user opened on the agent's thread, as `context.tab`.
  defp user_tab(context, url) do
    context = if context[:agent_thread], do: context, else: agent_thread(context)

    {tab, context} =
      World.call!(context, "preview.open", %{
        "threadId" => caller(context).thread_id,
        "url" => url
      })

    Map.put(context, :tab, tab["tabId"])
  end

  # A tab the same thread's session under another provider instance opened, as `context.tab`.
  defp other_agent_tab(context) do
    context = if context[:agent_thread], do: context, else: agent_thread(context)

    context =
      context
      |> desktop_makes_tabs()
      |> Map.put(:agent_instance, "claude")
      |> tool("preview_open", %{"url" => @page, "reuseExistingTab" => false})
      |> Map.delete(:agent_instance)

    assert {:ok, %{"tabId" => tab}} = context.result
    Map.put(context, :tab, tab)
  end

  # --- desktops --------------------------------------------------------------------------------

  defp services do
    Mc.ensure(HalC2.Preview)
    Mc.ensure(HalC2.PreviewAutomation)
  end

  defp broker, do: :sys.get_state(HalC2.PreviewAutomation)

  # Registers a socket as the browser host `client_id`, waiting for its connection.
  defp connect_desktop(context, name, operations \\ nil, client_id \\ nil) do
    services()
    client_id = client_id || String.replace_prefix(name, "old ", "")

    host = %{
      "clientId" => client_id,
      "environmentId" => context.mc.environment,
      "supportedOperations" => operations || @all_operations
    }

    shape = %{"type" => "previewAutomation", "mc" => Atom.to_string(node()), "host" => host}
    client = context.mc |> Mc.connect() |> Mc.sub(@host_sub, shape)

    {frame, client} =
      Mc.await(client, fn frame ->
        frame["t"] == "previewAutomation" and frame["event"]["type"] == "connected"
      end)

    desktop = %{
      client: client,
      client_id: client_id,
      connection_id: frame["event"]["connectionId"]
    }

    Map.put(context, :desktops, Map.put(context[:desktops] || %{}, name, desktop))
  end

  defp focus(context, name) do
    desktop = context.desktops[name]

    payload = %{
      "clientId" => desktop.client_id,
      "connectionId" => desktop.connection_id,
      "focused" => true
    }

    {nil, client} =
      Mc.call!(desktop.client, context.mc.environment, "previewAutomation.focusHost", payload)

    put_in(context, [:desktops, name, :client], client)
  end

  # Opens as the desktop does: the tab asked for (or the session's current
  # one), else a new tab of the thread made with `preview.open`.
  defp desktop_makes_tabs(context) do
    answer(context, "open", fn request, _context ->
      open =
        %{"threadId" => request["threadId"], "url" => @page}
        |> Map.merge(Map.take(request["input"] || %{}, ["profileId"]))

      reuse = request["tabIdExplicit"] or request["input"]["reuseExistingTab"] != false

      tab =
        (reuse && request["tabId"]) ||
          then(HalC2.Preview.open(open), fn {:ok, snapshot} -> snapshot["tabId"] end)

      {:ok, %{"tabId" => tab, "done" => "open"}}
    end)
  end

  defp answer(context, operation, fun),
    do: Map.put(context, :answers, Map.put(context[:answers] || %{}, operation, fun))

  # The browser's answer to a request: a result, an error, or `:timeout` (never answered).
  defp reply(request, context) do
    case (context[:answers] || %{})[request["operation"]] do
      nil -> default_reply(request, context)
      fun -> fun.(request, context)
    end
  end

  defp default_reply(%{"operation" => "status"} = request, context),
    do:
      {:ok,
       %{
         "tabId" => tab(request),
         "url" => context[:page] || @page,
         "title" => "Shop",
         "done" => "status"
       }}

  defp default_reply(%{"operation" => "snapshot"} = request, context),
    do: {:ok, Map.put(page(context), "tabId", tab(request))}

  defp default_reply(%{"operation" => "recordingStop"}, context) do
    {:ok, recording(upload(context))}
  end

  defp default_reply(%{"operation" => op} = request, _context),
    do: {:ok, %{"tabId" => tab(request), "done" => op}}

  defp tab(request), do: request["tabId"] || "tab-1"

  defp page(context) do
    Map.merge(
      %{
        "url" => context[:page] || @page,
        "title" => "Shop",
        "visibleText" => "Welcome to the shop",
        "interactiveElements" => [%{"ref" => "e1", "role" => "button", "name" => "Add to cart"}],
        "screenshot" => %{
          "data" => Base.encode64(png()),
          "mimeType" => "image/png",
          "width" => 1,
          "height" => 1
        }
      },
      context[:snapshot] || %{}
    )
  end

  # A 1x1 PNG.
  defp png,
    do:
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
      )

  # A blank grey PNG of that size.
  defp png(width, height) do
    chunk = fn type, data ->
      <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32([type, data])::32>>
    end

    rows = :binary.copy(<<0::size((width + 1) * 8)>>, height)

    <<137, "PNG\r\n", 26, "\n">> <>
      chunk.("IHDR", <<width::32, height::32, 8, 0, 0, 0, 0>>) <>
      chunk.("IDAT", :zlib.compress(rows)) <> chunk.("IEND", "")
  end

  defp png_size(<<137, "PNG\r\n", 26, "\n", 13::32, "IHDR", width::32, height::32, _::binary>>),
    do: {width, height}

  # The snapshot's page as the agent reads it: the bounded JSON text after the address.
  defp bounded(context) do
    assert {:ok, _metadata, [_url, %{"type" => "text", "text" => text} | _]} = context.result
    JSON.decode!(text)
  end

  defp images(content), do: for(%{"type" => "image"} = image <- content, do: image)

  defp artifacts, do: Path.join(Application.fetch_env!(:hal_c2, :home), "browser-artifacts")

  defp recording(id) do
    %{
      "fileName" => "recording.webm",
      "mimeType" => "video/webm",
      "sizeBytes" => byte_size(@recording)
    }
    |> then(&if(id, do: Map.put(&1, "uploadedAttachmentId", id), else: &1))
  end

  # Uploads the recording the way the desktop does: a signed URL, then an HTTP POST.
  defp upload(context) do
    {:ok, %{"attachmentId" => id, "relativeUrl" => path}} =
      HalC2.Attachments.create_upload_url(%{
        "name" => "recording.webm",
        "mimeType" => "video/webm",
        "sizeBytes" => byte_size(@recording),
        "type" => "file"
      })

    url = ~c"http://127.0.0.1:#{context.mc.port}#{path}"

    {:ok, {{_, 204, _}, _, _}} =
      :httpc.request(:post, {url, [], ~c"video/webm", @recording}, [], [])

    id
  end

  # --- the agent -------------------------------------------------------------------------------

  defp caller(context),
    do: %{
      thread_id: context[:agent_thread] || "th-agent",
      instance: context[:agent_instance] || "codex"
    }

  # The agent's thread as a real thread, for tools that read its row.
  defp agent_thread(context) do
    services()
    context = context |> World.create_project("Shop") |> World.create_thread("Agent")
    Map.put(context, :agent_thread, World.thread_id(context, "Agent"))
  end

  # The agent navigates "tab-1", which becomes its current tab.
  defp current_tab(context, url) do
    context =
      context
      |> Map.put(:page, url)
      |> tool("preview_navigate", %{"url" => url, "tabId" => "tab-1"})

    assert {:ok, %{"tabId" => "tab-1"}} = context.result
    context
  end

  defp act(context, action, extra \\ %{}) do
    {tool, args, _operation} = Map.fetch!(@actions, action)
    tool(context, tool, Map.merge(args, extra))
  end

  defp tool(context, name, args) do
    context = default_desktop(context)
    scope = caller(context)
    serve(context, fn -> HalC2.Mcp.Tools.call(name, args, scope) end)
  end

  # Starts an action and returns once its request reached a desktop, unanswered
  # (`context.held`), with the call still waiting (`context.task`).
  defp hold(context, action, extra) do
    {tool, args, operation} = Map.fetch!(@actions, action)
    context = default_desktop(context)
    scope = caller(context)
    task = Task.async(fn -> HalC2.Mcp.Tools.call(tool, Map.merge(args, extra), scope) end)

    case loop(Map.put(context, :task, task), &(&1["operation"] == operation)) do
      %{held: _} = context -> context
      context -> flunk("the action finished without waiting: #{inspect(context.result)}")
    end
  end

  # Answers the held request, then serves the call to its end.
  defp finish(%{held: {name, request}} = context) do
    context |> Map.delete(:held) |> respond(name, request) |> loop(nil)
  end

  defp finish(context), do: loop(context, nil)

  defp default_desktop(context) do
    if context[:desktops] in [nil, %{}] and !context[:no_desktop],
      do: connect_desktop(context, "desktop-1"),
      else: context
  end

  defp serve(context, fun), do: loop(Map.put(context, :task, Task.async(fun)), nil)

  # Handles the desktops' frames until the call returns (`context.result`), or a
  # request matches `until` (`context.held`). Other frames are kept in `context.passed`.
  defp loop(context, until) do
    case next_frame(context) do
      {name, %{"t" => "previewAutomation", "event" => %{"type" => "request"} = event}, context} ->
        request = event["request"]
        context = Map.update(context, :log, [{name, request}], &(&1 ++ [{name, request}]))

        if until && until.(request),
          do: Map.put(context, :held, {name, request}),
          else: context |> respond(name, request) |> loop(until)

      {name, frame, context} ->
        context |> Map.update(:passed, [{name, frame}], &(&1 ++ [{name, frame}])) |> loop(until)

      nil ->
        await_socket_or_result(context, until)
    end
  end

  defp await_socket_or_result(context, until) do
    %{ref: ref} = context.task

    sockets =
      Map.new(context[:desktops] || %{}, fn {name, d} ->
        {Mint.HTTP.get_socket(d.client.conn), name}
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        context |> Map.delete(:task) |> Map.put(:result, result)

      {tag, socket, _data} = message when tag in [:tcp, :ssl] and is_map_key(sockets, socket) ->
        name = sockets[socket]
        client = WsClient.feed(context.desktops[name].client, message)
        context |> put_in([:desktops, name, :client], client) |> loop(until)
    after
      5_000 -> flunk("the agent's preview tool never returned")
    end
  end

  defp next_frame(context) do
    Enum.find_value(context[:desktops] || %{}, fn
      {name, %{client: %{inbox: [frame | rest]}}} ->
        {name, frame, put_in(context, [:desktops, name, :client, :inbox], rest)}

      _ ->
        nil
    end)
  end

  defp respond(context, name, request) do
    case reply(request, context) do
      :timeout ->
        send(Process.whereis(HalC2.PreviewAutomation), {:timeout, request["requestId"]})
        context

      # A status check the desktop leaves unanswered until the broker gives up on it.
      :probe_timeout ->
        connection = context.desktops[name].connection_id

        send(
          Process.whereis(HalC2.PreviewAutomation),
          {:probe_timeout, connection, request["requestId"]}
        )

        context

      {:ok, result} ->
        send_response(context, name, request, %{"ok" => true, "result" => result})

      {:error, nil} ->
        send_response(context, name, request, %{"ok" => false})

      {:error, error} ->
        send_response(context, name, request, %{"ok" => false, "error" => error})
    end
  end

  # Not awaited: the reply frame is skipped like any other the desktop does not act on.
  defp send_response(context, name, request, response) do
    desktop = context.desktops[name]

    payload =
      Map.merge(response, %{
        "clientId" => desktop.client_id,
        "connectionId" => desktop.connection_id,
        "requestId" => request["requestId"]
      })

    id = System.unique_integer([:positive])

    client =
      Mc.rpc(desktop.client, context.mc.environment, id, "previewAutomation.respond", payload)

    put_in(context, [:desktops, name, :client], client)
  end

  defp new_tab_args, do: %{"url" => @page, "reuseExistingTab" => false}

  defp new_tab(context) do
    context = tool(context, "preview_open", new_tab_args())
    assert {:ok, %{"tabId" => _}} = context.result
    context
  end

  # The thread's tabs the agent session opened.
  defp agent_tabs(context) do
    scope = caller(context)

    for tab <- all_tabs(context),
        HalC2.PreviewAutomation.tab_ownership(scope, tab) == :own,
        do: tab
  end

  defp all_tabs(context) do
    {:ok, listed} = HalC2.Preview.list(%{"threadId" => caller(context).thread_id})
    Enum.map(listed["sessions"], & &1["tabId"])
  end

  # The agent tab used first, last used `minutes` and a bit ago.
  defp idle_agent_tab(minutes) do
    {tab, _} = Enum.min_by(broker().used, &elem(&1, 1))
    ago = (minutes + 1) * 60_000

    :sys.replace_state(HalC2.PreviewAutomation, fn state ->
      update_in(state, [:used, tab], fn {at, seq} -> {at - ago, seq} end)
    end)

    tab
  end

  # Like `hold`, for any tool call.
  defp hold_tool(context, tool, args, operation) do
    context = default_desktop(context)
    scope = caller(context)
    task = Task.async(fn -> HalC2.Mcp.Tools.call(tool, args, scope) end)

    case loop(Map.put(context, :task, task), &(&1["operation"] == operation)) do
      %{held: _} = context -> context
      context -> flunk("the call finished without waiting: #{inspect(context.result)}")
    end
  end

  defp requests(context, operation),
    do: for({name, %{"operation" => ^operation} = r} <- context[:log] || [], do: {name, r})
end
