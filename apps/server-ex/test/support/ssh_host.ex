defmodule HalC2.Test.SshHost do
  @moduledoc """
  A stand-in git host whose SSH says what a test has it say, and whose HTTPS addresses
  lead where the test has them lead, for real `git clone`s of repositories looked up with
  a stand-in `glab`. No SSH, host CLI or credential of the machine is asked.
  """

  @doc "The host's name."
  def host, do: "gitlab.example.com"

  @doc "The addresses `glab` gives for `name`."
  def ssh_url(name), do: "git@#{host()}:#{name}.git"
  def https_url(name), do: "https://#{host()}/#{name}"

  @doc """
  Writes the stand-ins under `dir`: `%{glab, gh, log, config}`, the commands, the file
  that gets a line for each connection over SSH, and git's configuration for them. SSH
  prints `said` and fails; `https` is what `https://gitlab.example.com/` stands for. `gh`
  only knows that the user prefers SSH.
  """
  def write(dir, said, https) do
    File.mkdir_p!(dir)
    log = Path.join(dir, "ssh.log")
    File.write!(Path.join(dir, "said"), said <> "\n")

    ssh =
      script(dir, "ssh", """
      echo "$*" >> "$(dirname "$0")/ssh.log"
      cat "$(dirname "$0")/said" >&2
      exit 255
      """)

    glab =
      script(dir, "glab", """
      printf '{"path_with_namespace":"%s","web_url":"https://#{host()}/%s",' "$3" "$3"
      printf '"ssh_url_to_repo":"git@#{host()}:%s.git"}' "$3"
      """)

    gh = script(dir, "gh", ~s([ "$*" = "config get git_protocol" ] && echo ssh))

    config = %{
      "core.sshCommand" => ssh,
      # Or git asks the command which ssh it is.
      "ssh.variant" => "ssh",
      "url.#{https}.insteadOf" => "https://#{host()}/"
    }

    %{glab: glab, gh: gh, log: log, config: config}
  end

  @doc "How often git connected over SSH."
  def connections(%{log: log}) do
    case File.read(log) do
      {:ok, lines} -> lines |> String.split("\n", trim: true) |> length()
      _ -> 0
    end
  end

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end
end
