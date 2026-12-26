defmodule HalC2.PortableSessionsPropTest do
  @moduledoc """
  A carried session placed in a project that is, or was, reached through a symlink.
  Whatever spelling of the source folder each record holds, the copy names the
  destination as the agent records it (Claude and Pi the real folder, Codex the root
  as given), leaves every other directory alone, and is where the agent looks.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.PortableSessions

  @moduletag timeout: :infinity

  @variables ~w(CLAUDE_CONFIG_DIR CODEX_HOME PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR)
  @name "rollout.jsonl"

  property "a copy names the destination the way its agent records it",
    numtests: HalC2.Prop.numtests(100) do
    forall {driver, from_linked, to_linked, records} <-
             {oneof(["claudeAgent", "codex", "pi"]), boolean(), boolean(),
              non_empty(list(record()))} do
      # Short: the folders below name these paths, and a file name has a limit.
      root = Path.join(System.tmp_dir!(), "pp-#{System.unique_integer([:positive])}")
      previous = for name <- @variables, do: {name, System.get_env(name)}
      System.put_env("CLAUDE_CONFIG_DIR", Path.join(root, "claude"))
      System.put_env("CODEX_HOME", Path.join(root, "codex"))
      System.put_env("PI_CODING_AGENT_DIR", Path.join(root, "pi"))
      System.delete_env("PI_CODING_AGENT_SESSION_DIR")

      try do
        from = project(root, "a", from_linked)
        to = project(root, "b", to_linked)
        cwds = for record <- records, do: recorded(record, from)

        session = %{
          "driver" => driver,
          "providerThreadId" => "pt",
          "nativeId" => "s1",
          "cwd" => from.spelled,
          "realCwd" => from.real,
          "files" => [
            %{"fileName" => @name, "data" => Enum.map_join(cwds, &line(driver, &1))}
          ]
        }

        {%{"carriedSession" => %{"path" => path}}, []} =
          PortableSessions.place(session, to.spelled, %{}, "shop")

        dest = if driver == "codex", do: to.spelled, else: to.real
        expected = for record <- records, do: expected(record, from, dest)

        placed =
          for text <- path |> File.read!() |> String.split("\n", trim: true),
              do: cwd(driver, JSON.decode!(text))

        equals({placed, Path.dirname(path)}, {expected, folder(driver, root, to)})
      after
        for {name, value} <- previous,
            do: if(value, do: System.put_env(name, value), else: System.delete_env(name))

        File.rm_rf!(root)
      end
    end
  end

  # A recorded directory: the project under either spelling, a sibling whose name
  # starts the same, or somewhere else; and how far below it.
  defp record do
    {oneof([:spelled, :real, :sibling, :elsewhere]), list(oneof(["lib", "web", "café"]))}
  end

  defp project(root, side, linked?) do
    dir = Path.join([root, side, "shop"])
    File.mkdir_p!(dir)
    {real, 0} = System.cmd("pwd", ["-P"], cd: dir)
    real = String.trim_trailing(real)

    spelled =
      if linked? do
        link = Path.join([root, side, "link"])
        File.ln_s!(dir, link)
        link
      else
        real
      end

    %{spelled: spelled, real: real}
  end

  defp recorded({:spelled, below}, from), do: join(from.spelled, below)
  defp recorded({:real, below}, from), do: join(from.real, below)
  defp recorded({:sibling, below}, from), do: join(from.real <> "-old", below)
  defp recorded({:elsewhere, below}, _from), do: join("/elsewhere", below)

  defp expected({kind, below}, _from, dest) when kind in [:spelled, :real], do: join(dest, below)
  defp expected(record, from, _dest), do: recorded(record, from)

  defp join(base, below), do: Enum.join([base | below], "/")

  defp line("codex", cwd),
    do: JSON.encode!(%{"type" => "turn_context", "payload" => %{"cwd" => cwd}}) <> "\n"

  defp line("pi", cwd), do: JSON.encode!(%{"type" => "session", "cwd" => cwd}) <> "\n"
  defp line("claudeAgent", cwd), do: JSON.encode!(%{"type" => "user", "cwd" => cwd}) <> "\n"

  defp cwd("codex", %{"payload" => %{"cwd" => cwd}}), do: cwd
  defp cwd(_driver, %{"cwd" => cwd}), do: cwd

  defp folder("codex", root, _to), do: Path.join(root, "codex")

  defp folder("claudeAgent", root, to),
    do: Path.join([root, "claude", "projects", String.replace(to.real, ~r/[^A-Za-z0-9]/, "-")])

  defp folder("pi", root, to) do
    name = "--" <> (to.real |> String.trim_leading("/") |> String.replace("/", "-")) <> "--"
    Path.join([root, "pi", "sessions", name])
  end
end
