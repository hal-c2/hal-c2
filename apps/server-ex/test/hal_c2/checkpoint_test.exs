defmodule HalC2.CheckpointTest do
  use ExUnit.Case, async: true

  alias HalC2.Checkpoint

  @moduletag :tmp_dir

  # No test here is about a baseline that takes too long: a busy disk outlasts its 5 s.
  setup_all do
    Application.put_env(:hal_c2, :checkpoint_baseline_timeout_ms, 60_000)
    on_exit(fn -> Application.delete_env(:hal_c2, :checkpoint_baseline_timeout_ms) end)
  end

  setup %{tmp_dir: dir} do
    git!(dir, ~w(init -q -b main))
    File.write!(Path.join(dir, "a.txt"), "one\n")
    git!(dir, ~w(add a.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    %{dir: dir}
  end

  test "ids and refs keep the format earlier installs wrote" do
    scope = Checkpoint.scope_id("thread-1")
    assert scope == "checkpoint-scope:thread:thread-1:name:root"

    assert Checkpoint.checkpoint_id(scope, 2) ==
             "checkpoint:scope:checkpoint-scope%3Athread%3Athread-1%3Aname%3Aroot:name:2"

    # sha256(scope)[0..32] as hex, then base64url.
    assert Checkpoint.ref(scope, 0) =~
             ~r"^refs/hal-c2/orchestration-v2/checkpoints/[A-Za-z0-9_-]{43}/ordinal/0$"
  end

  test "captures leave the user's index alone and summarize each run", %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    File.write!(Path.join(dir, "staged.txt"), "staged\n")
    git!(dir, ~w(add staged.txt))

    assert :ok = Checkpoint.baseline(dir, scope, 0)
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(dir, "new.txt"), "x\ny\n")

    checkpoint = Checkpoint.capture_run(dir, scope, 1, "run-1", "node-1", "t", nil)

    assert checkpoint["status"] == "ready"
    assert checkpoint["parentCheckpointId"] == Checkpoint.checkpoint_id(scope, 0)

    assert checkpoint["files"] == [
             %{"path" => "a.txt", "kind" => "modified", "additions" => 1, "deletions" => 0},
             %{"path" => "new.txt", "kind" => "modified", "additions" => 2, "deletions" => 0}
           ]

    assert git!(dir, ~w(diff --cached --name-only)) == "staged.txt\n"
  end

  test "turn diffs between checkpoints", %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    :ok = Checkpoint.baseline(dir, scope, 0)
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    File.write!(Path.join(dir, "b.txt"), "b\n")
    second = Checkpoint.capture_run(dir, scope, 2, "run-2", "n", "t", nil)

    state = %HalC2.StreamState{
      entities: %{
        "run" => %{
          "run-1" => %{"id" => "run-1", "status" => "completed"},
          "run-2" => %{"id" => "run-2", "status" => "completed"}
        },
        "checkpoint" => %{first["id"] => first, second["id"] => second},
        "checkpoint-scope" => %{
          scope => Checkpoint.scope("t", "run-2", "n", "pt", dir, "2026-01-01T00:00:00Z")
        }
      }
    }

    assert {:ok, %{"diff" => whole}} = Checkpoint.turn_diff(state, "t", 0, 2)
    assert whole =~ "+++ b/a.txt"
    assert whole =~ "+++ b/b.txt"

    assert {:ok, %{"diff" => last}} = Checkpoint.turn_diff(state, "t", 1, 2)
    refute last =~ "a.txt"
    assert last =~ "+b"

    assert {:ok, %{"diff" => ""}} = Checkpoint.turn_diff(state, "t", 2, 2)
    assert {:error, _} = Checkpoint.turn_diff(state, "t", 0, 3)
  end

  test "a nested repository with no commit yet is left out of the capture", %{dir: dir} do
    nested = Path.join(dir, "vendor/lib")
    File.mkdir_p!(nested)
    git!(nested, ~w(init -q -b main))
    File.write!(Path.join(nested, "lib.txt"), "lib\n")

    scope = Checkpoint.scope_id("t")
    checkpoint = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)

    assert checkpoint["status"] == "ready"
    tree = git!(dir, ["ls-tree", "-r", "--name-only", checkpoint["ref"]])
    assert tree =~ "a.txt"
    refute tree =~ "vendor"
  end

  test "more nested repositories than the recovery limit fail the capture", %{dir: dir} do
    for i <- 1..65 do
      nested = Path.join(dir, "nested-#{i}")
      File.mkdir_p!(nested)
      git!(nested, ~w(init -q -b main))
      File.write!(Path.join(nested, "lib.txt"), "lib\n")
    end

    scope = Checkpoint.scope_id("t")
    assert Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)["status"] == "error"
  end

  test "a cone sparse checkout keeps the folders it leaves out", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "src"))
    File.mkdir_p!(Path.join(dir, "docs"))
    File.write!(Path.join(dir, "src/a.ts"), "a\n")
    File.write!(Path.join(dir, "docs/guide.md"), "guide\n")
    git!(dir, ~w(add src docs))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m sparse))
    git!(dir, ~w(sparse-checkout set --cone src))
    refute File.exists?(Path.join(dir, "docs/guide.md"))

    scope = Checkpoint.scope_id("t")
    checkpoint = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)

    assert checkpoint["status"] == "ready"
    assert git!(dir, ["show", "#{checkpoint["ref"]}:docs/guide.md"]) == "guide\n"
    refute Enum.any?(checkpoint["files"], &String.starts_with?(&1["path"], "docs/"))
  end

  test "a non-cone sparse checkout whose index cannot be reused fails saying why",
       %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "docs"))
    File.write!(Path.join(dir, "docs/guide.md"), "guide\n")
    git!(dir, ~w(add docs))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m sparse))
    git!(dir, ["sparse-checkout", "set", "--no-cone", "/*", "!/docs/"])
    git!(dir, ~w(update-index --assume-unchanged a.txt))

    assert {:error, "Cannot rebuild a checkpoint index for non-cone sparse checkout."} =
             Checkpoint.capture(dir, "refs/hal-c2/test/non-cone")
  end

  test "checkpoints under the old ref namespace still diff, restore and delete", %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    :ok = Checkpoint.baseline(dir, scope, 0)
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)

    legacy = String.replace_prefix(first["ref"], "refs/hal-c2/", "refs/t3/")
    oid = String.trim(git!(dir, ["rev-parse", first["ref"]]))
    git!(dir, ["update-ref", legacy, oid])
    git!(dir, ["update-ref", "-d", first["ref"]])

    assert Checkpoint.exists?(dir, first["ref"])

    state = %HalC2.StreamState{
      entities: %{
        "run" => %{"run-1" => %{"id" => "run-1", "status" => "completed"}},
        "checkpoint" => %{first["id"] => first},
        "checkpoint-scope" => %{
          scope => Checkpoint.scope("t", "run-1", "n", "pt", dir, "2026-01-01T00:00:00Z")
        }
      }
    }

    assert {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", 0, 1)
    assert diff =~ "+two"

    File.write!(Path.join(dir, "a.txt"), "later\n")
    assert :ok = Checkpoint.restore(dir, first["ref"])
    assert File.read!(Path.join(dir, "a.txt")) == "one\ntwo\n"

    assert :ok = Checkpoint.delete_ref(dir, first["ref"])
    refute Checkpoint.exists?(dir, legacy)
  end

  test "rewound turns do not count in diff turn numbers", %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    :ok = Checkpoint.baseline(dir, scope, 0)
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    File.write!(Path.join(dir, "b.txt"), "b\n")
    second = Checkpoint.capture_run(dir, scope, 2, "run-2", "n", "t", nil)
    # Rewound to run 1, then a new run (ordinal 3) completes.
    :ok = Checkpoint.restore(dir, first["ref"])
    File.write!(Path.join(dir, "c.txt"), "c\n")
    third = Checkpoint.capture_run(dir, scope, 3, "run-3", "n", "t", nil)

    rolled_back = %{second | "status" => "stale"}

    state = %HalC2.StreamState{
      entities: %{
        "run" => %{
          "run-1" => %{"id" => "run-1", "status" => "completed"},
          "run-2" => %{"id" => "run-2", "status" => "rolled_back"},
          "run-3" => %{"id" => "run-3", "status" => "completed"}
        },
        "checkpoint" => %{
          first["id"] => first,
          rolled_back["id"] => rolled_back,
          third["id"] => third
        },
        "checkpoint-scope" => %{
          scope => Checkpoint.scope("t", "run-3", "n", "pt", dir, "2026-01-01T00:00:00Z")
        }
      }
    }

    # Turn 2 is now the new run.
    assert {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", 1, 2)
    assert diff =~ "+++ b/c.txt"
    refute diff =~ "b.txt"
  end

  # A stopped run is no turn, but its changes are in the next run's checkpoint: the
  # next turn's own diff starts from the stopped run's checkpoint, not the last turn's.
  test "a turn after a stopped run shows only its own changes", %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    :ok = Checkpoint.baseline(dir, scope, 0)
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    File.write!(Path.join(dir, "partial.txt"), "p\n")
    stopped = Checkpoint.capture_run(dir, scope, 2, "run-2", "n", "t", nil)
    File.write!(Path.join(dir, "c.txt"), "c\n")
    third = Checkpoint.capture_run(dir, scope, 3, "run-3", "n", "t", nil)

    state = %HalC2.StreamState{
      entities: %{
        "run" => %{
          "run-1" => %{"id" => "run-1", "status" => "completed"},
          "run-2" => %{"id" => "run-2", "status" => "interrupted"},
          "run-3" => %{"id" => "run-3", "status" => "completed"}
        },
        "checkpoint" => %{first["id"] => first, stopped["id"] => stopped, third["id"] => third},
        "checkpoint-scope" => %{
          scope => Checkpoint.scope("t", "run-3", "n", "pt", dir, "2026-01-01T00:00:00Z")
        }
      }
    }

    assert {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", 1, 2)
    assert diff =~ "+++ b/c.txt"
    refute diff =~ "partial.txt"
    refute diff =~ "a.txt"

    # A range of turns still spans everything between them.
    assert {:ok, %{"diff" => whole}} = Checkpoint.turn_diff(state, "t", 0, 2)
    assert whole =~ "+++ b/partial.txt"
  end

  test "baselines git cannot read are errors, not missing", %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    :ok = Checkpoint.baseline(dir, scope, 0)
    config = Path.join([dir, ".git", "config"])
    File.write!(config, File.read!(config) <> "[broken\n")

    assert ["error", "error"] =
             for(b <- Checkpoint.baselines(dir, scope, 2, "n", "t", nil), do: b["status"])
  end

  # A run abandoned as failed captures nothing; the next run's start baseline holds what
  # it wrote, as an ownerless checkpoint at its ordinal, so the next turn's own diff
  # starts after it.
  test "a turn after a failed run that captured nothing shows only its own changes",
       %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    :ok = Checkpoint.baseline(dir, scope, 0)
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    :ok = Checkpoint.baseline(dir, scope, 1)
    File.write!(Path.join(dir, "partial.txt"), "p\n")
    :ok = Checkpoint.baseline(dir, scope, 2)
    File.write!(Path.join(dir, "c.txt"), "c\n")
    third = Checkpoint.capture_run(dir, scope, 3, "run-3", "n", "t", nil)
    [_, failed] = Checkpoint.baselines(dir, scope, 3, "n", "t", nil)
    assert failed["status"] == "ready" and failed["runId"] == nil

    state = %HalC2.StreamState{
      entities: %{
        "run" => %{
          "run-1" => %{"id" => "run-1", "status" => "completed"},
          "run-2" => %{"id" => "run-2", "status" => "failed"},
          "run-3" => %{"id" => "run-3", "status" => "completed"}
        },
        "checkpoint" => %{first["id"] => first, failed["id"] => failed, third["id"] => third},
        "checkpoint-scope" => %{
          scope => Checkpoint.scope("t", "run-3", "n", "pt", dir, "2026-01-01T00:00:00Z")
        }
      }
    }

    assert {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", 1, 2)
    assert diff =~ "+++ b/c.txt"
    refute diff =~ "partial.txt"
  end

  test "a capture is taken when git refuses line-ending changes (core.safecrlf)", %{dir: dir} do
    git!(dir, ~w(config core.safecrlf true))
    git!(dir, ~w(config core.autocrlf true))
    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")

    scope = Checkpoint.scope_id("t")
    checkpoint = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)

    assert checkpoint["status"] == "ready"
    assert git!(dir, ["show", "#{checkpoint["ref"]}:a.txt"]) == "one\ntwo\n"
    # The user's own settings and index are unchanged.
    assert git!(dir, ~w(config core.safecrlf)) == "true\n"
    assert git!(dir, ~w(diff --cached --name-only)) == ""
  end

  test "a capture leaves a split index the repository still uses", %{dir: dir} do
    git!(dir, ~w(config core.splitIndex true))
    git!(dir, ~w(config splitIndex.sharedIndexExpire now))
    git!(dir, ~w(update-index --split-index))
    shared = Path.wildcard(Path.join(dir, ".git/sharedindex.*"))
    assert shared != []

    File.write!(Path.join(dir, "a.txt"), "one\ntwo\n")
    scope = Checkpoint.scope_id("t")
    assert Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)["status"] == "ready"

    for file <- shared, do: assert(File.exists?(file), "#{file} is gone")
    assert git!(dir, ~w(status --porcelain)) == " M a.txt\n"
  end

  test "flagged entries are captured as edited without touching the user's flags", %{dir: dir} do
    File.write!(Path.join(dir, "b.txt"), "bbbb\n")
    File.write!(Path.join(dir, "c.txt"), "cccc\n")
    git!(dir, ~w(add b.txt c.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m more))
    git!(dir, ~w(update-index --assume-unchanged b.txt))
    git!(dir, ~w(update-index --skip-worktree c.txt))
    File.write!(Path.join(dir, "b.txt"), "BB!!\n")
    File.write!(Path.join(dir, "c.txt"), "CC!!\n")

    scope = Checkpoint.scope_id("t")
    checkpoint = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)

    assert checkpoint["status"] == "ready"
    assert git!(dir, ["show", "#{checkpoint["ref"]}:b.txt"]) == "BB!!\n"
    assert git!(dir, ["show", "#{checkpoint["ref"]}:c.txt"]) == "CC!!\n"
    # The user's index keeps its flags.
    assert git!(dir, ~w(ls-files -v)) =~ "h b.txt"
    assert git!(dir, ~w(ls-files -v)) =~ "S c.txt"
  end

  # Upstream #36308: `git restore` skips skip-worktree entries, so a revert left a
  # file the user had flagged as the undone run wrote it.
  test "restoring writes back a file marked skip-worktree and keeps its flag", %{dir: dir} do
    File.write!(Path.join(dir, "flagged.txt"), "baseline\n")
    git!(dir, ~w(add flagged.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m flagged))
    git!(dir, ~w(update-index --skip-worktree flagged.txt))
    :ok = Checkpoint.capture(dir, "refs/hal-c2/test/flagged")
    File.write!(Path.join(dir, "flagged.txt"), "later\n")

    assert :ok = Checkpoint.restore(dir, "refs/hal-c2/test/flagged")

    assert File.read!(Path.join(dir, "flagged.txt")) == "baseline\n"
    assert git!(dir, ~w(ls-files -v flagged.txt)) == "S flagged.txt\n"
  end

  # Git drops a present file's skip-worktree bit as it reads a sparse checkout's
  # index unless `sparse.expectFilesOutsideOfPatterns` is set; the bits read here
  # are the ones the user's index file holds.
  @raw_bits ~w(-c sparse.expectFilesOutsideOfPatterns=true ls-files -v)

  for {mode, rules} <- [cone: ~w(--cone src), "non-cone": ~w(--no-cone /* !/docs/)],
      expect <- [false, true] do
    test "a #{mode} sparse checkout's restore writes back flagged files and leaves its folders out " <>
           "(expectFilesOutsideOfPatterns=#{expect})",
         %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "src"))
      File.mkdir_p!(Path.join(dir, "docs"))
      File.write!(Path.join(dir, "src/a.ts"), "a\n")
      File.write!(Path.join(dir, "docs/guide.md"), "guide\n")
      git!(dir, ~w(add src docs))
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m sparse))
      git!(dir, ["sparse-checkout", "set" | unquote(rules)])
      git!(dir, ~w(config sparse.expectFilesOutsideOfPatterns #{unquote(expect)}))
      refute File.exists?(Path.join(dir, "docs"))
      :ok = Checkpoint.capture(dir, "refs/hal-c2/test/sparse")
      # Flagged after the capture: a non-cone capture cannot reuse an index with one.
      git!(dir, ~w(update-index --skip-worktree src/a.ts))
      File.write!(Path.join(dir, "src/a.ts"), "later\n")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/test/sparse")

      assert File.read!(Path.join(dir, "src/a.ts")) == "a\n"
      refute File.exists?(Path.join(dir, "docs"))
      assert git!(dir, @raw_bits ++ ~w(src/a.ts docs/guide.md)) == "S docs/guide.md\nS src/a.ts\n"
    end

    # Left flagged, the one file the checkout keeps gave `git restore -- .`
    # nothing to match, and the restore failed before writing it back.
    if expect do
      test "a #{mode} sparse checkout whose every kept file is flagged restores it", %{dir: dir} do
        git!(dir, ~w(rm -q a.txt))
        File.mkdir_p!(Path.join(dir, "src"))
        File.mkdir_p!(Path.join(dir, "docs"))
        File.write!(Path.join(dir, "src/a.ts"), "a\n")
        File.write!(Path.join(dir, "docs/guide.md"), "guide\n")
        git!(dir, ~w(add src docs))
        git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m sparse))
        git!(dir, ["sparse-checkout", "set" | unquote(rules)])
        git!(dir, ~w(config sparse.expectFilesOutsideOfPatterns true))
        :ok = Checkpoint.capture(dir, "refs/hal-c2/test/sparse")
        git!(dir, ~w(update-index --skip-worktree src/a.ts))
        File.write!(Path.join(dir, "src/a.ts"), "later\n")

        assert :ok = Checkpoint.restore(dir, "refs/hal-c2/test/sparse")

        assert File.read!(Path.join(dir, "src/a.ts")) == "a\n"
        refute File.exists?(Path.join(dir, "docs"))
        assert git!(dir, ~w(ls-files -v)) == "S docs/guide.md\nS src/a.ts\n"
      end
    end
  end

  # A workspace folder's flagged files are named from the repository's top;
  # `update-index` reads its paths relative to where it runs.
  test "a sparse checkout restores a flagged file in a workspace folder", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "ws/src"))
    File.mkdir_p!(Path.join(dir, "ws/docs"))
    File.write!(Path.join(dir, "ws/src/a.ts"), "a\n")
    File.write!(Path.join(dir, "ws/docs/guide.md"), "guide\n")
    git!(dir, ~w(add ws))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m ws))
    git!(dir, ~w(sparse-checkout set --cone ws/src))
    git!(dir, ~w(config sparse.expectFilesOutsideOfPatterns true))
    ws = Path.join(dir, "ws")
    :ok = Checkpoint.capture(ws, "refs/hal-c2/test/ws")
    git!(dir, ~w(update-index --skip-worktree ws/src/a.ts))
    File.write!(Path.join(dir, "ws/src/a.ts"), "later\n")

    assert :ok = Checkpoint.restore(ws, "refs/hal-c2/test/ws")

    assert File.read!(Path.join(dir, "ws/src/a.ts")) == "a\n"
    refute File.exists?(Path.join(dir, "ws/docs"))
  end

  test "a workspace folder its repository ignores gets missing checkpoints", %{dir: dir} do
    File.write!(Path.join(dir, ".gitignore"), "sub/\n")
    git!(dir, ~w(add .gitignore))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m ignore))
    sub = Path.join(dir, "sub")
    File.mkdir_p!(sub)
    File.write!(Path.join(sub, "new.txt"), "new\n")

    scope = Checkpoint.scope_id("t")
    assert Checkpoint.capture_run(sub, scope, 1, "run-1", "n", "t", nil)["status"] == "missing"
  end

  test "tracked files in an ignored workspace folder are still checkpointed", %{dir: dir} do
    File.write!(Path.join(dir, ".gitignore"), "sub/\n")
    git!(dir, ~w(add .gitignore))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m ignore))
    sub = Path.join(dir, "sub")
    File.mkdir_p!(sub)
    File.write!(Path.join(sub, "tracked.txt"), "v1\n")
    git!(dir, ~w(add -f sub/tracked.txt))
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m tracked))
    File.write!(Path.join(sub, "tracked.txt"), "v2\n")
    File.write!(Path.join(sub, "ignored.txt"), "ignored\n")

    scope = Checkpoint.scope_id("t")
    checkpoint = Checkpoint.capture_run(sub, scope, 1, "run-1", "n", "t", nil)

    assert checkpoint["status"] == "ready"
    assert git!(sub, ["show", "#{checkpoint["ref"]}:sub/tracked.txt"]) == "v2\n"
    tree = git!(sub, ["ls-tree", "-r", "--name-only", checkpoint["ref"], "--", "."])
    refute tree =~ "ignored.txt"
  end

  test "restoring removes what a .gitignore from the undone work was hiding", %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    assert first["status"] == "ready"

    File.mkdir_p!(Path.join(dir, "web/node_modules"))
    File.write!(Path.join(dir, "web/.gitignore"), "node_modules/\n.env\n")
    File.write!(Path.join(dir, "web/node_modules/a.js"), "a\n")
    File.write!(Path.join(dir, "web/.env"), "secret\n")

    assert :ok = Checkpoint.restore(dir, first["ref"])
    refute File.exists?(Path.join(dir, "web/.gitignore"))
    refute File.exists?(Path.join(dir, "web/node_modules/a.js"))
    refute File.exists?(Path.join(dir, "web/.env"))
  end

  # `git clean` skips a nested repository on every pass, dry runs included:
  # one in the workspace must not read as files left behind, or every
  # restore in such a workspace fails. The repository itself is the user's,
  # and a restore leaves it alone.
  test "restoring succeeds with an untracked nested repository in the workspace",
       %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    assert first["status"] == "ready"

    nested = Path.join(dir, "vendor/lib")
    File.mkdir_p!(nested)
    git!(nested, ~w(init -q -b main))
    File.write!(Path.join(nested, "lib.txt"), "lib\n")

    File.write!(Path.join(dir, "a.txt"), "later\n")
    File.write!(Path.join(dir, "loose.txt"), "loose\n")

    assert :ok = Checkpoint.restore(dir, first["ref"])
    assert File.read!(Path.join(dir, "a.txt")) == "one\n"
    refute File.exists?(Path.join(dir, "loose.txt"))
    assert File.read!(Path.join(nested, "lib.txt")) == "lib\n"
  end

  test "a restore that cannot clear nested .gitignore hiding fails", %{dir: dir} do
    scope = Checkpoint.scope_id("t")
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    assert first["status"] == "ready"

    # Each level's .gitignore hides the next level's folder.
    levels = ~w(l1 l1/l2 l1/l2/l3 l1/l2/l3/l4 l1/l2/l3/l4/l5)

    for {level, next} <- Enum.zip(levels, tl(levels) ++ ["leaf"]) do
      File.mkdir_p!(Path.join(dir, level))
      File.write!(Path.join(dir, "#{level}/.gitignore"), "#{Path.basename(next)}/\n")
    end

    File.write!(Path.join(dir, "l1/l2/l3/l4/l5/leaf.txt"), "leaf\n")

    assert {:error, _} = Checkpoint.restore(dir, first["ref"])
  end

  test "restoring an empty checkpoint keeps a workspace folder inside a repository",
       %{dir: dir} do
    sub = Path.join(dir, "packages/app")
    File.mkdir_p!(sub)
    File.write!(Path.join(sub, "new.txt"), "x\n")

    empty = Path.join(dir, "empty-tree")
    File.write!(empty, "")
    tree = String.trim(git!(dir, ["hash-object", "-t", "tree", empty]))
    commit = String.trim(git!(dir, ["commit-tree", tree, "-m", "empty"]))
    ref = "refs/hal-c2/test/empty-subfolder"
    git!(dir, ["update-ref", ref, commit])

    assert :ok = Checkpoint.restore(sub, ref)
    assert File.ls!(sub) == []
    assert File.read!(Path.join(dir, "a.txt")) == "one\n"
  end

  test "restoring in a repository with no commits leaves nothing staged", %{tmp_dir: dir} do
    fresh = Path.join(dir, "fresh")
    File.mkdir_p!(fresh)
    git!(fresh, ~w(init -q -b main))
    File.write!(Path.join(fresh, "file.txt"), "v1\n")

    scope = Checkpoint.scope_id("t")
    first = Checkpoint.capture_run(fresh, scope, 1, "run-1", "n", "t", nil)
    assert first["status"] == "ready"
    File.write!(Path.join(fresh, "file.txt"), "v2\n")

    assert :ok = Checkpoint.restore(fresh, first["ref"])
    assert File.read!(Path.join(fresh, "file.txt")) == "v1\n"
    assert git!(fresh, ~w(diff --cached --name-only)) == ""
    assert git!(fresh, ~w(status --porcelain)) == "?? file.txt\n"
  end

  test "a checkout whose path holds a newline is captured and restored", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "two\nlines")
    File.mkdir_p!(dir)
    git!(dir, ~w(init -q -b main))
    File.write!(Path.join(dir, "a.txt"), "one\n")

    assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/newline")
    File.write!(Path.join(dir, "a.txt"), "two\n")
    assert :ok = Checkpoint.restore(dir, "refs/hal-c2/test/newline")
    assert File.read!(Path.join(dir, "a.txt")) == "one\n"
  end

  # The capture's private object directory was listed with a glob on its absolute path,
  # so a checkout named like a pattern published nothing and the checkpoint was lost.
  test "a capture in a checkout whose path holds glob characters is kept", %{tmp_dir: dir} do
    repo = Path.join(dir, "project[1]")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    File.write!(Path.join(repo, "file.txt"), "v1\n")

    scope = Checkpoint.scope_id("t")
    checkpoint = Checkpoint.capture_run(repo, scope, 1, "run-1", "n", "t", nil)
    assert checkpoint["status"] == "ready"
    File.write!(Path.join(repo, "file.txt"), "v2\n")

    assert :ok = Checkpoint.restore(repo, checkpoint["ref"])
    assert File.read!(Path.join(repo, "file.txt")) == "v1\n"
    git!(repo, ~w(fsck --connectivity-only --no-dangling))
  end

  test "outside a repository the checkpoint is missing" do
    # tmp_dir sits inside this repository's checkout, so use the system temp dir.
    outside =
      System.tmp_dir!() |> Path.join("hal-c2-no-repo-#{System.unique_integer([:positive])}")

    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)

    scope = Checkpoint.scope_id("t")
    assert Checkpoint.capture_run(outside, scope, 1, "r", "n", "t", nil)["status"] == "missing"
  end

  test "a capture is tried again for the lines git prints for a lock or a vanished file" do
    for message <- [
          "fatal: Unable to create '/r/.git/index.lock': File exists.",
          "fatal: Another git process seems to be running in this repository",
          ~s{error: open("f"): No such file or directory\nerror: unable to index file 'f'\nfatal: adding files failed},
          "error: unable to stat 'f': No such file or directory",
          "error: failed to insert into database"
        ] do
      assert Checkpoint.transient?(message), message
    end

    refute Checkpoint.transient?(
             "error: 'nested/' does not have a commit checked out\nerror: unable to index file 'nested/'"
           )

    refute Checkpoint.transient?("fatal: not a git repository (or any of the parent directories)")
    refute Checkpoint.transient?("fatal: cannot change to '/gone': No such file or directory")
  end

  test "parses renames in numstat" do
    numstat = "3\t1\tsrc.ex\u00000\t0\t\u0000old.ex\u0000new.ex\u0000-\t-\timg.png\u0000"

    assert Checkpoint.numstat_files(numstat) == [
             %{"path" => "img.png", "kind" => "modified", "additions" => 0, "deletions" => 0},
             %{"path" => "new.ex", "kind" => "modified", "additions" => 0, "deletions" => 0},
             %{"path" => "src.ex", "kind" => "modified", "additions" => 3, "deletions" => 1}
           ]
  end

  describe "a populated submodule" do
    setup %{dir: dir} do
      source = dir <> "-lib"
      File.mkdir_p!(source)
      on_exit(fn -> File.rm_rf!(source) end)
      git!(source, ~w(init -q -b main))
      File.write!(Path.join(source, "lib.txt"), "lib\n")
      git!(source, ~w(add lib.txt))
      git!(source, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
      git!(dir, ~w(-c protocol.file.allow=always submodule add -q) ++ [source, "vendor/lib"])
      git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m lib))
      %{sub: Path.join(dir, "vendor/lib")}
    end

    # A linked worktree inside the workspace is staged as a link too, and shares the
    # repository's refs: a restore found the checkpoint's own ref there and wrote the
    # workspace's files into it.
    test "a restore leaves a linked worktree beside it alone", %{dir: dir} do
      nested = Path.join(dir, "worktrees/n")
      git!(dir, ["worktree", "add", "-q", "-b", "n", nested])
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      File.write!(Path.join(nested, "a.txt"), "being written\n")
      File.write!(Path.join(nested, "new.txt"), "new\n")
      File.write!(Path.join(dir, "a.txt"), "changed\n")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert File.read!(Path.join(dir, "a.txt")) == "one\n"
      assert File.read!(Path.join(nested, "a.txt")) == "being written\n"
      assert File.read!(Path.join(nested, "new.txt")) == "new\n"
    end

    # With `submodule.recurse` set, the workspace's `git restore` checked each
    # submodule out at the commit the checkpoint recorded for it, moving its HEAD.
    test "a restore leaves its HEAD alone when git recurses into submodules",
         %{dir: dir, sub: sub} do
      git!(dir, ~w(config submodule.recurse true))
      head = git!(sub, ~w(rev-parse HEAD))
      File.write!(Path.join(sub, "lib.txt"), "edited\n")
      assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/recurse")
      File.write!(Path.join(sub, "lib.txt"), "later\n")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/test/recurse")
      assert File.read!(Path.join(sub, "lib.txt")) == "edited\n"
      assert git!(sub, ~w(rev-parse HEAD)) == head
      assert git!(sub, ~w(symbolic-ref -q HEAD)) == "refs/heads/main\n"
    end

    # Submodules were found in the user's index, so one unstaged with `git rm --cached`
    # was left out while the checkpoint still recorded it from HEAD.
    test "one unstaged from the index is still captured, restored and deleted",
         %{dir: dir, sub: sub} do
      git!(dir, ~w(rm -q --cached vendor/lib))
      File.write!(Path.join(sub, "lib.txt"), "edited\n")
      assert :ok = Checkpoint.capture(dir, "refs/hal-c2/test/unstaged")
      assert Checkpoint.exists?(sub, "refs/hal-c2/test/unstaged")
      File.write!(Path.join(sub, "lib.txt"), "later\n")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/test/unstaged")
      assert File.read!(Path.join(sub, "lib.txt")) == "edited\n"

      Checkpoint.delete_ref(dir, "refs/hal-c2/test/unstaged")
      refute Checkpoint.exists?(sub, "refs/hal-c2/test/unstaged")
    end

    # The submodule is captured first, so its ref was there with none in the workspace
    # around it to find it by.
    test "deleting a capture that failed after it deletes its ref", %{dir: dir, sub: sub} do
      # A file where the ref needs a folder.
      File.mkdir_p!(Path.join(dir, ".git/refs/hal-c2"))
      File.write!(Path.join(dir, ".git/refs/hal-c2/test"), "")

      assert {:error, _} = Checkpoint.capture(dir, "refs/hal-c2/test/half")
      assert Checkpoint.exists?(sub, "refs/hal-c2/test/half")

      Checkpoint.delete_ref(dir, "refs/hal-c2/test/half")
      refute Checkpoint.exists?(sub, "refs/hal-c2/test/half")
    end

    # A listing that failed read as no submodules: the capture recorded each one at its
    # HEAD, without its edits, and said it was ready.
    test "a capture that cannot list them fails saying so", %{dir: dir, sub: sub} do
      File.write!(Path.join(sub, "lib.txt"), "edited\n")
      File.write!(Path.join(dir, ".git/index"), "not an index")

      assert {:error, reason} = Checkpoint.capture(dir, "refs/hal-c2/test/unlisted")
      assert reason =~ "could not list submodules"
      refute Checkpoint.exists?(dir, "refs/hal-c2/test/unlisted")
    end
  end

  # Git removes the folder at a path, a repository in it too, to write a file there, and
  # says nothing: the repository's commits were gone with it.
  describe "a repository where the checkpoint has a file or link" do
    for {title, entry, nest, kind} <- [
          {"a file at its path", :file, "lib", :own},
          {"a file at a folder above it", :file, "lib/in/nest", :own},
          {"a link at its path", :link, "lib", :own},
          {"a link at a folder above it", :link, "lib/in/nest", :own},
          {"a file, git ignoring it", :file, "lib", :ignored},
          {"a file at a folder above it, git ignoring it", :file, "lib/nest", :ignored},
          {"a file, it having no commit yet", :file, "lib", :unborn},
          {"a file, the index linking to it", :file, "lib", :staged},
          {"a file, it being a bare repository", :file, "lib/nest.git", :bare},
          {"a file, it being a linked worktree", :file, "lib/nest", :worktree}
        ] do
      @entry entry
      @nest nest
      @kind kind
      test "is not restored over: #{title}", %{dir: dir} do
        in_the_way(dir, "lib", @entry)
        :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
        File.rm!(Path.join(dir, "lib"))
        nest = nest(dir, @nest, @kind)
        write!(dir, "a.txt", "later\n")
        write!(dir, "loose.txt", "loose\n")
        before = everything(dir)

        result = Checkpoint.restore(dir, "refs/hal-c2/cp")
        assert File.dir?(nest), "the repository is gone"
        assert {:error, {_, message}} = result
        assert message =~ "delete the git repository in #{@nest}, "
        assert message =~ "Move #{@nest} out of the workspace and try again"
        assert message =~ "or rewind the conversation without restoring files"
        assert everything(dir) == before
        # Known before anything is saved first, too.
        assert Checkpoint.restorable(dir, "refs/hal-c2/cp") == result
      end
    end

    # The submodules were restored after the workspace around them.
    test "in a submodule stops the restore before the workspace is written", %{dir: dir} do
      sub = submodule(dir, "vendor/lib")
      write!(sub, "nest", "a file\n")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      File.rm!(Path.join(sub, "nest"))
      nest(sub, "nest", :own)
      write!(dir, "a.txt", "later\n")
      before = everything(dir)

      result = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert everything(dir) == before
      assert {:error, {_, message}} = result
      assert message =~ "delete the git repository in vendor/lib/nest, "
    end

    test "is named from the workspace, when that is a folder in a repository", %{dir: dir} do
      app = Path.join(dir, "packages/app")
      write!(app, "lib", "a file\n")
      # Outside the workspace, which is all a restore writes.
      write!(dir, "beside", "a file\n")
      :ok = Checkpoint.capture(app, "refs/hal-c2/cp")
      File.rm!(Path.join(dir, "beside"))
      nest(dir, "beside", :own)
      assert :ok = Checkpoint.restore(app, "refs/hal-c2/cp")

      File.rm!(Path.join(app, "lib"))
      nest(app, "lib", :own)
      assert {:error, {_, message}} = Checkpoint.restore(app, "refs/hal-c2/cp")
      assert message =~ "delete the git repository in lib, "
    end

    # Git takes the link away, and nothing behind it.
    test "behind a link to a folder elsewhere stops nothing", %{dir: dir} do
      write!(dir, "src/lib", "a file\n")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      File.rm_rf!(Path.join(dir, "src"))
      elsewhere = dir <> "-elsewhere"
      on_exit(fn -> File.rm_rf!(elsewhere) end)
      nest = nest(elsewhere, "lib", :own)
      File.ln_s!(elsewhere, Path.join(dir, "src"))

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert File.read!(Path.join(dir, "src/lib")) == "a file\n"
      assert File.read!(Path.join(nest, "own.txt")) == "own\n"
    end

    test "gives way to nothing but a folder without one", %{dir: dir} do
      write!(dir, "lib", "a file\n")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      File.rm!(Path.join(dir, "lib"))
      write!(dir, "lib/in/plain.txt", "plain\n")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert File.read!(Path.join(dir, "lib")) == "a file\n"
    end

    # A failed rewind puts back the snapshot taken just before it. HEAD and the user's index
    # still have the file the repository replaced, and may flag it as unchanged. (With one
    # that has no commit yet at that very path no snapshot can be taken, so no rewind starts.)
    for {nest, kind} <- [
          {"lib", :own},
          {"lib/in/nest", :own},
          {"lib/in/nest", :unborn},
          {"lib", :ignored},
          {"lib", :bare},
          {"lib", :worktree},
          {"lib/nest", :cached}
        ],
        flag <- [nil, "--assume-unchanged", "--skip-worktree"] do
      @nest nest
      @kind kind
      @flag flag
      test "does not stop a snapshot taken with it there: #{kind} #{nest} #{flag}", %{dir: dir} do
        :ok = Checkpoint.capture(dir, "refs/hal-c2/target")
        write!(dir, "lib", "a file\n")
        commit!(dir, "lib")
        if @flag, do: git!(dir, ["update-index", @flag, "lib"])
        File.rm!(Path.join(dir, "lib"))
        nest = nest(dir, @nest, @kind)
        write!(dir, "a.txt", "the user's\n")
        :ok = Checkpoint.capture(dir, "refs/hal-c2/snapshot")
        before = everything(dir)

        assert :ok = Checkpoint.restore(dir, "refs/hal-c2/target")
        assert File.read!(Path.join(dir, "a.txt")) == "one\n"
        assert File.dir?(nest)

        assert :ok =
                 Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/target")

        assert everything(dir) == before
      end
    end
  end

  # The checkpoint has no repository there, and the restore would put its file in the place of
  # what one made since keeps: git then has no objects, or another HEAD, and says nothing.
  describe "a repository's own data where the checkpoint has something else" do
    for {title, path, entry} <- [
          {"a file where its objects are", "lib/objects", :file},
          {"a link where its objects are", "lib/objects", :link},
          {"a file where its refs are", "lib/refs", :file},
          {"a file where its branches are", "lib/refs/heads", :file},
          {"another HEAD", "lib/HEAD", :file},
          {"a link for a HEAD", "lib/HEAD", :link},
          {"other packed refs", "lib/packed-refs", :file},
          {"another config", "lib/config", :file},
          {"a hook it does not have", "lib/hooks/post-update", :file},
          {"a folder where its HEAD is", "lib/HEAD/notes.txt", :file},
          {"a submodule where its HEAD is", "lib/HEAD", :gitlink}
        ],
        kind <- [:bare, :separate] do
      @path path
      @entry entry
      @kind kind
      test "is not restored over: #{title}, #{kind}", %{dir: dir} do
        write!(dir, "lib/notes.txt", "notes\n")
        in_the_way(dir, @path, @entry)
        :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
        git!(dir, ~w(rm -r -q --cached --ignore-unmatch lib))
        File.rm_rf!(Path.join(dir, "lib"))
        later(nest(dir, "lib", @kind))
        write!(dir, "a.txt", "later\n")
        assert_part_kept(dir, "lib", @path)
      end
    end

    test "is not restored over deeper in the workspace, or in a submodule", %{dir: dir} do
      sub = submodule(dir, "vendor/lib")
      write!(sub, "in/store/objects", "a file\n")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      File.rm_rf!(Path.join(sub, "in"))
      later(nest(sub, "in/store", :bare))
      write!(dir, "a.txt", "later\n")
      assert_part_kept(dir, "vendor/lib/in/store", "vendor/lib/in/store/objects")
    end

    # A repository of the checkpoint's goes back to its older files, never to fewer of the
    # branches made since.
    for {title, then, now} <- [
          {"a branch where others are now", "a", "a/b"},
          {"a branch below another one of now", "a/b", "a"}
        ] do
      @then then
      @now now
      test "is not restored over when the checkpoint has the repository, with #{title}",
           %{dir: dir} do
        nest = nest(dir, "lib", :bare)
        git!(nest, ["--git-dir=.", "branch", @then])
        :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
        git!(nest, ["--git-dir=.", "branch", "-D", @then])
        git!(nest, ["--git-dir=.", "branch", @now])
        assert_part_kept(dir, "lib", "lib/refs/heads/#{@then}")
      end
    end

    # Its HEAD, config and branches would be another repository's, with its own commits left
    # in no branch.
    for {title, packed} <- [{"", false}, {", its refs packed", true}] do
      @packed packed
      test "is not restored over by another repository of the checkpoint's#{title}", %{dir: dir} do
        nest = nest(dir, "lib", :bare)
        later(nest)
        if @packed, do: git!(nest, ~w(--git-dir=. pack-refs --all))
        :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
        File.rm_rf!(nest)
        git!(dir, ~w(init -q --bare -b own lib))
        # Git knows the empty tree without storing it.
        tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
        identity = ~w(--git-dir=. -c user.name=t -c user.email=t@t)
        commit = String.trim(git!(nest, identity ++ ["commit-tree", "-m", "own", tree]))
        git!(nest, ["--git-dir=.", "update-ref", "HEAD", commit])
        before = everything(dir)

        assert {:error, {1, message}} = Checkpoint.restore(dir, "refs/hal-c2/cp")
        assert message =~ "replace part of the git repository in lib, "
        assert everything(dir) == before
      end
    end

    # Git may have packed all it had since, the branches too.
    test "goes back to its older state when it was packed since", %{dir: dir} do
      nest = nest(dir, "lib", :bare)
      then = later(nest)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      now = later(nest)
      git!(nest, ~w(--git-dir=. gc -q))

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert git!(nest, ~w(--git-dir=. rev-parse HEAD)) == then <> "\n"
      assert git!(nest, ["--git-dir=.", "cat-file", "-t", now]) == "commit\n"
    end

    test "goes back to its older state when its HEAD was emptied since", %{dir: dir} do
      nest = nest(dir, "lib", :bare)
      then = later(nest)
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      File.write!(Path.join(nest, "HEAD"), "")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert git!(nest, ~w(--git-dir=. rev-parse HEAD)) == then <> "\n"
    end

    # Git leaves the folders of a deleted branch behind.
    test "gives way when it is folders without a file", %{dir: dir} do
      nest = nest(dir, "lib", :bare)
      git!(nest, ~w(--git-dir=. branch a))
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      File.rm!(Path.join(nest, "refs/heads/a"))
      File.mkdir_p!(Path.join(nest, "refs/heads/a/b"))

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert git!(nest, ~w(--git-dir=. rev-parse a main)) =~ ~r/\A(\S+)\n\1\n\z/
    end

    test "stops no other file of its folder", %{dir: dir} do
      write!(dir, "lib/notes.txt", "notes\n")
      write!(dir, "lib/src/objects", "a file\n")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      File.rm_rf!(Path.join(dir, "lib"))
      nest = nest(dir, "lib", :bare)
      later = later(nest)
      write!(dir, "lib/notes.txt", "later\n")
      data = nest |> everything() |> Map.delete("notes.txt")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert git!(nest, ["--git-dir=.", "cat-file", "-t", later]) == "commit\n"

      assert everything(nest) ==
               Map.merge(data, %{"notes.txt" => "notes\n", "src/objects" => "a file\n"})
    end

    test "stops no file of the work tree of a repository made since", %{dir: dir} do
      write!(dir, "lib/objects", "a file\n")
      write!(dir, "lib/HEAD", "a file\n")
      write!(dir, "lib/refs/heads", "a file\n")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      nest = nest(dir, "lib", :own)
      write!(dir, "lib/objects", "later\n")
      head = git!(nest, ~w(rev-parse HEAD))

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert File.read!(Path.join(nest, "objects")) == "a file\n"
      assert git!(nest, ~w(rev-parse HEAD)) == head
    end

    # What the restore before it wrote is not the user's.
    for {title, users} <- [
          {"the user's files", %{"lib/objects" => "a file\n", "lib/HEAD" => "a file\n"}},
          {"the user's files beside ones git ignores",
           %{
             "lib/objects" => "a file\n",
             "lib/hooks/mine" => "a file\n",
             "lib/skipped" => "skipped\n"
           }}
        ] do
      @users users
      test "does not stop putting back #{title}, when a restore just wrote it", %{dir: dir} do
        write!(dir, ".git/info/exclude", "skipped\n")
        later(nest(dir, "lib", :bare))
        :ok = Checkpoint.capture(dir, "refs/hal-c2/target")
        File.rm_rf!(Path.join(dir, "lib"))
        for {name, text} <- @users, do: write!(dir, name, text)
        before = everything(dir)
        :ok = Checkpoint.capture(dir, "refs/hal-c2/snapshot")
        assert :ok = Checkpoint.restore(dir, "refs/hal-c2/target")
        assert File.dir?(Path.join(dir, "lib/objects"))
        # No repository was in its folder before: what else was there went.
        refute File.exists?(Path.join(dir, "lib/hooks/mine"))

        assert :ok = Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/target")
        assert everything(dir) == before
      end
    end
  end

  # A folder with these three names in it may be anything.
  describe "a folder with a HEAD, objects and refs" do
    for {title, files} <- [
          {"a HEAD of other text",
           %{"HEAD" => "the head\n", "objects/a" => "a\n", "refs/b" => "b\n"}},
          {"files for objects and refs",
           %{"HEAD" => "ref: refs/heads/main\n", "objects" => "a\n", "refs" => "b\n"}},
          {"a folder for a HEAD", %{"HEAD/a" => "a\n", "objects/a" => "a\n", "refs/b" => "b\n"}}
        ] do
      @files files
      test "goes as other files do when it is no repository: #{title}", %{dir: dir} do
        :ok = Checkpoint.capture(dir, "refs/hal-c2/none")
        write!(dir, "lib", "a file\n")
        :ok = Checkpoint.capture(dir, "refs/hal-c2/file")
        File.rm!(Path.join(dir, "lib"))
        for {name, text} <- @files, do: write!(dir, "lib/" <> name, text)

        assert :ok = Checkpoint.restorable(dir, "refs/hal-c2/file")
        assert :ok = Checkpoint.restore(dir, "refs/hal-c2/none")
        assert everything(dir) == %{"a.txt" => "one\n"}
      end
    end

    # Not sure is no reason to delete it.
    for {title, change} <- [
          {"a detached HEAD", :detached},
          {"a HEAD that is a link", :link},
          {"a HEAD that is a link to one elsewhere", :link_elsewhere},
          {"a HEAD that is a link to nothing", :dangling},
          {"a HEAD that cannot be read", :unreadable},
          {"an empty HEAD, as a crash leaves", :empty},
          {"objects that are a link to a folder", :linked_objects}
        ] do
      @change change
      test "is kept when it is a repository, with #{title}", %{dir: dir} do
        elsewhere = dir <> "-elsewhere"
        on_exit(fn -> File.rm_rf!(elsewhere) end)
        File.mkdir_p!(elsewhere)
        write!(dir, "way", "a file\n")
        :ok = Checkpoint.capture(dir, "refs/hal-c2/file")
        File.rm!(Path.join(dir, "way"))
        :ok = Checkpoint.capture(dir, "refs/hal-c2/none")
        nest = nest(dir, "way/lib", :bare)
        later(nest)
        change(nest, elsewhere, @change)
        listed = everything_or_unreadable(nest)

        assert {:error, {1, message}} = Checkpoint.restore(dir, "refs/hal-c2/file")
        assert message =~ "delete the git repository in way/lib, "
        assert :ok = Checkpoint.restore(dir, "refs/hal-c2/none")
        assert everything_or_unreadable(nest) == listed
      end
    end
  end

  # Only the folders it went through were timed: a checkpoint of many files with none in the
  # way had no limit.
  describe "a look for repositories past its time" do
    setup do
      Application.put_env(:hal_c2, :checkpoint_look_timeout_ms, 0)
      on_exit(fn -> Application.delete_env(:hal_c2, :checkpoint_look_timeout_ms) end)
    end

    for {title, change} <- [
          {"a file", :none},
          {"nothing", :gone},
          {"a folder", :folder}
        ] do
      @change change
      test "refuses the restore where the checkpoint's file is #{title} now", %{dir: dir} do
        :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
        if @change != :none, do: File.rm!(Path.join(dir, "a.txt"))
        if @change == :folder, do: write!(dir, "a.txt/b.txt", "b\n")
        write!(dir, "loose.txt", "loose\n")
        before = everything(dir)

        assert {:error, message} = Checkpoint.restore(dir, "refs/hal-c2/cp")
        name = if @change == :folder, do: "a.txt", else: "the workspace"
        assert message =~ "looking for git repositories in #{name} took longer than 0 ms. "
        assert message =~ ~r/try again, or rewind the conversation without restoring files\.\z/i
        assert message =~ "Move a.txt out" == (@change == :folder)
        assert everything(dir) == before
      end
    end

    test "refuses the restore of a checkpoint without files", %{dir: dir} do
      File.rm!(Path.join(dir, "a.txt"))
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      write!(dir, "loose.txt", "loose\n")

      assert {:error, message} = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert message =~ "looking for git repositories in the workspace took longer than 0 ms. "
      assert File.exists?(Path.join(dir, "loose.txt"))
    end
  end

  # A bare repository or a `--separate-git-dir` is untracked files to the git around it, and
  # a clean removed them, with commits nothing else had.
  describe "a git folder of another name than .git" do
    for {title, workspace, path, how} <- [
          {"the checkpoint does not have", ".", "store.git", :new},
          {"the checkpoint does not have, deep in a new folder", ".", "new/in/store.git", :new},
          {"the checkpoint does not have, in a workspace that is a folder of the repository",
           "packages/app", "store.git", :new},
          {"the checkpoint does not have, named like a pattern", ".", "s[to]*re", :new},
          {"git ignores", ".", "store.git", :ignored},
          {"a .gitignore of the undone run hid", ".", "store.git", :hidden},
          {"was staged since", ".", "store.git", :staged},
          {"the checkpoint has an older state of", ".", "store.git", :older}
        ],
        kind <- [:bare, :separate] do
      @workspace workspace
      @path path
      @how how
      @kind kind
      test "is kept by a restore, one #{title}: #{kind}", %{dir: dir} do
        cwd = Path.expand(@workspace, dir)
        write!(cwd, "kept.txt", "kept\n")
        if @how == :older, do: nest(cwd, @path, @kind)
        :ok = Checkpoint.capture(cwd, "refs/hal-c2/cp")
        nest = if @how == :older, do: Path.join(cwd, @path), else: nest(cwd, @path, @kind)
        if @how == :ignored, do: write!(dir, ".git/info/exclude", "/#{@path}/\n")
        if @how == :hidden, do: write!(dir, ".gitignore", "/#{@path}/\n")
        if @how == :staged, do: git!(cwd, ["add", @path])
        later = later(nest)
        before = everything(nest)
        write!(cwd, "kept.txt", "later\n")
        write!(cwd, "loose/HEAD", "an ordinary file\n")
        write!(cwd, "loose/objects/file", "an ordinary file\n")

        assert :ok = Checkpoint.restore(cwd, "refs/hal-c2/cp")
        assert File.read!(Path.join(cwd, "kept.txt")) == "kept\n"
        refute File.exists?(Path.join(cwd, "loose"))
        refute File.exists?(Path.join(dir, ".gitignore"))
        assert git!(nest, ["--git-dir=.", "cat-file", "-t", later]) == "commit\n"
        # Its refs are files of the checkpoint, when that has them.
        unless @how == :older, do: assert(everything(nest) == before)
      end
    end

    # Git tracks one of its files and ignores the rest, so no listing of untracked files names
    # it. The restore takes the tracked one away, and with any of these three gone nothing
    # tells a repository any more.
    for {title, path, ignore} <- [
          {"a .gitignore", "store.git", ".gitignore"},
          {"a nested .gitignore", "new/in/store.git", "new/in/.gitignore"},
          {"the repository's own exclude file", "store.git", ".git/info/exclude"}
        ],
        part <- [:head, :object, :ref],
        kind <- [:bare, :separate] do
      @path path
      @ignore ignore
      @part part
      @kind kind
      test "is kept with only its #{part} staged and the rest ignored by #{title}: #{kind}",
           %{dir: dir} do
        :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
        nest = nest(dir, @path, @kind)
        later = later(nest)
        git!(dir, ["add", Path.join(@path, part(@part, later))])
        write!(dir, @ignore, "/#{Path.basename(@path)}/\n")
        write!(dir, "a.txt", "later\n")
        before = everything(dir)
        :ok = Checkpoint.capture(dir, "refs/hal-c2/snapshot")

        assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
        assert File.read!(Path.join(dir, "a.txt")) == "one\n"
        assert git!(nest, ["--git-dir=.", "cat-file", "-t", later]) == "commit\n"
        left = Map.filter(before, fn {name, _} -> String.starts_with?(name, @path <> "/") end)
        assert everything(dir) == Map.put(left, "a.txt", "one\n")

        # As a failed rewind is undone.
        assert :ok = Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/cp")
        assert everything(dir) == before
      end
    end

    # The user's index has all of it, so nothing is lost with the files.
    test "goes as other files do with every file of it staged", %{dir: dir} do
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      later(nest(dir, "store.git", :bare))
      git!(dir, ~w(add store.git))
      write!(dir, ".gitignore", "/store.git/\n")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert everything(dir) == %{"a.txt" => "one\n"}
    end

    test "is kept in a submodule with only its HEAD staged and the rest ignored", %{dir: dir} do
      sub = submodule(dir, "vendor/lib")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      nest = nest(sub, "store.git", :bare)
      later = later(nest)
      git!(sub, ~w(add store.git/HEAD))
      write!(sub, ".gitignore", "/store.git/\n")
      before = everything(nest)

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert git!(nest, ["--git-dir=.", "cat-file", "-t", later]) == "commit\n"
      assert everything(nest) == before
      refute File.exists?(Path.join(sub, ".gitignore"))
    end

    test "is kept in a submodule", %{dir: dir} do
      sub = submodule(dir, "vendor/lib")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      nest = nest(sub, "store.git", :bare)
      before = everything(nest)
      write!(sub, "loose.txt", "loose\n")

      assert :ok = Checkpoint.restore(dir, "refs/hal-c2/cp")
      assert everything(nest) == before
      refute File.exists?(Path.join(sub, "loose.txt"))
    end
  end

  # A service without a UTF-8 locale: Erlang then gives a name's bytes, and the folder the
  # repository is in was looked for under another name.
  @tag timeout: 120_000
  test "a repository below a folder named beyond ASCII is seen without a UTF-8 locale",
       %{dir: dir} do
    write!(dir, "lib", "a file\n")
    :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
    File.rm!(Path.join(dir, "lib"))
    nest(dir, "lib/þí/nest", :own)
    now = everything(dir)
    args = [~c"+fnl" | Enum.flat_map(:code.get_path(), &[~c"-pa", &1])]
    {:ok, peer, _} = :peer.start_link(%{connection: :standard_io, args: args})
    call = &:peer.call(peer, &1, &2, &3, 60_000)
    assert call.(:file, :native_name_encoding, []) == :latin1
    {:ok, _} = call.(Application, :ensure_all_started, [:exile])

    for {key, value} <- Application.get_all_env(:hal_c2),
        do: call.(Application, :put_env, [:hal_c2, key, value])

    assert {:error, {1, message}} = call.(Checkpoint, :restorable, [dir, "refs/hal-c2/cp"])
    assert message =~ "delete the git repository in lib/þí/nest, "
    assert everything(dir) == now
    :peer.stop(peer)
  end

  # The target holds a bare repository as plain files, a fixture say. Where the user has
  # something else now, the rewind writes it, and a failed rewind has to take it away again.
  describe "a restore over a git folder another one just wrote" do
    for {title, users} <- [
          {"a file at its path", "lib/nest.git"},
          {"a file at a folder above it", "lib"},
          {"nothing there", nil}
        ],
        entry <- if(users, do: [:file, :link], else: [:file]) do
      @users users
      @entry entry
      test "puts back #{title}, a #{entry}", %{dir: dir} do
        {_nest, before} = written_over(dir, @users, @entry)
        assert :ok = Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/target")
        assert everything(dir) == before
      end
    end

    # Only what that restore wrote gives way.
    for {title, change} <- [
          {"a commit was made in it since", :commit},
          {"a repository was made in it since", :repository}
        ] do
      @change change
      test "is refused when #{title}", %{dir: dir} do
        {nest, _before} = written_over(dir, "lib", :file)
        if @change == :commit, do: later(nest), else: nest(nest, "own", :own)
        now = everything(dir)

        assert {:error, {_, message}} =
                 Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/target")

        assert message =~ "delete the git repository in lib/nest.git, "
        assert everything(dir) == now
      end
    end

    # A moved thread's files go into a new worktree of its branch, which wrote the fixture.
    test "puts a checkpoint's files into a new worktree of a commit that has one", %{dir: dir} do
      later(nest(dir, "lib/nest.git", :bare))
      commit!(dir, "lib")
      File.rm_rf!(Path.join(dir, "lib"))
      write!(dir, "lib", "the thread's\n")
      :ok = Checkpoint.capture(dir, "refs/hal-c2/cp")
      worktree = nest(dir, "worktree", :worktree)
      assert File.exists?(Path.join(worktree, "lib/nest.git/HEAD"))

      assert :ok = Checkpoint.restore_over(worktree, "refs/hal-c2/cp", "HEAD")
      assert File.read!(Path.join(worktree, "lib")) == "the thread's\n"
    end

    # Git lists nothing below a submodule, so what is in its folder is not in the listing.
    for {title, users} <- [{"is refused", "lib"}, {"leaves it", nil}] do
      @users users
      test "#{title} when a repository was made where that commit has a submodule",
           %{dir: dir} do
        if @users, do: write!(dir, @users, "a file\n")
        :ok = Checkpoint.capture(dir, "refs/hal-c2/snapshot")
        File.rm(Path.join(dir, "lib"))
        link = "160000,#{String.trim(git!(dir, ~w(rev-parse HEAD)))},lib"
        git!(dir, ["update-index", "--add", "--cacheinfo", link])
        git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m submodule))
        git!(dir, ~w(update-ref refs/hal-c2/target HEAD))
        later(nest(dir, "lib", :bare))
        write!(dir, "lib/extra.txt", "extra\n")
        now = everything(dir)

        restored = Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/target")

        if @users,
          do:
            assert(
              {:error, {1, "restoring would delete the git repository in lib," <> _}} = restored
            ),
          else: assert(restored == :ok)

        assert everything(dir) == now
      end
    end

    # A file of the workspace's own is no index of the MC's, whatever its name.
    test "is refused when an index in the workspace has the commit made in it since",
         %{dir: dir} do
      {nest, _before} = written_over(dir, "lib", :file)
      later(nest)
      index = [cd: dir, env: [{"GIT_INDEX_FILE", "hal-c2-no-index"}]]
      {_, 0} = System.cmd("git", ~w(add -A), index)
      now = everything(dir)

      assert {:error, {1, message}} =
               Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/target")

      assert message =~ "delete the git repository in lib/nest.git, "
      assert everything(dir) == now
    end

    test "puts the files back beside a file that is no index", %{dir: dir} do
      write!(dir, "hal-c2-no-index", "no index\n")
      {_nest, before} = written_over(dir, "lib", :file)
      assert :ok = Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/target")
      assert everything(dir) == before
    end

    test "is refused when that commit cannot be read", %{dir: dir} do
      written_over(dir, "lib", :file)
      now = everything(dir)

      assert {:error, _} =
               Checkpoint.restore_over(dir, "refs/hal-c2/snapshot", "refs/hal-c2/gone")

      assert everything(dir) == now
    end
  end

  # `target` has a bare repository's files where `snapshot` has the user's `entry` (at
  # `path`, or none), and was just restored. Answers it and what the snapshot has.
  defp written_over(dir, path, entry) do
    nest = nest(dir, "lib/nest.git", :bare)
    # Git tells no repository without `refs`, and a checkpoint has no empty folder: a clone's
    # refs are all in one file beside it.
    later(nest)
    :ok = Checkpoint.capture(dir, "refs/hal-c2/target")
    File.rm_rf!(Path.join(dir, "lib"))
    if path, do: in_the_way(dir, path, entry)
    before = everything(dir)
    :ok = Checkpoint.capture(dir, "refs/hal-c2/snapshot")
    :ok = Checkpoint.restore(dir, "refs/hal-c2/target")
    assert File.exists?(Path.join(nest, "HEAD"))
    {nest, before}
  end

  # The restore to `refs/hal-c2/cp` is refused as `repository` has its own data at `path`, and
  # changes nothing.
  defp assert_part_kept(dir, repository, path) do
    before = everything(dir)
    result = Checkpoint.restore(dir, "refs/hal-c2/cp")
    assert everything(dir) == before
    assert {:error, {1, message}} = result
    assert message =~ "replace part of the git repository in #{repository}, "
    assert message =~ "a file or link at #{path}. "
    assert message =~ "Move #{repository} out of the workspace and try again"
    assert message =~ "or rewind the conversation without restoring files"
    # Known before anything is saved first, too.
    assert Checkpoint.restorable(dir, "refs/hal-c2/cp") == result
  end

  # Makes the bare repository `nest` one that is told less easily.
  defp change(nest, elsewhere, change) do
    head = Path.join(nest, "HEAD")
    if change in [:link, :link_elsewhere, :dangling], do: File.rm!(head)

    case change do
      :detached ->
        File.write!(head, git!(nest, ~w(--git-dir=. rev-parse HEAD)))

      :link ->
        File.ln_s!("refs/heads/main", head)

      :link_elsewhere ->
        write!(elsewhere, "HEAD", "ref: refs/heads/main\n")
        File.ln_s!(Path.join(elsewhere, "HEAD"), head)

      :dangling ->
        File.ln_s!(Path.join(elsewhere, "gone"), head)

      :unreadable ->
        File.chmod!(head, 0)

      :empty ->
        File.write!(head, "")

      :linked_objects ->
        File.rename!(Path.join(nest, "objects"), Path.join(elsewhere, "objects"))
        File.ln_s!(Path.join(elsewhere, "objects"), Path.join(nest, "objects"))
    end
  end

  # Every file and link below `dir`, whether or not it can be read.
  defp everything_or_unreadable(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        {:ok, %{type: type, size: size}} = File.lstat(path),
        type != :directory,
        do: {Path.relative_to(path, dir), type, size}
  end

  # A commit in the git folder `nest` that no other one has.
  defp later(nest) do
    identity = ~w(--git-dir=. -c user.name=t -c user.email=t@t)
    commit = git!(nest, identity ++ ~w(commit-tree HEAD^{tree} -p HEAD -m later))
    git!(nest, ["--git-dir=.", "update-ref", "HEAD", String.trim(commit)])
    String.trim(commit)
  end

  # A file git tells the git folder by, or that of its commit `later`.
  defp part(:head, _later), do: "HEAD"
  defp part(:ref, _later), do: "refs/heads/main"

  defp part(:object, later) do
    {folder, name} = String.split_at(later, 2)
    Path.join(["objects", folder, name])
  end

  defp in_the_way(dir, path, :file), do: write!(dir, path, "a file\n")

  defp in_the_way(dir, path, :link) do
    File.mkdir_p!(Path.dirname(Path.join(dir, path)))
    File.ln_s!("packages", Path.join(dir, path))
  end

  # A submodule that is not filled: `git add` keeps it as long as its folder is there.
  defp in_the_way(dir, path, :gitlink) do
    File.mkdir_p!(Path.join(dir, path))
    link = "160000,#{String.trim(git!(dir, ~w(rev-parse HEAD)))},#{path}"
    git!(dir, ["update-index", "--add", "--cacheinfo", link])
    # A capture has a submodule that is not filled only once it is committed.
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m link))
  end

  # A repository at `path` below `dir`, with a commit of its own.
  defp nest(dir, path, :bare) do
    source = nest(dir <> "-source", "own", :own)
    on_exit(fn -> File.rm_rf!(dir <> "-source") end)
    nest = Path.join(dir, path)
    git!(dir, ["clone", "-q", "--bare", source, nest])
    nest
  end

  # The git folder of a repository whose files are elsewhere.
  defp nest(dir, path, :separate) do
    work = dir <> "-work"
    on_exit(fn -> File.rm_rf!(work) end)
    nest = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(nest))
    git!(dir, ["init", "-q", "-b", "main", "--separate-git-dir", nest, work])
    write!(work, "own.txt", "own\n")
    commit!(work, "own.txt")
    nest
  end

  defp nest(dir, path, :worktree) do
    nest = Path.join(dir, path)
    git!(dir, ["worktree", "add", "-q", "-b", "nest", nest])
    nest
  end

  # In a build cache, which a checkpoint leaves out.
  defp nest(dir, path, :cached) do
    tag = Path.join(Path.dirname(path), "CACHEDIR.TAG")
    write!(dir, tag, "Signature: 8a477f597d28d172789f06886806bc55\n")
    nest(dir, path, :own)
  end

  defp nest(dir, path, kind) do
    nest = Path.join(dir, path)
    write!(nest, "own.txt", "own\n")
    git!(nest, ~w(init -q -b main))
    if kind != :unborn, do: commit!(nest, "own.txt")
    if kind == :staged, do: git!(dir, ["add", path])
    if kind == :ignored, do: write!(dir, ".git/info/exclude", "/#{path}/\n")
    nest
  end

  defp submodule(dir, path) do
    source = nest(dir <> "-lib", "own", :own)
    on_exit(fn -> File.rm_rf!(dir <> "-lib") end)
    git!(dir, ~w(-c protocol.file.allow=always submodule add -q) ++ [source, path])
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m submodule))
    Path.join(dir, path)
  end

  # Every file and link below `dir`, the nested repositories' own files among them, and
  # not the repository's own.
  defp everything(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        name = Path.relative_to(path, dir),
        not String.starts_with?(name, ".git/"),
        {:ok, %{type: type}} = File.lstat(path),
        type != :directory,
        into: %{},
        do: {name, if(type == :symlink, do: File.read_link!(path), else: File.read!(path))}
  end

  defp write!(dir, path, text) do
    full = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, text)
  end

  defp commit!(dir, path) do
    git!(dir, ["add", path])
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m) ++ [path])
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    out
  end
end
