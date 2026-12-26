defmodule HalC2.Steps.Navigation.EnvironmentThemes do
  @moduledoc """
  Steps for `features/navigation/environment-themes.feature`.

  Published themes are observed the way a client sees them: a socket subscribed to
  the MC's config receives `config.themes` frames. A client following the
  environment's default theme is modelled by `context.theme_clients` (name →
  `%{theme, applied, published, settings, synced}`) and applies the settings it
  receives under the default-theme rule.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.WsClient

  @built_in ~w(t3-chat grove ocean ember iris)

  # --- publishing themes from the MC ---------------------------------------------

  step "the MC's themes folder is empty", context do
    context = watch_themes(context)
    assert File.ls!(themes_dir(context)) == []
    assert context.published == []
    context
  end

  step "{string} with a dark palette is written into the themes folder",
       %{args: [file]} = context do
    write_theme(context, file, palette("Nightfall", "#7aa2f7"))
    context
  end

  step "within a few seconds the MC publishes a theme with the id {string}",
       %{args: [id]} = context do
    await_themes(context, &(id in ids(&1)))
  end

  step "a client is watching the MC's configuration", context do
    watch_themes(context)
  end

  step "a theme file is added to the themes folder", context do
    write_theme(context, "aurora.json", palette("Aurora", "#9ece6a"))
    context
  end

  step "the client receives the updated list of published themes", context do
    context = await_themes(context, &("aurora" in ids(&1)))
    assert "aurora" in ids(context.published)
    context
  end

  step "the MC publishes {string}", %{args: [id]} = context do
    context = watch_themes(context)
    write_theme(context, "#{id}.json", palette(String.capitalize(id), "#7aa2f7"))
    await_themes(context, &(id in ids(&1)))
  end

  # A different length, so the change shows in the file's size as well as its time.
  step "the user changes the accent in {string}", %{args: [file]} = context do
    id = Path.basename(file, ".json")
    write_theme(context, file, palette(String.capitalize(id), "#fa0"))
    Map.put(context, :new_accent, "#fa0")
  end

  step "the published {string} has the new accent", %{args: [id]} = context do
    await_themes(context, fn themes ->
      Enum.any?(themes, &(&1["id"] == id and &1["accent"] == context.new_accent))
    end)
  end

  step "{string} is no longer published", %{args: [id]} = context do
    context = await_themes(context, &(id not in ids(&1)))
    refute File.exists?(Path.join(themes_dir(context), "#{id}.json"))
    context
  end

  step "a theme file gives only a name, an appearance, a canvas and an accent", context do
    context = watch_themes(context)

    write_theme(context, "dusk.json", %{
      "name" => "Dusk",
      "appearance" => "dark",
      "canvas" => "#1a1b26",
      "accent" => "#bb9af7"
    })

    Map.put(context, :written, "dusk")
  end

  step "the theme is published", context do
    context = await_themes(context, &(context.written in ids(&1)))
    theme = Enum.find(context.published, &(&1["id"] == context.written))
    assert %{"canvas" => "#1a1b26", "accent" => "#bb9af7", "appearance" => "dark"} = theme
    context
  end

  # A good theme is published first, so "the other themes" exist; the bad file
  # follows, then a second good one: once that one is published, the MC has
  # read the bad file too.
  step ~r/^a theme file that is (?<problem>.+) is written into the themes folder$/,
       %{args: [problem]} = context do
    context = watch_themes(context)
    write_theme(context, "aurora.json", palette("Aurora", "#9ece6a"))
    context = await_themes(context, &("aurora" in ids(&1)))

    bad = write_unusable(context, problem)
    write_theme(context, "zenith.json", palette("Zenith", "#e0af68"))
    context = await_themes(context, &("zenith" in ids(&1)))
    Map.put(context, :bad_id, bad)
  end

  step "it is not published", context do
    refute context.bad_id in ids(context.published),
           "#{context.bad_id} was published: #{inspect(ids(context.published))}"

    refute context.bad_id in ids(HalC2.EnvironmentThemes.current())
    context
  end

  step "the other themes are still published", context do
    assert Enum.sort(ids(context.published)) == ["aurora", "zenith"]
    context
  end

  step "{int} valid theme files are written into the themes folder", %{args: [count]} = context do
    context = watch_themes(context)

    for i <- 1..count do
      name = "theme-#{String.pad_leading(Integer.to_string(i), 2, "0")}"
      write_theme(context, "#{name}.json", palette(name, "#7aa2f7"))
    end

    Map.put(context, :written_count, count)
  end

  step "at most {int} themes are published", %{args: [max]} = context do
    assert context.written_count > max
    context = await_themes(context, &(length(&1) >= max))
    assert length(context.published) == max

    # All of them are in the folder; the MC's current set, what it publishes, stays capped.
    assert length(File.ls!(themes_dir(context))) == context.written_count
    assert length(HalC2.EnvironmentThemes.current()) == max
    context
  end

  # --- a default theme set on the server -------------------------------------------

  step "two clients are connected", context do
    follow_default(context, ["first", "second"])
  end

  step "both clients switch to {string}", %{args: [theme]} = context do
    context = context |> await_theme("first", theme) |> await_theme("second", theme)
    assert context.theme_clients["first"].theme == theme
    assert context.theme_clients["second"].theme == theme
    context
  end

  step "a client is offline", context do
    context |> follow_default("default") |> World.disconnect("default")
  end

  step "the client switches to {string}", %{args: [theme]} = context do
    await_theme(context, "default", theme)
  end

  step "the server default is {string} and the client applied it", %{args: [theme]} = context do
    server_default(context, theme)
  end

  step "the server default is {string} and the user switched to {string}",
       %{args: [theme, chosen]} = context do
    context |> server_default(theme) |> choose(chosen)
  end

  step "the server default is {string}", %{args: [theme]} = context do
    server_default(context, theme)
  end

  step "the client keeps {string}", %{args: [theme]} = context do
    assert context.theme_clients["default"].theme == theme
    context
  end

  # `hal-c2 theme ...` is `mix hal_c2.theme ...` on the MC. A theme must be published
  # before it can be set by id, so "nightfall" is published first when it is not yet.
  step ~r/^the server operator runs "hal-c2 theme (?<args>[^"]+)"(?: again)?$/,
       %{args: [args]} = context do
    if args == "set nightfall", do: publish(context, "nightfall")

    # A Given that renamed the file the command names says so here.
    args =
      Enum.reduce(Map.get(context, :renamed, %{}), args, fn {from, to}, args ->
        String.replace(args, from, to)
      end)

    operate(context, String.split(args))
  end

  step "no default is set", context do
    assert HalC2.EnvironmentThemes.show()["defaultTheme"] == nil

    # A settings file that cannot be read names no default either.
    case HalC2.Settings.saved() do
      {:ok, saved} ->
        refute Map.has_key?(saved, "defaultTheme")
        refute Map.has_key?(saved, "defaultThemeSetAt")

      {:error, _} ->
        :ok
    end

    assert context.operator_error || context.operator_output =~ "Environment theme cleared."
    context
  end

  # --- publishing a theme file with the command ------------------------------------

  step "the file {string} holds a valid theme", %{args: [path]} = context do
    context = context |> operator_home() |> watch_themes() |> follow_default(["first", "second"])
    write_file(context, path, JSON.encode!(palette("Nightfall", "#7aa2f7")))
    context
  end

  step "the MC publishes a theme with the id {string}", %{args: [id]} = context do
    assert context.operator_error == nil
    context = await_themes(context, &(id in ids(&1)))
    assert id in ids(context.published)
    context
  end

  step "connected clients switch to {string}", %{args: [theme]} = context do
    context = context |> await_theme("first", theme) |> await_theme("second", theme)
    assert context.theme_clients["first"].theme == theme
    assert context.theme_clients["second"].theme == theme
    context
  end

  # A theme, or in the model scenarios (`models_manifest_steps.exs`) a Codex model.
  step "{string} is the default", %{args: [id]} = context do
    case context do
      %{manifest_codex: true, models: models} ->
        slug = %{"model-b" => "gpt-6-astra"}[id]
        assert for(%{"isDefault" => true, "slug" => slug} <- models, do: slug) == [slug]

      _ ->
        assert context.operator_error == nil
        assert {:ok, %{"defaultTheme" => ^id}} = HalC2.Settings.saved()
    end

    context
  end

  step "the themes {string} and {string} are published", %{args: [one, two]} = context do
    context = watch_themes(context)
    publish(context, one)
    publish(context, two)
    await_themes(context, &(one in ids(&1) and two in ids(&1)))
  end

  step "the command fails saying {string} is not published", %{args: [id]} = context do
    assert context.operator_error =~ ~s("#{id}" was taken as a theme id)
    assert context.operator_error =~ "no theme of that name is published"
    context
  end

  step "it lists {string} and {string}", %{args: [one, two]} = context do
    [_, listed] = Regex.run(~r/Published: ([^.]*)\./, context.operator_error)
    assert Enum.sort(String.split(listed, ", ")) == Enum.sort([one, two])
    context
  end

  step "it says a theme is published by passing a theme file instead of an id", context do
    assert context.operator_error =~ "To publish a theme, pass a theme file"
    assert context.operator_error =~ "instead of an id"
    context
  end

  step "the command fails saying the file does not exist", context do
    assert context.operator_error =~ "themes/missing.json"
    assert context.operator_error =~ "the file does not exist"
    context
  end

  step ~r/^the file "(?<path>[^"]+)" is (?<problem>not valid JSON|without any colors|larger than 32 KB|a named pipe instead of a regular file|named with capital letters|named after a built-in theme)$/,
       %{args: [path, problem]} = context do
    context = context |> operator_home() |> services()
    valid = JSON.encode!(palette("Nightfall", "#7aa2f7"))
    renamed = fn name -> Path.join(Path.dirname(path), name) end

    {written, content, why} =
      case problem do
        "not valid JSON" ->
          {path, ~s({"name": "Nightfall", ), "it is not valid JSON"}

        "without any colors" ->
          {path, JSON.encode!(%{"name" => "Nightfall", "appearance" => "dark"}),
           "it has no colors"}

        "larger than 32 KB" ->
          {path, valid <> String.duplicate(" ", 33 * 1024), "it is larger than 32 KB"}

        "a named pipe instead of a regular file" ->
          {path, :pipe, "it is not a regular file"}

        "named with capital letters" ->
          {renamed.("Nightfall.json"), valid, ~s("Nightfall" cannot be a theme id)}

        "named after a built-in theme" ->
          {renamed.("grove.json"), valid, ~s("grove" is a built-in or reserved theme id)}
      end

    case content do
      :pipe -> {_, 0} = System.cmd("mkfifo", [file_at(context, written)])
      content -> write_file(context, written, content)
    end

    Map.merge(context, %{why: why, renamed: %{path => written}})
  end

  step "the command fails and says why", context do
    assert context.operator_error =~ context.why
    context
  end

  step "nothing is published", context do
    assert Path.wildcard(Path.join(themes_dir(context), "*")) == []
    assert HalC2.EnvironmentThemes.read() == []
    context
  end

  step "{string} is a symbolic link to a valid theme file", %{args: [path]} = context do
    context = context |> operator_home() |> watch_themes()
    write_file(context, "~/elsewhere/real.json", JSON.encode!(palette("Real", "#bb9af7")))
    File.ln_s!(file_at(context, "~/elsewhere/real.json"), file_at(context, path))
    context
  end

  step "the MC publishes {string} with the target's colors", %{args: [id]} = context do
    assert context.operator_error == nil
    context = await_themes(context, &(id in ids(&1)))

    assert %{"accent" => "#bb9af7", "canvas" => "#1a1b26", "colors" => colors} =
             Enum.find(context.published, &(&1["id"] == id))

    assert colors == palette("Real", "#bb9af7")["colors"]
    assert File.lstat!(Path.join(themes_dir(context), "#{id}.json")).type == :regular
    context
  end

  step "the theme {string} is published", %{args: [id]} = context do
    context = watch_themes(context)
    publish(context, id)
    context = await_themes(context, &(id in ids(&1)))
    Map.put(context, :earlier, File.read!(Path.join(themes_dir(context), "#{id}.json")))
  end

  step "the MC's settings cannot be written", context do
    World.put_app_env(:file_rename, fn _tmp, _path -> {:error, :eio} end)
    context
  end

  step ~r/^the server operator runs "hal-c2 theme (?<args>[^"]+)" with new colors$/,
       %{args: [args]} = context do
    context = operator_home(context)
    ["set", path] = args = String.split(args)
    write_file(context, path, JSON.encode!(palette("Nightfall", "#fa0")))
    operate(context, args)
  end

  step "the command fails", context do
    assert context.operator_error =~ "settings.json"
    context
  end

  step "{string} is still published with its earlier colors", %{args: [id]} = context do
    assert File.read!(Path.join(themes_dir(context), "#{id}.json")) == context.earlier
    HalC2.EnvironmentThemes.refresh()

    assert %{"accent" => "#7aa2f7"} =
             Enum.find(HalC2.EnvironmentThemes.current(), &(&1["id"] == id))

    context
  end

  step "the MC's settings file holds a key this version does not know", context do
    File.write!(settings_file(context), JSON.encode!(%{"fromALaterVersion" => %{"on" => true}}))
    services(context)
  end

  step "the settings file still holds that key", context do
    assert context.operator_error == nil

    assert %{"fromALaterVersion" => %{"on" => true}} =
             JSON.decode!(File.read!(settings_file(context)))

    context
  end

  step "it names {string} as the default theme", %{args: [id]} = context do
    assert %{"defaultTheme" => ^id} = JSON.decode!(File.read!(settings_file(context)))
    context
  end

  step "the MC's settings file is not valid JSON", context do
    File.write!(settings_file(context), ~s({"defaultTheme": ))
    services(context)
  end

  step "the command fails saying the settings cannot be read", context do
    assert context.operator_error =~ "Could not read #{settings_file(context)}"
    context
  end

  step "the settings file is left exactly as it was", context do
    assert File.read!(settings_file(context)) == ~s({"defaultTheme": )
    context
  end

  # --- the running MC in the default home ------------------------------------------

  step "no explicit base directory is given and no userdata server is running", context do
    context = operator_home(context)
    home = Application.fetch_env!(:hal_c2, :home)
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
    Application.put_env(:hal_c2, :home, nil)
    assert HalC2.RuntimeRecord.running(nil) == nil
    context
  end

  # A `/` in a plain step name means "either word", so this one is a pattern.
  step ~r/^a dev server is running with a live process in dev\/server-runtime\.json$/, context do
    dirs = profile_dirs(context, :dev)
    File.mkdir_p!(dirs.state)
    File.mkdir_p!(Path.join(dirs.config, "themes"))

    File.write!(
      Path.join(dirs.state, "server-runtime.json"),
      JSON.encode!(%{"pid" => String.to_integer(System.pid()), "origin" => "http://127.0.0.1:1"})
    )

    File.write!(
      Path.join(dirs.config, "themes/nightfall.json"),
      JSON.encode!(palette("Nightfall", "#7aa2f7"))
    )

    context
  end

  step "the theme is applied to the running dev server", context do
    assert context.operator_error == nil

    assert %{"defaultTheme" => "nightfall"} =
             profile_dirs(context, :dev).config
             |> Path.join("settings.json")
             |> File.read!()
             |> JSON.decode!()

    refute File.exists?(Path.join(profile_dirs(context, nil).config, "settings.json"))
    context
  end

  # --- the size of what is published -----------------------------------------------

  step "valid theme files of 30 KB each are written into the themes folder", context do
    context = watch_themes(context)

    for i <- 1..8 do
      name = "theme-0#{i}"
      theme = JSON.encode!(palette(name, "#7aa2f7"))
      padded = theme <> String.duplicate(" ", 30 * 1024 - byte_size(theme))
      File.write!(Path.join(themes_dir(context), "#{name}.json"), padded)
    end

    context
  end

  step "the published themes together stay within 192 KB", context do
    context = await_themes(context, &(length(&1) >= 6))

    total =
      context.published
      |> Enum.map(&File.stat!(Path.join(themes_dir(context), "#{&1["id"]}.json")).size)
      |> Enum.sum()

    assert total <= 192 * 1024
    context
  end

  step "the files that do not fit are not published", context do
    assert length(File.ls!(themes_dir(context))) == 8
    fitting = for i <- 1..6, do: "theme-0#{i}"
    assert ids(context.published) == fitting
    assert ids(HalC2.EnvironmentThemes.current()) == fitting
    context
  end

  step "every client keeps its current theme", context do
    assert context.themes_before != %{}

    Enum.reduce(context.themes_before, context, fn {name, theme}, context ->
      context =
        follow(context, name, &(&1.settings != nil and &1.settings["defaultTheme"] == nil))

      assert context.theme_clients[name].theme == theme
      context
    end)
  end

  step "the default theme and every published theme are listed", context do
    show = HalC2.EnvironmentThemes.show()
    assert show["defaultTheme"] != nil
    assert show["published"] != []
    assert context.operator_output =~ ~s(Environment theme: "#{show["defaultTheme"]}".)
    assert context.operator_output =~ "Published themes: #{Enum.join(show["published"], ", ")}."
    context
  end

  step "{string}, a valid theme saved with a UTF-8 byte-order mark, is written into the themes folder",
       %{args: [file]} = context do
    context = watch_themes(context)
    id = String.replace_suffix(file, ".json", "")
    File.mkdir_p!(themes_dir(context))

    File.write!(
      Path.join(themes_dir(context), file),
      "\uFEFF" <> JSON.encode!(palette(String.capitalize(id), "#7aa2f7"))
    )

    Map.put(context, :bom_theme, id)
  end

  step "{string} publishes the same file", context do
    output = run_theme_task(["set", context.bom_theme])
    assert output =~ ~s(Environment theme set to "#{context.bom_theme}".)
    assert HalC2.EnvironmentThemes.show()["defaultTheme"] == context.bom_theme
    context
  end

  step "no default theme is set", context do
    context = services(context)
    assert :ok = HalC2.EnvironmentThemes.clear_default()
    context
  end

  step "no theme is published", context do
    context = services(context)
    File.mkdir_p!(themes_dir(context))

    for file <- File.ls!(themes_dir(context)),
        String.ends_with?(file, ".json"),
        do: File.rm!(Path.join(themes_dir(context), file))

    context
  end

  step "the output says the environment theme is not set", context do
    assert context.operator_output =~ "Environment theme: not set."
    context
  end

  step "the output says none is published and where to put one", context do
    assert context.operator_output =~
             "Published themes: none (publish into #{themes_dir(context)})."

    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp themes_dir(context), do: Path.join(context.mc.home, "themes")

  # Starts the theme service with a short check interval (restored afterwards)
  # and the settings service, whose watchers the pushes go through.
  defp services(context) do
    unless Map.get(context, :theme_services) do
      previous = Application.get_env(:hal_c2, :theme_check_ms)
      Application.put_env(:hal_c2, :theme_check_ms, 50)

      ExUnit.Callbacks.on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :theme_check_ms, previous),
          else: Application.delete_env(:hal_c2, :theme_check_ms)
      end)

      Mc.ensure(HalC2.Settings)
      Mc.ensure(HalC2.EnvironmentThemes)
    end

    Map.put(context, :theme_services, true)
  end

  defp palette(name, accent),
    do: %{
      "name" => name,
      "appearance" => "dark",
      "canvas" => "#1a1b26",
      "accent" => accent,
      "colors" => %{"background" => "#1a1b26", "foreground" => "#c0caf5", "primary" => accent}
    }

  defp write_theme(context, file, theme) do
    File.mkdir_p!(themes_dir(context))
    File.write!(Path.join(themes_dir(context), file), JSON.encode!(theme))
  end

  defp publish(context, id) do
    unless File.exists?(Path.join(themes_dir(context), "#{id}.json")),
      do: write_theme(context, "#{id}.json", palette(String.capitalize(id), "#7aa2f7"))
  end

  # Writes a file the MC must skip; returns the id it would have had.
  defp write_unusable(context, problem) do
    dir = themes_dir(context)

    case problem do
      "not valid JSON" ->
        File.write!(Path.join(dir, "broken.json"), ~s({"name": "Broken", ))
        "broken"

      "without any colors" ->
        write_theme(context, "plain.json", %{"name" => "Plain", "appearance" => "dark"})
        "plain"

      "larger than 32 KB" ->
        theme = Map.put(palette("Bulky", "#7aa2f7"), "notes", String.duplicate("x", 33 * 1024))
        write_theme(context, "bulky.json", theme)
        "bulky"

      "a symbolic link" ->
        target = Path.join(Mc.tmp_dir(context.mc, "theme"), "linked.json")
        File.write!(target, JSON.encode!(palette("Linked", "#7aa2f7")))
        File.ln_s!(target, Path.join(dir, "linked.json"))
        "linked"

      "named system.json" ->
        write_theme(context, "system.json", palette("System", "#7aa2f7"))
        "system"

      "named after a built-in theme" ->
        write_theme(context, "grove.json", palette("Grove", "#7aa2f7"))
        "grove"

      "named with capital letters" ->
        write_theme(context, "Nightfall.json", palette("Nightfall", "#7aa2f7"))
        "Nightfall"
    end
  end

  defp ids(themes), do: Enum.map(themes, & &1["id"])

  defp themes_frame?(frame), do: frame["t"] == "config.themes"

  defp themes_client(context), do: context.clients["themes"]

  # A socket subscribed to the MC's config, keeping the last published set.
  defp watch_themes(context) do
    context = services(context)

    if context.clients["themes"] do
      context
    else
      client = Mc.sub(Mc.connect(context.mc), 1, config_shape())
      {frame, client} = Mc.await(client, &themes_frame?/1)
      context |> World.put_client("themes", client) |> Map.put(:published, frame["themes"])
    end
  end

  # Waits (the MC checks every 50 ms here) for a published set matching `fun`.
  defp await_themes(context, fun) do
    if fun.(context.published) do
      context
    else
      {frame, client} =
        Mc.await(themes_client(context), &(themes_frame?(&1) and fun.(&1["themes"])))

      context |> World.put_client("themes", client) |> Map.put(:published, frame["themes"])
    end
  end

  defp config_shape, do: %{"type" => "config", "mc" => Atom.to_string(node())}

  defp server_default(context, theme) do
    context = services(context)
    publish(context, theme)
    assert :ok = HalC2.EnvironmentThemes.set_default(theme)
    context |> follow_default("default") |> await_theme("default", theme)
  end

  defp choose(context, theme),
    do: update_in(context, [:theme_clients, "default"], &%{&1 | theme: theme})

  # Connects each of `names` to the MC's config as a client following its default
  # theme. A client starts on its own theme and has applied no default yet. All
  # sockets open before any subscribes, as opening one reads the process mailbox.
  defp follow_default(context, names) when is_list(names) do
    context = services(context)
    context = Enum.reduce(names, context, &World.put_client(&2, &1, Mc.connect(&2.mc)))

    Enum.reduce(names, context, fn name, context ->
      model =
        get_in(context, [Access.key(:theme_clients, %{}), name]) ||
          %{theme: "t3-chat", applied: nil, published: [], settings: nil}

      context
      |> World.put_client(name, Mc.sub(context.clients[name], 1, config_shape()))
      |> put_in([Access.key(:theme_clients, %{}), name], Map.put(model, :synced, false))
      |> Map.put(:on_choose, fn context, choice -> choose(context, choice) end)
      |> Map.put(:after_reconnect, fn context -> follow_default(context, "default") end)
      # Synced once the snapshot and the published themes that follow it are in.
      |> follow(name, & &1.synced)
    end)
  end

  defp follow_default(context, name), do: follow_default(context, [name])

  defp await_theme(context, name, theme), do: follow(context, name, &(&1.theme == theme))

  # Feeds `name`'s config frames to its model until `done?` holds.
  defp follow(context, name, done?) do
    model = context.theme_clients[name]

    if done?.(model) do
      context
    else
      {frame, client} = WsClient.recv(context.clients[name], 2_000)

      context
      |> World.put_client(name, client)
      |> put_in([:theme_clients, name], observe(model, frame))
      |> follow(name, done?)
    end
  end

  defp observe(model, %{"t" => "config", "config" => config}),
    do: apply_default(%{model | settings: config["settings"] || %{}})

  defp observe(model, %{"t" => "config.themes", "themes" => themes}),
    do: apply_default(%{model | published: ids(themes), synced: true})

  defp observe(model, %{"t" => "config.settings", "settings" => settings}),
    do: apply_default(%{model | settings: settings})

  defp observe(model, _frame), do: model

  # A set is applied once: its generation is the theme and when it was set, and a
  # client adopts a generation it has not applied when it knows the theme.
  defp apply_default(%{settings: settings} = model) when is_map(settings) do
    theme = settings["defaultTheme"]
    set_at = settings["defaultThemeSetAt"]

    generation =
      cond do
        not is_binary(theme) or theme == "" -> nil
        is_binary(set_at) and set_at != "" -> "#{theme}@#{set_at}"
        true -> theme
      end

    if generation && generation != model.applied && theme in (@built_in ++ model.published),
      do: %{model | applied: generation, theme: theme},
      else: model
  end

  defp apply_default(model), do: model

  # A scratch home for the operator, so `~` and the XDG directories never name the
  # real ones.
  defp operator_home(%{operator_home: _} = context), do: context

  defp operator_home(context) do
    names = ~w(HOME HAL_C2_HOME HAL_C2_MC_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME
               XDG_CACHE_HOME)

    previous = Map.new(names, &{&1, System.get_env(&1)})

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    home = Mc.tmp_dir(context.mc, "operator")
    Enum.each(names, &System.delete_env/1)
    System.put_env("HOME", home)
    Map.put(context, :operator_home, home)
  end

  defp file_at(context, "~/" <> rest) do
    path = Path.join(context.operator_home, rest)
    File.mkdir_p!(Path.dirname(path))
    path
  end

  defp write_file(context, path, content), do: File.write!(file_at(context, path), content)

  defp settings_file(context), do: Path.join(context.mc.home, "settings.json")

  defp profile_dirs(context, profile),
    do: HalC2.Paths.mc_dirs(profile, %{}, context.operator_home)

  # Runs the command, keeping what it prints and why it failed.
  defp operate(context, args) do
    before = context |> Map.get(:theme_clients, %{}) |> Map.new(fn {k, v} -> {k, v.theme} end)

    {output, error} =
      try do
        {run_theme_task(args), nil}
      rescue
        error in Mix.Error -> {"", Exception.message(error)}
      end

    Map.merge(context, %{operator_output: output, operator_error: error, themes_before: before})
  end

  # Runs the operator's command in this process, capturing what it prints.
  defp run_theme_task(args) do
    home = Application.fetch_env!(:hal_c2, :home)
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    try do
      Mix.Tasks.HalC2.Theme.run(args)
    after
      Mix.shell(shell)
    end

    assert Application.fetch_env!(:hal_c2, :home) == home
    collect_output([])
  end

  defp collect_output(lines) do
    receive do
      {:mix_shell, :info, [line]} -> collect_output([line | lines])
    after
      0 -> lines |> Enum.reverse() |> Enum.join("\n")
    end
  end
end
