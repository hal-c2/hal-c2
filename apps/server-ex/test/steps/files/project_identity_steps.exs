defmodule HalC2.Steps.Files.ProjectIdentity do
  @moduledoc """
  Steps for `features/files/project-identity.feature`: a project's icon through a
  `project-favicon` asset URL fetched over HTTP, and the themes an MC publishes
  from `<home>/themes` in its config subscription (`config.themes` frames). The ids
  a client was last offered go in `context.offered`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @config 8101

  # --- repositories --------------------------------------------------------------------

  step "the MC identifies a repository whose root name ends in a space", context do
    parent = Mc.tmp_dir(context.mc, "roots")

    # Its neighbour, of the name without the space, is another repository.
    for {name, repository} <- [{"notes ", "ours"}, {"notes", "theirs"}] do
      root = Path.join(parent, name)
      File.mkdir_p!(root)
      World.git!(root, ~w(init -q -b main))
      World.git!(root, ~w(remote add origin https://github.com/acme/#{repository}.git))
    end

    exact = Path.join(parent, "notes ")
    Map.merge(context, %{exact: exact, identity: HalC2.Projects.repository_identity(exact)})
  end

  step "the identity belongs to that exact directory", context do
    assert context.identity["rootPath"] == context.exact
    assert context.identity["canonicalKey"] == "github.com/acme/ours"
    context
  end

  # Upstream #35764. The project marks its fork as gh's default; the other checkout, whose
  # `GIT_DIR` the MC was started with, marks a repository of its own.
  step "the MC inherited GIT_DIR for another checkout", context do
    [exact, other] =
      for {name, marked} <- [{"ours", "fork"}, {"theirs", "origin"}] do
        root = World.git_repo(context, name)

        for remote <- ~w(origin fork),
            do:
              World.git!(root, ~w(remote add #{remote} https://github.com/#{remote}/#{name}.git))

        World.git!(root, ~w(config remote.#{marked}.gh-resolved base))
        root
      end

    World.put_os_env("GIT_DIR", Path.join(other, ".git"))
    Map.put(context, :exact, exact)
  end

  step "the MC identifies the project's default GitHub remote", context do
    Map.put(context, :identity, HalC2.Projects.repository_identity(context.exact))
  end

  step "only the project's own remote selection applies", context do
    assert context.identity["rootPath"] == HalC2.Workspace.real(context.exact)
    assert context.identity["canonicalKey"] == "github.com/fork/ours"
    assert context.identity["locator"]["remoteName"] == "fork"
    context
  end

  # --- icons -------------------------------------------------------------------------

  # Each file holds its own relative path, so what was served says which file it was.
  step "the checkout of {string} has {string}", %{args: [project, file]} = context do
    put_icon(context, project, file)
  end

  step "the checkout of {string} has {string} and {string}",
       %{args: [project, first, second]} = context do
    context |> put_icon(project, first) |> then(&put_icon(&1, project, second))
  end

  step "the checkout of {string} has {string} only", %{args: [project, file]} = context do
    put_icon(context, project, file)
  end

  step "the checkout of {string} has {string} linking the icon {string}",
       %{args: [project, file, href]} = context do
    write(context, project, file, ~s(<html><head><link rel="icon" href="#{href}"></head></html>))
  end

  step "the checkout of {string} has {string} declaring an icon with the address {string}",
       %{args: [project, file, href]} = context do
    write(
      context,
      project,
      file,
      ~s|export const Route = { head: () => ({ links: [{ rel: "icon", href: "#{href}" }] }) }|
    )
  end

  step "the checkout of {string} has {string} naming {string} as its icon",
       %{args: [project, file, icon]} = context do
    write(context, project, file, JSON.encode!(%{"iconPath" => icon}))
  end

  step "{string} has the saved icon path {string}", %{args: [project, path]} = context do
    %{id: id} = World.project(context, project)

    {reply, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.update",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "projectId" => id,
        "faviconPath" => path
      })

    assert {:ok, _} = reply
    context
  end

  step "this checkout has no {string} but has {string}", %{args: [missing, file]} = context do
    refute File.exists?(Path.join(World.project(context, "shop").root, missing))
    put_icon(context, "shop", file)
  end

  step "the icon of {string} was served from {string}", %{args: [project, file]} = context do
    context = put_icon(context, project, file)
    served(ask(context, project).icon, context.favicon)
    context
  end

  step "the user deletes {string} and a client asks for the icon again",
       %{args: [file]} = context do
    File.rm!(Path.join(World.project(context, "shop").root, file))
    ask(context, "shop")
  end

  step "the next icon candidate is served or the MC answers that there is no icon", context do
    assert {status, _} = context.icon
    assert status in [200, 404]
    refute status == 200 and String.contains?(elem(context.icon, 1), "public/favicon.svg")
    context
  end

  step "that file is not served", context do
    assert {404, _} = context.icon
    context
  end

  step "the usual icon locations are tried instead", context do
    assert {404, _} = context.icon
    context
  end

  step "the checkout of {string} has no favicon", %{args: [project]} = context do
    root = World.project(context, project).root
    assert Path.wildcard(Path.join(root, "**/*{favicon,icon,logo}*"), match_dot: true) == []
    context
  end

  step "a client asks for the icon of {string}", %{args: [project]} = context do
    ask(context, project)
  end

  step "the favicon is served", context do
    assert {200, body} = context.icon
    assert body == File.read!(context.favicon)
    context
  end

  step "the MC answers that there is no icon", context do
    assert {404, _} = context.icon
    context
  end

  # --- themes ------------------------------------------------------------------------

  step "the HAL-C2 home of {string} has the theme file {string}",
       %{args: [_env, file]} = context do
    theme(context, file)
    context
  end

  step "a client connects to {string}", %{args: [_env]} = context do
    connect(context)
  end

  step "a client is connected to {string}", %{args: [_env]} = context do
    connect(context)
  end

  # As a Given it publishes the theme first; afterwards it checks what was offered.
  step "the theme {string} is offered", %{args: [id]} = context do
    context =
      if Map.has_key?(context, :offered),
        do: context,
        else: context |> tap(&theme(&1, "themes/#{id}.json")) |> connect()

    assert id in context.offered, "#{id} not in #{inspect(context.offered)}"
    context
  end

  step "the user adds the theme file {string}", %{args: [file]} = context do
    theme(context, file)
    context
  end

  step "the client is offered the theme {string} within a few seconds", %{args: [id]} = context do
    await_themes(context, &(id in &1))
  end

  # With `context.no_longer_offered` (a fun of the context and the name), that checks
  # it: a registry agent's command in providers/acp-registry.feature.
  step "{string} is no longer offered", %{args: [id]} = context do
    case context do
      %{no_longer_offered: check} when is_function(check, 2) -> check.(context, id)
      _ -> await_themes(context, &(id not in &1))
    end
  end

  step "the themes folder has a file named {string}", %{args: [name]} = context do
    bad(context, String.replace_suffix(name, ".json", ""), fn path -> write(path, valid(name)) end)
  end

  step "the themes folder has a file larger than {int} KB", %{args: [kb]} = context do
    bad(context, "big", fn path ->
      write(path, String.duplicate(" ", kb * 1024) <> JSON.encode!(valid("Big")))
    end)
  end

  step "the themes folder has a link to a theme elsewhere", context do
    bad(context, "linked", fn path ->
      elsewhere = Path.join(Mc.tmp_dir(context.mc, "elsewhere"), "linked.json")
      write(elsewhere, valid("Linked"))
      File.ln_s!(elsewhere, path)
    end)
  end

  step "the themes folder has a file that is not valid JSON", context do
    bad(context, "broken", fn path -> write(path, "{\"name\": ") end)
  end

  step "the themes folder has a theme with the colour {string} instead of hex",
       %{args: [colour]} = context do
    bad(context, "named-colour", fn path -> write(path, %{valid("Red") | "canvas" => colour}) end)
  end

  step "the themes folder has a theme without colours", context do
    bad(context, "colourless", fn path ->
      write(path, Map.drop(valid("Plain"), ~w(canvas accent colors)))
    end)
  end

  step "the MC reads its themes", context do
    connect(context)
  end

  step "that theme is not offered", context do
    refute context.bad_theme in context.offered
    context
  end

  step "the other themes are offered", context do
    assert context.offered == ["dawn"]
    context
  end

  step "the themes folder has {int} valid theme files", %{args: [count]} = context do
    for n <- 1..count, do: theme(context, "themes/t#{pad(n)}.json")
    context
  end

  step "at most {int} themes are offered", %{args: [max]} = context do
    assert length(context.offered) == max
    context
  end

  step "the themes folder has valid theme files totalling {int} KB", %{args: [kb]} = context do
    # Files of 20 KB, each under the per-file limit.
    sizes =
      for n <- 1..div(kb, 20) do
        id = "t#{pad(n)}"
        body = JSON.encode!(%{valid(id) | "name" => id}) <> String.duplicate(" ", 20 * 1024)
        write(Path.join([context.mc.home, "themes", "#{id}.json"]), body)
        {id, byte_size(body)}
      end

    Map.put(context, :theme_sizes, sizes)
  end

  step "only the themes within the first {int} KB are offered", %{args: [kb]} = context do
    expected =
      context.theme_sizes
      |> Enum.scan({nil, 0}, fn {id, size}, {_, total} -> {id, total + size} end)
      |> Enum.take_while(fn {_, total} -> total <= kb * 1024 end)
      |> Enum.map(&elem(&1, 0))

    assert context.offered == expected
    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp valid(name),
    do: %{"name" => name, "appearance" => "dark", "canvas" => "#101820", "accent" => "#f2aa4c"}

  defp theme(context, file) do
    id = Path.basename(file, ".json")
    write(Path.join(context.mc.home, file), valid(String.capitalize(id)))
  end

  # A rule-breaking file next to one good theme, "dawn".
  defp bad(context, id, write_bad) do
    theme(context, "themes/dawn.json")
    write_bad.(Path.join([context.mc.home, "themes", "#{id}.json"]))
    Map.put(context, :bad_theme, id)
  end

  defp write(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, if(is_binary(content), do: content, else: JSON.encode!(content)))
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp connect(context) do
    # The folder is checked often so a change reaches clients quickly.
    Application.put_env(:hal_c2, :theme_check_ms, 50)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :theme_check_ms) end)
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.EnvironmentThemes)

    client =
      Mc.sub(Mc.connect(context.mc), @config, %{
        "type" => "config",
        "mc" => Atom.to_string(node())
      })

    context = World.put_client(context, "themes", client)
    await_themes(context, fn _ -> true end)
  end

  defp await_themes(context, fun) do
    {frame, client} =
      Mc.await(
        World.client(context, "themes"),
        &(&1["t"] == "config.themes" and &1["id"] == @config and fun.(ids(&1))),
        5_000
      )

    context |> World.put_client("themes", client) |> Map.put(:offered, ids(frame))
  end

  defp ids(frame), do: Enum.map(frame["themes"], & &1["id"])

  defp put_icon(context, project, file) do
    write(
      context,
      project,
      file,
      ~s(<svg xmlns="http://www.w3.org/2000/svg"><!-- #{file} --></svg>\n)
    )
  end

  defp write(context, project, file, text) do
    path = Path.join(World.project(context, project).root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    Map.put(context, :favicon, path)
  end

  defp ask(context, project) do
    root = World.project(context, project).root

    {reply, context} =
      World.call(context, "assets.createUrl", %{
        "resource" => %{"_tag" => "project-favicon", "cwd" => root}
      })

    assert {:ok, %{"relativeUrl" => url}} = reply
    Map.put(context, :icon, get(context, url))
  end

  defp served({status, body}, path) do
    assert status == 200
    assert body == File.read!(path)
  end

  defp get(context, url) do
    :inets.start()

    {:ok, {{_, status, _}, _headers, body}} =
      :httpc.request(:get, {~c"http://127.0.0.1:#{context.mc.port}#{url}", []}, [],
        body_format: :binary
      )

    {status, body}
  end
end
