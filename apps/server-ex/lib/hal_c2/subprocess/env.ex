defmodule HalC2.Subprocess.Env do
  @moduledoc """
  The environment of a program that runs the user's or an agent's work: the MC's
  own, less what the running OTP release put there (#1866) and less the variables that
  name a git repository (#3101).

  A release's launcher (`bin/hal_c2`, then `erts-*/bin/erl`) leads `PATH` with the
  release's `erts-*/bin` and `bin` and exports `RELEASE_*`, `ROOTDIR`, `BINDIR`,
  `EMU` and `PROGNAME`. A child that inherits them runs the release's `erl` for the
  project's `erl`, `mix` or `elixir`, and that `erl` cannot boot outside the release.
  The user's own `ERL_*` and `MIX_*` settings stay, unless they point into the
  release. Under `mix` there is no release and these variables all stay.

  An MC started from a git hook, or under a shell that exports them, has `GIT_DIR` and
  the other `repository_vars/0` in its environment. A child that inherits them runs
  every git against that one repository, whatever directory it runs in: an agent's
  commit would land there. They go with a release or without one; every other `GIT_*`
  setting stays.

  The release also adds flags of its own to the user's `ELIXIR_ERL_OPTIONS`
  (`rel/env.sh.eex`), which every `elixir` a child runs would boot with: those go
  (`without_boot_flags/1`) and the user's stay.
  """

  # Exported by the launcher on every boot, whatever the user had: the release's own.
  @launcher ~w(ROOTDIR BINDIR EMU PROGNAME)
  # Possibly the user's own, so dropped only when they point into the release.
  @user_prefixes ~w(ERL_ MIX_)
  # `git rev-parse --local-env-vars`, less the `GIT_CONFIG*` settings, plus `GIT_NAMESPACE`.
  @repository_vars ~w(GIT_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_INDEX_FILE
                      GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR
                      GIT_NAMESPACE GIT_PREFIX GIT_GRAFT_FILE GIT_SHALLOW_FILE
                      GIT_NO_REPLACE_OBJECTS GIT_REPLACE_REF_BASE)

  @doc "What git reads to find a repository, its work tree and its objects."
  @spec repository_vars() :: [String.t()]
  def repository_vars, do: @repository_vars

  @doc """
  The running release's root, or `nil` when the MC does not run as a release (under
  `mix`). A release's `RELEASE_ROOT` is the runtime's own root; a `RELEASE_ROOT` the
  user set is not. `config :hal_c2, release_root:` stands in for it in tests.
  """
  @spec release_root() :: String.t() | nil
  def release_root do
    case Application.fetch_env(:hal_c2, :release_root) do
      {:ok, root} ->
        root

      :error ->
        root = to_string(:code.root_dir())
        if System.get_env("RELEASE_ROOT") == root, do: root
    end
  end

  @doc """
  `env` without the `repository_vars/0` and without what the release at `root` put
  there, which is nothing when `root` is nil.
  """
  @spec clean(%{String.t() => String.t()}, String.t() | nil) :: %{String.t() => String.t()}
  def clean(env \\ System.get_env(), root \\ release_root())

  def clean(env, nil), do: Map.drop(env, @repository_vars)

  def clean(env, root) do
    env = Map.drop(env, @repository_vars)

    for {name, value} <- env,
        keep?(name, value, root),
        value = own(String.upcase(name), value, root),
        into: %{},
        do: {name, value}
  end

  @doc """
  `options`, an `ELIXIR_ERL_OPTIONS`, without the flags the MC's release boots with
  (`rel/env.sh.eex`), or nil when it holds no others. The same flag with another value
  than the release gives is the user's, except `-ssl_dist_optfile`: its value is a path
  of the MC's own, so any is dropped.
  """
  @spec without_boot_flags(String.t()) :: String.t() | nil
  def without_boot_flags(options) do
    ours =
      ~r/(?<!\S)(-proto_dist inet_tls|-ssl_dist_optfile \S+|-setcookie hal_c2|-shutdown_time 120000|\+zhft 5000)(?!\S)/

    case Regex.replace(ours, options, "") do
      ^options -> options
      rest -> with "" <- String.trim(rest), do: nil
    end
  end

  # What of `value` is the user's own, nil when nothing is.
  defp own("PATH", value, root),
    do: value |> String.split(sep()) |> Enum.reject(&inside?(&1, root)) |> Enum.join(sep())

  defp own("ELIXIR_ERL_OPTIONS", value, _root), do: without_boot_flags(value)
  defp own(_name, value, _root), do: value

  @doc """
  `clean/2` as changes on top of the MC's environment, for the spawn APIs that add
  to it (`Exile`, `Port.open/2`, `System.cmd/3`): `caller` as given, then each other
  variable `clean/2` drops (as `""`, which all three unset) or changes.
  """
  @spec overlay(Enumerable.t(), %{String.t() => String.t()}, String.t() | nil) ::
          [{String.t(), String.t()}]
  def overlay(caller \\ [], env \\ System.get_env(), root \\ release_root()) do
    caller = Enum.to_list(caller)
    given = MapSet.new(caller, fn {name, _} -> to_string(name) end)
    cleaned = clean(env, root)

    caller ++
      for {name, value} <- env,
          not MapSet.member?(given, name),
          Map.fetch(cleaned, name) != {:ok, value},
          do: {name, Map.get(cleaned, name, "")}
  end

  @doc """
  The variables a background check of a program adds: a mise shim for a tool that is
  not installed then fails instead of downloading it. A session keeps the plain
  environment, where mise still installs.
  """
  @spec probe_vars() :: [{String.t(), String.t()}]
  def probe_vars, do: [{"MISE_OFFLINE", "1"}]

  defp keep?(name, value, root) do
    cond do
      name in @launcher or String.starts_with?(name, "RELEASE_") -> false
      String.starts_with?(name, @user_prefixes) -> not Enum.any?(split(value), &inside?(&1, root))
      true -> true
    end
  end

  # A path list or a line of flags, into the paths it may name.
  defp split(value), do: String.split(value, [sep(), " "], trim: true)

  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp sep, do: if(match?({:win32, _}, :os.type()), do: ";", else: ":")
end
