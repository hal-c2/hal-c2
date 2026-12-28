defmodule HalC2.Mcp.Preview do
  @moduledoc """
  The `preview_*` MCP tools: an agent drives the browser panel of a desktop client
  through `HalC2.PreviewAutomation`.

  Snapshots come back as bounded JSON text (`{:ok, structured, content}`), with
  the screenshot as image content only when the agent asks for it, and a stopped
  recording is claimed into the thread as an attachment the agent can open.
  """

  @tools ~w(preview_status preview_open preview_navigate preview_resize preview_set_appearance
            preview_snapshot preview_click preview_type preview_press preview_scroll
            preview_evaluate preview_wait_for preview_recording_start preview_recording_stop)

  @operations %{
    "preview_status" => "status",
    "preview_open" => "open",
    "preview_navigate" => "navigate",
    "preview_resize" => "resize",
    "preview_set_appearance" => "setColorScheme",
    "preview_click" => "click",
    "preview_type" => "type",
    "preview_press" => "press",
    "preview_scroll" => "scroll",
    "preview_wait_for" => "waitFor",
    "preview_recording_start" => "recordingStart"
  }
  # Only these take the tool's own timeoutMs (the schema caps it at 60000); others
  # use the broker's default and refuse one, so a wait is never silently shorter.
  @timed ~w(preview_navigate preview_resize preview_click preview_type preview_wait_for
            preview_evaluate preview_snapshot)
  @recording_stop_timeout 120_000

  def names, do: @tools

  def call(name, %{"timeoutMs" => timeout}, _caller)
      when name not in @timed and timeout != nil do
    {:error, "PreviewAutomationInvalidInputError",
     "#{name} does not take timeoutMs; only #{Enum.join(@timed, ", ")} do. Call it without timeoutMs."}
  end

  def call("preview_snapshot", args, caller) do
    {_, input} = Map.split(args, ~w(includeImage save tabId timeoutMs))
    # The desktop narrows the screenshot for the agent; a saved one is the whole capture.
    input = if args["save"] == true, do: Map.put(input, "fullScreenshot", true), else: input

    case invoke(caller, "snapshot", input, tab: args["tabId"], timeout: args["timeoutMs"]) do
      {:ok, snapshot} ->
        snapshot |> HalC2.Mcp.Preview.Secrets.mask() |> snapshot_content(args)

      # A missing tab says what to do next, not just that it is missing.
      {:error, "PreviewAutomationTabNotFoundError", message} ->
        {:error, "PreviewAutomationTabNotFoundError",
         message <> " Open a preview with preview_open first."}

      error ->
        error
    end
  end

  def call("preview_evaluate", args, caller) do
    {tab, input} = Map.pop(args, "tabId")
    {timeout, input} = Map.pop(input, "timeoutMs")

    with {:ok, value, icon} <-
           invoke_with_icon(caller, "evaluate", input, tab: tab, timeout: timeout),
         do: {:ok, with_icon(%{"value" => value}, icon)}
  end

  def call("preview_recording_stop", args, caller) do
    {tab, input} = Map.pop(args, "tabId")
    input = Map.put(input, "transferToEnvironment", true)

    with {:ok, artifact, icon} <-
           invoke_with_icon(caller, "recordingStop", input,
             tab: tab,
             timeout: @recording_stop_timeout
           ),
         {:ok, recording} <- claim_recording(caller.thread_id, artifact) do
      {:ok, with_icon(recording, icon)}
    end
  end

  def call("preview_open", args, caller) do
    with {:ok, args} <- open_args(args) do
      {tab, input} = Map.pop(args, "tabId")

      with {:ok, result, icon} <- invoke_with_icon(caller, "open", input, tab: tab) do
        {:ok, with_icon(if(is_map(result), do: result, else: %{}), icon)}
      end
    end
  end

  # The tab's status from its desktop, and every tab of the thread as the MC
  # sees it: who opened it, whether it is this session's, who is using it,
  # whether it is shown, and its browser profile.
  def call("preview_status", args, caller) do
    {tab, input} = Map.pop(args, "tabId")

    with {:ok, result, icon} <- invoke_with_icon(caller, "status", input, tab: tab) do
      result = if is_map(result), do: result, else: %{}
      {:ok, with_icon(Map.put(result, "tabs", thread_tabs(caller)), icon)}
    end
  end

  def call(name, args, caller) do
    args = if name == "preview_navigate", do: navigate_input(args), else: args
    {tab, input} = Map.pop(args, "tabId")
    timeout = if name in @timed, do: args["timeoutMs"]

    with {:ok, result, icon} <-
           invoke_with_icon(caller, @operations[name], input, tab: tab, timeout: timeout) do
      {:ok, with_icon(if(is_map(result), do: result, else: %{}), icon)}
    end
  end

  # `show` is `open`; a preview the agent said nothing about follows the user's
  # desktop preference, so an unstated `open` stays unstated. A dev-server
  # `target` knows its environment, so it wins over an address given with it;
  # a bare address must be one a tab can show.
  defp open_args(args) do
    open = Map.get(args, "open", args["show"])
    args = if open == nil, do: args, else: Map.merge(args, %{"open" => open, "show" => open})
    args = Map.put_new(args, "reuseExistingTab", true)

    cond do
      is_map(args["target"]) ->
        {:ok, Map.delete(args, "url")}

      is_binary(args["url"]) ->
        with {:ok, url} <- checked_address(args["url"]), do: {:ok, Map.put(args, "url", url)}

      true ->
        {:ok, args}
    end
  end

  # An address a preview tab can show, schemeless hosts included, or the
  # reason it is refused in the agent's words. Navigation keeps addresses the
  # browser itself understands (such as about:blank); only opening a tab is
  # limited to web pages.
  @address_guidance "Use an absolute http(s) URL or a schemeless host such as localhost:5173 or t3.chat; loopback hosts use http and public hosts use https. Omit the address to open a blank tab."

  defp checked_address(address) do
    address = String.trim(address)

    cond do
      address == "" ->
        {:error, "PreviewAutomationInvalidInputError",
         "Preview address is empty. " <> @address_guidance}

      # Only a leading scheme counts: a "://" in a query is part of the page.
      match = Regex.run(~r/^([a-zA-Z][a-zA-Z0-9+.-]*):\/\//, address) ->
        scheme = match |> List.last() |> String.downcase()

        if scheme in ["http", "https"],
          do: {:ok, address},
          else: unsupported_protocol(scheme)

      true ->
        case Regex.run(~r/^([a-zA-Z][a-zA-Z0-9+.-]*):(?!\d)/, address) do
          [_, scheme] -> unsupported_protocol(String.downcase(scheme))
          nil -> {:ok, with_scheme(address)}
        end
    end
  end

  defp unsupported_protocol(scheme),
    do:
      {:error, "PreviewAutomationInvalidInputError",
       "Preview address protocol \"#{scheme}:\" is unsupported. " <> @address_guidance}

  defp navigate_input(args) do
    case args["url"] do
      url when is_binary(url) ->
        if Regex.match?(~r/^[a-zA-Z][a-zA-Z0-9+.-]*:(?!\d)/, String.trim(url)),
          do: args,
          else: Map.put(args, "url", with_scheme(String.trim(url)))

      _ ->
        args
    end
  end

  defp with_scheme(address) do
    host =
      address
      |> String.split(~r/[\/?#]/, parts: 2)
      |> hd()
      |> String.split("@")
      |> List.last()
      |> bracketed_or_host()
      |> String.downcase()

    if host == "localhost" or String.ends_with?(host, ".localhost") or
         String.starts_with?(host, "127.") or host == "::1",
       do: "http://" <> address,
       else: "https://" <> address
  end

  # "[::1]:3000" is the host ::1; otherwise the host ends at the port colon.
  defp bracketed_or_host("[" <> rest), do: rest |> String.split("]", parts: 2) |> hd()
  defp bracketed_or_host(host), do: host |> String.split(":", parts: 2) |> hd()

  defp thread_tabs(caller) do
    scope = %{thread_id: caller.thread_id, instance: caller.instance}

    sessions =
      case HalC2.Preview.list(%{"threadId" => caller.thread_id}) do
        {:ok, %{"sessions" => sessions}} -> sessions
        _ -> []
      end

    states = HalC2.PreviewAutomation.tab_states(scope, Enum.map(sessions, & &1["tabId"]))

    for session <- sessions do
      state = states[session["tabId"]]
      nav = session["navStatus"] || %{}

      %{
        "tabId" => session["tabId"],
        "url" => nav["url"],
        "title" => nav["title"],
        "openedBy" => if(state.owner == :not_agent, do: "user", else: "agent"),
        "mine" => state.owner == :own,
        "inUseBy" => state.in_use,
        "shown" => state.shown,
        "profileId" => session["profileId"] || "default"
      }
    end
  catch
    :exit, _ -> []
  end

  # --- broker ----------------------------------------------------------------------

  defp invoke(caller, operation, input, opts) do
    scope = %{thread_id: caller.thread_id, instance: caller.instance}

    opts =
      [tab_id: opts[:tab], timeout_ms: opts[:timeout], update_current_tab: opts[:update_tab]]
      |> Enum.reject(fn {_key, value} -> value == nil end)

    case HalC2.PreviewAutomation.invoke(scope, operation, input, opts) do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, error["_tag"], error_message(error, input)}
    end
  end

  # A click that timed out names its target and, when the browser could say,
  # whether it is on the page — and warns the click may still have landed.
  defp error_message(
         %{
           "_tag" => "PreviewAutomationTimeoutError",
           "operation" => "click",
           "targetMatched" => matched
         } = error,
         input
       )
       when is_boolean(matched) do
    target =
      cond do
        is_map(input) and is_binary(input["selector"]) ->
          "the selector \"#{input["selector"]}\""

        is_map(input) and is_binary(input["locator"]) ->
          "the locator \"#{input["locator"]}\""

        true ->
          "its target"
      end

    presence =
      if matched,
        do: "matches an element on the page",
        else: "matches no element on the page"

    "Preview automation click timed out after #{error["timeoutMs"]}ms. " <>
      "The click's target, #{target}, #{presence}. The click may still have happened." <>
      HalC2.PreviewAutomation.timeout_cause(error)
  end

  # A rejected target says what the tool accepts instead, in the terms of the
  # target the agent actually sent.
  defp error_message(%{"_tag" => "PreviewAutomationInvalidSelectorError"} = error, input) do
    message = HalC2.PreviewAutomation.message(error)

    cond do
      is_map(input) and is_binary(input["locator"]) ->
        message <>
          " Locators look like role=button[name='Send'] or text=Continue; call preview_snapshot first to see the page's locators."

      is_map(input) and is_binary(input["selector"]) ->
        message <>
          " Use a CSS selector such as button[type='submit'], or a locator like role=button[name='Send'] instead."

      true ->
        message
    end
  end

  defp error_message(error, _input), do: HalC2.PreviewAutomation.message(error)

  # Actions also report the page they left the tab on, for the tool's icon.
  defp invoke_with_icon(caller, operation, input, opts) do
    with {:ok, result} <- invoke(caller, operation, input, opts) do
      if operation in ~w(status open navigate) do
        {:ok, result, nil}
      else
        tab = (operation != "evaluate" && is_map(result) && result["tabId"]) || opts[:tab]

        page =
          case invoke(caller, "status", %{}, tab: tab, timeout: 500, update_tab: false) do
            {:ok, %{"url" => "http" <> _ = url}} when byte_size(url) <= 4096 -> url
            _ -> nil
          end

        {:ok, result, page && %{"_tag" => "website", "pageUrl" => page}}
      end
    end
  end

  defp with_icon(result, nil), do: result
  defp with_icon(result, icon), do: Map.put(result, "toolIcon", icon)

  # --- recordings ------------------------------------------------------------------

  @max_recording_bytes 50 * 1024 * 1024

  defp claim_recording(_thread_id, %{"sizeBytes" => size})
       when is_integer(size) and size > @max_recording_bytes,
       do:
         {:error, "PreviewAutomationRecordingTooLargeError",
          "The recording exceeds 50 MiB. The saved copy remains on the desktop."}

  defp claim_recording(thread_id, %{"uploadedAttachmentId" => "pending-" <> _ = id} = artifact) do
    upload = %{
      "id" => id,
      "name" => artifact["fileName"] || "recording",
      "sizeBytes" => artifact["sizeBytes"]
    }

    case HalC2.Attachments.claim(thread_id, [upload]) do
      {:ok, [%{"id" => claimed} = attachment]} ->
        recording =
          artifact
          |> Map.delete("uploadedAttachmentId")
          |> Map.merge(%{"id" => claimed, "path" => HalC2.Attachments.path(attachment)})

        {:ok, recording}

      _ ->
        {:error, "PreviewAutomationRecordingTransferError",
         "The preview recording could not be transferred to this environment."}
    end
  end

  defp claim_recording(_thread_id, %{} = _artifact),
    do:
      {:error, "PreviewAutomationRecordingDesktopUpdateRequiredError",
       "Update HAL-C2's desktop app to transfer preview recordings."}

  defp claim_recording(_thread_id, _other),
    do:
      {:error, "PreviewAutomationRecordingTransferError",
       "The preview recording could not be transferred to this environment."}

  # --- snapshots ---------------------------------------------------------------------

  # Claude Code drops any MCP result past ~25k tokens, locators and all, so the
  # snapshot text stays under this and says what was cut.
  @max_text_bytes 60_000
  @max_visible_text 8_000
  @max_element_name 200
  @max_log_entries 40
  @max_log_text 500
  @max_identifier 2_048
  @shed_order ~w(actionTimeline networkEntries consoleEntries interactiveElements)

  defp snapshot_content(%{"screenshot" => shot} = snapshot, args) do
    page = Map.drop(snapshot, ~w(screenshot fullScreenshot))
    # An older desktop sends no full capture.
    full = snapshot["fullScreenshot"] || shot

    with {:ok, saved} <- maybe_save(args["save"] == true, snapshot["url"] || "", full) do
      url = cut(snapshot["url"] || "", @max_identifier)

      # Providers replay a tool's images on every later request, and some
      # refuse them, so the screenshot is sent only when asked for. A saved
      # screenshot the agent did not also ask to see returns just where it is.
      if saved && args["includeImage"] != true do
        {:ok, %{"url" => url, "screenshotPath" => saved},
         [text_block(JSON.encode!(%{"url" => url})), text_block("Screenshot saved to #{saved}")]}
      else
        metadata =
          page
          |> Map.put("screenshot", Map.take(shot, ~w(mimeType width height)))
          |> then(&if(saved, do: Map.put(&1, "screenshotPath", saved), else: &1))

        {text, omitted} = bound(metadata)

        content =
          [
            text_block(JSON.encode!(%{"url" => url})),
            text_block(text)
          ] ++
            if(omitted == [],
              do: [],
              else: [
                text_block("Snapshot text was bounded. Omitted: #{Enum.join(omitted, "; ")}.")
              ]
            ) ++
            if(args["includeImage"] == true,
              do: [%{"type" => "image", "data" => shot["data"], "mimeType" => shot["mimeType"]}],
              else: []
            )

        {:ok, metadata, content}
      end
    end
  end

  defp snapshot_content(_snapshot, _args),
    do: {:error, "PreviewSnapshotError", "Preview snapshot failed: the page sent no screenshot."}

  defp text_block(text), do: %{"type" => "text", "text" => text}

  @doc false
  # Where saved screenshots go, kept with the user's data.
  def artifacts_dir, do: Path.join(HalC2.Paths.data_dir(), "browser-artifacts")

  defp maybe_save(false, _url, _shot), do: {:ok, nil}

  defp maybe_save(true, url, shot) do
    png = Base.decode64!(shot["data"])
    dir = artifacts_dir()
    stamp = System.system_time(:millisecond) |> Integer.to_string(36) |> String.downcase()
    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    path = Path.join(dir, "browser-screenshot-#{site_slug(url)}-#{stamp}-#{suffix}.png")

    with :ok <- File.mkdir_p(dir), :ok <- File.write(path, png) do
      {:ok, path}
    else
      _ -> {:error, "PreviewScreenshotSaveError", "Could not save preview screenshot to #{path}."}
    end
  end

  defp site_slug(url) do
    slug =
      case URI.parse(url) do
        %URI{host: host} when is_binary(host) ->
          host
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9]+/, "-")
          |> String.trim("-")
          |> String.slice(0, 40)
          |> String.trim_trailing("-")

        _ ->
          ""
      end

    if slug == "", do: "site", else: slug
  end

  # Drops the accessibility tree; cuts page text, names, identifiers and log text;
  # keeps the newest log entries; then halves lists, elements last, until it fits.
  defp bound(metadata) do
    elements = metadata["interactiveElements"] || []
    url = metadata["url"] || ""
    title = metadata["title"] || ""
    visible = metadata["visibleText"] || ""

    omitted =
      [
        Map.has_key?(metadata, "accessibilityTree") &&
          "accessibilityTree (use interactiveElements locators or preview_evaluate)",
        (String.length(url) > @max_identifier or String.length(title) > @max_identifier) &&
          "url or title after #{@max_identifier} characters",
        Enum.any?(elements, &(String.length(&1["name"] || "") > @max_element_name)) &&
          "element names longer than #{@max_element_name} characters",
        String.length(visible) > @max_visible_text &&
          "visibleText after #{@max_visible_text} characters (use preview_evaluate for more)"
      ]
      |> Enum.filter(& &1)

    {logs, omitted} =
      Enum.reduce(
        [
          {"consoleEntries", "console entries"},
          {"networkEntries", "network entries"},
          {"actionTimeline", "action timeline entries"}
        ],
        {%{}, omitted},
        fn {key, label}, {logs, omitted} ->
          entries = metadata[key] || []
          count = length(entries)
          kept = Enum.take(entries, -@max_log_entries)

          omitted =
            omitted ++
              if(count > @max_log_entries,
                do: ["#{count - @max_log_entries} older #{label}"],
                else: []
              ) ++
              if(Enum.any?(kept, &long_string?/1),
                do: ["#{label} text after #{@max_log_text} characters"],
                else: []
              )

          {Map.put(logs, key, Enum.map(kept, &cut_entry/1)), omitted}
        end
      )

    lists =
      Map.put(
        logs,
        "interactiveElements",
        Enum.map(elements, &Map.put(&1, "name", cut(&1["name"] || "", @max_element_name)))
      )

    base =
      metadata
      |> Map.delete("accessibilityTree")
      |> Map.merge(%{
        "url" => cut(url, @max_identifier),
        "title" => cut(title, @max_identifier),
        "visibleText" => cut(visible, @max_visible_text)
      })

    {text, final} = shed(base, lists)

    dropped =
      for key <- @shed_order, (n = length(lists[key]) - length(final[key])) > 0 do
        "#{n} of #{length(lists[key])} #{key}"
      end

    {text, omitted ++ dropped}
  end

  defp shed(base, lists) do
    text = JSON.encode!(Map.merge(base, lists))

    key =
      Enum.find(@shed_order -- ["interactiveElements"], &(lists[&1] != [])) ||
        if lists["interactiveElements"] != [], do: "interactiveElements"

    if byte_size(text) <= @max_text_bytes or key == nil do
      {text, lists}
    else
      list = lists[key]
      keep = div(length(list), 2)

      kept =
        cond do
          keep == 0 -> []
          key == "interactiveElements" -> Enum.take(list, keep)
          true -> Enum.take(list, -keep)
        end

      shed(base, Map.put(lists, key, kept))
    end
  end

  defp long_string?(%{} = entry),
    do: Enum.any?(entry, fn {_k, v} -> is_binary(v) and String.length(v) > @max_log_text end)

  defp long_string?(_entry), do: false

  defp cut_entry(%{} = entry),
    do: Map.new(entry, fn {k, v} -> {k, if(is_binary(v), do: cut(v, @max_log_text), else: v)} end)

  defp cut_entry(entry), do: entry

  defp cut(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max) <> "…", else: text
  end
end
