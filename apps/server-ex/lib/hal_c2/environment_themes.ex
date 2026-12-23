defmodule HalC2.EnvironmentThemes do
  @moduledoc """
  Palettes this machine publishes for clients to follow: a desktop that retints its apps writes
  `<home>/themes/<id>.json`, and every client watching this MC's config gets
  the whole set when it changes (`{:hal_c2_themes, mc, themes}` through
  `HalC2.Settings` watchers). The filename is the theme's id.

  Theming is cosmetic, so a file that is missing, too big, a symlink, malformed or
  colorless is skipped, never an error. The directory is checked every couple of
  seconds; a check reads only file sizes and times unless something changed.

  `publish/2` puts a file there, and judges it with the code that reads the folder,
  so what the command accepts is what the MC publishes.
  """

  use GenServer

  @max_files 32
  @max_file_bytes 32 * 1024
  @max_total_bytes 192 * 1024
  @id ~r/^(?!(?:system|light|dark)$)[a-z0-9](?:[a-z0-9-]{0,47})$/
  @reserved ~w(system light dark t3-chat grove ocean ember iris t3-chat-dark hal-c2-grove hal-c2-ocean
               hal-c2-ember hal-c2-iris hal-c2)
  @color ~r/^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/
  @role ~r/^[a-zA-Z][a-zA-Z0-9]{0,63}$/

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The published set right now."
  def current do
    GenServer.call(__MODULE__, :current)
  catch
    :exit, {:noproc, _} -> []
  end

  @doc """
  Reads the folder now and answers the set published, for `HalC2.Settings`, which tells
  the watchers. `:error` when the themes cannot be asked, or not within `timeout`; the
  watchers then hear of a change once it has been read (`check/1`).
  """
  def refresh(timeout \\ 5_000) do
    {:ok, GenServer.call(__MODULE__, :refresh, timeout)}
  catch
    :exit, _ -> :error
  end

  @impl true
  def init(nil) do
    File.mkdir_p(dir())
    schedule()
    {:ok, %{stamp: stamp(), themes: read()}}
  end

  @impl true
  def handle_call(:current, _from, state), do: {:reply, state.themes, state}

  def handle_call(:refresh, _from, state) do
    next = check(state)
    {:reply, next.themes, next}
  end

  @impl true
  def handle_info(:check, state) do
    schedule()
    {:noreply, check(state)}
  end

  # Every change found is announced, also one a `refresh/1` asked for: its caller may
  # have stopped waiting, and the next check would find nothing new.
  defp check(state) do
    stamp = stamp()

    if stamp == state.stamp do
      state
    else
      themes = read()
      if themes != state.themes, do: HalC2.Settings.notify_themes()
      %{state | stamp: stamp, themes: themes}
    end
  end

  defp schedule do
    case Application.get_env(:hal_c2, :theme_check_ms, 2_000) do
      nil -> :ok
      ms -> Process.send_after(self(), :check, ms)
    end
  end

  defp dir, do: Path.join(HalC2.Paths.config_dir(), "themes")

  # What a change would show in: names, sizes, modification times and, for a file
  # replaced within the same second by one of the same size, the inode.
  defp stamp do
    case File.ls(dir()) do
      {:ok, names} ->
        for name <- Enum.sort(names), String.ends_with?(name, ".json") do
          case File.lstat(Path.join(dir(), name), time: :posix) do
            {:ok, stat} -> {name, stat.size, stat.mtime, stat.type, stat.inode}
            _ -> {name, nil}
          end
        end

      _ ->
        []
    end
  end

  @doc false
  def read, do: files() |> select() |> Enum.map(&elem(&1, 1))

  # The theme files in the folder, `{name, id, source}` in the order they are read.
  defp files do
    case File.ls(dir()) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            String.ends_with?(name, ".json"),
            id = String.replace_suffix(name, ".json", ""),
            id?(id),
            do: {name, id, {:file, Path.join(dir(), name)}}

      _ ->
        []
    end
  end

  # The files published, `{id, theme}` in order: the first `@max_files`, leaving out
  # each that cannot be a theme or would take the total past `@max_total_bytes`.
  # Files examined, not themes accepted, are capped, so a directory of bad files is
  # not read in full on every change.
  defp select(files) do
    files
    |> Enum.take(@max_files)
    |> Enum.reduce({[], 0}, fn {_name, id, source}, {themes, total} ->
      with {:ok, raw} <- contents(source),
           true <- total + byte_size(raw) <= @max_total_bytes,
           {:ok, theme} <- parse(id, raw) do
        {[{id, theme} | themes], total + byte_size(raw)}
      else
        _ -> {themes, total}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp id?(id), do: Regex.match?(@id, id) and id not in @reserved

  defp contents({:raw, raw}), do: {:ok, raw}

  # A link found in the folder is not followed.
  defp contents({:file, path}), do: bounded_read(path, File.lstat(path))

  # Only what `stat` shows as a regular file of a theme's size is opened, so a pipe or a
  # device lying there does not block the reader, and one that grew since is read no
  # further than the cap. A file swapped for another kind between the two is not caught.
  # The path is in the themes folder, or the file the operator named.
  # sobelow_skip ["Traversal.FileModule"]
  defp bounded_read(path, stat) do
    case stat do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_file_bytes ->
        case File.open(path, [:read, :binary], &IO.binread(&1, @max_file_bytes + 1)) do
          {:ok, :eof} -> {:ok, ""}
          {:ok, raw} when is_binary(raw) and byte_size(raw) <= @max_file_bytes -> {:ok, raw}
          {:ok, raw} when is_binary(raw) -> {:error, :too_big}
          {:ok, {:error, reason}} -> {:error, reason}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %File.Stat{type: :regular}} ->
        {:error, :too_big}

      {:ok, _} ->
        {:error, :not_regular}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # What the MC publishes for a file's bytes under `id`, or why it publishes nothing.
  defp parse(id, raw) do
    # A file saved as "UTF-8 with BOM" (Windows editors) is the same JSON.
    case JSON.decode(String.trim_leading(raw, "\uFEFF")) do
      {:ok, %{} = file} -> theme(id, file)
      {:ok, _} -> {:error, :not_an_object}
      {:error, _} -> {:error, :not_json}
    end
  end

  # The file's own `id` is ignored: the filename is the identity.
  defp theme(id, file) do
    name = file["name"]
    colors = file["colors"]

    cond do
      file["version"] not in [nil, 1] ->
        {:error, :version}

      not (is_binary(name) and String.trim(name) != "" and String.length(name) <= 48) ->
        {:error, :name}

      file["appearance"] not in ["light", "dark"] ->
        {:error, :appearance}

      not Enum.all?([file["canvas"], file["accent"]], &(&1 == nil or color?(&1))) ->
        {:error, :hex}

      not palette?(colors) ->
        {:error, :colors}

      not variants?(file["variants"]) ->
        {:error, :variants}

      not ((file["canvas"] != nil and file["accent"] != nil) or (is_map(colors) and colors != %{})) ->
        {:error, :colorless}

      true ->
        {:ok,
         file
         |> Map.take(~w(version name appearance canvas accent colors variants))
         |> Map.put("id", id)}
    end
  end

  defp color?(value), do: is_binary(value) and Regex.match?(@color, value)

  defp palette?(nil), do: true

  defp palette?(%{} = colors) do
    Enum.all?(colors, fn {role, value} ->
      Regex.match?(@role, role) and is_binary(value) and String.trim(value) != "" and
        String.length(value) <= 64
    end)
  end

  defp palette?(_), do: false

  defp variants?(nil), do: true

  defp variants?(%{} = variants),
    do: palette?(variants["light"]) and palette?(variants["dark"])

  defp variants?(_), do: false

  # --- the environment's theme (`mix hal_c2.theme`) -----------------------------------

  @built_in ~w(t3-chat grove ocean ember iris)

  @doc """
  Writes the theme file at `source` into the themes folder as `id` (the file's own
  name without one) and sets it as the default: `{:ok, id}`, or `{:error, why}` with
  the folder as it was. A link at `source` is followed; one in the folder is replaced.

  One command at a time does this for a home, from the first look at the folder to the
  last write, so none takes the room another counted on or puts back an older file over
  another's. It waits about two seconds for its turn.

  The theme is written before the settings. A command killed between the two
  leaves the theme published and the default unchanged.
  """
  # The target is `<themes>/<id>.json`, `id` having passed the id rule.
  # sobelow_skip ["Traversal.FileModule"]
  def publish(source, id \\ nil) do
    id = id || Path.basename(source, ".json")

    with :ok <- check_source(source),
         :ok <- check_id(id),
         {:ok, raw} <- read_source(source),
         :ok <- check_theme(source, id, raw) do
      lock = Path.join(HalC2.Paths.data_dir(), "themes.lock")

      case HalC2.HomeLock.with_lock(lock, fn -> install(id, raw) end) do
        {:error, :held} -> {:error, "Another command is publishing a theme. Run this again."}
        result -> result
      end
    end
  end

  defp install(id, raw) do
    target = Path.join(dir(), "#{id}.json")

    with :ok <- check_room(id, raw),
         :ok <- check_settings(),
         {:ok, earlier} <- earlier(target),
         :ok <- write(target, raw) do
      case set_default(id) do
        :ok ->
          {:ok, id}

        {:error, why} ->
          case restore(target, earlier) do
            :ok -> {:error, why}
            _ -> {:error, "#{why} #{target} could not be put back as it was."}
          end
      end
    end
  end

  defp check_source(source) do
    if File.exists?(source),
      do: :ok,
      else: {:error, "#{source} was taken as a theme file: the file does not exist."}
  end

  defp check_id(id) do
    cond do
      id?(id) ->
        :ok

      id in @reserved ->
        {:error, ~s("#{id}" is a built-in or reserved theme id. Choose another with --id.)}

      true ->
        {:error,
         ~s("#{id}" cannot be a theme id: use up to 48 lowercase letters, digits and ) <>
           "hyphens, starting with a letter or digit. Choose one with --id."}
    end
  end

  defp read_source(source) do
    case bounded_read(source, File.stat(source)) do
      {:ok, raw} -> {:ok, raw}
      {:error, :too_big} -> refused(source, "it is larger than 32 KB")
      {:error, :not_regular} -> refused(source, "it is not a regular file")
      {:error, reason} -> refused(source, "it cannot be read (#{:file.format_error(reason)})")
    end
  end

  defp check_theme(source, id, raw) do
    case parse(id, raw) do
      {:ok, _} -> :ok
      {:error, reason} -> refused(source, why(reason))
    end
  end

  defp why(:not_json), do: "it is not valid JSON"
  defp why(:not_an_object), do: "it is not a JSON object"
  defp why(:version), do: ~s(its "version" is not 1)
  defp why(:name), do: ~s(it needs a "name" of 1 to 48 characters)
  defp why(:appearance), do: ~s(its "appearance" must be "light" or "dark")
  defp why(:hex), do: ~s("canvas" and "accent" must be hex colors such as "#1a1b26")
  defp why(:colors), do: ~s(its "colors" must map color names to color values)
  defp why(:variants), do: ~s(its "variants" hold colors that are not valid)
  defp why(:colorless), do: ~s(it has no colors: give "canvas" and "accent", or "colors")

  defp refused(source, why), do: {:error, "#{source} is not a theme the MC publishes: #{why}."}

  # The new file has to be published, and push no published theme out.
  defp check_room(id, raw) do
    name = "#{id}.json"
    now = files()

    with_new =
      [{name, id, {:raw, raw}} | List.keydelete(now, name, 0)] |> Enum.sort_by(&elem(&1, 0))

    before = for {id, _} <- select(now), do: id
    published = for {id, _} <- select(with_new), do: id

    cond do
      id in published and before -- published == [] ->
        :ok

      length(with_new) > @max_files ->
        {:error,
         ~s(No room for "#{id}": the MC reads #{@max_files} theme files and #{dir()} is full. Remove one first.)}

      true ->
        {:error,
         ~s(No room for "#{id}": the published themes would pass #{div(@max_total_bytes, 1024)} KB. Remove one from #{dir()} first.)}
    end
  end

  # Settings that cannot be read stop the command before anything is written.
  defp check_settings do
    case HalC2.Settings.saved() do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error,
         "The settings cannot be read (#{inspect(reason)}). Fix or remove " <>
           "#{Path.join(HalC2.Paths.config_dir(), "settings.json")}, then run this again."}
    end
  end

  # What is at `target` now, to put back if the default cannot be set. A file larger
  # than a theme is not one the MC published, so it is left for the operator to remove.
  # sobelow_skip ["Traversal.FileModule"]
  defp earlier(target) do
    case File.lstat(target) do
      {:error, :enoent} ->
        {:ok, :none}

      {:ok, %File.Stat{type: :symlink}} ->
        with {:ok, to} <- File.read_link(target), do: {:ok, {:link, to}}

      {:ok, %File.Stat{type: :regular, mode: mode} = stat} ->
        case bounded_read(target, {:ok, stat}) do
          {:ok, content} ->
            {:ok, {:file, content, Bitwise.band(mode, 0o777)}}

          {:error, :too_big} ->
            {:error,
             "#{target} is larger than 32 KB, so it is no theme. Remove it, then run this again."}

          {:error, reason} ->
            unwritable(target, reason)
        end

      {:ok, _} ->
        {:error, "#{target} is not a file. Remove it, then run this again."}

      {:error, reason} ->
        unwritable(target, reason)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write(target, raw) do
    with :ok <- File.mkdir_p(dir()),
         :ok <- HalC2.Paths.write_replace(target, raw, 0o644) do
      :ok
    else
      {:error, reason} -> unwritable(target, reason)
    end
  end

  defp unwritable(target, reason),
    do: {:error, "Could not write #{target} (#{:file.format_error(reason)})."}

  # sobelow_skip ["Traversal.FileModule"]
  defp restore(target, :none), do: File.rm(target)

  # sobelow_skip ["Traversal.FileModule"]
  defp restore(target, {:link, to}) do
    with :ok <- File.rm(target), do: File.ln_s(to, target)
  end

  defp restore(target, {:file, content, mode}),
    do: HalC2.Paths.write_replace(target, content, mode)

  @doc """
  Sets the theme connected clients switch to: `defaultTheme`, with
  `defaultThemeSetAt` so setting the same theme again still acts. Clients apply
  each set once, so a theme the user picks afterwards sticks until the next set.
  The id is a built-in theme or one this machine publishes.
  """
  def set_default(id) do
    id = String.trim(id)
    published = Enum.map(read(), & &1["id"]) |> Enum.sort()

    cond do
      id == "" ->
        {:error, "Provide a theme id, or run `mix hal_c2.theme clear` to remove the theme."}

      id not in @built_in and id not in published ->
        listed = if published == [], do: "none", else: Enum.join(published, ", ")

        {:error,
         ~s("#{id}" was taken as a theme id, and no theme of that name is published. ) <>
           "Published: #{listed}. Built in: #{Enum.join(@built_in, ", ")}. " <>
           "To publish a theme, pass a theme file (a path such as ./#{id}.json) instead of an id."}

      true ->
        set_at = DateTime.to_iso8601(DateTime.utc_now())

        HalC2.Settings.update(
          &Map.merge(&1, %{"defaultTheme" => id, "defaultThemeSetAt" => set_at})
        )
        |> saved()
    end
  end

  @doc "Removes the environment's theme; clients keep the theme they have."
  def clear_default,
    do: HalC2.Settings.update(&Map.drop(&1, ~w(defaultTheme defaultThemeSetAt))) |> saved()

  @doc "The environment's theme (or nil) and the ids this machine publishes."
  def show do
    settings =
      if Process.whereis(HalC2.Settings) do
        HalC2.Settings.settings()
      else
        case HalC2.Settings.saved() do
          {:ok, settings} -> settings
          _ -> %{}
        end
      end

    default = settings["defaultTheme"]

    %{
      "defaultTheme" => if(is_binary(default) and default != "", do: default),
      "published" => read() |> Enum.map(& &1["id"]) |> Enum.sort(),
      "themesDirectory" => dir()
    }
  end

  defp saved({:error, _} = error), do: error
  defp saved(_), do: :ok
end
