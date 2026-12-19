defmodule HalC2Plugins.CliProxyApi.Config do
  @moduledoc "Managed CLIProxyAPI config overlaid on the user's preserved sections."

  @preserved ~w(routing requests observability oauth upstream api-keys)

  def merge(preserved, managed) do
    kept = Map.take(preserved, @preserved)

    Map.merge(kept, managed, fn _key, user, own ->
      if is_map(user) and is_map(own), do: merge_maps(user, own), else: own
    end)
  end

  defp merge_maps(user, own) do
    Map.merge(user, own, fn _key, left, right ->
      if is_map(left) and is_map(right), do: merge_maps(left, right), else: right
    end)
  end
end
