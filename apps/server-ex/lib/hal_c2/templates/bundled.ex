defmodule HalC2.Templates.Bundled do
  @moduledoc """
  Bundled app template packages shipped with every MC (`priv/bundled-templates.txt`).

  Mirrors `HalC2.Plugins.Bundled`: resolves from `:bundled_templates_dir` (tests),
  then the release's `priv/bundled-templates/<id>`, then a checkout's
  `templates/<id>`. A user-installed template with the same id replaces a bundled
  template only when its semver is strictly newer.
  """

  @list Path.expand("../../../priv/bundled-templates.txt", __DIR__)
  @external_resource @list
  @packages (if File.exists?(@list) do
               @list
               |> File.read!()
               |> String.split(["\n", "\r"], trim: true)
               |> Enum.map(&String.trim/1)
               |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
             else
               []
             end)

  @checkout Path.expand("../../../../../templates", __DIR__)

  @doc "The ids of the bundled template packages, from `priv/bundled-templates.txt`."
  def packages, do: Application.get_env(:hal_c2, :bundled_templates, @packages)

  @doc "Directories of bundled templates available on disk."
  def package_dirs do
    for id <- packages(), dir = package_dir(id), do: dir
  end

  defp package_dir(id) do
    candidates =
      case Application.get_env(:hal_c2, :bundled_templates_dir) do
        root when is_binary(root) -> [Path.join(root, id)]
        _ -> []
      end ++
        [
          Application.app_dir(:hal_c2, Path.join(["priv", "bundled-templates", id])),
          Path.join(@checkout, id)
        ]

    Enum.find(candidates, &File.exists?(Path.join(&1, "template.json")))
  end
end
