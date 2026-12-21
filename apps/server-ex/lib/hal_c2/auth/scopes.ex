defmodule HalC2.Auth.Scopes do
  @moduledoc """
  The scope vocabulary, and how a grant written in an older one keeps working.

  Sensitive actions have their own scopes (`settings:write`, `filesystem:read`, ...),
  each split from a legacy parent (`orchestration:operate`, ...). Sessions and links
  keep the scopes they were written with; what they may do is `effective/1`:

    * A grant naming only legacy scopes is in the old vocabulary, where a parent
      covered everything since split from it, so it still holds every child. Paired
      clients and the links and defaults that name only legacy scopes keep working.
    * A grant naming any newer scope is exact: it holds what it names.

  So a grant of legacy parents without some of their children is not expressible; ask
  for the children wanted by name instead. Clients that know only the legacy vocabulary
  are told `told/1` and decode it; newer ones read the whole grant as `permissions`.
  """

  @legacy ~w(orchestration:read orchestration:operate terminal:operate review:write access:read access:write relay:read relay:write)

  # Each newer scope and the legacy one it was split from.
  @parents %{
    "filesystem:read" => "orchestration:read",
    "diagnostics:read" => "orchestration:read",
    "settings:write" => "orchestration:operate",
    "providers:manage" => "orchestration:operate",
    "environment:maintain" => "orchestration:operate",
    "source-control:write" => "orchestration:operate",
    "filesystem:write" => "orchestration:operate",
    "preview:operate" => "orchestration:operate",
    "terminal:read" => "terminal:operate"
  }

  @split ~w(settings:write providers:manage environment:maintain source-control:write filesystem:read filesystem:write preview:operate diagnostics:read terminal:read)

  @doc "Every scope the MC knows, legacy ones first."
  @spec all() :: [String.t()]
  def all, do: @legacy ++ @split

  @doc "What a grant of `scopes` may do (see the moduledoc), in `all/0`'s order."
  @spec effective([String.t()]) :: [String.t()]
  def effective(scopes) do
    held =
      if exact?(scopes),
        do: scopes,
        else: scopes ++ for({child, parent} <- @parents, parent in scopes, do: child)

    Enum.filter(all(), &(&1 in held))
  end

  @doc """
  A grant as the store keeps it, read back by `load/1`. A legacy grant is written as
  is. In an exact grant, a legacy parent without some of its children is written
  `exact:<parent>`: an MC from before the split (after a release downgrade) reads a
  parent as every child too, and reading a name it does not know it holds nothing, so it
  denies rather than widen what the grant withholds.
  """
  @spec store([String.t()]) :: String.t()
  def store(scopes) do
    if exact?(scopes) do
      Enum.map_join(scopes, " ", fn scope ->
        if Enum.all?(children(scope), &(&1 in scopes)), do: scope, else: "exact:" <> scope
      end)
    else
      Enum.join(scopes, " ")
    end
  end

  @doc "A grant `store/1` wrote, or one written before it, as the scopes it names."
  @spec load(String.t()) :: [String.t()]
  def load(text) do
    scopes = String.split(text)
    {marked, plain} = Enum.split_with(scopes, &String.starts_with?(&1, "exact:"))

    # A marked parent is held only beside a newer scope, which keeps the grant exact.
    if marked != [] and exact?(plain),
      do: Enum.map(scopes, &String.replace_prefix(&1, "exact:", "")),
      else: plain
  end

  defp exact?(scopes), do: Enum.any?(scopes, &Map.has_key?(@parents, &1))

  defp children(scope), do: for({child, ^scope} <- @parents, do: child)

  @doc """
  What a client that knows only the legacy vocabulary is told of a grant: its legacy
  names, in the grant's order, so a legacy grant reads back exactly as written.
  """
  @spec told([String.t()]) :: [String.t()]
  def told(scopes), do: scopes |> Enum.filter(&(&1 in @legacy)) |> Enum.uniq()

  @doc """
  A token exchange's `scope`: `told/1`'s names, or, for a grant naming only newer
  scopes, its exact ones. The field is never empty: OAuth answers with the scope granted,
  and every client decodes it as a non-empty string without reading the names.
  """
  @spec oauth_scope([String.t()]) :: String.t()
  def oauth_scope(scopes) do
    case told(scopes) do
      [] -> effective(scopes)
      told -> told
    end
    |> Enum.join(" ")
  end

  @doc """
  The legacy scope an older client knows `scope` by: itself, or the one it was split
  from. Refusals name it as `requiredScope` and the exact scope as `requiredPermission`.
  """
  @spec legacy(String.t()) :: String.t()
  def legacy(scope), do: Map.get(@parents, scope, scope)

  @doc "The `EnvironmentScopeRequiredError` refusing a call that needs `scope`."
  @spec required_error(String.t()) :: map
  def required_error(scope) do
    %{
      "_tag" => "EnvironmentScopeRequiredError",
      "requiredScope" => legacy(scope),
      "requiredPermission" => scope,
      "message" => "#{scope} is required"
    }
  end

  @doc """
  Whether a grant of `granted` may hand out `requested` (to a narrower session or a
  pairing link): everything `requested` may do, `granted` may too. A request in the
  legacy vocabulary means its children as well, so it is stored as written. A name
  outside the vocabulary is never covered.
  """
  @spec covers?([String.t()], [String.t()]) :: boolean
  def covers?(granted, requested) do
    may = effective(granted)
    Enum.all?(requested, &(&1 in all())) and Enum.all?(effective(requested), &(&1 in may))
  end
end
