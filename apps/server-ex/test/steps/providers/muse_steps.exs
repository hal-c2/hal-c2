defmodule HalC2.Steps.Providers.Muse do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/providers/muse.feature`. The MC runs Muse Code over the Muse
  Session Protocol (`HalC2.Muse`, `HalC2.Muse.ThreadRuntime`); the scripted fake
  host (`fake_muse_msp.py`, through `HalC2.Test.FakeAcp.install_muse/3`) is the
  user's `muse`, sessions and all.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @turns [
    %{"match" => "run a command", "steps" => [%{"shell" => "npm test"}, %{"text" => "Ran it."}]},
    %{
      "match" => "run two commands",
      "steps" => [
        %{"shell" => "npm test"},
        %{"shell" => "npm run lint"},
        %{"text" => "Ran both."}
      ]
    },
    %{
      "match" => "run a guarded command",
      "steps" => [%{"shell" => "npm test", "requirements" => 2}, %{"text" => "Ran it."}]
    },
    %{
      "match" => "edit a file",
      "steps" => [%{"edit" => "src/app.ts"}, %{"text" => "Edited it."}]
    },
    %{
      "match" => "a guarded workflow command",
      "steps" => [
        %{"childShell" => "make", "approvable" => true, "requirements" => 2},
        %{"text" => "Done."}
      ]
    },
    %{
      "match" => "plan the work",
      "steps" => [
        %{
          "todos" => [
            %{"text" => "Read", "status" => "completed"},
            %{"text" => "Dropped", "status" => "cancelled"},
            %{"text" => "Write", "status" => "inProgress"}
          ]
        },
        %{"text" => "Planned."}
      ]
    },
    %{
      "match" => "delegate the review",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff for bugs\nFocus on app.ts",
            "role" => "reviewer",
            "progress" => "Reading the diff",
            "answer" => "Found one bug in app.ts."
          }
        },
        %{"text" => "Reviewed."}
      ]
    },
    %{
      "match" => "delegate a failing review",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "progress" => "Reading the diff",
            "answer" => "",
            "status" => "failed",
            "failure" => "The reviewer ran out of budget."
          }
        },
        %{"text" => "Gave up."}
      ]
    },
    %{
      "match" => "delegate two reviews",
      "steps" => [
        %{
          "subagents" => [
            %{
              "objective" => "Review app.ts",
              "progress" => "Reading app.ts",
              "answer" => "app.ts is fine."
            },
            %{
              "objective" => "Review api.ts",
              "progress" => "Reading api.ts",
              "answer" => "api.ts has a bug."
            }
          ]
        },
        %{"text" => "Reviewed both."}
      ]
    },
    %{
      "match" => "delegate a quick review",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "progress" => "Read the diff",
            "answer" => "No bugs.",
            "seenEnded" => true
          }
        },
        %{"text" => "Reviewed."}
      ]
    },
    %{
      # Muse names items within a turn, so every turn's subagent has this id.
      "match" => "delegate the named review",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "progress" => "Reading the diff",
            "answer" => "Found nothing.",
            "itemId" => "item-review"
          }
        },
        %{"text" => "Reviewed."}
      ]
    },
    %{
      "match" => "delegate a summarized review",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "answer" => "",
            "summary" => "No bugs."
          }
        },
        %{"text" => "Reviewed."}
      ]
    },
    %{
      "match" => "delegate a review Muse cancels",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "progress" => "Reading the diff",
            "answer" => "",
            "status" => "cancelled"
          }
        },
        %{"text" => "Stopped it."}
      ]
    },
    %{
      "match" => "delegate a review that fails partway",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "answer" => "Found one bug so far.",
            "status" => "failed"
          }
        },
        %{"text" => "Gave up."}
      ]
    },
    %{
      "match" => "delegate a review that stops partway with a reason",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "answer" => "Found one bug so far.",
            "status" => "failed",
            "failure" => "The reviewer ran out of budget."
          }
        },
        %{"text" => "Gave up."}
      ]
    },
    %{
      "match" => "delegate a review Muse stops in the other spelling",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "progress" => "Reading the diff",
            "answer" => "Found one bug so far.",
            "status" => "canceled"
          }
        },
        %{"text" => "Stopped it."}
      ]
    },
    %{
      "match" => "delegate a queued review",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "progress" => "Waiting for a slot",
            "progressStatus" => "queued",
            "answer" => "Found nothing."
          }
        },
        %{"text" => "Reviewed."}
      ]
    },
    %{
      "match" => "delegate a review Muse ends in its own words",
      "steps" => [
        %{
          "subagent" => %{
            "objective" => "Review the diff",
            "progress" => "Reading the diff",
            "answer" => "Found one bug so far.",
            "status" => "timedOut",
            "failure" => "The reviewer ran out of time."
          }
        },
        %{"text" => "Gave up."}
      ]
    },
    %{
      "match" => "a workflow command",
      "steps" => [%{"childShell" => "rm -rf build"}, %{"text" => "Done."}]
    },
    %{
      "match" => "count the context",
      "steps" => [
        %{"text" => "Counted."},
        %{"usage" => %{"inputTokens" => 900, "outputTokens" => 300, "reasoningTokens" => 120}},
        %{"contextAfter" => %{"usedTokens" => 1234, "windowTokens" => 200_000}}
      ]
    },
    %{
      "match" => "count it late",
      "steps" => [
        %{"text" => "Counted."},
        %{"contextAfter" => %{"usedTokens" => 4321, "windowTokens" => 200_000}, "late" => true}
      ]
    },
    %{
      "match" => "a long task",
      "steps" => [%{"text" => "Working on it."}, %{"waitInterrupt" => true}]
    },
    %{
      # Goes on by itself once what it left running ends (SIGCONT), until the next one.
      "match" => "leave the tests running",
      "steps" => [
        %{"text" => "Waiting for the tests."},
        %{
          "ownTurn" => %{
            "held" => true,
            "steps" => [
              %{"text" => "Reading the results."},
              %{"waitInterrupt" => true},
              %{"shell" => "mix test --failed"},
              %{"text" => "All 12 tests passed."}
            ]
          }
        }
      ]
    },
    %{
      "match" => "use the quota",
      "steps" => [
        %{
          "fail" => %{
            "kind" => "modelError",
            "message" => "API error 429: Subscription quota exhausted. (rate_limit_error)",
            "quota" => %{"limitKind" => "tierLimit", "resetsAtMs" => :quota_reset_ms},
            "retryable" => false
          }
        }
      ]
    },
    %{
      "match" => "hit a rate limit",
      "steps" => [
        %{
          "fail" => %{
            "kind" => "modelError",
            "message" => "API error 429: Too many requests. (rate_limit_error)",
            "retryable" => false
          }
        }
      ]
    },
    %{
      "match" => "pick a color",
      "steps" => [
        %{
          "question" => %{
            "header" => "Color",
            "question" => "Pick a color",
            "options" => ~w(red green blue)
          }
        }
      ]
    }
  ]

  # The next 10:45 (UTC): a reset already past is no limit, so it is never today's if gone.
  defp quota_reset_ms do
    now = DateTime.utc_now()
    today = DateTime.new!(DateTime.to_date(now), ~T[10:45:00], "Etc/UTC")
    at = if DateTime.compare(today, now) == :gt, do: today, else: DateTime.add(today, 1, :day)
    DateTime.to_unix(at, :millisecond)
  end

  # HAL-C2's MCP server is up, so a thread's session is offered its tools.
  defp install(context, config \\ %{}, opts \\ []) do
    Mc.ensure(HalC2.Mcp)
    FakeAcp.install_muse(context, config, Keyword.merge([enabled: true, turns: @turns], opts))
  end

  defp muse(context), do: FakeAcp.find(context.providers, "muse")

  # The hosts that served the thread: `muse serve` in the project, not the read-only
  # ones that read the catalog.
  defp thread_starts(context) do
    cwd = World.project(context).root

    Enum.filter(
      FakeAcp.starts(context),
      &(&1["cwd"] == cwd and "serve" in &1["argv"] and "--disable-write" not in &1["argv"])
    )
  end

  defp state(context, title \\ nil) do
    id = World.thread_id(context, title || context.thread)
    HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
  end

  defp replies(context, title \\ nil) do
    for m <-
          context
          |> state(title)
          |> StreamState.list("message")
          |> Enum.sort_by(& &1["createdAt"]),
        m["role"] == "assistant",
        do: m["text"]
  end

  # Sends `text` and waits for its (new) run to finish as `status`.
  defp turn(context, text, status \\ "completed", title \\ nil) do
    before = for run <- StreamState.list(state(context, title), "run"), do: run["id"]
    context = FakeAcp.send_message(context, text, title)

    run =
      World.await_stream(World.thread_id(context, title || context.thread), fn state ->
        Enum.find(
          StreamState.list(state, "run"),
          &(&1["id"] not in before and &1["status"] in ~w(completed failed interrupted))
        )
      end)

    assert run["status"] == status, "run ended #{run["status"]}: #{inspect(run)}"
    context
  end

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true))

  defp session_id(context) do
    state = state(context)
    thread = StreamState.get(state, "thread")[World.thread_id(context, context.thread)]
    provider_thread = StreamState.get(state, "provider-thread")[thread["activeProviderThreadId"]]
    get_in(provider_thread, ["nativeThreadRef", "nativeId"])
  end

  defp received(context, method), do: for(m <- FakeAcp.received(context, method), do: m["params"])

  defp items(context, type),
    do: context |> state() |> StreamState.list("turn-item") |> Enum.filter(&(&1["type"] == type))

  # Muse ran the scenario's one turn in `root`, and was given no other name for it.
  defp assert_turn_ran_in(context, root) do
    assert [%{"cwd" => ^root}] =
             Enum.filter(
               FakeAcp.starts(context),
               &("serve" in &1["argv"] and "--disable-write" not in &1["argv"])
             )

    assert [%{"workspaceRoot" => ^root}] = received(context, "session/start")
    assert [%{"workspaceRoots" => [^root]}] = received(context, "turn/start")
    assert replies(context) == ["Reply to hello Muse after []"]
    context
  end

  # --- enabling and status ---

  step "Muse Code is installed but not enabled", context do
    install(context, %{}, enabled: false)
  end

  step "no Muse Code process is started", context do
    HalC2.Acp.load()
    assert %{"enabled" => false} = FakeAcp.entry("muse")
    assert FakeAcp.starts(context, "muse") == []
    context
  end

  step "the muse command is not installed on the MC", context do
    FakeAcp.services()
    HalC2.Acp.forget("muse")
    missing = Path.join(Mc.tmp_dir(context.mc, "no-muse"), "muse")
    FakeAcp.settings(&put_in(&1, ["providers"], %{"muse" => %{"binaryPath" => missing}}))
    Map.put(context, :provider, "muse")
  end

  step "Muse Code is not offered", context do
    assert context.providers != nil
    assert FakeAcp.find(context.providers, "muse") == nil
    context
  end

  step "the user enables Muse Code", context do
    {_, context} = FakeAcp.open_config(context)
    FakeAcp.enable(context, "muse")
  end

  step "Muse Code is listed as not installed, saying it was not found", context do
    {providers, context} =
      FakeAcp.await_providers(
        context,
        &match?(%{"enabled" => true, "message" => _}, FakeAcp.find(&1, "muse"))
      )

    assert %{"installed" => false, "status" => "error", "message" => message} =
             FakeAcp.find(providers, "muse")

    assert message =~ "not found"
    context
  end

  step "Muse Code is installed but its version check fails", context do
    install(context, %{"versionExit" => 2}, enabled: false)
  end

  step "Muse Code is installed but exits while listing its models", context do
    install(context, %{"modelListExit" => true}, enabled: false)
  end

  step "Muse Code is listed as unavailable, saying it could not list its models", context do
    {providers, context} =
      FakeAcp.await_providers(
        context,
        &match?(%{"enabled" => true, "message" => _}, FakeAcp.find(&1, "muse"))
      )

    assert %{"status" => "error", "message" => message} = FakeAcp.find(providers, "muse")
    assert message =~ "could not list its models"
    context
  end

  step "Muse Code is listed as unavailable, saying it could not be run", context do
    {providers, context} =
      FakeAcp.await_providers(
        context,
        &match?(%{"enabled" => true, "message" => _}, FakeAcp.find(&1, "muse"))
      )

    assert %{"status" => "error", "message" => message} = FakeAcp.find(providers, "muse")
    assert message =~ "could not be run"
    context
  end

  step "the Muse launcher exits nonzero reporting that its installed binary is missing",
       context do
    install(context, %{
      "versionExit" => 1,
      "versionError" => "error: the installed binary is missing: /opt/muse/bin/muse-core"
    })
  end

  step "the MC checks Muse's status", context do
    FakeAcp.probe("muse")
    {_, context} = FakeAcp.open_config(context)
    context
  end

  step "the status says Muse Code has not finished installing and tells the user to run {string} on the host and refresh",
       %{args: [command]} = context do
    assert %{"status" => "error", "message" => message} = muse(context)
    assert message =~ "Muse Code has not finished installing."
    assert message =~ "Run `#{command}` on this machine"
    assert message =~ "refresh its status"
    context
  end

  step "Muse Code offers the model {string}", %{args: [id]} = context do
    # Muse labels it with its id.
    model = %{"modelId" => id, "providerId" => "meta", "displayLabel" => id, "isDefault" => true}
    context |> install(%{"models" => [model]}) |> Map.merge(%{picker_instance: "muse", model: id})
  end

  step "the model is listed as {string}", %{args: [name]} = context do
    assert [%{"slug" => slug, "name" => ^name}] = muse(context)["models"]
    assert slug == context.model
    context
  end

  step "Muse Code is listed with the models from Muse's catalog", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        match?(%{"enabled" => true, "models" => [_ | _]}, FakeAcp.find(providers, "muse"))
      end)

    muse = FakeAcp.find(providers, "muse")
    assert [%{"slug" => "fake/one", "name" => "Fake One"}] = muse["models"]

    # The catalog came from a host that can neither run commands nor write.
    assert [%{"argv" => argv} | _] = FakeAcp.starts(context)
    assert ["serve", "--disable-shell", "--disable-write", "--no-session-log"] = argv
    context
  end

  step "Muse Code is installed and enabled", context do
    install(context)
  end

  step "Muse Code's binary path is set to {string}", %{args: [path]} = context do
    install(context, %{}, path: HalC2.Test.Mc.Host.path(context, path))
  end

  step "the user sends a message to Muse Code", context do
    context = if context[:thread], do: context, else: FakeAcp.thread(context)
    turn(context, "hello Muse")
  end

  step "the turn runs on the user's own Muse Code installation", context do
    assert_runs_on(context, FakeAcp.fake(context).bin)
  end

  step "the project {string} is opened through a symbolic link to its folder",
       %{args: [title]} = context do
    project = World.project(context, title)
    link = Path.join(Mc.tmp_dir(context.mc, "links"), "shop")
    File.ln_s!(project.root, link)

    {:ok, %{"workspaceRoot" => ^link}} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "workspaceRoot" => link
      })

    HalC2.Streams.flush_shell(project.id)
    install(context)
  end

  step "Muse Code runs the turn in the folder the link points to", context do
    assert_turn_ran_in(context, World.project(context).root)
  end

  # This disk tells case apart, so the folder is there under one name only, as macOS
  # lists it, once the project was added under the other.
  step "the project was added as {string} while the folder on disk is {string}",
       %{args: [added, on_disk]} = context do
    root = HalC2.Test.Mc.Host.path(context, added)
    File.mkdir_p!(root)
    World.git!(root, ~w(init -q -b main))
    context = World.create_project(context, "eevee", %{"workspaceRoot" => root})
    File.rename!(root, HalC2.Test.Mc.Host.path(context, on_disk))
    install(context)
  end

  step "the user sends a message to Muse Code in that project", context do
    selection = %{"instanceId" => "muse", "model" => "fake/one"}

    context
    |> World.create_thread("Work", "eevee", %{
      "modelSelection" => selection,
      "runtimeMode" => "full-access"
    })
    |> Map.merge(%{
      thread: "Work",
      assert_ran_in: &assert_turn_ran_in(&1, HalC2.Test.Mc.Host.path(&1, &2))
    })
    |> turn("hello Muse")
  end

  step "that Muse Code binary runs the turn", context do
    assert_runs_on(context, HalC2.Test.Mc.Host.path(context, "/opt/muse/bin/muse"))
  end

  # That binary served the thread from the project, without updating itself, and Muse
  # got the message as a turn in the session HAL-C2 started.
  defp assert_runs_on(context, bin) do
    assert [%{"argv" => argv, "env" => env}] = thread_starts(context)
    assert env["FAKE_BIN"] == bin
    assert env["MUSE_NO_AUTO_UPDATE"] == "1"
    assert ["serve", "--trust-workspace" | _] = argv
    assert [%{"sessionId" => session}] = received(context, "session/start")

    assert [%{"sessionId" => ^session, "input" => [%{"text" => "hello Muse"}]}] =
             received(context, "turn/start")

    assert replies(context) == ["Reply to hello Muse after []"]
    context
  end

  step "a Muse Code thread with history", context do
    context |> install() |> FakeAcp.thread() |> turn("hello Muse")
  end

  step "the MC restarts and the user sends another message", context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    FakeAcp.services()
    turn(context, "hello again")
  end

  # The host the thread's runtime holds dies on its own; the runtime has seen it go
  # once the connection is down and the runtime answered after that.
  step "Muse Code exits and the user sends another message", context do
    [{runtime, _}] =
      Registry.lookup(HalC2.Muse.Registry, World.thread_id(context, context.thread))

    %{conn: conn} = :sys.get_state(runtime)
    ref = Process.monitor(conn)
    [%{"pid" => pid}] = thread_starts(context)
    {_, 0} = System.cmd("kill", ["-9", "#{pid}"])
    assert_receive {:DOWN, ^ref, _, _, _}, 10_000
    assert %{conn: nil} = :sys.get_state(runtime)
    turn(context, "hello again")
  end

  # A new host resumed the session the thread recorded.
  step "Muse Code continues the same session", context do
    assert [_, _] = thread_starts(context)
    assert [%{"sessionId" => session}] = received(context, "session/start")
    assert [%{"sessionId" => ^session}] = received(context, "session/resume")
    assert session_id(context) == session
    assert List.last(replies(context)) == "Reply to hello again after [hello Muse]"
    context
  end

  # A session/resume only goes to a host that does not have the session yet: the
  # thread's first host exits after a turn.
  step ~r/^a Muse Code thread whose host answers (?<method>session\/start|session\/resume|turn\/start) for another id$/,
       %{args: [method]} = context do
    context = context |> install() |> FakeAcp.thread()

    context =
      if method == "session/resume" do
        context = turn(context, "hello Muse")

        [{runtime, _}] =
          Registry.lookup(HalC2.Muse.Registry, World.thread_id(context, context.thread))

        %{conn: conn} = :sys.get_state(runtime)
        ref = Process.monitor(conn)
        [%{"pid" => pid}] = thread_starts(context)
        {_, 0} = System.cmd("kill", ["-9", "#{pid}"])
        assert_receive {:DOWN, ^ref, _, _, _}, 10_000
        assert %{conn: nil} = :sys.get_state(runtime)
        context
      else
        context
      end

    FakeAcp.configure(context, &Map.put(&1, "mismatch", method))
  end

  step "the user sends a message that Muse Code takes under that other id", context do
    turn(context, "out of step", "failed")
  end

  # The run's failure stopped the host it ran on, before anything else reached it.
  step "the turn fails and that Muse Code host is stopped", context do
    %{"pid" => pid} = List.last(thread_starts(context))
    refute alive?(pid)
    context
  end

  step "the next message runs on a new Muse Code host", context do
    before = length(thread_starts(context))
    context = context |> FakeAcp.configure(&Map.delete(&1, "mismatch")) |> turn("back in step")
    assert length(thread_starts(context)) == before + 1
    assert List.last(replies(context)) =~ "back in step"
    context
  end

  step "Muse Code reports no models", context do
    install(context, %{"models" => []})
  end

  step "Muse Code is shown with a warning to run \"muse login\" on the environment", context do
    assert %{"status" => "warning", "message" => message} = muse(context)
    assert message =~ "muse login"
    context
  end

  step "Muse Code is shown as ready without claiming the user is signed in or out", context do
    assert %{"status" => "ready", "auth" => %{"status" => "unknown"}} = muse(context)
    context
  end

  # --- reasoning ---

  step "the Muse Code model reports the reasoning levels low, medium, high and max with high as its default",
       context do
    install(context, %{
      "models" => [
        %{
          "modelId" => "fake/one",
          "providerId" => "meta",
          "displayLabel" => "Fake One",
          "variants" => ~w(low medium high max),
          "defaultReasoningEffort" => "high"
        }
      ]
    })
  end

  step "the Muse Code model does not report its reasoning levels", context do
    install(context)
  end

  step "the user opens the options for the Muse Code model", context do
    FakeAcp.probe("muse")
    {providers, context} = FakeAcp.open_config(context)
    [model] = FakeAcp.find(providers, "muse")["models"]

    assert [%{"id" => "reasoningEffort", "type" => "select", "label" => "Reasoning"} = effort] =
             model["capabilities"]["optionDescriptors"]

    Map.put(context, :effort, effort)
  end

  step "the user adds the custom Muse Code model {string}", %{args: [slug]} = context do
    FakeAcp.settings(&put_in(&1, ["providers", "muse", "customModels"], [slug]))
    Map.put(context, :custom_model, slug)
  end

  step "the user opens the options for the custom Muse Code model", context do
    FakeAcp.probe("muse")
    {providers, context} = FakeAcp.open_config(context)

    model =
      Enum.find(FakeAcp.find(providers, "muse")["models"], &(&1["slug"] == context.custom_model))

    assert [%{"id" => "reasoningEffort"} = effort] = model["capabilities"]["optionDescriptors"]
    Map.put(context, :effort, effort)
  end

  step "low, medium, high and max are offered under \"Reasoning\"", context do
    assert Enum.map(context.effort["options"], & &1["label"]) == ~w(Low Medium High Max)
    context
  end

  step "low, medium, high, extra high and max are offered under \"Reasoning\"", context do
    assert Enum.map(context.effort["options"], & &1["label"]) ==
             ["Low", "Medium", "High", "Extra High", "Max"]

    context
  end

  step "high is marked as the default", context do
    assert [%{"id" => "high"}] = Enum.filter(context.effort["options"], & &1["isDefault"])
    context
  end

  step "a Muse Code thread with reasoning set to max", context do
    context
    |> install()
    |> FakeAcp.thread("Work", "full-access", %{
      "modelSelection" => %{
        "instanceId" => "muse",
        "model" => "fake/one",
        "options" => [%{"id" => "reasoningEffort", "value" => "max"}]
      }
    })
  end

  step "a Muse Code thread with reasoning set to max on a model that offers low, medium and high",
       context do
    context =
      install(context, %{
        "models" => [
          %{
            "modelId" => "fake/one",
            "providerId" => "meta",
            "displayLabel" => "Fake One",
            "variants" => ~w(low medium high),
            "defaultReasoningEffort" => "medium"
          }
        ]
      })

    FakeAcp.probe("muse")

    FakeAcp.thread(context, "Work", "full-access", %{
      "modelSelection" => %{
        "instanceId" => "muse",
        "model" => "fake/one",
        "options" => [%{"id" => "reasoningEffort", "value" => "max"}]
      }
    })
  end

  step "Muse Code runs the turn at the model's own default reasoning", context do
    assert [params] = received(context, "turn/start")
    refute Map.has_key?(params, "reasoningEffort")
    context
  end

  step "Muse Code runs the turn at max reasoning", context do
    assert [%{"reasoningEffort" => "max"}] = received(context, "turn/start")
    context
  end

  # --- access modes ---

  step "the user opens the permission mode choices in a Muse Code thread", context do
    context = context |> install() |> FakeAcp.thread("Work", "approval-required")
    {_, context} = FakeAcp.open_config(context)
    Map.put(context, :permission_modes, muse(context)["supportedRuntimeModes"])
  end

  step "supervised and full access are offered", context do
    assert context.permission_modes == ~w(approval-required full-access)
    context
  end

  step "auto-accept edits and auto are not offered", context do
    refute "auto-accept-edits" in context.permission_modes
    refute "auto" in context.permission_modes
    context
  end

  step ~r/^the thread runs Muse Code in (?<mode>supervised|full access)$/,
       %{args: [mode]} = context do
    mode = if mode == "supervised", do: "approval-required", else: "full-access"
    context |> install() |> FakeAcp.thread("Work", mode) |> Map.put(:mode, mode)
  end

  step "a Muse Code workflow asks to run a command it offers no way to approve", context do
    FakeAcp.send_message(context, "please run a workflow command")
  end

  step "a Muse Code workflow asks twice to run a command it can be approved for", context do
    FakeAcp.send_message(context, "please run a guarded workflow command")
  end

  step "both approvals are given without asking the user", context do
    FakeAcp.await_run(context, "completed")

    assert [%{"requirementId" => "req-1"}, %{"requirementId" => "req-2"}] =
             received(context, "approval/decide")

    assert context |> state() |> StreamState.list("runtime-request") == []
    assert List.last(replies(context)) == "Done."
    context
  end

  step "Muse Code shares a plan with a step it cancelled", context do
    context |> install() |> FakeAcp.thread() |> turn("plan the work")
  end

  step "the plan leaves the cancelled step out", context do
    assert [%{"steps" => steps}] = context |> state() |> StreamState.list("plan")

    assert [
             %{"text" => "Read", "status" => "completed"},
             %{"text" => "Write", "status" => "running"}
           ] = steps

    context
  end

  step "Muse Code delegates a review to a subagent that reports progress and answers", context do
    context |> install() |> FakeAcp.thread() |> turn("delegate the review")
  end

  step "the subagent is shown as a child of the turn with its progress and its answer", context do
    state = state(context)
    [run] = StreamState.list(state, "run")

    assert [
             %{
               "origin" => "provider_native",
               "status" => "completed",
               "title" => "Review the diff for bugs",
               "prompt" => "Review the diff for bugs\nFocus on app.ts",
               "progress" => "Reading the diff",
               "result" => "Found one bug in app.ts."
             } = subagent
           ] = StreamState.list(state, "subagent")

    assert subagent["runId"] == run["id"]

    # One subagent item, not also a bare tool call.
    assert [%{"status" => "completed", "subagentId" => id}] = items(context, "subagent")
    assert id == subagent["id"]
    assert items(context, "tool") == []
    assert "Reviewed." in replies(context)
    Map.put(context, :subagent, subagent)
  end

  step "the user can open the subagent's own thread with its task and its answer", context do
    child_id = context.subagent["childThreadId"]
    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(child_id))

    assert [
             {"user", "Review the diff for bugs\nFocus on app.ts"},
             {"assistant", "Found one bug in app.ts."}
           ] ==
             child
             |> StreamState.list("message")
             |> Enum.sort_by(& &1["createdAt"])
             |> Enum.map(&{&1["role"], &1["text"]})

    context
  end

  step "Muse Code delegates a review to a subagent that fails", context do
    context |> install() |> FakeAcp.thread() |> turn("delegate a failing review")
  end

  step "the subagent is shown as failed with Muse's reason", context do
    assert [
             %{
               "status" => "failed",
               "progress" => "Reading the diff",
               "result" => "The reviewer ran out of budget."
             }
           ] = context |> state() |> StreamState.list("subagent")

    assert [%{"status" => "failed"}] = items(context, "subagent")
    context
  end

  step "Muse Code delegates two reviews to subagents that run at once", context do
    context |> install() |> FakeAcp.thread() |> turn("delegate two reviews")
  end

  step "each subagent is shown with its own progress and its own answer", context do
    subagents =
      context |> state() |> StreamState.list("subagent") |> Enum.sort_by(& &1["title"])

    assert [
             %{
               "title" => "Review api.ts",
               "status" => "completed",
               "progress" => "Reading api.ts",
               "result" => "api.ts has a bug."
             },
             %{
               "title" => "Review app.ts",
               "status" => "completed",
               "progress" => "Reading app.ts",
               "result" => "app.ts is fine."
             }
           ] = subagents

    assert length(items(context, "subagent")) == 2
    context
  end

  step "Muse Code delegates a review to a subagent it first reports as done", context do
    context |> install() |> FakeAcp.thread() |> turn("delegate a quick review")
  end

  step "the subagent is shown with what it did and its answer", context do
    assert [%{"status" => "completed", "progress" => "Read the diff", "result" => "No bugs."}] =
             context |> state() |> StreamState.list("subagent")

    context
  end

  step "Muse Code delegates a review to a subagent in each of two turns", context do
    context
    |> install()
    |> FakeAcp.thread()
    |> turn("delegate the named review")
    |> turn("delegate the named review")
  end

  step "each turn's subagent is its own, with its own thread", context do
    state = state(context)
    runs = state |> StreamState.list("run") |> Enum.map(& &1["id"]) |> Enum.sort()
    subagents = StreamState.list(state, "subagent")

    assert length(runs) == 2
    assert subagents |> Enum.map(& &1["runId"]) |> Enum.sort() == runs
    assert Enum.all?(subagents, &(&1["status"] == "completed"))

    for child_id <- subagents |> Enum.map(& &1["childThreadId"]) |> Enum.uniq() do
      child = HalC2.Streams.Server.state(HalC2.Streams.ensure(child_id))

      assert [{"user", "Review the diff"}, {"assistant", "Found nothing."}] ==
               child
               |> StreamState.list("message")
               |> Enum.sort_by(& &1["createdAt"])
               |> Enum.map(&{&1["role"], &1["text"]})
    end

    assert subagents |> Enum.map(& &1["childThreadId"]) |> Enum.uniq() |> length() == 2
    context
  end

  step "Muse Code delegates a review to a subagent that answers only with a summary", context do
    context |> install() |> FakeAcp.thread() |> turn("delegate a summarized review")
  end

  step "the subagent's answer is its summary", context do
    assert [%{"status" => "completed", "result" => "No bugs."}] =
             context |> state() |> StreamState.list("subagent")

    context
  end

  step "Muse Code delegates a review to a subagent it cancels", context do
    context |> install() |> FakeAcp.thread() |> turn("delegate a review Muse cancels")
  end

  step "the subagent is shown as cancelled, without an answer", context do
    assert [%{"status" => "cancelled", "progress" => "Reading the diff"} = subagent] =
             context |> state() |> StreamState.list("subagent")

    assert subagent["result"] in [nil, ""]
    assert [%{"status" => "cancelled"}] = items(context, "subagent")
    context
  end

  step "Muse Code delegates a review to a subagent that fails without a reason after answering in part",
       context do
    context |> install() |> FakeAcp.thread() |> turn("delegate a review that fails partway")
  end

  step "the subagent is shown as failed with what it answered", context do
    assert [%{"status" => "failed", "result" => "Found one bug so far."}] =
             context |> state() |> StreamState.list("subagent")

    context
  end

  step "Muse Code delegates a review to a subagent that fails with a reason after answering in part",
       context do
    context
    |> install()
    |> FakeAcp.thread()
    |> turn("delegate a review that stops partway with a reason")
  end

  step "the subagent is shown as failed with Muse's reason and what it answered", context do
    assert [
             %{
               "status" => "failed",
               "result" => "The reviewer ran out of budget.\nFound one bug so far."
             }
           ] = context |> state() |> StreamState.list("subagent")

    context
  end

  step "Muse Code delegates a review to a subagent it cancels in the other spelling after answering in part",
       context do
    context
    |> install()
    |> FakeAcp.thread()
    |> turn("delegate a review Muse stops in the other spelling")
  end

  step "the subagent is shown as cancelled with what it answered", context do
    assert [%{"status" => "cancelled", "result" => "Found one bug so far."}] =
             context |> state() |> StreamState.list("subagent")

    assert [%{"status" => "cancelled"}] = items(context, "subagent")
    context
  end

  step "Muse Code delegates a review to a subagent it reports in a state of its own before it answers",
       context do
    context |> install() |> FakeAcp.thread() |> turn("delegate a queued review")
  end

  step "the subagent is shown running, then with its answer", context do
    assert [
             %{
               "status" => "completed",
               "progress" => "Waiting for a slot",
               "result" => "Found nothing."
             }
           ] = context |> state() |> StreamState.list("subagent")

    context
  end

  step "Muse Code delegates a review to a subagent it ends with a status HAL-C2 has not seen",
       context do
    context
    |> install()
    |> FakeAcp.thread()
    |> turn("delegate a review Muse ends in its own words")
  end

  step "the subagent is shown as stopped with the turn, with the answer it had already sent",
       context do
    assert [
             %{
               "status" => "interrupted",
               "progress" => "Reading the diff",
               "result" => "The reviewer ran out of time.\nFound one bug so far."
             }
           ] = context |> state() |> StreamState.list("subagent")

    assert [%{"status" => "interrupted"}] = items(context, "subagent")
    context
  end

  step "the request is shown to the user", context do
    assert %{"status" => "pending", "kind" => "command"} =
             request = FakeAcp.await_request(context)

    assert received(context, "approval/decide") == []
    FakeAcp.respond(context, request["id"], %{"decision" => "decline"})
    FakeAcp.await_run(context, "completed")
    assert [%{"choiceId" => "reject"}] = received(context, "approval/decide")
    context
  end

  step "Muse Code reports its context usage after the turn has ended", context do
    context |> FakeAcp.thread() |> turn("count the context")
  end

  # The usage arrives after the run ended, so it is waited for, not read once.
  # The meter reads the provider thread; the turn keeps its own record, with the turn's
  # reasoning share of its output.
  step "the turn's context usage is shown", context do
    usage? = &match?(%{"usedTokens" => 1234, "maxTokens" => 200_000}, &1)

    World.await_stream(World.thread_id(context, context.thread), fn state ->
      Enum.any?(StreamState.list(state, "provider-thread"), &usage?.(&1["contextUsage"])) and
        Enum.any?(
          StreamState.list(state, "provider-turn"),
          &(usage?.(&1["tokenUsage"]) and &1["tokenUsage"]["reasoningOutputTokens"] == 120)
        )
    end)

    context
  end

  step "Muse Code reports a turn's context usage as the next turn starts", context do
    context |> FakeAcp.thread() |> turn("count it late") |> turn("hello again")
  end

  step "the usage stays with the turn it followed", context do
    turns =
      World.await_stream(World.thread_id(context, context.thread), fn state ->
        turns = StreamState.get(state, "provider-turn")

        turns =
          for run <- Enum.sort_by(StreamState.list(state, "run"), & &1["ordinal"]),
              do: Enum.find_value(turns, fn {id, t} -> String.ends_with?(id, run["id"]) && t end)

        if match?([%{"tokenUsage" => %{"usedTokens" => 4321}}, _], turns), do: turns
      end)

    assert [_, second] = turns
    refute get_in(second, ["tokenUsage", "usedTokens"])
    context
  end

  step "Muse Code reported a usage window that resets at 10:45", context do
    reset = quota_reset_ms()

    turns =
      for turn <- @turns do
        if turn["match"] == "use the quota",
          do: put_in(turn, ["steps", Access.at(0), "fail", "quota", "resetsAtMs"], reset),
          else: turn
      end

    context |> install(%{}, turns: turns) |> Map.put(:quota_reset_ms, reset) |> FakeAcp.thread()
  end

  step "Muse Code reports its usage in a thread", context do
    now = System.os_time(:second)

    quota = %{
      "observedAtMs" => now * 1000,
      "tier" => "Muse Pro",
      "window" => %{
        "usedPercent" => 41,
        "windowDurationMins" => 300,
        "resetsAtMs" => (now + 3600) * 1000
      },
      "weekly" => %{"usedPercent" => 12.5, "resetsAtMs" => (now + 86_400) * 1000}
    }

    turns = [%{"match" => "Hello", "steps" => [%{"quota" => quota}, %{"text" => "Hi."}]}]
    Mc.ensure(HalC2.ProviderUsageLimits)

    context
    |> World.fake_providers()
    |> install(%{}, turns: turns)
    |> FakeAcp.thread()
    |> turn("Hello")
    |> Map.put(:quota_at, now)
  end

  step "Limits shows its session and weekly limits, with its tier as the plan", context do
    # The turn's last word comes after the report, which this has then heard.
    _ = :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    muse = FakeAcp.find(providers, "muse")

    at =
      &(DateTime.from_unix!((context.quota_at + &1) * 1000, :millisecond)
        |> DateTime.to_iso8601())

    assert muse["usageLimits"]["windows"] == [
             %{
               "id" => "session",
               "kind" => "session",
               "label" => "Session",
               "usedPercent" => 41,
               "windowDurationMins" => 300,
               "resetsAt" => at.(3600)
             },
             %{
               "id" => "weekly",
               "kind" => "weekly",
               "label" => "Weekly",
               "usedPercent" => 12.5,
               "windowDurationMins" => 10_080,
               "resetsAt" => at.(86_400)
             }
           ]

    assert muse["auth"]["label"] == "Muse Pro"
    context
  end

  step "a turn is refused because the subscription quota is used up", context do
    turn(context, "use the quota", "failed")
  end

  step "the thread is Limited until 10:45, not failed", context do
    row =
      World.await_row(
        World.thread_id(context, context.thread),
        &(&1["lastErrorClass"] == "usage_limit" and &1["usageLimitResetAt"] != nil)
      )

    reset = DateTime.from_unix!(context.quota_reset_ms, :millisecond)
    assert row["usageLimitResetAt"] == DateTime.to_iso8601(reset)
    assert Calendar.strftime(reset, "%H:%M") == "10:45"

    context
  end

  step "a plain rate limit still fails the turn", context do
    context =
      context
      |> FakeAcp.thread("Plain")
      |> turn("hit a rate limit", "failed", "Plain")

    row = World.await_row(World.thread_id(context, "Plain"), &(&1["lastErrorClass"] != nil))
    assert row["lastErrorClass"] == "provider_error"
    assert row["usageLimitResetAt"] == nil
    context
  end

  step "Muse Code is busy with a long task and overloaded the first two times it is steered",
       context do
    context =
      context
      |> install(%{"overloaded" => %{"turn/steer" => 2}})
      |> FakeAcp.thread()
      |> FakeAcp.send_message("a long task")

    World.await_stream(World.thread_id(context, context.thread), fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] == "Working on it."))
    end)

    context
  end

  step "the user steers the Muse Code turn", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "cmd-steer",
        "threadId" => World.thread_id(context, context.thread),
        "messageId" => "msg-steer",
        "text" => "also this",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    context
  end

  step "Muse Code is asked again until the steer lands", context do
    FakeAcp.await_run(context, "completed")
    assert length(received(context, "turn/steer")) == 3
    assert "steered: also this" in replies(context)
    context
  end

  step "the user dismisses the Muse Code question", context do
    request = FakeAcp.await_request(context)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.user-input.dismiss",
               "threadId" => World.thread_id(context, context.thread),
               "requestId" => request["id"]
             })

    Map.put(context, :request, request)
  end

  step "Muse Code is told and the turn goes on", context do
    FakeAcp.await_run(context, "completed")

    assert [%{"answers" => [%{"questionId" => "q1", "freeText" => "The user dismissed" <> _}]}] =
             received(context, "userInput/answer")

    assert %{"status" => "cancelled"} =
             context
             |> state()
             |> StreamState.get("runtime-request")
             |> Map.get(context.request["id"])

    context
  end

  step "Muse Code wants to run a command", context do
    FakeAcp.send_message(context, "please run a command")
  end

  step "the command is asked for approval", context do
    assert %{"status" => "pending", "kind" => "command"} =
             request = FakeAcp.await_request(context)

    assert [%{"approvalMode" => "promptUnmatched"}] = received(context, "session/start")
    # A supervised host keeps Muse's sandbox.
    assert [%{"argv" => argv}] = thread_starts(context)
    refute "--disable-sandbox" in argv
    FakeAcp.respond(context, request["id"], %{"decision" => "accept"})
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the command is allowed without asking", context do
    state = FakeAcp.await_run(context, "completed")
    assert StreamState.list(state, "runtime-request") == []
    assert [%{"approvalMode" => "allowAll"}] = received(context, "session/start")
    assert [%{"argv" => argv}] = thread_starts(context)
    assert "--disable-sandbox" in argv

    assert [%{"asked" => false, "approved" => true}] =
             for(%{"tool" => t} <- FakeAcp.log(context), do: t)

    context
  end

  # --- approvals and questions ---

  step "Muse Code asked to edit a file", context do
    context =
      context
      |> install()
      |> FakeAcp.thread("Work", "approval-required")
      |> FakeAcp.send_message("please edit a file")

    Map.put(context, :request, FakeAcp.await_request(context))
  end

  step "Muse Code asked to run a command", context do
    context =
      context
      |> install()
      |> FakeAcp.thread("Work", "approval-required")
      |> FakeAcp.send_message("please run a command")

    Map.put(context, :request, FakeAcp.await_request(context))
  end

  step "Muse Code asked to run the first of two commands", context do
    context =
      context
      |> install()
      |> FakeAcp.thread("Work", "approval-required")
      |> FakeAcp.send_message("please run two commands")

    Map.put(context, :request, FakeAcp.await_request(context))
  end

  step "the user switches the Muse Code thread to full access", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, context.thread),
        "runtimeMode" => "full-access"
      })

    context
  end

  step "the waiting command is approved without the user", context do
    FakeAcp.await_run(context, "completed")
    assert [%{"mode" => "allowAll"}] = received(context, "session/setApprovalMode")
    assert [%{"choiceId" => "once"}] = received(context, "approval/decide")

    assert [%{"id" => id, "status" => "resolved"}] =
             context |> state() |> StreamState.list("runtime-request")

    assert id == context.request["id"]
    context
  end

  step "Muse Code runs the second command without asking", context do
    assert [%{"asked" => true, "approved" => true}, %{"asked" => false, "approved" => true}] =
             for(%{"tool" => t} <- FakeAcp.log(context), do: t)

    assert "Ran both." in replies(context)
    context
  end

  step "Muse Code asked to run a command that needs two approvals", context do
    context =
      context
      |> install()
      |> FakeAcp.thread("Work", "approval-required")
      |> FakeAcp.send_message("please run a guarded command")

    Map.put(context, :request, FakeAcp.await_request(context))
  end

  step "the user approves the Muse Code command", context do
    assert context.request["kind"] == "command"
    FakeAcp.respond(context, context.request["id"], %{"decision" => "accept"})
  end

  # Muse named its next requirement before acknowledging the first approval.
  step "the request still waits for the user", context do
    assert [%{"status" => "pending"}] =
             context |> state() |> StreamState.list("runtime-request")

    assert [%{"requirementId" => "req-1"}] = received(context, "approval/decide")
    assert for(%{"tool" => t} <- FakeAcp.log(context), do: t) == []
    context
  end

  step "Muse Code runs the command and the turn continues", context do
    FakeAcp.await_run(context, "completed")

    assert [%{"requirementId" => "req-1"}, %{"requirementId" => "req-2"}] =
             received(context, "approval/decide")

    assert [%{"name" => "shell", "approved" => true}] =
             for(%{"tool" => t} <- FakeAcp.log(context), do: t)

    assert [%{"status" => "resolved", "decision" => "accept"}] =
             context |> state() |> StreamState.list("runtime-request")

    assert List.last(replies(context)) == "Ran it."
    context
  end

  step "a Muse Code instance the user added runs a muse whose version check fails", context do
    context = install(context, %{"versionExit" => 2})
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.forget("museWork") end)

    FakeAcp.settings(
      &put_in(&1, [Access.key("providerInstances", %{}), "museWork"], %{
        "driver" => "muse",
        "enabled" => true,
        "config" => %{"binaryPath" => FakeAcp.fake(context).bin}
      })
    )

    {_providers, context} =
      FakeAcp.await_providers(
        context,
        &match?(%{"status" => "error", "message" => _}, FakeAcp.find(&1, "museWork"))
      )

    context
  end

  step "the user points that instance at a working muse", context do
    dir = Mc.tmp_dir(context.mc, "working-muse")
    File.write!(Path.join(dir, "config.json"), "{}")
    bin = Path.join(dir, "muse")

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(dir)}
    exec python3 -u #{sh(Path.expand("../../support/fake_muse_msp.py", __DIR__))} "$@"
    """)

    File.chmod!(bin, 0o755)

    FakeAcp.settings(&put_in(&1, ["providerInstances", "museWork", "config", "binaryPath"], bin))

    context
  end

  step "that instance is listed with the models from Muse's catalog", context do
    {providers, context} =
      FakeAcp.await_providers(
        context,
        &match?(%{"models" => [_ | _]}, FakeAcp.find(&1, "museWork"))
      )

    refute FakeAcp.find(providers, "museWork")["status"] == "error"
    context
  end

  step "the user approves the Muse Code request", context do
    assert context.request["kind"] == "file-change"
    FakeAcp.respond(context, context.request["id"], %{"decision" => "accept"})
  end

  step "the user declines the Muse Code request", context do
    FakeAcp.respond(context, context.request["id"], %{"decision" => "decline"})
  end

  step "Muse Code edits the file and the turn continues", context do
    FakeAcp.await_run(context, "completed")
    assert [%{"choiceId" => "allow"}] = received(context, "approval/decide")

    assert [%{"name" => "edit", "approved" => true}] =
             for(%{"tool" => t} <- FakeAcp.log(context), do: t)

    assert [%{"status" => "completed", "fileName" => "src/app.ts"}] =
             items(context, "file_change")

    assert List.last(replies(context)) == "Edited it."
    context
  end

  # Shell approvals offer no plain "deny", so declining is Muse's "abort" choice.
  step "Muse Code is told the command was declined and the turn continues without it", context do
    FakeAcp.await_run(context, "completed")
    assert [%{"choiceId" => "reject"}] = received(context, "approval/decide")

    assert [%{"name" => "shell", "approved" => false}] =
             for(%{"tool" => t} <- FakeAcp.log(context), do: t)

    assert List.last(replies(context)) == "Ran it."

    assert [%{"status" => "resolved", "decision" => "decline"}] =
             context |> state() |> StreamState.list("runtime-request")

    context
  end

  step "Muse Code asks the user a question with choices", context do
    context |> install() |> FakeAcp.thread() |> FakeAcp.send_message("pick a color")
  end

  step "the choices appear in the composer and the answer goes back to Muse Code", context do
    request = FakeAcp.await_request(context)
    assert request["kind"] == "user_input"

    [item] =
      World.await_stream(World.thread_id(context, context.thread), fn state ->
        case Enum.filter(
               StreamState.list(state, "turn-item"),
               &(&1["type"] == "user_input_request")
             ) do
          [] -> nil
          items -> items
        end
      end)

    assert [%{"id" => "q1", "header" => "Color", "options" => options}] = item["questions"]
    assert Enum.map(options, & &1["label"]) == ~w(red green blue)

    context = FakeAcp.respond(context, request["id"], %{"answers" => %{"q1" => "green"}})
    FakeAcp.await_run(context, "completed")

    assert [
             %{
               "userInputId" => "input-1",
               "answers" => [%{"questionId" => "q1", "selectedLabel" => "green"}]
             }
           ] =
             received(context, "userInput/answer")

    assert List.last(replies(context)) == "Picked green."
    context
  end

  # --- interrupt and compaction ---

  step "a Muse Code turn is running", context do
    long_task(context, %{})
  end

  # Muse accepts each steer and keeps it queued: the turn never takes it in.
  step "a Muse Code turn is running that has not taken in its steers", context do
    long_task(context, %{"queueSteers" => true})
  end

  # The steer reaches the runtime, and Muse accepts it, before the dispatch returns.
  step "the user steers the Muse Code turn with {string}", %{args: [text]} = context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, context.thread),
        "messageId" => "msg-#{System.unique_integer([:positive])}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    assert [_] = received(context, "turn/steer")
    context
  end

  # Muse ends the turn it waits in failed, as the fake does on SIGUSR1.
  step "Muse Code ends the turn with an error", context do
    %{"pid" => pid} = List.last(thread_starts(context))
    {_, 0} = System.cmd("kill", ["-USR1", "#{pid}"])
    FakeAcp.await_run(context, "failed")
    Map.put(context, :ended, "failed")
  end

  # The notice's first sentence says how the turn ended: stopped, or `context.ended`.
  step "the Muse Code thread shows a notice quoting {string}", %{args: [text]} = context do
    ended = Map.get(context, :ended, "interrupted")
    FakeAcp.await_run(context, ended)

    notice =
      World.await_stream(World.thread_id(context, context.thread), fn state ->
        Enum.find(
          StreamState.list(state, "turn-item"),
          &(&1["type"] == "system_notice" and &1["message"] =~ ~s("#{text}"))
        )
      end)

    assert notice["status"] == "completed"
    assert notice["title"] == "Muse Code never read your steer"
    word = if ended == "failed", do: "failed", else: "stopped"
    assert notice["message"] =~ ~r/^The turn #{word} before Muse Code read /
    Map.put(context, :notice, notice)
  end

  defp long_task(context, config) do
    context =
      context |> install(config) |> FakeAcp.thread() |> FakeAcp.send_message("a long task")

    FakeAcp.await_run(context, "running")

    World.await_stream(World.thread_id(context, context.thread), fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] == "Working on it."))
    end)

    context
  end

  step "a Muse Code turn is running on a Muse that refuses its interrupt", context do
    stop_refused(context, %{"interruptFails" => true})
  end

  # Muse's silence is waited out for half a second instead of the usual thirty.
  step "a Muse Code turn is running on a Muse that never answers its interrupt", context do
    context = stop_refused(context, %{"interruptHangs" => true})
    Application.put_env(:hal_c2, :muse_command_timeout_ms, 500)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :muse_command_timeout_ms) end)
    context
  end

  defp stop_refused(context, config) do
    context =
      context
      |> install(config)
      |> FakeAcp.thread()
      |> FakeAcp.send_message("a long task")

    FakeAcp.await_run(context, "running")

    World.await_stream(World.thread_id(context, context.thread), fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] == "Working on it."))
    end)

    context
  end

  step "the turn is shown as interrupted and its Muse host is closed", context do
    FakeAcp.await_run(context, "interrupted")
    assert [_] = received(context, "turn/interrupt")

    case Registry.lookup(HalC2.Muse.Registry, World.thread_id(context, context.thread)) do
      [{runtime, _}] -> assert %{conn: nil} = :sys.get_state(runtime)
      [] -> :ok
    end

    context
  end

  step "Muse Code stops working and the turn is shown as interrupted", context do
    FakeAcp.await_run(context, "interrupted")

    [%{"turnId" => turn}] =
      received(context, "turn/start") |> Enum.map(&%{"turnId" => &1["commandId"]})

    assert [%{"turnId" => ^turn}] = received(context, "turn/interrupt")
    context
  end

  # --- turns Muse starts by itself ---

  step "a Muse Code thread whose turn ended with a command still running", context do
    context |> install() |> FakeAcp.thread() |> turn("leave the tests running")
  end

  step "the command ends and Muse Code goes on by itself", context do
    go_on(context)
    context
  end

  step "the thread is working again and shows what Muse Code says", context do
    World.await_row(World.thread_id(context, context.thread), &(&1["status"] == "running"))
    await_reply(context, "Reading the results.")
    assert [%{"status" => "completed"}, %{"status" => "running"}] = ordered_runs(context)
    assert replies(context) == ["Waiting for the tests.", "Reading the results."]
    context
  end

  step "the thread is done with all of it shown once Muse Code ends that turn", context do
    go_on(context)
    FakeAcp.await_runs(context, 2)
    World.await_row(World.thread_id(context, context.thread), &(&1["status"] == "completed"))
    assert [_, %{"id" => own, "status" => "completed"}] = ordered_runs(context)

    assert ["Waiting for the tests.", "Reading the results.", "All 12 tests passed."] =
             replies(context)

    assert [%{"runId" => ^own, "input" => "mix test --failed", "status" => "completed"}] =
             items(context, "command_execution")

    # The user's message is the only one Muse was sent.
    assert [_] = received(context, "turn/start")
    context
  end

  step "Muse Code went on by itself after its turn ended", context do
    context = context |> install() |> FakeAcp.thread() |> turn("leave the tests running")
    go_on(context)
    await_reply(context, "Reading the results.")
    context
  end

  step "Muse Code stops that work and it is shown as interrupted", context do
    FakeAcp.await_run(context, "interrupted")
    assert [%{"status" => "completed"}, %{"status" => "interrupted"}] = ordered_runs(context)
    [%{"commandId" => first}] = received(context, "turn/start")
    assert [%{"turnId" => own}] = received(context, "turn/interrupt")
    assert own != first
    refute "All 12 tests passed." in replies(context)
    context
  end

  step "a delegated Muse Code task whose subagent answered that it waits for a command it left running",
       context do
    context =
      context |> install() |> FakeAcp.thread("parent") |> FakeAcp.send_message("a long task")

    FakeAcp.await_run(context, "running", "parent")
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, "parent"))

    input = %{
      "task" => "leave the tests running",
      "mode" => "async",
      "target" => %{"providerInstanceId" => "muse"}
    }

    assert {:ok, %{"childThreadId" => child}} =
             World.mcp_tool(context, "parent", "delegate_task", input, "muse")

    context = put_in(context, [:threads, "subagent"], child)
    assert [first] = await_results(context, 1)
    assert first =~ "Waiting for the tests."
    Map.put(context, :thread, "subagent")
  end

  step "the command ends and the subagent's Muse Code goes on by itself to its answer", context do
    go_on(context)
    await_reply(context, "Reading the results.")
    go_on(context)
    context
  end

  step "the caller receives that answer as the subagent's result, once", context do
    assert [_, second] = await_results(context, 2)
    assert second =~ "All 12 tests passed."
    refute second =~ "Waiting for the tests."
    FakeAcp.await_runs(context, 2)
    :ok = HalC2.Orchestration.Wake.drain()
    assert [_, _] = await_results(context, 2)

    assert ["completed", "completed"] =
             for(
               task <- StreamState.list(state(context, "parent"), "subagent"),
               do: task["status"]
             )

    context
  end

  # What the newest Muse waits for is over.
  defp go_on(context) do
    %{"pid" => pid} = List.last(thread_starts(context))
    {_, 0} = System.cmd("kill", ["-CONT", "#{pid}"])
  end

  defp await_reply(context, text) do
    World.await_stream(World.thread_id(context, context.thread), fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] == text))
    end)
  end

  defp ordered_runs(context),
    do: context |> state() |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  # The results of its tasks the thread "parent" got, oldest first, once there are `count`.
  defp await_results(context, count) do
    World.await_stream(World.thread_id(context, "parent"), fn state ->
      results =
        for %{"text" => text, "role" => "user"} = message <- StreamState.list(state, "message"),
            text =~ "<delegated_task_result",
            do: message

      if length(results) >= count,
        do: results |> Enum.sort_by(& &1["createdAt"]) |> Enum.map(& &1["text"])
    end)
  end

  step "the user sends {string} to Muse Code", %{args: [text]} = context do
    turn(context, text)
  end

  step "Muse Code compacts its conversation", context do
    assert [%{"sessionId" => session}] = received(context, "session/compact")
    assert session == session_id(context)
    # Only the first message was a turn.
    assert [_] = received(context, "turn/start")
    context
  end

  step "the compaction is shown in the thread", context do
    assert [%{"status" => "completed", "title" => "Context compacted"}] =
             items(context, "compaction")

    context
  end

  # --- forks ---

  step "a Muse Code thread with three turns", context do
    context = context |> install() |> FakeAcp.thread()
    context = Enum.reduce(~w(first second third), context, &turn(&2, &1))
    Map.put(context, :current_thread, context.thread)
  end

  step "the user forks the Muse Code thread after the second turn", context do
    context = World.fork(context, context.thread, 2, "fork")
    assert {:ok, _} = context.reply
    turn(context, "where are we", "completed", "fork")
  end

  # The fork is a new Muse session whose first message carries the earlier turns.
  step "the fork's first Muse Code turn starts from a summary of the first two turns", context do
    assert [_, _] = received(context, "session/start")
    %{"input" => [%{"text" => text} | _]} = List.last(received(context, "turn/start"))
    assert text =~ "first"
    assert text =~ "second"
    refute text =~ "third"
    assert text =~ "where are we"
    context
  end

  # --- the web, and what Muse keeps to itself ---

  step "Muse Code searches the web and finds three pages", context do
    pages =
      for n <- 1..3 do
        %{
          "title" => "Page #{n}",
          "url" => "https://example.com/#{n}",
          "snippet" => "What page #{n} says."
        }
      end

    context
    |> tool_turn("web_search", %{"query" => "elixir"}, JSON.encode!(%{"results" => pages}))
    |> Map.put(:pages, pages)
  end

  step "the search shows three results, each with its title, link and snippet", context do
    assert [%{"status" => "completed", "patterns" => ["elixir"], "results" => results}] =
             items(context, "web_search")

    assert length(results) == 3
    assert results == context.pages
    context
  end

  step "Muse Code fetches {string}", %{args: [url]} = context do
    tool_turn(context, "web_fetch", %{"url" => url}, "# Docs\n\nHow to start.")
  end

  step "the fetch shows one result linking {string}", %{args: [url]} = context do
    assert [%{"status" => "completed", "results" => results}] = items(context, "web_search")
    assert results == [%{"url" => url, "snippet" => "# Docs\n\nHow to start."}]
    context
  end

  step "Muse Code runs a turn that reminds itself of its skills", context do
    reminder = %{
      "as" => "reminder",
      "kind" => "reminderChild",
      "fallbackText" => "Reminder child session"
    }

    item_turn(context, [reminder, %{"as" => "reminder", "status" => "completed"}])
  end

  step "the timeline shows no row for that reminder", context do
    state = state(context)
    kinds = for item <- StreamState.list(state, "turn-item"), do: item["type"]
    assert Enum.sort(kinds -- ["checkpoint"]) == ["assistant_message", "user_message"]
    assert StreamState.list(state, "subagent") == []
    assert replies(context) == ["Done."]
    context
  end

  # A turn in which Muse runs `tool`, which answers `output`.
  defp tool_turn(context, tool, args, output) do
    call = %{"as" => "call", "kind" => "toolCall", "tool" => tool, "args" => JSON.encode!(args)}
    done = %{"as" => "call", "status" => "completed", "visibleOutput" => output}
    item_turn(context, [call, done])
  end

  defp item_turn(context, items) do
    steps = Enum.map(items, &%{"item" => &1}) ++ [%{"text" => "Done."}]

    context
    |> install(%{}, turns: [%{"match" => "go on", "steps" => steps}])
    |> FakeAcp.thread()
    |> turn("go on")
  end

  # --- HAL-C2's tools ---

  step "HAL-C2's orchestration tools are attached as an optional MCP server", context do
    assert [%{"capabilities" => %{"requestedCapabilities" => ["sessionMcp"]}}] =
             for(
               p <- received(context, "initialize"),
               p["capabilities"]["requestedCapabilities"] != [],
               do: p
             )

    assert [%{"config" => %{"mcpServers" => %{"hal-c2" => server}}}] =
             received(context, "session/start")

    assert %{"transport" => "streamableHttp", "mode" => "optional", "url" => "http" <> _} = server
    assert %{"Authorization" => "Bearer " <> _} = server["headers"]
    context
  end

  # --- generated text ---

  step "the user opens the model choices for generated text", context do
    FakeAcp.probe("muse")
    {_, context} = FakeAcp.open_config(context)
    context
  end

  step "no Muse Code model is offered", context do
    assert %{"enabled" => true, "supportsTextGeneration" => false} = muse(context)
    context
  end
end
