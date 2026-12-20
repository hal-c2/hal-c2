defmodule Mix.Tasks.HalC2.Plugins.Install do
  @shortdoc "Installs or updates this checkout's plugin packages in an MC"
  @moduledoc """
  Copies plugin packages from this checkout's `plugins/` into an MC's plugins
  directory and has the running MC load them, as Look for plugins does; an MC that
  is not running loads them when it starts.

      mix hal_c2.plugins.install                # every package, into the dev MC
      mix hal_c2.plugins.install code-review    # just these
      mix hal_c2.plugins.install --release      # into the installed MC

  A package is replaced whole, so files an older version had do not linger. Files
  git ignores stay behind.

  A package that ships with the MC (`HalC2.Plugins.Bundled`) is not copied: the MC
  runs it from where it ships, and a copy replaces that only with a newer version
  in its `plugin.json`, which a bundled package never has (`HalC2.Plugins`). Into the
  dev MC, which runs bundled packages from its checkout, the task removes such a
  copy instead. With `--release` it refuses one named, and leaves bundled packages
  out of every package: the installed MC runs the version it was built with until
  it moves to a newer build (`mise run mc:reload --release`).
  """

  use Mix.Task

  # Where the packages come from; a test points it at a checkout of its own.
  @checkout Path.expand("../../../../..", __DIR__)

  @impl true
  def run(args) do
    {opts, ids} =
      OptionParser.parse!(Mix.Tasks.HalC2.Home.take_flags!(args), strict: [release: :boolean])

    # A checkout's own home is the dev profile; the installed MC's is the user's.
    if opts[:release] && Application.get_env(:hal_c2, :home) == :dev,
      do: Application.delete_env(:hal_c2, :home)

    checkout =
      Path.expand(Application.get_env(:hal_c2, :plugins_install_checkout, @checkout))

    source = Path.join(checkout, "plugins")
    explicit? = ids != []
    ids = if explicit?, do: ids, else: packages(source)

    for id <- ids,
        not File.regular?(Path.join([source, id, "plugin.json"])),
        do: Mix.raise("No plugin package at plugins/#{id}")

    plugins = Path.join(HalC2.Paths.data_dir(), "plugins")
    {bundled, copied} = Enum.split_with(ids, &(&1 in HalC2.Plugins.Bundled.packages()))

    ids =
      if opts[:release] do
        refuse(bundled, explicit?, plugins)
        copied
      else
        Enum.each(bundled, &remove(&1, plugins))
        ids
      end

    File.mkdir_p!(plugins)
    Enum.each(copied, &install(&1, plugins, checkout))

    if ids != [], do: rescan(ids, copied, plugins)
  end

  defp rescan(ids, copied, plugins) do
    case HalC2.Cluster.Command.request(:post, "/api/plugins/rescan", %{}, 90_000) do
      {:ok, %{"plugins" => listed}} ->
        for %{"id" => id} = entry <- listed, id in ids do
          # A package that failed to reload leaves the one before it running.
          said = entry["reloadError"] || entry["error"] || entry["status"]
          Mix.shell().info("#{id} #{entry["version"]}: #{said}")
        end

      {:error, message} ->
        if copied != [],
          do: Mix.shell().info("Installed #{Enum.join(copied, ", ")} in #{plugins}.")

        Mix.shell().info(message)

        # With nothing copied, the task only removed copies of bundled packages.
        if copied != [],
          do: Mix.shell().info("They load when the MC starts."),
          else: Mix.shell().info("The MC runs them from its checkout when it starts.")
    end
  end

  # The installed MC runs the bundled packages it was built with: a copy would be
  # passed over, and a version stamped newer would outlive the MC's next release.
  defp refuse(bundled, explicit?, plugins) do
    if explicit? and bundled != [],
      do:
        Mix.raise("""
        #{Enum.join(bundled, ", ")} ship with the MC, and the installed MC runs the version it \
        was built with. A copy in #{plugins} replaces that only with a newer version in its \
        plugin.json. Move the installed MC to this checkout (mise run mc:reload --release) to \
        run this checkout's.\
        """)

    for id <- bundled,
        do: Mix.shell().info("#{id} ships with the MC; mise run mc:reload --release updates it.")
  end

  # The dev MC runs bundled packages from its checkout, so a copy could only be the
  # same or older, and would be passed over.
  defp remove(id, plugins) do
    copy = Path.join(plugins, id)

    if File.dir?(copy) do
      File.rm_rf!(copy)

      Mix.shell().info(
        "#{id} ships with the MC, which runs it from its checkout: removed #{copy}."
      )
    end
  end

  defp packages(source) do
    source
    |> File.ls!()
    |> Enum.filter(&File.regular?(Path.join([source, &1, "plugin.json"])))
    |> Enum.sort()
  end

  # Staged beside the plugins directory, where a rescan does not see it, then swapped in
  # by `HalC2.Plugins.Package.replace/3`, which never leaves the package missing.
  defp install(id, plugins, checkout) do
    {files, 0} =
      System.cmd(
        "env",
        HalC2.Git.env_prefix_args() ++
          ["git" | ~w(ls-files -z --cached --others --exclude-standard)] ++ ["plugins/#{id}"],
        cd: checkout
      )

    package = Path.join(checkout, "plugins/#{id}")

    HalC2.Plugins.Package.replace(plugins, id, fn staged ->
      # A link that leads out of the package is left out, as `HalC2.Plugins.Package.copy/2` does.
      for file <- String.split(files, <<0>>, trim: true),
          relative = Path.relative_to(file, "plugins/#{id}"),
          File.regular?(Path.join(package, relative)),
          {:ok, _} <- [Path.safe_relative(relative, package)] do
        to = Path.join(staged, relative)
        File.mkdir_p!(Path.dirname(to))
        File.cp!(Path.join(package, relative), to)
      end
    end)
  end
end
