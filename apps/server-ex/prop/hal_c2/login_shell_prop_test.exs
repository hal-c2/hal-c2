defmodule HalC2.LoginShellPropTest do
  @moduledoc """
  `HalC2.LoginShell.merge/2` over generated launcher and login-shell environments: the
  MC's PATH names the login shell's folders first, then the launcher's, each once,
  none dropped and each as written (POSIX allows spaces at a folder's ends); a certificate, SSH agent or mise variable the launcher gave is kept,
  one it lacks comes from the login shell, and nothing else the login shell sets is
  taken. A merge with nothing new changes nothing.

  `HalC2.LoginShell.merge_windows/2` over generated Windows environments and saved
  settings, where names and folders are the same whatever their case: the PATH keeps
  the environment's own folders first and in order, then adds the settings' folders and
  the usual command folders, each once and nothing else, under the environment's own
  spelling of the name; a variable the environment has is kept, one it lacks comes from
  the settings. Merging again changes nothing.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.LoginShell

  @filled ~w(SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS SSH_AUTH_SOCK MISE_SHELL __MISE_DIFF)
  @other ~w(EDITOR LANG FOO)

  property "the login shell adds folders and fills gaps, and never takes what the MC was given",
    numtests: HalC2.Prop.numtests(300),
    max_size: 20 do
    forall {env, login} <- {environment(), environment()} do
      changes = LoginShell.merge(env, login)
      merged = Map.merge(env, Map.new(changes))
      expected_path = Enum.uniq(folders(login) ++ folders(env))

      checks = [
        path: folders(merged) == expected_path,
        path_changed:
          Map.has_key?(Map.new(changes), "PATH") ==
            (expected_path != [] and Enum.join(expected_path, ":") != env["PATH"]),
        kept: Enum.all?(@filled ++ @other, &(blank?(env[&1]) or merged[&1] == env[&1])),
        filled:
          Enum.all?(
            @filled,
            &(not blank?(env[&1]) or blank?(login[&1]) or merged[&1] == login[&1])
          ),
        others: Enum.all?(@other, &(merged[&1] == env[&1])),
        idempotent: LoginShell.merge(merged, login) == []
      ]

      Enum.all?(checks, &elem(&1, 1))
      |> when_fail(
        IO.puts("""
        env     #{inspect(env)}
        login   #{inspect(login)}
        changes #{inspect(changes)}
        failed  #{inspect(for {name, false} <- checks, do: name)}
        """)
      )
      |> aggregate(path_changed: Map.has_key?(Map.new(changes), "PATH"))
    end
  end

  property "Windows settings add folders once and fill gaps, whatever the case",
    numtests: HalC2.Prop.numtests(300),
    max_size: 20 do
    forall {env, settings} <- {windows_env(), windows_settings()} do
      changes = LoginShell.merge_windows(env, settings)
      {key, current} = Enum.find(env, {"Path", nil}, fn {name, _} -> path?(name) end)
      merged = Map.merge(env, Map.new(changes))
      path = windows_folders(merged[key])
      saved = Enum.find_value(settings, fn {name, value} -> path?(name) && value end)
      own = Enum.uniq_by(windows_folders(current), &norm/1)

      inputs =
        windows_folders(current) ++ windows_folders(saved) ++ LoginShell.usual_folders(env)

      checks = [
        key: Enum.all?(changes, fn {name, _} -> not path?(name) or name == key end),
        once: length(Enum.uniq_by(path, &norm/1)) == length(path),
        own_first: Enum.take(path, length(own)) == own,
        none_dropped:
          Enum.all?(inputs, fn folder -> Enum.any?(path, &(norm(&1) == norm(folder))) end),
        nothing_else: Enum.all?(path, &(&1 in inputs)),
        kept:
          Enum.all?(env, fn {name, value} ->
            path?(name) or blank?(value) or merged[name] == value
          end),
        filled:
          Enum.all?(settings, fn {name, value} ->
            path?(name) or blank?(value) or has?(env, name) or merged[name] == value
          end),
        idempotent: LoginShell.merge_windows(merged, settings) == []
      ]

      Enum.all?(checks, &elem(&1, 1))
      |> when_fail(
        IO.puts("""
        env      #{inspect(env)}
        settings #{inspect(settings)}
        changes  #{inspect(changes)}
        failed   #{inspect(for {name, false} <- checks, do: name)}
        """)
      )
      |> aggregate(path_changed: Enum.any?(changes, fn {name, _} -> path?(name) end))
    end
  end

  defp path?(name), do: String.upcase(name) == "PATH"

  defp has?(env, name),
    do:
      Enum.any?(env, fn {key, value} ->
        String.upcase(key) == String.upcase(name) and not blank?(value)
      end)

  # A PATH's folders as Windows reads them: quotes dropped, trimmed, empty ones gone.
  defp windows_folders(path) do
    for folder <- String.split(path || "", ";"),
        folder = folder |> String.replace("\"", "") |> String.trim(),
        folder != "",
        do: folder
  end

  defp norm(folder),
    do: folder |> String.replace("/", "\\") |> String.trim_trailing("\\") |> String.downcase()

  defp windows_env do
    let {path, roots, vars} <-
          {windows_path(), list({oneof(~w(APPDATA LOCALAPPDATA USERPROFILE)), root()}),
           list({windows_name(), value()})} do
      env = Map.merge(Map.new(vars), Map.new(roots))
      if path, do: Map.put(env, elem(path, 0), elem(path, 1)), else: env
    end
  end

  defp windows_settings do
    let {path, vars} <- {windows_path(), list({windows_name(), value()})} do
      vars = Map.new(vars)
      if path, do: Map.put(vars, elem(path, 0), elem(path, 1)), else: vars
    end
  end

  defp windows_path do
    oneof([
      nil,
      let {name, dirs} <-
            {oneof(["Path", "PATH", "path"]),
             list(
               oneof([
                 "C:\\Windows\\system32",
                 "c:\\windows\\System32\\",
                 "\"C:\\Program Files\\Git\\cmd\"",
                 "C:/Program Files/Git/cmd",
                 "C:\\Users\\ada\\.bun\\bin",
                 "C:\\Users\\Ada\\scoop\\shims\\",
                 "",
                 " "
               ])
             )} do
        {name, Enum.join(dirs, ";")}
      end
    ])
  end

  defp root,
    do: oneof(["C:\\Users\\ada", "C:\\Users\\ada\\", "C:\\Users\\ada\\AppData\\Local", "", " "])

  defp windows_name, do: oneof(~w(JAVA_HOME java_home TEMP Temp FNM_DIR))

  # A PATH's folders as a POSIX shell searches them: empty and blank ones are no folder,
  # and the rest are kept byte for byte.
  defp folders(env),
    do: for(folder <- String.split(env["PATH"] || "", ":"), not blank?(folder), do: folder)

  defp blank?(value), do: value in [nil, ""] or String.trim(value) == ""

  defp environment do
    let {path, vars} <- {path(), list({oneof(@filled ++ @other), value()})} do
      vars = Map.new(vars)
      if path, do: Map.put(vars, "PATH", path), else: vars
    end
  end

  defp path do
    oneof([
      nil,
      let(
        dirs <-
          list(
            oneof([
              "/usr/bin",
              "/bin",
              "/opt/a",
              "/opt/b",
              "/opt/tools ",
              " /opt/a",
              "~/.cargo/bin",
              "",
              " "
            ])
          ),
        do: Enum.join(dirs, ":")
      )
    ])
  end

  defp value, do: oneof(["", " ", "/a", "/b", "x"])
end
