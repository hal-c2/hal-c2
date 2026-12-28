defmodule HalC2.PullRequests.OpenedTest do
  use ExUnit.Case, async: true

  alias HalC2.PullRequests.Opened

  @url "https://github.com/acme/shop/pull/43"

  test "a create command's pull request is the address it printed on a line of its own" do
    printed = "\nCreating pull request for feature/tax into main in acme/shop\n\n#{@url}\n"

    for input <- [
          "gh pr create --fill",
          "git push -u origin HEAD && gh pr create --title Tax --body ''",
          "bash -lc 'gh pr new --draft'",
          "hub pull-request -m Tax"
        ],
        do: assert(Opened.urls(input, printed) == [@url], input)

    # Coloured, with Windows line ends, printed twice, and the one already open.
    assert Opened.urls("gh pr create", "\e[0;32m#{@url}\e[0m\r\n#{@url}\r\n") == [@url]

    assert Opened.urls(
             "gh pr create",
             "a pull request for branch \"feature/tax\" into branch \"main\" already exists:\n#{@url}\n"
           ) == [@url]
  end

  test "a command that only reads pull requests, or mentions one in passing, gives none" do
    for input <- [
          "gh pr view 43",
          "gh pr list --json url",
          "gh pr checks 43",
          "echo gh pr creates"
        ],
        do: assert(Opened.urls(input, "#{@url}\n") == [], input)

    assert Opened.urls("gh pr create", "see #{@url} for the old one\n") == []
    assert Opened.urls("gh pr create", "https://github.com/acme/shop/issues/43\n") == []
    assert Opened.urls(nil, @url) == []
  end

  defp url(number), do: "https://github.com/acme/shop/pull/#{number}"

  # Upstream #24813, and what agents write around a create command.
  test "the create may be anywhere in a script, behind what a shell allows before it" do
    for input <- [
          "cd apps/shop && git push 2>&1 | tail -2 && gh pr create --fill",
          "GH_HOST=github.com NO_COLOR=1 gh pr create --fill",
          "env -u GIT_CONFIG_COUNT timeout 60 /usr/bin/gh pr create --fill",
          "timeout -k 5 60 gh pr create --fill",
          "gh pr -R acme/shop create --fill",
          "url=$(gh pr create --fill); echo \"$url\"",
          "echo \"$(gh pr create --fill)\"",
          "url=`gh pr create --fill`\necho $url",
          "if ! git diff --quiet; then gh pr create --fill; fi",
          "(cd shop; gh pr create --fill)",
          "gh pr create --title Tax --body \"$(cat <<'EOF'\nDon't use `gh pr list`; see #42.\nEOF\n)\"",
          "cat > body.md <<-EOF\n\tCloses #42\n\tEOF\ngh pr create --body-file body.md",
          "cat > empty.md <<'EOF'\nEOF\ngh pr create --fill",
          "/bin/zsh -lc \"cat > b.md <<'EOF'\nSet \"'`hidden`'\" on.\nEOF\ngh pr create --fill\"",
          "/bin/bash -l -c 'git push && gh pr create --fill'",
          "gh pr create \\\n  --title 'fix: 43 things' \\\n  --fill"
        ],
        do: assert(Opened.urls(input, "ok\n#{@url}\n") == [@url], input)

    assert Opened.urls("gh pr create --fill --head a; gh pr create --fill --head b", """
           #{url(43)}
           #{url(44)}
           """) == [url(43), url(44)]
  end

  test "a create that is text, and not a command the script runs, gives none" do
    for input <- [
          ~s(echo "gh pr create"),
          ~s(echo 'run gh pr create; gh pr create --fill'),
          ~s(sqlite3 a.db "select * from items where input like '%gh pr create%'"),
          "cat > notes.md <<EOF\ngh pr create --fill\nEOF\ncat url.txt",
          "cat url.txt # then gh pr create",
          "cat url.txt;# then; gh pr create",
          "gh pr create#typo; cat url.txt",
          "gh pr created",
          "grep -r gh pr create ."
        ],
        do: assert(Opened.urls(input, "#{@url}\n") == [], input)
  end

  test "an address another command of the script may have printed is not given" do
    both = "#{url(120)}\n#{url(43)}\n"

    # Named by the script: it was there before the create ran.
    for input <- [
          "gh pr view 120 --json url --jq .url && gh pr create --fill",
          "gh pr view #{url(120)} --json url --jq .url && gh pr create --fill",
          "echo #{url(120)}; gh pr create --fill",
          "gh pr edit 120 --add-label tax; gh pr create --fill"
        ] do
      assert Opened.urls(input, both) == [url(43)], input
      assert Opened.urls(input, "#{url(120)}\n") == [], input
    end

    # Any pull request, or the branch's from before the create.
    for input <- [
          "gh pr list --json url --jq '.[].url'; gh pr create --fill > /dev/null",
          "gh pr create --fill > /dev/null; gh pr status",
          "gh api repos/acme/shop/pulls --jq '.[].html_url' && gh pr create --fill",
          "gh search prs tax --json url; gh pr create --fill",
          "gh pr view --json url --jq .url || gh pr create --fill",
          "gh pr view develop --json url --jq .url || gh pr create --fill",
          "gh pr create --fill > /dev/null; gh pr view develop --json url --jq .url",
          "glab mr list; glab mr create --fill"
        ],
        do: assert(Opened.urls(input, "#{url(120)}\n") == [], input)

    # More addresses than creates: which is the new one is not known.
    assert Opened.urls("cat old.txt; gh pr create --fill", both) == []

    # Another host's, and a comment's.
    assert Opened.urls("glab mr create --fill", "#{url(43)}\n") == []
    assert Opened.urls("gh pr create --fill", "#{url(43)}#issuecomment-1\n") == []

    # The branch's own, read back after the create, is the one created.
    assert Opened.urls("gh pr create --fill && gh pr view --json url --jq .url", """
           #{url(43)}
           #{url(43)}
           """) == [url(43)]
  end

  test "another host's is the address its own CLI printed" do
    mr = "https://gitlab.com/acme/shop/-/merge_requests/3"

    for input <- ["glab mr create --fill --yes", "glab mr new --fill"],
        do: assert(Opened.urls(input, "!3 Tax (feature/tax)\n #{mr}\n") == [mr], input)

    pull = "https://codeberg.org/acme/shop/pulls/3"
    assert Opened.urls("tea pulls create --head feature/tax", "#{pull}\n") == [pull]
  end

  test "a script cut short or badly quoted is read as far as it goes" do
    assert Opened.urls("gh pr create --title 'Tax", "#{@url}\n") == [@url]
    assert Opened.urls("cat <<EOF\ngh pr create", "#{@url}\n") == []

    for input <- [
          "",
          "$(",
          "`",
          "\"",
          "\\",
          "<<",
          ">",
          "sh -c",
          "env",
          "timeout 5",
          ")",
          "((",
          "a <<"
        ],
        do: assert(Opened.urls(input, "#{@url}\n") == [], input)
  end

  # So long that a reader whose time grows by the square of the length takes many times the
  # limit, and one that reads it once a small part of it, on a slow machine too.
  test "a long script is read without delay" do
    for part <- ["gh pr ", "# x\n", "$(", "\"$(", "(", "\"", "<<A\n", "<<A\nA\n", "a; "] do
      long = String.duplicate(part, 40_000) <> "\ngh pr create"
      {micros, _} = :timer.tc(fn -> Opened.urls(long, "#{@url}\n") end)
      assert micros < 2_000_000, "#{part}: #{micros}"
    end
  end
end
