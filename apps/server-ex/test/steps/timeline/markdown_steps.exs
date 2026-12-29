defmodule HalC2.Steps.Timeline.Markdown do
  @moduledoc """
  Steps for the `@mc` scenarios of `features/timeline/markdown.feature`: what the MC does
  with a path an agent wrote in a reply. A client asks for a reply's images as it shows
  it and for a linked file when it is opened, so the steps ask as a client that did not
  see through the path would. `HalC2.Test.CallTrace` tells what the MC looked up.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.CallTrace
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}

  # A stand-in Windows host (`os_type`): the project is a folder of this machine's own
  # disk, as `C:\\work\\shop` is of a Windows one's.
  step ~r/^the thread's project is "C:\\work\\shop"$/, context do
    context = World.working_thread(context, World.current(context))
    File.write!(Path.join(World.project(context).root, "here.png"), "picture")
    World.put_app_env(:os_type, {:win32, :nt})
    CallTrace.lookups()
    World.put_client(context, World.client(context))
  end

  step ~r/^a client asks for the file "(?<path>[^"]+)" as media or to read it$/,
       %{args: [path]} = context do
    ask(context, path)
  end

  step "the MC refuses it without touching the path", context do
    refused(context)
    untouched(context, "attacker.test")
  end

  # The MC has no request for a file's details alone, which upstream's file chips ask for.
  step "it never looks up details of a network path for a file chip", context do
    {reply, context} =
      World.call(context, "filesystem.getMetadata", %{
        "cwd" => World.project(context).root,
        "path" => context.asked
      })

    assert {:error, _, _} = reply
    untouched(context, "attacker.test")
  end

  step ~r/^the agent's reply (?<uses>embeds an image from|links to) "(?<path>[^"]+)"$/,
       %{args: [uses, path]} = context do
    title = World.current(context)
    image = if uses == "embeds an image from", do: "!"
    reply = "See #{image}[this](#{path})."

    item = %{"type" => "agentMessage", "id" => "msg-network-path", "text" => reply}
    World.codex_notify(context, title, "item/started", %{"item" => %{item | "text" => ""}})
    World.codex_notify(context, title, "item/completed", %{"item" => item})

    World.await_state(context, title, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["text"] == reply))
    end)

    # What a client that takes the URL for a file asks for.
    ask(context, String.replace_prefix(path, "file:", ""))
  end

  step "the image is blocked", context do
    refused(context)
  end

  step "it is not a file link and nothing is read", context do
    refused(context)
  end

  step "the machine running the MC never opens a connection to {string}",
       %{args: [host]} = context do
    untouched(context, host)
  end

  # The project has a folder named `~` with a file of that path too, which is not the one.
  step ~r/^a reply links media as "~\/(?<path>[^"]+)"$/, %{args: [path]} = context do
    context = World.working_thread(context, World.current(context))
    home = Path.join(Host.home(context), path)
    decoy = Path.join([World.project(context).root, "~", path])

    for {file, bytes} <- [{home, "the home's"}, {decoy, "the project's"}] do
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, bytes)
    end

    Map.put(context, :linked, "~/" <> path)
  end

  step "the media is requested", context do
    {media, context} = media(context, context.linked)
    Map.put(context, :media, media)
  end

  step "the path expands to the environment's home before project-relative resolution",
       context do
    assert {:ok, %{"relativeUrl" => url}} = context.media
    assert Mc.http(context.mc, :get, url) == {200, "the home's"}
    context
  end

  defp ask(context, path) do
    {media, context} = media(context, path)
    {read, context} = read(context, path)
    Map.merge(context, %{asked: path, media: media, read: read})
  end

  defp media(context, path) do
    World.call(context, "assets.createUrl", %{
      "resource" => %{
        "_tag" => "media-file",
        "threadId" => World.thread_id(context, World.current(context)),
        "path" => path
      }
    })
  end

  defp read(context, path) do
    World.call(context, "projects.readFile", %{
      "cwd" => World.project(context).root,
      "relativePath" => path
    })
  end

  defp refused(context) do
    assert {:error, _, %{"_tag" => "AssetWorkspaceAssetNotFoundError"}} = context.media

    assert {:error, _, %{"_tag" => "ProjectReadFileError"}} = context.read
    context
  end

  # A picture of the project's own is found, and the trace tells of it.
  defp untouched(context, host) do
    {reply, context} = media(context, Path.join(World.project(context).root, "here.png"))
    assert {:ok, _} = reply
    assert CallTrace.looked_up?("here.png")
    refute CallTrace.looked_up?(host)
    context
  end
end
