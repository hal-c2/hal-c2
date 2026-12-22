defmodule HalC2.Subprocess.Env do
  @moduledoc """
  The environment of a program that runs the user's or an agent's work: the MC's
  own, less what the running OTP release put there (#1866).

  A release's launcher (`bin/hal_c2`, then `erts-*/bin/erl`) leads `PATH` with the
  release's `erts-*/bin` and `bin` and exports `RELEASE_*`, `ROOTDIR`, `BINDIR`,
  `EMU` and `PROGNAME`. A child that inherits them runs the release's `erl` for the
  project's `erl`, `mix` or `elixir`, and that `erl` cannot boot outside the release.
  The user's own `ERL_*` and `MIX_*` settings stay, unless they point into the
  release. Under `mix` there is no release and nothing changes.

  `ELIXIR_ERL_OPTIONS` is not here: the MC drops its own flags from it when it
  starts distribution (`HalC2.Cluster.Distribution`) and keeps the user's.
  """

  # Exported by the launcher on every boot, whatever the user had: the release's own.
  @launcher ~w(ROOTDIR BINDIR EMU PROGNAME)
  # Possibly the user's own, so dropped only when they point into the release.
  @user_prefixes ~w(ERL_ MIX_)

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

  @doc "`env` without what the release at `root` put there; `env` itself when `root` is nil."
  @spec clean(%{String.t() => String.t()}, String.t() | nil) :: %{String.t() => String.t()}
  def clean(env \\ System.get_env(), root \\ release_root())

  def clean(env, nil), do: env

  def clean(env, root) do
    for {name, value} <- env, keep?(name, value, root), into: %{} do
      if String.upcase(name) == "PATH",
        do:
          {name,
           value |> String.split(sep()) |> Enum.reject(&inside?(&1, root)) |> Enum.join(sep())},
        else: {name, value}
    end
  end

  @doc """
  `clean/2` as changes on top of the MC's environment, for the spawn APIs that add
  to it (`Exile`, `Port.open/2`, `System.cmd/3`): `caller` as given, then each other
  variable `clean/2` drops (as `""`, which all three unset) or changes. Under `mix`
  it is `caller`.

  A PATH that leads with Omarchy's dispatchers has the CLIs mise runs after them
  (`HalC2.ProviderCli.dispatch_path/1`).
  """
  @spec overlay(Enumerable.t(), %{String.t() => String.t()}, String.t() | nil) ::
          [{String.t(), String.t()}]
  def overlay(caller \\ [], env \\ System.get_env(), root \\ release_root()) do
    caller = Enum.to_list(caller)
    given = MapSet.new(caller, fn {name, _} -> to_string(name) end)
    cleaned = clean(env, root) |> Map.new(&dispatched/1)

    Enum.map(caller, &dispatched/1) ++
      for {name, value} <- env,
          not MapSet.member?(given, name),
          (new = Map.get(cleaned, name, "")) != value,
          do: {name, new}
  end

  defp dispatched({"PATH", path}) when is_binary(path),
    do: {"PATH", HalC2.ProviderCli.dispatch_path(path)}

  defp dispatched(variable), do: variable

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
