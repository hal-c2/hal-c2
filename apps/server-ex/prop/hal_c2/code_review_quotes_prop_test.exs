for file <- ~w(checkout code_review),
    not Code.ensure_loaded?(
      Module.concat([
        "HalC2Plugins",
        "CodeReview" | if(file == "checkout", do: ["Checkout"], else: [])
      ])
    ),
    do: Code.require_file("../../../../plugins/code-review/mc/#{file}.ex", __DIR__)

defmodule HalC2.CodeReviewQuotesPropTest do
  @moduledoc """
  What the prompt of a review tells its agent of what others wrote about the pull
  request (`HalC2Plugins.CodeReview.existing_comments/4` and `prompt/3`).

  A pull request has up to six review threads of up to four comments, each by this
  machine's own account, a member who can write, one who can only read, one whose role the
  host did not say, a listed bot or a stranger, and each plain, with a
  severity's badge, or ending in the plugin's marker of a sandboxed review, of one
  outside a sandbox, or of the latter with more text after it. Its last run, if any, was
  in a sandbox, was not, or does not say.

  - An agent in a sandbox is told all of it.
  - An agent on this machine is told a comment's text only when its author can write (the
    first of the plugin's own thread counts as such) and it is not a finding a sandboxed
    review may have made, and the last run's summary and findings only when that run says
    it was outside a sandbox. It is told that there was such a run either way.
  """
  use ExUnit.Case, async: true
  use PropCheck

  @plugin HalC2Plugins.CodeReview
  @here "<!-- hal-c2-code-review:acme/api#1@abc unsandboxed -->"
  @boxed "<!-- hal-c2-code-review:acme/api#1@abc -->"

  property "an agent on this machine is told no words of who cannot write or a sandboxed agent",
    numtests: HalC2.Prop.numtests(300) do
    forall {sandboxed, threads, previous} <- {boolean(), threads(), previous()} do
      threads = number(threads)
      told = told(sandboxed, threads, previous)

      expected =
        for {thread, _} <- Enum.with_index(threads),
            {{author, kind, text}, i} <- Enum.with_index(thread),
            do: {text, sandboxed or quoted?(thread, author, kind, i)}

      wrong = for {text, shown} <- expected, String.contains?(told, text) != shown, do: text

      run_told = sandboxed or previous == :here

      run_right =
        previous == :none or
          (told =~ "You reviewed this pull request before, at abc" and
             told =~ "Its summary." == run_told and told =~ "Its finding." == run_told)

      (wrong == [] and run_right)
      |> when_fail(IO.puts("wrong: #{inspect(wrong)}, last run right: #{run_right}\n#{told}"))
      |> aggregate([{:sandboxed, sandboxed}, {:previous, previous}])
    end
  end

  # Whether an agent on this machine is told comment `i` of `thread`. A thread is there at
  # all when its first comment is its own or by someone who can write.
  defp quoted?([{first, first_kind, _} | _], author, kind, i) do
    writes? = &(&1 in [:own, :member, :bot])

    writes?.(first) and writes?.(author) and
      case kind do
        :plain -> true
        # A badge alone says a finding only of this plugin's own thread.
        :badge -> not (i == 0 and first == :own and first_kind == :badge)
        :boxed -> false
        :here -> true
        # Not at the end, it is no marker of the MC's: only its own thread's is a finding.
        :edited -> not (i == 0 and first == :own)
      end
  end

  defp told(sandboxed, threads, previous) do
    settings = %{
      "prompt" => "Review",
      "readReviewMd" => false,
      "trustedLogins" => "hubot[bot]",
      "trustedBindings" => %{
        "github.com" => %{
          "hubot[bot]" => %{"login" => "hubot", "id" => "id-hubot", "type" => "Bot"}
        }
      }
    }

    review = %{
      "number" => 1,
      "repository" => "acme/api",
      "sandboxed" => sandboxed,
      "previous" => previous_run(previous),
      "trust" => %{"viewer" => "monalisa", "viewerId" => "id-monalisa", "host" => "github.com"}
    }

    threads =
      for {thread, n} <- Enum.with_index(threads) do
        %{
          "id" => "T#{n}",
          "path" => "a.ts",
          "line" => 1,
          "isResolved" => false,
          "comments" =>
            for(
              {author, kind, text} <- thread,
              do: %{"author" => account(author), "body" => body(kind, text)}
            )
        }
      end

    quoted = apply(@plugin, :existing_comments, [settings, review, sandboxed, threads])
    review = Map.put(review, "existingComments", quoted)
    apply(@plugin, :prompt, [settings, review, %{"path" => "/nowhere", "headSha" => "def"}])
  end

  defp previous_run(:none), do: nil

  defp previous_run(kind) do
    run = %{
      "reviewedSha" => "abc",
      "verdict" => "comment",
      "summary" => "Its summary.",
      "comments" => [%{"path" => "a.ts", "line" => 1, "body" => "Its finding."}]
    }

    case kind do
      :unsaid -> run
      :boxed -> Map.put(run, "sandboxed", true)
      :here -> Map.put(run, "sandboxed", false)
    end
  end

  defp account(:own), do: %{"login" => "monalisa", "isUser" => true, "id" => "id-monalisa"}

  defp account(:member), do: Map.put(account(:unsaid), "role", "write")
  defp account(:reader), do: Map.put(account(:unsaid), "role", "read")
  defp account(:unsaid), do: %{"login" => "octocat", "isUser" => true, "association" => "MEMBER"}

  defp account(:bot),
    do: %{"login" => "hubot", "isBot" => true, "id" => "id-hubot", "type" => "Bot"}

  defp account(:stranger), do: %{"login" => "mallory", "isUser" => true, "association" => "NONE"}

  defp body(:plain, text), do: text
  defp body(:badge, text), do: "🔴 **High:**\n\n#{text}"
  defp body(:boxed, text), do: "#{text}\n\n#{@boxed}"
  defp body(:here, text), do: "#{text}\n\n#{@here}"
  defp body(:edited, text), do: "#{text}\n\n#{@here}\n\nEdited."

  # Each comment gets a text of its own, no part of another's.
  defp number(threads) do
    for {thread, n} <- Enum.with_index(threads),
        do:
          for(
            {{author, kind}, i} <- Enum.with_index(thread),
            do: {author, kind, "<text #{n}.#{i}>"}
          )
  end

  defp threads do
    let n <- choose(0, 6) do
      vector(n, let(k <- choose(1, 4), do: vector(k, comment())))
    end
  end

  defp comment,
    do:
      {oneof([:own, :member, :reader, :unsaid, :bot, :stranger]),
       oneof([:plain, :badge, :boxed, :here, :edited])}

  defp previous, do: oneof([:none, :unsaid, :boxed, :here])
end
