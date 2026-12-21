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
      if Enum.any?(scopes, &Map.has_key?(@parents, &1)),
        do: scopes,
        else: scopes ++ for({child, parent} <- @parents, parent in scopes, do: child)

    Enum.filter(all(), &(&1 in held))
  end

  @doc """
  What a client that knows only the legacy vocabulary is told of a grant: its legacy
  names, in the grant's order, so a legacy grant reads back exactly as written.
  """
  @spec told([String.t()]) :: [String.t()]
  def told(scopes), do: scopes |> Enum.filter(&(&1 in @legacy)) |> Enum.uniq()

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
