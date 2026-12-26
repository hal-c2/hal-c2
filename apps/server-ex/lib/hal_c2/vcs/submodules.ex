defmodule HalC2.Vcs.Submodules do
  @moduledoc """
  The submodules git calls changed for nothing but an MC's own files.

  `HalC2.Workspace.git_scope/1` leaves those files out of what git is asked, but git
  looks into a submodule with no pathspec: an MC's directory in one shows the submodule
  as changed in the repository around it, where there is nothing to commit. One that has
  changes of the user's besides, or another commit checked out, is changed.
  """

  alias HalC2.{Git, Workspace}

  # A listing of a submodule's changes past this has some of the user's, or a home with
  # nothing to tell it by.
  @most_bytes 64_000

  @status ~w(status --porcelain=2 -z --untracked-files=all --ignore-submodules=none --)

  @doc """
  The entries of `status`, what `git status --porcelain -z --no-renames` printed in `cwd`,
  as `{two status letters, path}`, without such submodules. `env` is what that git ran
  with.
  """
  @spec changes(Path.t(), binary, [{String.t(), String.t()}]) :: [{charlist, String.t()}]
  def changes(cwd, status, env \\ []) do
    changes =
      for <<x, y, ?\s, path::binary>> <- String.split(status, <<0>>, trim: true),
          do: {[x, y], path}

    case among(cwd, for({~c" M", path} <- changes, do: path), env) do
      [] -> changes
      unchanged -> Enum.reject(changes, fn {_xy, path} -> path in unchanged end)
    end
  end

  @doc "Such submodules among `paths`, tracked ones from the top of the repository around `cwd`."
  @spec among(Path.t(), [String.t()], [{String.t(), String.t()}]) :: [String.t()]
  def among(cwd, paths, env \\ []) do
    with top when top != nil <- Workspace.repository_top(Workspace.real(cwd)),
         [_ | _] = subs <- Enum.filter(paths, &Workspace.repository?(Path.join(top, &1))),
         specs = Enum.map(subs, &(":(top,literal)" <> &1)),
         {:ok, %{status: 0, truncated: false, out: out}} <-
           Git.run(top, @status ++ specs, env: env) do
      unchanged(top, String.split(out, <<0>>, trim: true))
    else
      _ -> []
    end
  end

  @doc """
  Such submodules among `records`, those of a `git status --porcelain=2 -z` in the
  repository at `top`. Only a submodule git calls changed costs a look.
  """
  @spec unchanged(Path.t() | nil, [String.t()]) :: [String.t()]
  def unchanged(nil, _records), do: []

  def unchanged(top, records) do
    # The commit checked out is the index's, and that is HEAD's (`.M`, `S.`): what is
    # left is modified (`M`) and untracked (`U`) files.
    for <<"1 .M S.", _modified, untracked, ?\s, fields::binary>> <- records,
        path = fields |> String.split(" ", parts: 6) |> List.last(),
        only_mc?(Path.join(top, path), untracked == ?U),
        do: path
  end

  # A home in a submodule of this one shows as untracked files here.
  defp only_mc?(sub, untracked?) do
    scope = Workspace.git_scope(sub)

    with true <- scope.held != [] or untracked?,
         {:ok, %{status: 0, truncated: false, out: out}} <-
           Git.run(sub, @status ++ scope.all, max_bytes: @most_bytes) do
      records = String.split(out, <<0>>, trim: true)
      length(unchanged(sub, records)) == length(records)
    else
      _ -> false
    end
  end
end
