defmodule HalC2.ThemeCommand do
  @moduledoc """
  The theme commands of the command line (`mix hal_c2.theme`, `hal-c2-service theme`):

      theme set ID | FILE [--id ID]
      theme clear
      theme show

  The argument of `set` is a file when it holds a `/` (or `\\`), starts with `~` or
  ends in `.json`, and a theme id otherwise, whatever is in the current folder.

  With no home chosen, the command acts on the MC that is running, installed or
  development, its own first (`HalC2.RuntimeRecord.locate/2`), and on its own when
  neither is.
  """

  alias HalC2.EnvironmentThemes

  @usage "usage: theme [--home-dir DIR | --base-dir DIR] set ID|FILE [--id ID] | clear | show"

  @doc "The release's entry point: prints the outcome, and exits 1 on a failure."
  def main(argv) do
    case run(argv) do
      {:ok, lines} ->
        Enum.each(lines, &IO.puts/1)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc "Runs `argv` as typed in `cwd` by a user whose home is `home`: lines to print, or why not."
  @spec run([String.t()], String.t(), String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def run(argv, cwd \\ File.cwd!(), home \\ HalC2.Paths.user_home()) do
    with {:ok, argv} <- HalC2.Paths.take_home_flags(argv),
         {:ok, command} <- parse(argv, cwd, home) do
      in_running_home(fn -> perform(command) end)
    end
  end

  defp parse(argv, cwd, home) do
    case OptionParser.parse(argv, strict: [id: :string]) do
      {opts, ["set", argument], []} -> set(argument, opts[:id], cwd, home)
      {[], ["clear"], []} -> {:ok, :clear}
      {[], ["show"], []} -> {:ok, :show}
      _ -> {:error, @usage}
    end
  end

  defp set(argument, id, cwd, home) do
    cond do
      argument =~ ~r{^~|[/\\]|\.json$} ->
        path = argument |> String.replace(~r{^~(?=/|$)}, home) |> Path.expand(cwd)
        {:ok, {:publish, path, id}}

      id ->
        {:error,
         ~s(--id names the theme a file is published as, and "#{argument}" was taken as a ) <>
           "theme id. Pass a path such as ./#{argument}.json to publish a file."}

      true ->
        {:ok, {:set, argument}}
    end
  end

  # A home chosen by flag or environment is used as it is.
  defp in_running_home(fun) do
    case Application.get_env(:hal_c2, :home) do
      own when own in [nil, :dev] ->
        case HalC2.RuntimeRecord.locate(own, installed_root()) do
          {running, _record} ->
            Application.put_env(:hal_c2, :home, running)

            try do
              fun.()
            after
              Application.put_env(:hal_c2, :home, own)
            end

          nil ->
            fun.()
        end

      _chosen ->
        fun.()
    end
  rescue
    error in HalC2.RuntimeRecord.Unreadable -> {:error, Exception.message(error)}
  end

  # A `HAL_C2_HOME` root is the installed MC's home; a checkout does not read it.
  defp installed_root do
    root = System.get_env("HAL_C2_HOME")
    if root && HalC2.Paths.root?(root, :root, HalC2.Paths.user_home()), do: {:root, root}
  end

  defp perform({:publish, path, id}) do
    with {:ok, id} <- EnvironmentThemes.publish(path, id) do
      {:ok, [~s(Published "#{id}" from #{path}.), set_to(id)]}
    end
  end

  defp perform({:set, id}) do
    with :ok <- EnvironmentThemes.set_default(id), do: {:ok, [set_to(String.trim(id))]}
  end

  defp perform(:clear) do
    with :ok <- EnvironmentThemes.clear_default(), do: {:ok, ["Environment theme cleared."]}
  end

  defp perform(:show) do
    show = EnvironmentThemes.show()

    default =
      if show["defaultTheme"],
        do: ~s(Environment theme: "#{show["defaultTheme"]}".),
        else: "Environment theme: not set."

    published =
      case show["published"] do
        [] -> "Published themes: none (publish into #{show["themesDirectory"]})."
        ids -> "Published themes: #{Enum.join(ids, ", ")}."
      end

    {:ok, [default, published]}
  end

  defp set_to(id), do: ~s(Environment theme set to "#{id}".)
end
