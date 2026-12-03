defmodule HalC2Plugins.BrowserImport.Sources do
  @moduledoc """
  Which browsers are installed on this machine and the profiles each holds,
  found under the user's home. A source is
  `%{"id", "name", "profiles" => [%{"directory", "name", "cookieCount"?}],
  "unavailable"?}`: every known browser is listed, one that cannot be
  imported from with the reason (`notInstalled`, `unsupportedPlatform`, and
  the rest the wizard tells apart as it recovers). A profile counts when its
  cookie store is there; a folder a browser left behind without one offers
  nothing. The count is read from a copy of the store without decrypting
  anything, and left out when the store cannot be read.

  `directory` is what an import names back. It is only ever matched against
  what discovery found — a name discovery never listed reads no file — and
  for the Firefox family it is the profile's path under the home, since two
  installs can hold a folder of the same name. A profile `profiles.ini`
  points outside the home (`IsRelative=0`) keeps its absolute path instead,
  and is used as is wherever `directory` is turned back into a path.
  """

  alias HalC2Plugins.BrowserImport.Sqlite

  # A Chromium-family browser: its user-data folders per system, paths under
  # the home. On Windows their cookies are app-bound encrypted, which this
  # plugin does not work around; Helium keeps the standard encryption (a
  # Chromium read either way), and Arc has no Linux build.
  @chromium [
    {"chrome", "Chrome",
     %{
       linux: [".config/google-chrome"],
       macos: ["Library/Application Support/Google/Chrome"],
       windows: ["AppData/Local/Google/Chrome/User Data"]
     }},
    {"edge", "Edge",
     %{
       linux: [".config/microsoft-edge"],
       macos: ["Library/Application Support/Microsoft Edge"],
       windows: ["AppData/Local/Microsoft/Edge/User Data"]
     }},
    {"brave", "Brave",
     %{
       linux: [".config/BraveSoftware/Brave-Browser"],
       macos: ["Library/Application Support/BraveSoftware/Brave-Browser"],
       windows: ["AppData/Local/BraveSoftware/Brave-Browser/User Data"]
     }},
    {"vivaldi", "Vivaldi",
     %{
       linux: [".config/vivaldi"],
       macos: ["Library/Application Support/Vivaldi"],
       windows: ["AppData/Local/Vivaldi/User Data"]
     }},
    {"opera", "Opera",
     %{
       linux: [".config/opera"],
       macos: ["Library/Application Support/com.operasoftware.Opera"],
       windows: ["AppData/Roaming/Opera Software/Opera Stable"]
     }},
    {"arc", "Arc",
     %{
       linux: [],
       macos: ["Library/Application Support/Arc/User Data"],
       windows: [
         "AppData/Local/Packages/TheBrowserCompany.Arc_ttt1ap7aakyb4/LocalCache/Local/Arc/User Data"
       ]
     }},
    {"helium", "Helium",
     %{
       linux: [".config/helium"],
       macos: ["Library/Application Support/Helium"],
       windows: ["AppData/Local/Helium/User Data"]
     }}
  ]

  # The Firefox family: the folders holding `profiles.ini`, under the home.
  @firefox [
    {"firefox", "Firefox",
     %{
       linux: [".mozilla/firefox", "snap/firefox/common/.mozilla/firefox"],
       macos: ["Library/Application Support/Firefox"],
       windows: ["AppData/Roaming/Mozilla/Firefox"]
     }},
    # Zen keeps Firefox-style profiles, in ~/.config/zen or the older ~/.zen.
    {"zen", "Zen Browser",
     %{
       linux: [".config/zen", ".zen"],
       macos: ["Library/Application Support/zen"],
       windows: ["AppData/Roaming/Zen"]
     }}
  ]

  @doc "The system this machine runs, as the tables name it."
  def os do
    case :os.type() do
      {:unix, :darwin} -> :macos
      {:win32, _} -> :windows
      _ -> :linux
    end
  end

  @doc "Every known browser on the machine whose home is `home`, found or not."
  def sources(home, os) do
    chromium = for {id, name, roots} <- @chromium, do: chromium(home, os, id, name, roots)
    firefox = for {id, name, roots} <- @firefox, do: firefox(home, os, id, name, roots)
    chromium ++ firefox ++ [safari(home, os)]
  end

  @doc """
  The profile `directory` of source `id` as discovery found it, with where its
  cookie store is: `{:ok, %{family: :chromium | :firefox | :safari, store:
  path}}`, `{:error, :unknown_source}` when no such browser can be imported
  from here, and `{:error, :unknown_profile}` when it holds no such profile.
  """
  def resolve(home, os, id, directory) do
    case Enum.find(sources(home, os), &(&1["id"] == id)) do
      nil ->
        {:error, :unknown_source}

      %{"unavailable" => _} ->
        {:error, :unknown_source}

      source ->
        case Enum.find(source["profiles"], &(&1["directory"] == directory)) do
          nil -> {:error, :unknown_profile}
          profile -> {:ok, %{family: family(id), store: store(home, os, id, profile)}}
        end
    end
  end

  defp family(id) do
    cond do
      Enum.any?(@chromium, &(elem(&1, 0) == id)) -> :chromium
      Enum.any?(@firefox, &(elem(&1, 0) == id)) -> :firefox
      true -> :safari
    end
  end

  defp store(home, _os, "safari", _profile), do: safari_store(home)

  defp store(home, os, id, profile) do
    case family(id) do
      :chromium ->
        {_id, _name, roots} = Enum.find(@chromium, &(elem(&1, 0) == id))
        root = root(home, roots[os])
        cookies = Path.join([root, profile["directory"], "Cookies"])

        if File.exists?(cookies),
          do: cookies,
          else: Path.join([root, profile["directory"], "Network/Cookies"])

      :firefox ->
        Path.join(profile_path(home, profile["directory"]), "cookies.sqlite")
    end
  end

  # A Firefox-family profile's folder: `directory` is under the home, except
  # one `profiles.ini` points outside it, whose absolute path is used as is.
  # `Path.join([home, absolute, ...])` would re-root the absolute path under
  # the home instead.
  defp profile_path(home, directory) do
    if Path.type(directory) == :absolute, do: directory, else: Path.join(home, directory)
  end

  # --- Chromium ----------------------------------------------------------------

  defp chromium(home, os, id, name, roots) do
    profiles =
      case root(home, roots[os]) do
        nil -> []
        root -> chromium_profiles(root)
      end

    unavailable =
      cond do
        os == :windows and id != "helium" -> "unsupportedPlatform"
        os == :linux and roots[os] == [] -> "unsupportedPlatform"
        profiles == [] -> "notInstalled"
        true -> nil
      end

    source(id, name, profiles, unavailable)
  end

  defp chromium_profiles(root) do
    names = local_state_names(root)

    candidates =
      if names == %{} do
        case File.ls(root) do
          {:ok, entries} ->
            for entry <- entries,
                entry == "Default" or String.starts_with?(entry, "Profile "),
                do: {entry, entry}

          _ ->
            []
        end
      else
        names
      end

    for {directory, name} <- candidates,
        store =
          Enum.find(
            ["Cookies", "Network/Cookies"],
            &File.exists?(Path.join([root, directory, &1]))
          ),
        store != nil do
      profile(directory, name, count(Path.join([root, directory, store]), "cookies"))
    end
  end

  # The names `Local State` gives the profile folders; nothing when it is
  # missing or unreadable, and the folders are scanned instead.
  defp local_state_names(root) do
    with {:ok, bytes} <- File.read(Path.join(root, "Local State")),
         {:ok, %{"profile" => %{"info_cache" => cache}}} <- JSON.decode(bytes) do
      Map.new(cache, fn {directory, info} -> {directory, info["name"] || directory} end)
    else
      _ -> %{}
    end
  end

  # --- Firefox -----------------------------------------------------------------

  defp firefox(home, os, id, name, roots) do
    # The same profile reached through two roots (Zen's two Linux folders, one
    # often a link to the other) is offered once: by the folder it is, where
    # the filesystem can say, else by its path.
    profiles =
      (roots[os] || [])
      |> Enum.flat_map(&firefox_profiles(home, &1))
      |> Enum.uniq_by(fn profile ->
        case File.stat(profile_path(home, profile["directory"])) do
          {:ok, stat} -> {stat.major_device, stat.minor_device, stat.inode}
          _ -> profile["directory"]
        end
      end)

    source(id, name, profiles, if(profiles == [], do: "notInstalled"))
  end

  defp firefox_profiles(home, root) do
    dir = Path.join(home, root)

    case File.read(Path.join(dir, "profiles.ini")) do
      {:ok, ini} ->
        for %{"Name" => name, "Path" => path} = entry <- parse_ini(ini),
            full = if(entry["IsRelative"] == "0", do: path, else: Path.join(dir, path)),
            File.exists?(Path.join(full, "cookies.sqlite")) do
          profile(
            # Under the home the path home-relative, outside it the absolute
            # path as is; `profile_path/2` reads both back the same way.
            if(String.starts_with?(full, home <> "/"),
              do: Path.relative_to(full, home),
              else: full
            ),
            name,
            count(Path.join(full, "cookies.sqlite"), "moz_cookies")
          )
        end

      _ ->
        []
    end
  end

  # The `Profile*` sections of a `profiles.ini`, each a map of its keys.
  defp parse_ini(text) do
    {current, sections} =
      Enum.reduce(String.split(text, "\n"), {nil, []}, fn line, {current, sections} ->
        line = String.trim(line)

        cond do
          String.starts_with?(line, "[") ->
            {%{}, sections ++ List.wrap(current)}

          current != nil and String.contains?(line, "=") ->
            [key, value] = String.split(line, "=", parts: 2)
            {Map.put(current, String.trim(key), String.trim(value)), sections}

          true ->
            {current, sections}
        end
      end)

    Enum.reject(sections ++ List.wrap(current), &(not Map.has_key?(&1, "Path")))
  end

  # --- Safari ------------------------------------------------------------------

  defp safari(home, os) do
    store = safari_store(home)

    cond do
      os != :macos -> source("safari", "Safari", [], "unsupportedPlatform")
      store == nil -> source("safari", "Safari", [], "notInstalled")
      true -> source("safari", "Safari", [profile("Default", "Default", nil)], nil)
    end
  end

  defp safari_store(home) do
    Enum.find(
      [
        "Library/Cookies/Cookies.binarycookies",
        "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"
      ],
      &File.exists?(Path.join(home, &1))
    )
    |> case do
      nil -> nil
      relative -> Path.join(home, relative)
    end
  end

  # --- shared ------------------------------------------------------------------

  defp root(home, relatives) do
    Enum.find_value(relatives || [], fn relative ->
      path = Path.join(home, relative)
      if File.dir?(path), do: path
    end)
  end

  defp source(id, name, profiles, unavailable) do
    %{"id" => id, "name" => name, "profiles" => profiles}
    |> then(&if(unavailable, do: Map.put(&1, "unavailable", unavailable), else: &1))
  end

  defp profile(directory, name, count) do
    %{"directory" => directory, "name" => name}
    |> then(&if(count == nil, do: &1, else: Map.put(&1, "cookieCount", count)))
  end

  defp count(path, table) do
    case Sqlite.query(path, "SELECT count(*) FROM #{table}") do
      {:ok, [[count]]} when is_integer(count) -> count
      _ -> nil
    end
  end
end
