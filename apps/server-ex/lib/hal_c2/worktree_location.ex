defmodule HalC2.WorktreeLocation do
  @moduledoc """
  Where this MC makes new worktrees: the per-machine `worktreesDirectory` setting, or
  `<data>/worktrees` while it is empty. New worktrees go to `<location>/<repo>/<branch>`;
  existing ones stay where they were made, so everything that looks for the MC's own
  worktrees (storage cleanup, the workspace and review roots) asks `roots/0`, which
  holds the default, the current location and every location used before it
  (`previousWorktreesDirectories`, kept by `remember/2` on each settings save).
  """

  @doc "The folder new worktrees go in while the setting is empty."
  def default, do: Path.join(HalC2.Paths.data_dir(), "worktrees")

  @doc """
  The folder new worktrees go in: `{:ok, dir}`, or `{:error, detail}` naming the setting
  when it is not an absolute folder on this machine (a `D:\\worktrees` synced to a Linux
  MC) or is a filesystem root, which would make every path on the drive look managed.
  """
  def root, do: resolve(HalC2.Settings.settings()["worktreesDirectory"])

  @doc false
  def resolve(setting) when setting in [nil, ""], do: {:ok, default()}

  def resolve(setting) when is_binary(setting) do
    trimmed = String.trim(setting)
    # `~` and `~/` are the user's home; `~name` stays relative, so it is refused.
    expanded = HalC2.Paths.expand_home(trimmed, System.user_home!())

    cond do
      trimmed == "" -> {:ok, default()}
      Path.type(expanded) != :absolute -> {:error, invalid(setting)}
      filesystem_root?(Path.expand(expanded)) -> {:error, invalid(setting)}
      true -> {:ok, Path.expand(expanded)}
    end
  end

  def resolve(setting), do: {:error, invalid(inspect(setting))}

  defp invalid(setting),
    do:
      "The worktree location \"#{setting}\" must be an absolute folder on this machine, " <>
        "not a drive root. Change it in Settings → Storage."

  @doc "Whether `dir` is a filesystem root. Callers check again after resolving links."
  def filesystem_root?(dir), do: Path.dirname(dir) == dir

  @doc "Every folder holding this MC's worktrees: the default first, then the settings'."
  def roots, do: roots(HalC2.Settings.settings())

  @doc false
  def roots(settings) do
    previous =
      case settings["previousWorktreesDirectories"] do
        list when is_list(list) -> list
        _ -> []
      end

    custom =
      for setting <- [settings["worktreesDirectory"] | previous],
          {:ok, dir} <- [resolve(setting)],
          do: dir

    Enum.uniq([default() | custom])
  end

  @doc """
  `settings` with the location `old` held remembered in `previousWorktreesDirectories`
  when it changes, so worktrees made there stay the MC's own. What either document
  remembered is kept, except the current location.
  """
  def remember(settings, old) do
    was = old["worktreesDirectory"] || ""
    now = settings["worktreesDirectory"] || ""
    held = List.wrap(old["previousWorktreesDirectories"])
    given = List.wrap(settings["previousWorktreesDirectories"])
    moved = if was != "" and was != now, do: [was], else: []
    previous = (held ++ given ++ moved) |> Enum.filter(&is_binary/1) |> Enum.uniq()
    previous = previous -- [now]

    if previous == [] and not Map.has_key?(settings, "previousWorktreesDirectories"),
      do: settings,
      else: Map.put(settings, "previousWorktreesDirectories", previous)
  end
end
