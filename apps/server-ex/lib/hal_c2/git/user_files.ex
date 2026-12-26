defmodule HalC2.Git.UserFiles do
  @moduledoc """
  The files the user's own git settings name: what a git that cannot see the home folder
  must still be shown to work as the user set it up (`HalC2.Git.Contained`). A settings
  file git cannot read it leaves out without a word, and a commit is then signed off as
  somebody else.
  """

  @doc """
  Every file that `~/.gitconfig`, `~/.config/git/config` and `$GIT_CONFIG_GLOBAL` include,
  whether or not its condition holds, and those they name for ignored files, attributes,
  hooks, commit messages and signatures. Of a signing key only the public half. Only
  those that exist.
  """
  @spec files() :: [String.t()]
  def files do
    home = HalC2.Paths.user_home()
    xdg = System.get_env("XDG_CONFIG_HOME") || Path.join(home, ".config")

    [
      System.get_env("GIT_CONFIG_GLOBAL"),
      Path.join(home, ".gitconfig"),
      Path.join(xdg, "git/config")
    ]
    |> Enum.reject(&(&1 in [nil, "", "/dev/null"]))
    |> read(home, [], [])
    |> Enum.filter(&File.exists?/1)
    |> Enum.uniq()
  end

  @doc "The value of `section.name` (lower case) in the user's own git settings, or nil."
  @spec setting(String.t(), String.t()) :: String.t() | nil
  def setting(section, name) do
    values =
      for file <- Enum.reverse(files()), {^section, ^name, value} <- settings(file), do: value

    List.last(values)
  end

  # `read` holds the settings files read so far, so ones that include each other end.
  defp read([], _home, read, named), do: read ++ named

  defp read([file | rest], home, read, named) do
    if file in read do
      read(rest, home, read, named)
    else
      settings = settings(file)
      included = for {"include", "path", path} <- settings, do: expand(path, file, home)
      more = for {_, _, path} = setting <- settings, names?(setting), do: public(path, file, home)
      read(included ++ rest, home, [file | read], more ++ named)
    end
  end

  defp names?({"core", name, _}), do: name in ~w(excludesfile attributesfile hookspath)
  defp names?({"commit", "template", _}), do: true
  defp names?({"gpg", name, _}), do: name in ~w(allowedsignersfile revocationfile)
  defp names?({"user", "signingkey", "key::" <> _}), do: false
  defp names?({"user", "signingkey", path}), do: String.contains?(path, "/")
  defp names?(_setting), do: false

  defp public(path, file, home) do
    path = expand(path, file, home)
    # A private key's own name is what is set as often as its `.pub`.
    if File.regular?(path <> ".pub"), do: path <> ".pub", else: unless_key(path)
  end

  defp unless_key(path) do
    if private_key?(path), do: path <> ".pub", else: path
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp private_key?(path) do
    case File.open(path, [:read], &IO.binread(&1, 64)) do
      {:ok, "-----BEGIN" <> _} -> true
      _ -> false
    end
  end

  defp expand("~/" <> rest, _file, home), do: Path.join(home, rest)
  defp expand(path, file, _home), do: Path.expand(path, Path.dirname(file))

  # `{section, name, value}` of each setting, the names in lower case and without the
  # subsection: enough of the format to find paths, which git itself then reads.
  # sobelow_skip ["Traversal.FileModule"]
  defp settings(file) do
    case File.read(file) do
      {:ok, text} ->
        text
        |> String.split(["\r\n", "\n"])
        |> Enum.reduce({"", []}, fn line, {section, settings} ->
          {section, line} = section(String.trim(line), section)

          case Regex.run(~r/^([A-Za-z][A-Za-z0-9-]*)\s*=\s*(.*)$/, line) do
            [_, name, value] ->
              {section, [{section, String.downcase(name), value(value)} | settings]}

            nil ->
              {section, settings}
          end
        end)
        |> elem(1)

      _ ->
        []
    end
  end

  # A header, after which a setting may follow on the same line.
  defp section("[" <> _ = line, section) do
    case Regex.run(~r/^\[\s*([A-Za-z0-9.-]+)[^\]]*\]\s*(.*)$/, line) do
      [_, name, rest] -> {name |> String.downcase() |> included(), rest}
      nil -> {section, ""}
    end
  end

  defp section(line, section), do: {section, line}

  defp included("includeif"), do: "include"
  defp included(name), do: name

  defp value("\"" <> _ = quoted) do
    case Regex.run(~r/^"((?:[^"\\]|\\.)*)"/, quoted) do
      [_, inner] -> String.replace(inner, ~r/\\(.)/, "\\1")
      nil -> quoted
    end
  end

  defp value(plain),
    do: plain |> String.split([" #", " ;", "\t#", "\t;"]) |> hd() |> String.trim()
end
