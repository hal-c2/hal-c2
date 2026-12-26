defmodule HalC2.PortableSessionsPropTest do
  @moduledoc """
  A carried session placed in a project that is, or was, reached through a symlink.
  Whatever spelling of the source folder each record holds, the copy names the
  destination as the agent records it (Claude and Pi the real folder, Codex the root
  as given), leaves every other directory alone, and is where the agent looks.

  And a Codex rollout, whichever of its files Codex has left and wherever it keeps them:
  it is carried whole or not at all, and neither machine's own files change.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.AgentSessions
  alias HalC2.PortableSessions
  alias HalC2.StreamState

  @moduletag timeout: :infinity

  @variables ~w(CLAUDE_CONFIG_DIR CODEX_HOME PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR)
  @name "rollout.jsonl"
  @day "sessions/2026/09/26"
  @rollout "rollout-2026-09-26T10-00-00-abc.jsonl"

  property "a copy names the destination the way its agent records it",
    numtests: HalC2.Prop.numtests(100) do
    forall {driver, from_linked, to_linked, records} <-
             {oneof(["claudeAgent", "codex", "pi"]), boolean(), boolean(),
              non_empty(list(record()))} do
      in_homes(fn root ->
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
      end)
    end
  end

  property "a Codex rollout is carried whole or not at all, and no file of either machine changes",
    numtests: HalC2.Prop.numtests(100) do
    forall {source, dest, sizes, archived} <-
             {rollout(), oneof([:none, :plain, :packed]), non_empty(list(range(0, 40_000))),
              boolean()} do
      in_homes(fn root ->
        from = project(root, "a", false).real
        to = project(root, "b", false).real
        text = Enum.map_join(sizes, &rollout_line(from, &1))

        System.put_env("CODEX_HOME", Path.join(root, "codex-a"))
        folder = if archived, do: "archived_sessions", else: @day
        write(Path.join([root, "codex-a", folder, @rollout]), source, text)
        kept = files(Path.join(root, "codex-a"))
        carried = carry(from, Path.join(root, "unpacked"))

        System.put_env("CODEX_HOME", Path.join(root, "codex-b"))
        own = Path.join([root, "codex-b", @day, @rollout])
        write(own, dest, "its own\n")
        there = files(Path.join(root, "codex-b"))
        moved = Enum.map_join(sizes, &rollout_line(to, &1))

        placed =
          with {:ok, session} <- carried do
            {%{"carriedSession" => %{"path" => ^own}}, []} =
              PortableSessions.place(session, to, %{}, "shop")

            files(Path.join(root, "codex-b"))
          end

        expected =
          cond do
            match?({:cut, _}, source) -> {:error, :damaged}
            dest == :none -> %{own => moved}
            true -> there
          end

        equals(
          {placed, files(Path.join(root, "codex-a")), files(Path.join(root, "unpacked"))},
          {expected, kept, %{}}
        )
      end)
    end
  end

  # What Codex has of a rollout: the plain file, the compressed one, both while it is
  # still compressing (what it wrote so far of it), or a compressed one cut short.
  defp rollout do
    oneof([:plain, :packed, {:both, float(0.0, 1.0)}, {:cut, float(0.0, 0.999)}])
  end

  defp write(_path, :none, _text), do: :ok

  defp write(path, form, text) do
    File.mkdir_p!(Path.dirname(path))
    packed = IO.iodata_to_binary(:zstd.compress(text))
    part = &binary_part(packed, 0, trunc(byte_size(packed) * &1))
    if form == :plain or match?({:both, _}, form), do: File.write!(path, text)

    case form do
      :plain -> :ok
      :packed -> File.write!(path <> ".zst", packed)
      {_, share} -> File.write!(path <> ".zst", part.(share))
    end
  end

  # The session as a thread file carries it, by way of the folder `scratch`.
  defp carry(cwd, scratch) do
    thread = %{"id" => "pt", "driver" => "codex", "nativeThreadRef" => %{"nativeId" => "abc"}}
    state = %StreamState{entities: %{"provider-thread" => %{"pt" => thread}}}

    %{"files" => [{name, source}]} =
      session =
      PortableSessions.export(state, %{"id" => "t", "activeProviderThreadId" => "pt"}, cwd)

    with {:ok, data} <- carried_data(source, scratch),
         do: {:ok, %{session | "files" => [%{"fileName" => name, "data" => data}]}}
  end

  defp carried_data({:compressed, path}, scratch) do
    File.mkdir_p!(scratch)
    to = Path.join(scratch, "rollout")

    with :ok <- AgentSessions.unpack(path, to) do
      data = File.read!(to)
      File.rm!(to)
      {:ok, data}
    end
  end

  defp carried_data(path, _scratch), do: File.read(path)

  defp files(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {path, File.read!(path)}
  end

  # Text that does not compress away, so a rollout is read over several pieces.
  defp rollout_line(cwd, size) do
    said = noise(size)

    JSON.encode!(%{"type" => "turn_context", "payload" => %{"cwd" => cwd, "said" => said}}) <>
      "\n"
  end

  defp noise(size) do
    for(n <- 0..div(size, 44), do: Base.encode64(:crypto.hash(:sha256, <<size::32, n::32>>)))
    |> IO.iodata_to_binary()
  end

  # Runs `fun` with every agent's home in a folder of its own, which goes with it.
  defp in_homes(fun) do
    # Short: the folders of a session name these paths, and a file name has a limit.
    root = Path.join(System.tmp_dir!(), "pp-#{System.unique_integer([:positive])}")
    previous = for name <- @variables, do: {name, System.get_env(name)}
    System.put_env("CLAUDE_CONFIG_DIR", Path.join(root, "claude"))
    System.put_env("CODEX_HOME", Path.join(root, "codex"))
    System.put_env("PI_CODING_AGENT_DIR", Path.join(root, "pi"))
    System.delete_env("PI_CODING_AGENT_SESSION_DIR")

    try do
      fun.(root)
    after
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))

      File.rm_rf!(root)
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
