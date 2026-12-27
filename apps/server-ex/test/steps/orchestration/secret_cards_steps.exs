defmodule HalC2.Steps.Orchestration.SecretCards do
  @moduledoc """
  Steps for the secret cards of `features/mc/orchestration/mcp-server.feature`: the agent
  of "caller" asks with `request_secret` over MCP, and the user answers as a client does.

  `context.asking` holds the calls still waiting, in the order they were made,
  `context.wanted` the last call's arguments, `context.value` what the user enters and
  `context.saved` the answer the agent got.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  require Logger

  alias HalC2.{SecretFiles, StreamState}
  alias HalC2.Test.{KeptValues, Mc, Wait}
  alias HalC2.Test.Mc.World

  @thread "caller"
  @day_ms :timer.hours(24)
  @first_line "the scenario's log is kept from here"

  # --- a private file ----------------------------------------------------------------

  step "an agent needs a token for a command-line tool", context do
    context
    |> ready()
    |> Map.put(:wanted, %{"label" => "Forge token", "reason" => "push the branch"})
    |> Map.put(:value, " tok_never-in-chat \"1\" ")
  end

  step "it asks for a secret to be delivered as a file", context do
    context = Map.update!(context, :wanted, &Map.put(&1, "delivery", "file"))
    Map.put(context, :asking, [ask(context, context.wanted)])
  end

  step "the card tells the user the value stays out of chat, in a private file this agent's commands can read for 24 hours",
       context do
    question = question(context, card(context, "Forge token"))
    assert %{"header" => "Forge token", "secret" => true} = question
    assert question["question"] =~ "push the branch"

    assert question["question"] =~
             "The value stays out of chat, in a private file this agent's commands can read for 24 hours."

    context
  end

  step "saving it gives the agent only the path of a file only the user's account can read",
       context do
    context = save(context, "Forge token")
    refute inspect(context.saved) =~ "never-in-chat"
    assert_private_file(context.saved["path"], context.value)
    context
  end

  step "the value leaves the secret store, and the file is removed 24 hours after it was made",
       context do
    secrets = Path.dirname(SecretFiles.root())

    assert [context.saved["path"]] ==
             for(
               path <- Path.wildcard(Path.join(secrets, "**"), match_dot: true),
               File.regular?(path),
               File.read!(path) =~ "never-in-chat",
               do: path
             )

    assert_removed_after_a_day(context.saved["path"])
    context
  end

  step "the transcript never holds the value", context do
    # The question is found where the value is not, so the search does look there.
    assert "events.patch" in KeptValues.places(context.mc.home, context.wanted["reason"])
    assert KeptValues.places(context.mc.home, "never-in-chat", [SecretFiles.root()]) == []
    context
  end

  step "an agent asked for a secret delivered as a file and the user saved it", context do
    context = context |> ready() |> Map.put(:value, "first-value")

    wanted = %{"label" => "Forge token", "reason" => "push", "delivery" => "file"}

    context
    |> Map.merge(%{wanted: wanted, asking: [ask(context, wanted)]})
    |> save("Forge token")
  end

  step "the agent repeats the same request", context do
    assert {:ok, answer} = at_once(context, context.wanted)
    Map.put(context, :repeated, answer)
  end

  step "it is given the same file path", context do
    assert %{"status" => "saved", "path" => path} = context.repeated
    assert path == context.saved["path"]
    assert File.read!(path) == context.value
    assert length(cards(context)) == 1
    context
  end

  # --- several, and where to sign in ----------------------------------------------------

  step "an agent needs three credentials the user copied as three lines", context do
    context |> ready() |> Map.put(:lines, ["User name", "Password", "Recovery code"])
  end

  step "it asks the user for them", context do
    asking = for label <- context.lines, do: ask(context, %{"label" => label, "reason" => "go"})
    Map.put(context, :asking, asking)
  end

  step "the thread shows three cards, one labelled for each credential", context do
    for label <- context.lines do
      assert question(context, card(context, label))["header"] == label
    end

    assert context |> cards() |> Enum.map(& &1["secret"]["label"]) |> Enum.sort() ==
             Enum.sort(context.lines)

    context
  end

  step "a single request naming more than one value is refused", context do
    for wanted <- [
          %{"label" => Enum.join(context.lines, "\n"), "reason" => "go"},
          %{"label" => context.lines, "reason" => "go"},
          %{"labels" => context.lines, "reason" => "go"},
          %{"label" => "All", "reason" => "go", "secrets" => context.lines}
        ] do
      assert {:error, "invalid_request", _} =
               at_once(context, wanted)
    end

    assert length(cards(context)) == 3
    context
  end

  step "an agent signing a CLI in asks for the code with the sign-in address {string}",
       %{args: [url]} = context do
    context = ready(context)
    wanted = %{"label" => "Sign-in code", "reason" => "sign the CLI in", "signInUrl" => url}
    Map.merge(context, %{wanted: wanted, asking: [ask(context, wanted)]})
  end

  # The button is the client's; the MC gives the card the address it opens.
  step ~r/^the card offers "Open (?<host>[^"]+)"$/, %{args: [host]} = context do
    question = question(context, card(context, "Sign-in code"))
    assert URI.parse(question["signInUrl"]).host == host
    context
  end

  step "the full address is shown as text the user can copy", context do
    question = question(context, card(context, "Sign-in code"))
    assert question["question"] =~ "Sign in at: " <> context.wanted["signInUrl"]
    context
  end

  step "an address that is not http or https is refused", context do
    for url <- ["javascript:alert(1)", "file:///etc/passwd", "auth.example.com/device"] do
      wanted = %{context.wanted | "signInUrl" => url}

      assert {:error, "invalid_request", message} =
               at_once(context, wanted)

      assert message =~ "http or https"
    end

    assert length(cards(context)) == 1
    context
  end

  # --- a pasted secret -------------------------------------------------------------------

  step "the user pasted a pairing code into the thread", context do
    context = ready(context)
    code = "  pasted-7731\r\n\tsecond line "

    context
    |> World.queue_message(@thread, "The pairing code is" <> code)
    |> Map.put(:value, code)
  end

  step "the agent hands the pasted code to the secret tool to save as a file", context do
    wanted = %{
      "label" => "Pairing code",
      "reason" => "pair",
      "delivery" => "file",
      "pastedSecret" => context.value
    }

    assert {:ok, answer} = at_once(context, wanted)
    Map.merge(context, %{wanted: wanted, saved: answer})
  end

  step "the code is saved exactly as pasted to a file only the user's account can read, removed after 24 hours",
       context do
    assert_private_file(context.saved["path"], context.value)
    assert_removed_after_a_day(context.saved["path"])
    context
  end

  step "the agent gets the file's path at once, with no card and no wait", context do
    assert %{"status" => "saved", "path" => _} = context.saved
    refute inspect(context.saved) =~ "pasted-7731"
    assert cards(context) == []
    context
  end

  step "the code is not logged", context do
    log = World.logged(context)
    assert log =~ @first_line
    refute log =~ "pasted-7731"
    context
  end

  step "handing a pasted secret over while asking for a one-use reference is refused", context do
    wanted = %{context.wanted | "delivery" => "reference"}
    kept = File.ls!(SecretFiles.root())

    assert {:error, "invalid_request", message} =
             at_once(context, wanted)

    refute message =~ "pasted-7731"
    assert File.ls!(SecretFiles.root()) == kept
    context
  end

  # --- sudo -----------------------------------------------------------------------------

  # A `sudo` of the scenario's own, first on the PATH of what the agent runs. As the real
  # one does, it wants the password as a line, and `-n` fails rather than ask for it.
  step "sudo on the machine asks for a password", context do
    context = ready(context)
    bin = Mc.tmp_dir(context.mc, "sudo")
    password = Path.join(bin, "password")
    File.write!(password, "hunter-never-shown")

    script(Path.join(bin, "sudo"), """
    printf '%s\\n' "$*" >> #{sh(Path.join(bin, "calls"))}
    if [ "$1" = -n ]; then
      shift
      [ ! -e #{sh(password)} ] || { echo 'sudo: a password is required' >&2; exit 1; }
    elif [ "$1" = -S ]; then
      shift
      if [ "$1" = -p ]; then shift 2; fi
      IFS= read -r given || { echo 'sudo: no password was provided' >&2; exit 1; }
      [ "$given" = "$(cat #{sh(password)})" ] || { echo 'sudo: try again' >&2; exit 1; }
    elif [ -e #{sh(password)} ]; then
      echo 'sudo: a terminal is required to read the password' >&2
      exit 1
    fi
    exec "$@"
    """)

    script(Path.join(bin, "command"), "echo ran >> #{sh(Path.join(bin, "ran"))}")
    Map.merge(context, %{sudo: bin, value: "hunter-never-shown"})
  end

  step "the user asks the agent to run a command with sudo", context do
    Map.put(context, :asking, [Task.async(fn -> run_with_sudo(context) end)])
  end

  step "the agent asks for the password through a card that delivers it as a file", context do
    request = card(context, "sudo password")
    assert request["secret"]["delivery"] == "file"
    assert question(context, request)["question"] =~ "in a private file"
    refute File.exists?(Path.join(context.sudo, "ran"))
    context
  end

  step "sudo reads the password from that file, never from the command line or chat", context do
    context = respond(context, "sudo password")
    [agent] = context.asking
    assert {"", 0} = Task.await(agent, Wait.ms())
    assert File.read!(Path.join(context.sudo, "ran")) == "ran\n"

    calls = File.read!(Path.join(context.sudo, "calls"))
    assert calls =~ "-S"
    refute calls =~ context.value

    assert KeptValues.places(context.mc.home, context.value, [context.sudo, SecretFiles.root()]) ==
             []

    context
  end

  step "on a machine where sudo needs no password the agent asks for nothing and runs the command once",
       context do
    for name <- ~w(password ran calls), do: File.rm!(Path.join(context.sudo, name))
    before = length(cards(context))
    assert {"", 0} = fn -> run_with_sudo(context) end |> Task.async() |> Task.await(Wait.ms())
    assert File.read!(Path.join(context.sudo, "ran")) == "ran\n"
    assert length(cards(context)) == before
    context
  end

  # What an agent does that follows the tool's own words: the check it names, then the
  # command as it is, or with the password's file the way it says.
  defp run_with_sudo(context) do
    {200, %{"result" => %{"tools" => tools}}} = World.mcp(context, @thread, "tools/list")
    %{"description" => text} = Enum.find(tools, &(&1["name"] == "request_secret"))
    assert [[_, check], [_, with_file]] = Regex.scan(~r/`([^`]*sudo[^`]+)`/, text)
    command = sh(Path.join(context.sudo, "command"))

    case shell(context, check) do
      {_, 0} ->
        shell(context, "sudo " <> command)

      _ ->
        {:ok, %{"path" => path}} =
          World.mcp_tool(context, @thread, "request_secret", %{
            "label" => "sudo password",
            "reason" => "install the package"
          })

        with_file
        |> String.replace("<command>", command)
        |> String.replace("<path>", sh(path))
        |> then(&shell(context, &1))
    end
  end

  defp shell(context, line) do
    path = context.sudo <> ":" <> System.get_env("PATH")
    System.cmd("/bin/sh", ["-c", line], env: [{"PATH", path}], stderr_to_stdout: true)
  end

  defp script(path, body) do
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  # --- shared ---------------------------------------------------------------------------

  # Everything the MC says is logged, so a value in it would be found.
  defp ready(context) do
    level = Logger.level()
    Logger.configure(level: :debug)
    ExUnit.Callbacks.on_exit(fn -> Logger.configure(level: level) end)
    Mc.ensure(SecretFiles)
    context = World.capture_log(context)
    Logger.debug(@first_line)
    context
  end

  defp ask(context, wanted),
    do: Task.async(fn -> World.mcp_tool(context, @thread, "request_secret", wanted) end)

  # A call that must not open a card: one that does waits for the user, and fails here.
  defp at_once(context, wanted) do
    call = ask(context, wanted)

    case Task.yield(call, Wait.ms()) || Task.shutdown(call, :brutal_kill) do
      {:ok, answer} -> answer
      nil -> flunk("the call waited for the user: #{inspect(Map.delete(wanted, "pastedSecret"))}")
    end
  end

  defp save(context, label) do
    context = respond(context, label)
    [call | waiting] = context.asking
    assert {:ok, %{"status" => "saved"} = saved} = Task.await(call, Wait.ms())
    Map.merge(context, %{asking: waiting, saved: saved})
  end

  # As a client answers any question.
  defp respond(context, label) do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => card(context, label)["id"],
        "answers" => %{"secret" => context.value}
      })

    assert {:ok, _} = reply
    context
  end

  defp cards(context) do
    context
    |> World.state(@thread)
    |> StreamState.list("runtime-request")
    |> Enum.filter(& &1["secret"])
  end

  defp card(context, label) do
    pending = &(&1["status"] == "pending" and &1["secret"]["label"] == label)

    context
    |> World.await_state(@thread, fn state ->
      state |> StreamState.list("runtime-request") |> Enum.any?(pending)
    end)
    |> StreamState.list("runtime-request")
    |> Enum.find(pending)
  end

  defp question(context, request) do
    [question] =
      for %{"requestId" => id, "questions" => questions} <-
            context |> World.state(@thread) |> StreamState.list("turn-item"),
          id == request["id"],
          question <- questions,
          do: question

    question
  end

  defp assert_private_file(path, value) do
    assert File.read!(path) == value
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700
  end

  defp assert_removed_after_a_day(path) do
    [made, _] = path |> Path.basename() |> String.split("-")
    made = String.to_integer(made)
    assert abs(made - File.stat!(path, time: :posix).mtime * 1000) < 5_000

    SecretFiles.sweep(made + @day_ms - 1)
    assert File.exists?(path)
    SecretFiles.sweep(made + @day_ms)
    refute File.exists?(path)
  end
end
