defmodule HalC2.ThreadCommand do
  @moduledoc """
  The thread commands of the command line (`mix hal_c2.thread`, `hal-c2-service thread`),
  after upstream's `t3 thread`, for scripts and terminals that drive threads:

      thread start MESSAGE [--project FOLDER] [--title TITLE]
                           [--access supervised|auto-accept|full]
      thread send THREAD MESSAGE
      thread wait THREAD [--timeout SECONDS]

  `start` launches a thread in the project whose folder holds `--project`, or the current
  directory without it, and prints its id. A quoted `"~/My Project"`, which the shell leaves
  as it is, is in the home folder (upstream #30721). `send` queues a message behind any
  running turn; `wait` waits for the thread's latest run and prints how it ended, exiting 0
  with the reply, 1 with the error of a run that failed or was stopped, and 2 when it waits
  for the user's answer.

  Each command signs in to the running MC for its own length: it asks the MC for an
  outside MCP credential (`HalC2.Mcp.outside/2`, through `POST /api/mcp/outside` with the
  MC's access token) bound to the project and to `--access` (Full by default), calls the
  same thread tools an agent does with it, and revokes it when it ends, however it ends.
  """

  @usage "usage: thread start MESSAGE [--project FOLDER] [--title TITLE] " <>
           "[--access supervised|auto-accept|full] | " <>
           "send THREAD MESSAGE | wait THREAD [--timeout SECONDS]"

  @access %{
    "supervised" => "approval-required",
    "auto-accept" => "auto-accept-edits",
    "full" => "full-access"
  }

  @doc "The release's entry point: prints the outcome and exits with its status."
  def main(argv) do
    {:ok, _} = Application.ensure_all_started(:inets)

    case run(argv) do
      {:ok, lines, status} ->
        Enum.each(lines, &IO.puts/1)
        if status != 0, do: System.halt(status)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc """
  Runs `argv` as typed in `cwd`: `{:ok, lines, exit_status}`, or why not. `observe`
  sees each sign-in: called with `{:signed_in, authorization}` and
  `{:signed_out, authorization}`.
  """
  @spec run([String.t()], String.t(), (term -> any)) ::
          {:ok, [String.t()], non_neg_integer} | {:error, String.t()}
  def run(argv, cwd \\ File.cwd!(), observe \\ fn _ -> :ok end) do
    with {:ok, argv} <- HalC2.Paths.take_home_flags(argv),
         {:ok, request} <- parse(argv),
         {:ok, base, token} <- HalC2.Web.local_mc(),
         {:ok, mcp} <-
           sign_in(base, token, folder(request, cwd), request[:access] || "full-access") do
      observe.({:signed_in, mcp["authorization"]})

      try do
        perform(request, mcp)
      after
        sign_out(base, token, mcp)
        observe.({:signed_out, mcp["authorization"]})
      end
    end
  end

  # The folder whose project the command is for.
  defp folder(request, cwd) do
    (request[:project] || "")
    |> HalC2.Paths.expand_home(HalC2.Paths.user_home())
    |> Path.expand(cwd)
  end

  defp parse(["start" | args]) do
    case OptionParser.parse(args, strict: [project: :string, title: :string, access: :string]) do
      {opts, [message], []} ->
        with {:ok, access} <- access(opts[:access]) do
          request = %{command: :start, message: message, title: opts[:title], access: access}
          {:ok, Map.put(request, :project, opts[:project])}
        end

      _ ->
        {:error, @usage}
    end
  end

  defp parse(["send", thread, message]),
    do: {:ok, %{command: :send, thread: thread, message: message}}

  defp parse(["wait" | args]) do
    case OptionParser.parse(args, strict: [timeout: :integer]) do
      {opts, [thread], []} -> {:ok, %{command: :wait, thread: thread, timeout: opts[:timeout]}}
      _ -> {:error, @usage}
    end
  end

  defp parse(_argv), do: {:error, @usage}

  defp access(nil), do: {:ok, nil}

  defp access(name) do
    case @access[name] do
      nil -> {:error, "--access is one of supervised, auto-accept or full."}
      mode -> {:ok, mode}
    end
  end

  defp perform(%{command: :start} = request, mcp) do
    title = request.title || title(request.message)

    with {:ok, result} <-
           tool(mcp, "hal_c2_thread_launch", %{"title" => title, "message" => request.message}),
         do: {:ok, [result["threadId"]], 0}
  end

  defp perform(%{command: :send} = request, mcp) do
    with {:ok, result} <-
           tool(mcp, "hal_c2_thread_send", %{
             "threadId" => request.thread,
             "message" => request.message,
             "mode" => "queue"
           }),
         do: {:ok, [result["messageId"]], 0}
  end

  defp perform(%{command: :wait} = request, mcp) do
    arguments =
      if request.timeout,
        do: %{"threadId" => request.thread, "timeoutMs" => request.timeout * 1000},
        else: %{"threadId" => request.thread, "timeoutMs" => 3_600_000}

    with {:ok, result} <- tool(mcp, "hal_c2_thread_wait", arguments) do
      cond do
        result["pendingRequest"] != nil ->
          {:ok, ["The thread waits for your answer."], 2}

        result["timedOut"] ->
          {:error, "The thread was still running when the wait ended."}

        result["status"] in ["failed", "interrupted", "cancelled", "rolled_back"] ->
          {:ok, [result["failure"] || "The run ended: #{ended(result["status"])}."], 1}

        true ->
          with {:ok, reply} <- reply(mcp, request.thread), do: {:ok, [reply], 0}
      end
    end
  end

  @title_units 80

  # The message's first line, cut as Upstream #29563 cuts it: at most 80 UTF-16 units with
  # the "…", and never through a character.
  defp title(message) do
    line = message |> String.trim() |> String.split(~r/\R/, parts: 2) |> hd() |> String.trim()
    if units(line) <= @title_units, do: line, else: cut(line, @title_units - 1) <> "…"
  end

  defp cut(line, room) do
    line
    |> String.graphemes()
    |> Enum.reduce_while({"", room}, fn grapheme, {kept, room} ->
      left = room - units(grapheme)
      if left < 0, do: {:halt, {kept, room}}, else: {:cont, {kept <> grapheme, left}}
    end)
    |> elem(0)
    |> String.trim_trailing()
  end

  defp units(text), do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

  defp ended("failed"), do: "a failure"
  defp ended("rolled_back"), do: "rolled back"
  defp ended(status), do: status

  # The thread's last message, when it is the agent's: how many messages there are, then
  # the last one.
  defp reply(mcp, thread) do
    with {:ok, %{"thread" => %{"totalItems" => total}}} <-
           tool(mcp, "hal_c2_thread_read", %{"threadId" => thread, "limit" => 1}),
         {:ok, %{"items" => items}} <-
           tool(mcp, "hal_c2_thread_read", %{
             "threadId" => thread,
             "afterPosition" => total - 2,
             "limit" => 1
           }) do
      case items do
        [%{"type" => "assistant_message", "text" => text}] -> {:ok, text}
        _ -> {:ok, ""}
      end
    end
  end

  defp sign_in(base, token, folder, access) do
    case post(base, token, "/api/mcp/outside", %{"folder" => folder, "access" => access}) do
      {:ok, 200, body} ->
        {:ok, body}

      {:ok, _status, body} ->
        {:error, body["message"] || "The MC refused to sign the command in."}

      {:error, reason} ->
        {:error, "The MC at #{base} did not reply: #{inspect(reason)}"}
    end
  end

  defp sign_out(base, token, mcp),
    do: post(base, token, "/api/mcp/outside/revoke", %{"authorization" => mcp["authorization"]})

  # One MCP tool call: `{:ok, structuredContent}`, or the tool's error as the message.
  defp tool(mcp, name, arguments) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => arguments}
    }

    http =
      {~c"#{mcp["url"]}", [{~c"authorization", ~c"#{mcp["authorization"]}"}],
       ~c"application/json", JSON.encode!(request)}

    case :httpc.request(:post, http, [timeout: :infinity], body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} ->
        case JSON.decode!(body) do
          %{"result" => %{"isError" => true, "content" => [%{"text" => text} | _]}} ->
            case JSON.decode(text) do
              {:ok, %{"message" => message}} -> {:error, message}
              _ -> {:error, text}
            end

          %{"result" => %{"structuredContent" => result}} ->
            {:ok, result}

          %{"error" => %{"message" => message}} ->
            {:error, message}
        end

      {:ok, {{_, status, _}, _, _}} ->
        {:error, "The MC refused #{name} (HTTP #{status})."}

      {:error, reason} ->
        {:error, "The MC did not reply to #{name}: #{inspect(reason)}"}
    end
  end

  defp post(base, token, path, body) do
    http =
      {~c"#{base}#{path}", [{~c"authorization", ~c"Bearer #{token}"}], ~c"application/json",
       JSON.encode!(body)}

    case :httpc.request(:post, http, [timeout: 10_000], body_format: :binary) do
      {:ok, {{_, status, _}, _, reply}} ->
        {:ok, status,
         case(JSON.decode(reply),
           do: (
             {:ok, %{} = map} -> map
             _ -> %{}
           )
         )}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Signs an outside agent in for `folder`'s project at `access`, in the MC: the credential
  as `%{"url", "authorization", "projectId"}`, or why not. The project is the one whose
  folder is `folder` or holds it, the deepest when several do; from a git worktree outside
  its project's folder, the project of the repository's main checkout. When the worktree
  and the checkout it belongs to are both projects, it is refused naming them.
  """
  @spec outside(map) :: {:ok, map} | {:error, String.t()}
  def outside(%{"folder" => folder, "access" => access}) when is_binary(folder) do
    folder = Path.expand(folder)

    if access not in HalC2.Mcp.access_ceilings() do
      {:error, "The access is one of #{Enum.join(HalC2.Mcp.access_ceilings(), ", ")}."}
    else
      case candidates(folder) do
        [] ->
          {:error, "No project of this MC holds #{folder}."}

        [project] ->
          %{url: url, authorization: authorization} = HalC2.Mcp.outside(project["id"], access)
          {:ok, %{"url" => url, "authorization" => authorization, "projectId" => project["id"]}}

        several ->
          names = Enum.map_join(several, ", ", &"#{&1["title"]} (#{&1["workspaceRoot"]})")

          {:error,
           "#{folder} belongs to several projects: #{names}. " <>
             "Run the command from the folder of the one you mean."}
      end
    end
  end

  def outside(_request), do: {:error, "A sign-in names the folder and the access."}

  # The projects `folder` can mean: the deepest holding it, and, when it is a git worktree
  # kept outside its project's folder, the deepest holding the repository's main checkout.
  # One when they agree or only one exists; two when the worktree is a project of its own
  # beside the one it belongs to.
  defp candidates(folder) do
    stored = HalC2.Projects.stored()

    [folder, main_checkout(folder)]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&physical/1)
    |> Enum.map(&deepest_holding(stored, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1["id"])
  end

  defp deepest_holding(projects, folder) do
    projects
    |> Enum.filter(fn project ->
      root = physical(project["workspaceRoot"] || "/nonexistent")
      folder == root or String.starts_with?(folder, root <> "/")
    end)
    |> Enum.max_by(&String.length(&1["workspaceRoot"]), fn -> nil end)
  end

  # `path` with its symlinks resolved, as git names the folders it reports; a folder named
  # through a link (`~/tmp` on another drive, say) is the project's all the same.
  # A symlink loop stops after as many links as the kernel follows (ELOOP) and keeps
  # the path as named from there.
  defp physical(path, hops \\ 40) do
    path
    |> Path.expand()
    |> Path.split()
    |> Enum.reduce("/", &resolve(Path.join(&2, &1), hops))
  end

  defp resolve(path, 0), do: path

  defp resolve(path, hops) do
    case File.read_link(path) do
      {:ok, target} -> physical(Path.expand(target, Path.dirname(path)), hops - 1)
      _ -> path
    end
  end

  # The folder of the checkout that owns the repository `folder` is in, whether `folder`
  # is that checkout or one of its linked worktrees; nil outside git.
  defp main_checkout(folder) do
    with true <- File.dir?(folder),
         {:ok, common} <-
           HalC2.Git.ok(folder, ["rev-parse", "--path-format=absolute", "--git-common-dir"]),
         common = HalC2.Git.path(common),
         true <- Path.basename(common) == ".git" do
      Path.dirname(common)
    else
      _ -> nil
    end
  end
end
