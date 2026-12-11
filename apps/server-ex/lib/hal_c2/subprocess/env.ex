defmodule HalC2.Subprocess.Env do
  @moduledoc """
  Scrubs HAL-C2's own runtime, OTP release, BEAM, and AppImage environment
  from child processes while preserving the user's toolchain and any variables
  the caller passes explicitly.

  When HAL-C2 runs as an OTP release (or under `mix`), the BEAM boot scripts
  export `RELEASE_*`, `ROOTDIR`, `BINDIR`, `EMU`, `PROGNAME`, and
  `ELIXIR_ERL_OPTIONS`, and `erlexec` prepends `erts-*/bin` and the release's
  `bin` to `PATH`. Leaving those in a child's environment causes `mix`, `iex`,
  `elixir`, `erl`, and `mix release` in user repositories to pick up HAL-C2's
  bundled ERTS and release settings instead of the project's toolchain.
  """

  import Bitwise

  # Exact variables exported by the BEAM / OTP release boot (`erl`, `rel/env.sh.eex`).
  @scrubbed_names ~w(ROOTDIR BINDIR EMU PROGNAME ELIXIR_ERL_OPTIONS)

  # Prefixes owned by HAL-C2 or the OTP release / Erlang runtime.
  @scrubbed_prefixes ~w(HAL_C2_ RELEASE_ ERL_)

  # AppImage markers and search paths that point into the temporary AppImage mount.
  @appimage_names ~w(APPIMAGE APPDIR ARGV0 OWD)
  @appimage_search_paths ~w(PATH LD_LIBRARY_PATH XDG_DATA_DIRS GSETTINGS_SCHEMA_DIR)

  # Standard system bin directories that must never be stripped from PATH even if
  # a host sets ROOTDIR or BINDIR to an unusual prefix.
  @system_bins ~w(/bin /sbin /usr/bin /usr/sbin /usr/local/bin /usr/local/sbin)

  @type env_entry :: {String.t() | charlist(), String.t() | charlist() | nil | false}

  @doc """
  Returns `base_env` with HAL-C2's MC, BEAM, OTP release, and AppImage variables
  removed and `PATH` (plus AppImage search paths) cleaned of HAL-C2's release
  and ERTS entries.

  Options:
    * `:exclude` - additional exact variable names (matched case-insensitively)
    * `:exclude_prefixes` - additional prefixes (matched case-insensitively)
    * `:windows` - override host OS path conventions (for tests)
  """
  @spec clean_map(%{optional(String.t()) => String.t()}, keyword()) ::
          %{optional(String.t()) => String.t()}
  def clean_map(base_env \\ System.get_env(), opts \\ []) when is_map(base_env) do
    windows? = Keyword.get(opts, :windows, host_windows?())
    extra_names = opts |> Keyword.get(:exclude, []) |> Enum.map(&String.upcase/1)
    extra_prefixes = opts |> Keyword.get(:exclude_prefixes, []) |> Enum.map(&String.upcase/1)
    excluded_names = MapSet.new(@scrubbed_names ++ extra_names)
    excluded_prefixes = @scrubbed_prefixes ++ extra_prefixes

    base_env
    |> drop_excluded(excluded_names, excluded_prefixes)
    |> drop_appimage(base_env, windows?)
    |> clean_path_in_map(base_env, windows?)
  end

  @doc """
  Returns `clean_map/2` merged with `caller_env` as a list of `{name, value}`
  pairs, suitable for `:exec.run/2` with `{:env, [:clear | env]}`.

  Caller entries win over scrubbing; a caller value of `nil` or `false` removes
  the variable.
  """
  @spec clean_list(Enumerable.t(), %{optional(String.t()) => String.t()}, keyword()) ::
          [{String.t(), String.t()}]
  def clean_list(caller_env \\ [], base_env \\ System.get_env(), opts \\ []) do
    cleaned = clean_map(base_env, opts)

    caller_env
    |> Enum.reduce(cleaned, fn {key, value}, acc ->
      name = to_string(key)

      if value in [nil, false] do
        Map.delete(acc, name)
      else
        Map.put(acc, name, to_string(value))
      end
    end)
    |> Enum.to_list()
  end

  @doc """
  Returns `path` with HAL-C2's OTP release (`$RELEASE_ROOT/bin`,
  `$RELEASE_ROOT/erts-*/bin`), BEAM ERTS (`$BINDIR`), and AppImage (`$APPDIR`)
  entries removed, preserving the original spelling and order of every other
  entry.
  """
  @spec clean_path(String.t() | nil, %{optional(String.t()) => String.t()}, keyword()) ::
          String.t()
  def clean_path(path \\ System.get_env("PATH"), base_env \\ System.get_env(), opts \\ [])

  def clean_path(nil, _base_env, _opts), do: ""
  def clean_path("", _base_env, _opts), do: ""

  def clean_path(path, base_env, opts) when is_binary(path) and is_map(base_env) do
    windows? = Keyword.get(opts, :windows, host_windows?())
    sep = if windows?, do: ";", else: ":"
    spec = strip_spec(base_env, windows?)

    path
    |> String.split(sep, trim: true)
    |> Enum.reject(&strip_path_entry?(&1, spec, windows?))
    |> Enum.join(sep)
  end

  @doc """
  Returns an `env:` list for `Exile` (`Exile.Process.start_link/2`,
  `Exile.stream/2`) that overlays `caller_env` onto the MC's environment while
  unsetting scrubbed variables and replacing modified search paths (`PATH`, etc.).

  Exile passes `env` to OTP `Port.open/2` after converting values to charlists,
  and `open_port` unsets any variable whose value is the empty string `""`.
  """
  @spec for_exile(Enumerable.t(), %{optional(String.t()) => String.t()}) ::
          [{String.t(), String.t()}]
  def for_exile(caller_env \\ [], base_env \\ System.get_env()) do
    caller =
      Enum.map(caller_env, fn
        {key, value} when value in [nil, false] -> {to_string(key), ""}
        {key, value} -> {to_string(key), to_string(value)}
      end)

    caller ++ diff_entries(caller, base_env, "")
  end

  @doc """
  Returns an `env:` list for OTP `Port.open/2` (`{charlist, charlist | false}`)
  that overlays `caller_env` onto the MC's environment while explicitly unsetting
  scrubbed variables with `false` and updating modified search paths.
  """
  @spec for_port(Enumerable.t(), %{optional(String.t()) => String.t()}) ::
          [{charlist(), charlist() | false}]
  def for_port(caller_env \\ [], base_env \\ System.get_env()) do
    caller =
      Enum.map(caller_env, fn
        {key, value} when value in [nil, false] -> {to_string(key), false}
        {key, value} -> {to_string(key), to_string(value)}
      end)

    (caller ++ diff_entries(caller, base_env, false))
    |> Enum.map(fn
      {key, false} -> {String.to_charlist(key), false}
      {key, value} -> {String.to_charlist(key), String.to_charlist(value)}
    end)
  end

  @doc """
  Returns an `env:` list for `System.cmd/3` (`{String.t(), String.t() | nil}`)
  that overlays `caller_env` onto the MC's environment while unsetting scrubbed
  variables with `nil` and updating modified search paths.
  """
  @spec for_system_cmd(Enumerable.t(), %{optional(String.t()) => String.t()}) ::
          [{String.t(), String.t() | nil}]
  def for_system_cmd(caller_env \\ [], base_env \\ System.get_env()) do
    caller =
      Enum.map(caller_env, fn
        {key, value} when value in [nil, false] -> {to_string(key), nil}
        {key, value} -> {to_string(key), to_string(value)}
      end)

    caller ++ diff_entries(caller, base_env, nil)
  end

  @doc """
  Finds `program` on `path` (defaulting to `clean_path/0`) rather than the MC's
  own `PATH`, so bare command names do not resolve into HAL-C2's bundled ERTS or
  release `bin`.
  """
  @spec find_executable(String.t(), String.t()) :: String.t() | nil
  def find_executable(program, path \\ clean_path())

  def find_executable("", _path), do: nil

  def find_executable(program, path) when is_binary(program) do
    if String.contains?(program, ["/", "\\"]) do
      System.find_executable(program)
    else
      windows? = host_windows?()
      sep = if windows?, do: ";", else: ":"
      candidates = candidate_names(program, windows?)

      path
      |> to_string()
      |> String.split(sep, trim: true)
      |> Enum.find_value(fn dir ->
        Enum.find_value(candidates, fn name ->
          full = Path.join(dir, name)
          if executable_file?(full, windows?), do: full
        end)
      end)
    end
  end

  # --- internals ------------------------------------------------------------------

  defp diff_entries(caller, base_env, unset_value) do
    given = MapSet.new(caller, fn {name, _} -> String.upcase(name) end)
    cleaned = clean_map(base_env)

    Enum.flat_map(base_env, fn {key, orig} ->
      if MapSet.member?(given, String.upcase(key)) do
        []
      else
        case Map.fetch(cleaned, key) do
          :error -> [{key, unset_value}]
          {:ok, ^orig} -> []
          {:ok, updated} -> [{key, updated}]
        end
      end
    end)
  end

  defp drop_excluded(env, excluded_names, excluded_prefixes) do
    for {key, value} <- env,
        upper = String.upcase(key),
        not MapSet.member?(excluded_names, upper),
        not String.starts_with?(upper, excluded_prefixes),
        into: %{} do
      {key, value}
    end
  end

  defp drop_appimage(env, base_env, windows?) do
    if appimage?(base_env) do
      mount = base_env |> lookup_ci("APPDIR") |> normalize_dir(windows?)
      env = drop_ci(env, @appimage_names)

      if mount == "" do
        env
      else
        Enum.reduce(@appimage_search_paths, env, &drop_mount(&2, &1, mount, windows?))
      end
    else
      env
    end
  end

  defp appimage?(base_env) do
    lookup_ci(base_env, "APPIMAGE") != nil or lookup_ci(base_env, "APPDIR") != nil
  end

  defp drop_ci(env, names) do
    drop = MapSet.new(names, &String.upcase/1)

    for {key, value} <- env, not MapSet.member?(drop, String.upcase(key)), into: %{} do
      {key, value}
    end
  end

  defp drop_mount(env, target_key, mount, windows?) do
    sep = if windows?, do: ";", else: ":"

    case find_key_ci(env, target_key) do
      nil ->
        env

      key ->
        kept =
          env[key]
          |> String.split(sep, trim: true)
          |> Enum.reject(&within_mount?(normalize_dir(&1, windows?), mount))

        if kept == [], do: Map.delete(env, key), else: Map.put(env, key, Enum.join(kept, sep))
    end
  end

  defp clean_path_in_map(env, base_env, windows?) do
    case find_key_ci(env, "PATH") do
      nil ->
        env

      key ->
        cleaned = clean_path(env[key], base_env, windows: windows?)
        if cleaned == "", do: Map.delete(env, key), else: Map.put(env, key, cleaned)
    end
  end

  defp strip_spec(base_env, windows?) do
    release_root = base_env |> lookup_ci("RELEASE_ROOT") |> normalize_dir(windows?)
    rootdir = base_env |> lookup_ci("ROOTDIR") |> normalize_dir(windows?)
    bindir = base_env |> lookup_ci("BINDIR") |> normalize_dir(windows?)

    appdir =
      if appimage?(base_env),
        do: base_env |> lookup_ci("APPDIR") |> normalize_dir(windows?),
        else: ""

    %{
      release_root: release_root,
      rootdir: rootdir,
      bindir: bindir,
      appdir: appdir
    }
  end

  defp strip_path_entry?(entry, spec, windows?) do
    norm = normalize_dir(entry, windows?)

    cond do
      norm == "" ->
        false

      spec.appdir != "" and within_mount?(norm, spec.appdir) ->
        true

      spec.release_root != "" ->
        release_path?(norm, spec.release_root) or
          (not system_bin?(norm, windows?) and
             ((spec.rootdir != "" and release_path?(norm, spec.rootdir)) or
                (spec.bindir != "" and norm == spec.bindir)))

      spec.bindir != "" ->
        norm == spec.bindir and erts_bin?(norm)

      true ->
        false
    end
  end

  defp release_path?(entry, root) do
    entry == root <> "/bin" or erts_bin_under?(entry, root)
  end

  defp erts_bin_under?(entry, root) do
    erts_bin?(entry) and Path.dirname(Path.dirname(entry)) == root
  end

  defp erts_bin?(entry) do
    Path.basename(entry) == "bin" and
      String.starts_with?(Path.basename(Path.dirname(entry)), "erts-")
  end

  defp within_mount?(entry, mount) do
    entry == mount or String.starts_with?(entry, mount <> "/")
  end

  defp system_bin?(_entry, true), do: false
  defp system_bin?(entry, false), do: entry in @system_bins

  defp normalize_dir(nil, _windows?), do: ""
  defp normalize_dir("", _windows?), do: ""

  defp normalize_dir(dir, true) do
    dir
    |> String.replace("\\", "/")
    |> trim_trailing_slash()
    |> String.downcase()
  end

  defp normalize_dir(dir, false) do
    trim_trailing_slash(dir)
  end

  defp trim_trailing_slash("/"), do: "/"
  defp trim_trailing_slash(dir), do: String.trim_trailing(dir, "/")

  defp lookup_ci(env, target) do
    case find_key_ci(env, target) do
      nil -> nil
      key -> Map.get(env, key)
    end
  end

  defp find_key_ci(env, target) do
    if Map.has_key?(env, target) do
      target
    else
      upper = String.upcase(target)

      Enum.find_value(env, fn {key, _} ->
        if String.upcase(key) == upper, do: key
      end)
    end
  end

  defp candidate_names(program, false), do: [program]

  defp candidate_names(program, true) do
    exts =
      System.get_env("PATHEXT", ".COM;.EXE;.BAT;.CMD")
      |> String.split(";", trim: true)

    if Path.extname(program) != "" do
      [program]
    else
      [program | Enum.map(exts, &(program <> &1))]
    end
  end

  defp executable_file?(path, true), do: File.regular?(path)

  defp executable_file?(path, false) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> (mode &&& 0o111) != 0
      _ -> false
    end
  end

  defp host_windows?, do: match?({:win32, _}, :os.type())
end
