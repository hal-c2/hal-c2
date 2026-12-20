defmodule HalC2.Steps.SourceControl.PullRequestReviewAzure do
  @moduledoc """
  Azure DevOps steps of `features/source-control/pull-request-review.feature` and
  `review-diffs.feature`. Azure is the fake `az`; `context.azure` holds the pull request
  (`azure_pull_request/2`): its policies, threads and iterations (pushes), each a list
  of changed files with both versions, answered afresh by `answer/1` on each change.
  Blobs are answered as `az devops invoke` writes them, a zip named by blob id.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @repository "acme/shop/_git/shop"
  @web "https://dev.azure.com/acme/shop/_git/shop"
  @build "0609b952-1397-4640-95ec-e00a01b2c241"
  @status "cbdc66da-9728-4af8-aada-9a5a32e4a226"
  @reviewers "fa4e907d-c16b-4a4c-9dfa-4906e5d171dd"
  @connection "ERROR: HTTPSConnectionPool(host='dev.azure.com', port=443): Max retries exceeded with url: /acme/shop/_apis/git (Caused by NewConnectionError('Failed to establish a new connection: [Errno 111] Connection refused'))"
  # A slice's ceilings in `HalC2.PullRequests.Azure`.
  @slice_bytes 256 * 1024
  @slice_edits 6000

  # --- the pull request -----------------------------------------------------------------

  step "an Azure DevOps comment on pull request {int} is pinned to the path {string}",
       %{args: [number, path]} = context do
    context
    |> azure_pull_request(number)
    |> put_in([:azure, :threads], [
      thread(11, path, [{1, "Rename this", "2026-07-05T10:00:00Z"}])
    ])
    |> answer()
  end

  step "the comment is pinned to {string}, as the diff names it", %{args: [path]} = context do
    context = read_activity(context)
    assert [%{"kind" => "review-comment", "path" => ^path}] = context.activity["comments"]
    assert [%{"path" => ^path, "line" => 3}] = context.activity["reviewThreads"]
    context
  end

  step "the comment is a general comment, not pinned to a file", context do
    context = read_activity(context)
    assert [%{"kind" => "issue-comment", "path" => nil}] = context.activity["comments"]
    assert context.activity["reviewThreads"] == []
    context
  end

  step "an Azure DevOps pull request with one thread on {string} and one thread on no file",
       %{args: [path]} = context do
    # Each thread's replies come newest first, as Azure need not order them, and the
    # host's own notes of what happened are among them.
    context
    |> azure_pull_request(42)
    |> put_in([:azure, :threads], [
      thread(11, "/" <> path, [
        {2, "Done, it is.", "2026-07-05T10:20:00Z"},
        {3, "Policy evaluation", "2026-07-05T10:21:00Z", "system"},
        {1, "This should round down.", "2026-07-05T10:00:00Z"}
      ]),
      thread(12, nil, [
        {2, "Yes, at debug.", "2026-07-05T10:30:00Z"},
        {1, "Should we log this?", "2026-07-05T10:10:00Z"}
      ]),
      thread(13, nil, [{1, "Microsoft.VisualStudio voted 10", "2026-07-05T10:40:00Z", "system"}])
    ])
    |> Map.put(:azure_file, path)
    |> answer()
  end

  step "the thread on {string} is listed as a comment on that file", %{args: [path]} = context do
    on_file = Enum.filter(context.activity["comments"], &(&1["path"] == path))
    assert Enum.map(on_file, & &1["kind"]) == ["review-comment", "review-comment"]

    assert [%{"path" => ^path, "line" => 3, "side" => "right", "isResolved" => false}] =
             context.activity["reviewThreads"]

    context
  end

  step "the other thread is listed as a plain comment", context do
    plain = Enum.filter(context.activity["comments"], &(&1["path"] == nil))
    assert Enum.map(plain, & &1["kind"]) == ["issue-comment", "issue-comment"]
    assert Enum.map(plain, & &1["body"]) == ["Should we log this?", "Yes, at debug."]
    context
  end

  step "the replies of each thread follow it oldest first", context do
    [thread] = context.activity["reviewThreads"]

    assert Enum.map(thread["comments"], & &1["body"]) ==
             ["This should round down.", "Done, it is."]

    times = Enum.map(context.activity["comments"], & &1["createdAt"])
    assert times == Enum.sort(times)
    assert length(times) == 4
    context
  end

  step "Azure DevOps cannot say where the conversation of pull request {int} is kept",
       %{args: [number]} = context do
    context
    |> azure_pull_request(number)
    |> put_in([:azure, :threads], [thread(11, nil, [{1, "Hidden", "2026-07-05T10:00:00Z"}])])
    |> put_in([:azure, :pr, "repository"], %{"webUrl" => @web})
    |> answer()
  end

  step "no comments are listed", context do
    assert context.activity["comments"] == []
    context
  end

  step "no review threads or commits are listed", context do
    assert context.activity["reviewThreads"] == []
    assert context.activity["commits"] == []
    context
  end

  step "an Azure DevOps pull request has Build and Status policy evaluations alongside reviewer policies",
       context do
    context
    |> azure_pull_request(42)
    |> put_in([:azure, :policies], [
      policy(@build, "Build", %{"displayName" => "CI"}, "approved", %{"buildId" => 99}),
      policy(@status, "Status", %{"statusName" => "coverage"}, "rejected", %{}),
      policy(
        @reviewers,
        "Minimum number of reviewers",
        %{"minimumApproverCount" => 2},
        "queued",
        %{}
      )
    ])
    |> answer()
  end

  step "the MC loads pull request detail, summary or checks for a watch", context do
    {checks, context} = World.call(context, "pullRequests.checks", Shared.pr_ref(context))
    ref = Map.put(Shared.pr_ref(context), "host", "dev.azure.com")

    Map.put(context, :azure_reads, %{
      detail: Shared.pr_detail!(context),
      checks: checks,
      summary: HalC2.PullRequests.summaries([ref])[ref]
    })
  end

  step "Build and Status policy evaluations are reported as pull request checks while reviewer policies are excluded",
       context do
    %{detail: detail, checks: checks, summary: summary} = context.azure_reads
    assert {:ok, %{"checks" => from_checks}} = checks

    expected = [
      %{
        "name" => "CI",
        "status" => "success",
        "description" => nil,
        "url" => "https://dev.azure.com/acme/shop/_build/results?buildId=99"
      },
      %{"name" => "coverage", "status" => "failure", "description" => nil, "url" => nil}
    ]

    assert from_checks == expected
    assert detail["checks"] == expected
    assert detail["provider"] == "azure-devops"
    assert %{"checksState" => "failing", "failedChecks" => [%{"name" => "coverage"}]} = summary
    context
  end

  # --- the code -------------------------------------------------------------------------

  step "an Azure DevOps pull request whose change is larger than one slice may carry", context do
    # Eight files that cost a slice its effort before their size, then four whose size
    # fills one before its effort.
    narrow =
      for f <- 1..8,
          do: added("src/gen/f#{f}.ts", lines(1000, &"export const v#{f}_#{&1} = #{&1};"))

    wide = for f <- 1..4, do: added("src/wide/w#{f}.txt", lines(1000, &wide_line(f, &1)))
    azure_code(context, [narrow ++ wide])
  end

  step "each slice stops at its size and effort ceiling", context do
    {done, [_last]} = Enum.split(context.slices, -1)
    assert length(done) >= 2

    reasons =
      for slice <- done do
        sections = sections(slice["patch"])
        {bytes, edits} = weight(sections)
        {bytes_before, edits_before} = weight(Enum.drop(sections, -1))
        # It stopped once a ceiling was reached, not before nor a file after.
        assert bytes >= @slice_bytes or edits >= @slice_edits
        assert bytes_before < @slice_bytes and edits_before < @slice_edits
        if edits >= @slice_edits, do: :effort, else: :size
      end

    assert :effort in reasons and :size in reasons
    context
  end

  step "the next slice carries on from where the last one stopped", context do
    assert slice_paths(context.slices) == paths(context, 1)
    context
  end

  step "an Azure DevOps pull request changes a file too large to compare", context do
    big = lines(20_000, &"#{&1}: #{String.duplicate("x", 40)}")

    azure_code(context, [
      [
        changed("src/cart.ts", "total\n", "total + tax\n"),
        added("data/fixtures.json", big),
        changed("src/tax.ts", "rate\n", "rate * 2\n")
      ]
    ])
    |> Map.put(:azure_file, "data/fixtures.json")
  end

  step "the file is listed in its place without its changes", context do
    assert_withheld_in_place(context)
  end

  step "the other files are shown with theirs", context do
    for {path, section} <- by_path(context.slices), path != context.azure_file do
      assert section =~ ~r/^@@ /m, path
    end

    context
  end

  step "the connection to Azure DevOps fails while its code is being read", context do
    context
    |> azure_code([
      [changed("src/cart.ts", "total\n", "total + tax\n"), added("src/tax.ts", "rate\n")]
    ])
    |> put_in([:azure, :blob_failure], @connection)
    |> put_in([:azure, :item_failure], @connection)
    |> answer()
  end

  step "the user opens the code of an Azure DevOps pull request", context do
    open_code(context)
  end

  step "the user opens the code of the pull request", context do
    open_code(context)
  end

  step "the files are not listed as unreadable one by one", context do
    assert {502, body} = context.diff_read
    refute Map.has_key?(body, "patch")
    assert body["detail"] =~ "Max retries exceeded"
    context
  end

  step "Azure DevOps refuses to hand over the contents of one changed file", context do
    context
    |> azure_code([
      [
        changed("src/cart.ts", "total\n", "total + tax\n"),
        added("src/locked.bin.ts", "secret\n"),
        changed("src/tax.ts", "rate\n", "rate * 2\n")
      ]
    ])
    |> put_in([:azure, :withheld], MapSet.new(["src/locked.bin.ts"]))
    |> put_in([:azure, :refused], MapSet.new(["src/locked.bin.ts"]))
    |> Map.put(:azure_file, "src/locked.bin.ts")
    |> answer()
  end

  step "that file is listed in its place without its changes", context do
    assert_withheld_in_place(context)
  end

  step "the user is reading the code of an Azure DevOps pull request in slices", context do
    files = for f <- 1..8, do: added("src/gen/f#{f}.ts", lines(1000, &"v1 #{f}.#{&1}"))
    context = azure_code(context, [files])
    {200, first} = post_diff(context, nil)
    assert is_binary(first["nextCursor"])
    Map.put(context, :slices, [first])
  end

  step "the author pushes again between two slices", context do
    # The new push changes every file and adds one ahead of them all.
    pushed =
      [added("src/aaa.ts", "new\n")] ++
        for f <- 1..8, do: added("src/gen/f#{f}.ts", lines(1000, &"v2 #{f}.#{&1}"))

    context
    |> update_in([:azure, :iterations], &(&1 ++ [pushed]))
    |> answer()
  end

  step "the next slice is read", context do
    [first] = context.slices
    Map.put(context, :slices, [first | follow(context, first["nextCursor"])])
  end

  step "it carries on from the push the first slice was read at", context do
    patch = Enum.map_join(context.slices, & &1["patch"])
    assert patch =~ "+v1 8.1000"
    refute patch =~ "v2 "
    context
  end

  step "no file is repeated or skipped", context do
    assert slice_paths(context.slices) == paths(context, 1)
    context
  end

  step "a client holds a diff position that did not come from Azure DevOps", context do
    context
    |> azure_code([
      [
        changed("src/cart.ts", "total\n", "total + tax\n"),
        added("src/tax.ts", "rate\n"),
        added("src/zone.ts", "zone\n")
      ]
    ])
    |> Map.put(:cursor, "Y3Vyc29yOnYyOpHOAAAB")
  end

  step "it asks for the next slice of an Azure DevOps pull request", context do
    {200, slice} = post_diff(context, context.cursor)
    Map.put(context, :slices, [slice])
  end

  step "the diff starts again from its first file", context do
    assert slice_paths(context.slices) == paths(context, 1)
    context
  end

  step "an Azure DevOps pull request whose list of changed files runs past the longest list the MC follows",
       context do
    files = for f <- 1..15, do: added("src/page/p#{f}.ts", "page #{f}\n")
    context |> azure_code([files]) |> put_in([:azure, :pages], 5) |> answer()
  end

  step "the files read are listed", context do
    assert slice_paths(context.slices) == paths(context, 1)
    context
  end

  step "the diff says it is incomplete", context do
    assert List.last(context.slices)["truncated"] == true
    context
  end

  step "an Azure DevOps pull request whose change includes a folder", context do
    azure_code(context, [
      [
        folder("src/lib"),
        added("src/lib/a.ts", "a\n"),
        added("src/lib/b.ts", "b\n")
      ]
    ])
  end

  step "only the files inside it are listed", context do
    assert slice_paths(context.slices) == ["src/lib/a.ts", "src/lib/b.ts"]
    context
  end

  step "an Azure DevOps pull request changes dozens of files", context do
    files = for f <- 1..40, do: changed("src/many/m#{f}.ts", "old #{f}\n", "new #{f}\n")
    azure_code(context, [files])
  end

  step "the user opens the pull request Code tab", context do
    open_code(context)
  end

  step "the MC fetches changed file blobs in batched requests of up to 100 blobs instead of spawning two Azure CLI runs per file",
       context do
    batches = World.cli_calls(context, "--resource blobs")
    assert [_ | _] = batches
    asked = for call <- batches, do: JSON.decode!(call["stdin"])
    assert Enum.all?(asked, &(length(&1) <= 100))
    assert asked |> List.flatten() |> length() == 80
    assert length(batches) < 40
    assert World.cli_calls(context, "--resource items") == []

    for {path, section} <- by_path(context.slices) do
      assert section =~ ~r/^@@ /m, path
    end

    assert length(slice_paths(context.slices)) == 40
    context
  end

  step "Azure DevOps reports TF400733 without an HTTP status while reading a file", context do
    context
    |> azure_code([[changed("src/cart.ts", "total\n", "total + tax\n")]])
    |> put_in([:azure, :withheld], MapSet.new(["src/cart.ts"]))
    |> put_in(
      [:azure, :item_failure],
      "ERROR: TF400733: The request has been canceled: Request was blocked due to exceeding usage of resource 'Concurrency' in namespace 'User'."
    )
    |> answer()
    |> open_code()
  end

  step "the diff fails with a rate limit error instead of showing an empty file change",
       context do
    assert {502, body} = context.diff_read
    refute Map.has_key?(body, "patch")
    assert body["detail"] =~ ~r/rate limit/i
    assert body["detail"] =~ "TF400733"
    context
  end

  # --- the fake ---------------------------------------------------------------------------

  # An Azure DevOps project with the open pull request `number`, which the scenario's
  # pull request steps (`Shared.pr_ref/1`) then read.
  defp azure_pull_request(%{azure: _} = context, _number), do: context

  defp azure_pull_request(context, number) do
    context = World.create_project(context, @repository)
    World.git!(World.project(context, @repository).root, ["remote", "add", "origin", @web])

    context
    |> World.fake_cli(["az"])
    |> Map.merge(%{pr_repository: @repository, pr_number: number})
    |> Map.put(:azure, %{
      number: number,
      dir: Mc.tmp_dir(context.mc, "azure"),
      pr: %{
        "pullRequestId" => number,
        "title" => "Add the tax table",
        "description" => "Adds the tax table.",
        "status" => "active",
        "isDraft" => false,
        "sourceRefName" => "refs/heads/feature/tax",
        "targetRefName" => "refs/heads/main",
        "creationDate" => "2026-07-01T09:00:00Z",
        "createdBy" => %{"uniqueName" => "ada@example.com", "displayName" => "Ada"},
        "reviewers" => [%{"uniqueName" => "grace@example.com", "displayName" => "Grace"}],
        "lastMergeSourceCommit" => %{"commitId" => "head-1"},
        "repository" => %{
          "id" => "repo-guid",
          "name" => "shop",
          "webUrl" => @web,
          "project" => %{"id" => "project-guid", "name" => "shop"}
        },
        "_links" => %{"web" => %{"href" => "#{@web}/pullrequest/#{number}"}}
      },
      policies: [],
      threads: [],
      iterations: [],
      withheld: MapSet.new(),
      refused: MapSet.new(),
      blob_failure: nil,
      item_failure: nil,
      pages: nil
    })
    |> answer()
  end

  # The pull request with `iterations`, each the files one push left changed.
  defp azure_code(context, iterations) do
    context |> azure_pull_request(42) |> put_in([:azure, :iterations], iterations) |> answer()
  end

  defp answer(%{azure: az} = context) do
    number = az.number

    iterations =
      for {_files, i} <- Enum.with_index(az.iterations, 1) do
        %{
          "id" => i,
          "sourceRefCommit" => %{"commitId" => "head-#{i}"},
          "commonRefCommit" => %{"commitId" => "base"},
          "targetRefCommit" => %{"commitId" => "main"}
        }
      end

    zip = Path.join(az.dir, "blobs-#{System.unique_integer([:positive])}.zip")
    File.write!(zip, zip(az))

    blobs =
      if az.blob_failure,
        do: %{
          "cmd" => "az",
          "args" => ["--resource blobs"],
          "exit" => 1,
          "stderr" => az.blob_failure
        },
        else: %{"cmd" => "az", "args" => ["--resource blobs"], "out_file" => zip}

    item_failure =
      if az.item_failure,
        do: [
          %{
            "cmd" => "az",
            "args" => ["--resource items"],
            "exit" => 1,
            "stderr" => az.item_failure
          }
        ],
        else: []

    rules =
      item_failure ++
        [
          blobs,
          %{"cmd" => "az", "args" => ["repos pr show", "--id #{number}"], "stdout" => az.pr},
          %{
            "cmd" => "az",
            "args" => ["repos pr policy list", "--id #{number}"],
            "stdout" => az.policies
          },
          %{
            "cmd" => "az",
            "args" => ["--resource pullRequestThreads", "pullRequestId=#{number}"],
            "stdout" => %{"value" => az.threads, "count" => length(az.threads)}
          },
          %{
            "cmd" => "az",
            "args" => ["--resource pullRequestIterations ", "pullRequestId=#{number}"],
            "stdout" => %{"value" => iterations, "count" => length(iterations)}
          }
        ] ++
        change_rules(az) ++ item_rules(az)

    World.cli_rules(context, rules)
  end

  # Each push's change list; with `pages`, the first push's list in that many pages, the
  # last of which still names a page further on than the MC follows.
  defp change_rules(az) do
    for {files, i} <- Enum.with_index(az.iterations, 1), reduce: [] do
      rules ->
        entries = Enum.map(files, &entry/1)

        paged =
          if az.pages && i == 1 do
            per = div(length(entries) + az.pages - 1, az.pages)

            for {chunk, p} <- Enum.with_index(Enum.chunk_every(entries, per)) do
              %{
                "cmd" => "az",
                "args" => [
                  "--resource pullRequestIterationChanges",
                  "iterationId=#{i}",
                  "$skip=#{p * 2000} "
                ],
                "stdout" => %{"changeEntries" => chunk, "nextSkip" => (p + 1) * 2000}
              }
            end
          else
            []
          end

        paged ++
          [
            %{
              "cmd" => "az",
              "args" => ["--resource pullRequestIterationChanges", "iterationId=#{i}"],
              "stdout" => %{"changeEntries" => entries, "nextSkip" => 0}
            }
          ] ++ rules
    end
  end

  # A file read by path, for the blobs the batch did not give: refused when the scenario
  # has Azure refuse it.
  defp item_rules(az) do
    for {files, i} <- Enum.with_index(az.iterations, 1),
        %{folder: false} = file <- files,
        {text, commit} <- [{file.old, "base"}, {file.new, "head-#{i}"}],
        is_binary(text) do
      args = [
        "--resource items",
        "path=#{URI.encode("/" <> file.path, &URI.char_unreserved?/1)} ",
        "version=#{commit} "
      ]

      if file.path in az.refused,
        do: %{
          "cmd" => "az",
          "args" => args,
          "exit" => 1,
          "stderr" =>
            "ERROR: TF401174: The item '/#{file.path}' could not be found in the repository 'shop'.\n"
        },
        else: %{
          "cmd" => "az",
          "args" => args,
          "stdout" => %{"path" => "/" <> file.path, "content" => text}
        }
    end
  end

  defp zip(az) do
    files =
      for files <- az.iterations,
          %{folder: false} = file <- files,
          file.path not in az.withheld,
          text <- [file.old, file.new],
          is_binary(text),
          uniq: true,
          do: {~c"#{blob_id(text)}", text}

    {:ok, {_name, zip}} = :zip.create(~c"blobs.zip", files, [:memory])
    zip
  end

  defp entry(%{folder: true, path: path}),
    do: %{
      "changeType" => "add",
      "item" => %{"path" => "/" <> path, "isFolder" => true, "gitObjectType" => "tree"}
    }

  defp entry(file) do
    %{
      "changeType" =>
        cond do
          file.old == nil -> "add"
          file.new == nil -> "delete"
          true -> "edit"
        end,
      "item" =>
        %{"path" => "/" <> file.path, "gitObjectType" => "blob"}
        |> put_id("objectId", file.new)
        |> put_id("originalObjectId", file.old)
    }
  end

  defp put_id(item, _key, nil), do: item
  defp put_id(item, key, text), do: Map.put(item, key, blob_id(text))

  defp blob_id(text), do: :crypto.hash(:sha, text) |> Base.encode16(case: :lower)

  defp added(path, text), do: %{path: path, old: nil, new: text, folder: false}
  defp changed(path, old, new), do: %{path: path, old: old, new: new, folder: false}
  defp folder(path), do: %{path: path, old: nil, new: nil, folder: true}

  defp lines(n, line), do: Enum.map_join(1..n, &(line.(&1) <> "\n"))

  defp wide_line(f, n), do: "#{f}.#{n} " <> String.duplicate("w", 120)

  defp thread(id, path, comments) do
    %{
      "id" => id,
      "status" => "active",
      "isDeleted" => false,
      "comments" =>
        for c <- comments do
          {cid, body, at, type} =
            case c do
              {cid, body, at} -> {cid, body, at, "text"}
              four -> four
            end

          %{
            "id" => cid,
            "content" => body,
            "publishedDate" => at,
            "commentType" => type,
            "author" => %{"uniqueName" => "grace@example.com", "displayName" => "Grace"}
          }
        end
    }
    |> then(fn t ->
      if path,
        do:
          Map.put(t, "threadContext", %{
            "filePath" => path,
            "rightFileStart" => %{"line" => 3, "offset" => 1}
          }),
        else: t
    end)
  end

  defp policy(type, type_name, settings, status, context) do
    %{
      "configuration" => %{
        "isEnabled" => true,
        "isBlocking" => true,
        "isDeleted" => false,
        "type" => %{"id" => type, "displayName" => type_name},
        "settings" => settings,
        "url" => "https://dev.azure.com/acme/shop/_apis/policy/configurations/1"
      },
      "context" => context,
      "status" => status,
      "evaluationId" => "eval-#{System.unique_integer([:positive])}"
    }
  end

  # --- reading ----------------------------------------------------------------------------

  defp read_activity(context) do
    {reply, context} = World.call(context, "pullRequests.activity", Shared.pr_ref(context))
    assert {:ok, activity} = reply
    Map.put(context, :activity, activity)
  end

  defp open_code(context) do
    case post_diff(context, nil) do
      {200, slice} ->
        context
        |> Map.put(:diff_read, {200, slice})
        |> Map.put(:slices, [slice | follow(context, slice["nextCursor"])])

      read ->
        Map.put(context, :diff_read, read)
    end
  end

  defp follow(_context, nil), do: []

  defp follow(context, cursor) do
    assert {200, slice} = post_diff(context, cursor)
    [slice | follow(context, slice["nextCursor"])]
  end

  defp post_diff(context, cursor) do
    ref = Shared.pr_ref(context)

    World.http_post(
      context,
      "/api/pull-requests/diff",
      if(cursor, do: Map.put(ref, "cursor", cursor), else: ref)
    )
  end

  defp paths(context, iteration),
    do: for(%{folder: false} = f <- Enum.at(context.azure.iterations, iteration - 1), do: f.path)

  defp slice_paths(slices), do: slices |> by_path() |> Enum.map(&elem(&1, 0))

  # `{path, section}` per file section of the slices' patches, in order.
  defp by_path(slices) do
    for slice <- slices, section <- sections(slice["patch"]) do
      [_, path] = Regex.run(~r/\Adiff --git a\/\S+ b\/(\S+)/, section)
      {path, section}
    end
  end

  defp sections(patch), do: Regex.split(~r/^(?=diff --git )/m, patch, trim: true)

  # The bytes and the added or removed lines of some sections, as a slice counts them.
  defp weight(sections) do
    bytes = sections |> Enum.map(&byte_size/1) |> Enum.sum()

    edits =
      Enum.count(
        for section <- sections,
            [_header, hunks] <- [String.split(section, ~r/^@@/m, parts: 2)],
            line <- String.split(hunks, "\n"),
            String.starts_with?(line, ["+", "-"]),
            do: line
      )

    {bytes, edits}
  end

  defp assert_withheld_in_place(context) do
    listed = by_path(context.slices)
    assert Enum.map(listed, &elem(&1, 0)) == paths(context, 1)
    {_, section} = List.keyfind(listed, context.azure_file, 0)
    refute section =~ ~r/^@@/m
    assert Enum.any?(context.slices, & &1["truncated"])
    context
  end
end
