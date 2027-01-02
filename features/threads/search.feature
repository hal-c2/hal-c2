# Sources:
#   https://github.com/pingdotgg/t3code/pull/31545
#   https://github.com/pingdotgg/t3code/pull/38155
#   https://github.com/pingdotgg/t3code/pull/37204
#   https://github.com/pingdotgg/t3code/pull/39295
#   https://github.com/pingdotgg/t3code/pull/27109
#   https://github.com/pingdotgg/t3code/pull/24637
#   https://github.com/pingdotgg/t3code/pull/31593
#   https://github.com/pingdotgg/t3code/pull/37022
#   https://github.com/pingdotgg/t3code/pull/34402
#   https://github.com/pingdotgg/t3code/pull/36768
#   https://github.com/pingdotgg/t3code/pull/22352
#   https://github.com/pingdotgg/t3code/pull/10439 (find in thread)
#   https://github.com/pingdotgg/t3code/pull/14658
#   https://github.com/pingdotgg/t3code/pull/25463
#   https://github.com/pingdotgg/t3code/pull/22627
#   docs/user/thread-sidebar.md (Searching threads)
#   apps/web/src/components/Sidebar.tsx (thread search, result keyboard)
#   apps/web/src/components/Sidebar.logic.ts (title search, content matches)
#   apps/web/src/components/ThreadSearchMatch.tsx, search/HighlightedSearchLine.tsx (the excerpt)
#   packages/shared/src/threadPullRequests.ts (threadPullRequestSearchTerms)
#   apps/tui/src/components/Sidebar.logic.ts (filter)
#   apps/tui/src/commands.ts (Filter threads)
#   apps/tui/src/host/threadFind.ts (the terminal's find bar)
#   packages/qml/HalC2/Bricks/Sidebar.qml (Search opens the palette)
#   packages/contracts/src/rpc.ts (searchThreads)
#   apps/server-ex/lib/hal_c2/search.ex, thread_find.ex (find in one thread)
#   https://github.com/pingdotgg/t3code/pull/34991

Feature: Searching threads
  The user finds a thread by its title or by something said in it, across every connected
  environment.

  Background:
    Given a connected environment with the threads "Fix OAuth loop" and "Add dark mode" in the project "shop"

  @tui
  Scenario: Filtering the thread list by title
    When the user filters the thread list by "oauth"
    Then only "Fix OAuth loop" is listed

  @tui
  Scenario: Filtering the thread list by project name
    Given the project "docs" has the thread "Write guide"
    When the user filters the thread list by "docs"
    Then "Write guide" is listed

  @tui
  Scenario: Clearing the filter shows every thread again
    Given the thread list is filtered by "oauth"
    When the user clears the filter
    Then "Fix OAuth loop" and "Add dark mode" are listed

  # As the palette's "Choosing a message match opens the thread at that message" (upstream #24343).
  @tui
  Scenario: Choosing a thread found by a message opens it at that message
    Given an older message of "Add dark mode" says "the palette reads prefers-color-scheme"
    When the user filters the thread list by "prefers-color-scheme"
    And the user opens the thread found
    Then "Add dark mode" is open at that message, with "prefers-color-scheme" marked

  @desktop
  Scenario: Searching from the thread list opens the command palette
    When the user starts a search from the thread list
    Then the command palette opens ready to search threads

  @backlog @desktop @mobile @priority-high
  Scenario: Title search ignores case and project details
    When the user searches threads for "DARK"
    Then "Add dark mode" is found
    And threads are not found only because their project matches

  @mc
  Scenario: Searching what was said in threads
    Given the agent in "Add dark mode" said "the palette now reads prefers-color-scheme"
    When a client searches threads for "prefers-color-scheme"
    Then "Add dark mode" is returned with the matching words in a short excerpt

  @mc
  Scenario: A thread is returned once, preferring what the user wrote
    Given the user and the agent both wrote "rate limit" in "Fix OAuth loop"
    When a client searches threads for "rate limit"
    Then "Fix OAuth loop" is returned once
    And its excerpt comes from the user's message

  @mc
  Scenario: Archived and deleted threads are not searched
    Given "Add dark mode" is archived
    When a client searches threads for "dark"
    Then "Add dark mode" is not returned

  @mc
  Scenario: Messages still being written are not searched
    Given the agent is still writing "flaky test" in "Fix OAuth loop"
    When a client searches threads for "flaky test"
    Then "Fix OAuth loop" is not returned until the message is finished

  @mc
  Scenario: Threads from before search existed are searchable
    Given the environment has threads written before it kept a search index
    When the environment starts
    Then the old threads are indexed once and can be searched

  @mc
  Scenario: Search returns at most fifty threads by default
    Given 80 threads mention "refactor"
    When a client searches threads for "refactor"
    Then 50 threads are returned

  @backlog @desktop @mobile
  Scenario: Message search starts after two characters
    When the user types "d" in the thread search
    Then only titles are matched
    When the user types "da"
    Then threads whose messages contain "da" are added below the title matches

  @desktop
  Scenario Outline: Threads are found by their linked pull requests
    Given "Fix OAuth loop" is linked to pull request 12 "Rotate refresh tokens" of "acme/app"
    When the user searches threads for "<query>"
    Then "Fix OAuth loop" is found

    Examples:
      | query                               |
      | #12                                 |
      | acme/app#12                         |
      | https://github.com/acme/app/pull/12 |
      | refresh tokens                      |

  # Upstream #14658: thread search also matches the branch pull request's number, reference and URL
  @backlog @desktop @mobile @priority-low
  Scenario Outline: Threads are found by their branch's pull request
    Given "Fix OAuth loop" is on a branch whose pull request is 12 of "acme/app", and is not linked to it
    When the user searches threads for "<query>"
    Then "Fix OAuth loop" is found
    And the result says it matched pull request 12

    Examples:
      | query                               |
      | #12                                 |
      | acme/app#12                         |
      | https://github.com/acme/app/pull/12 |

  # Upstream #22627: a result found by one of a stack's pull requests showed only that number.
  @backlog @desktop
  Scenario: A result found by a pull request shows the thread's pull requests as its row does
    Given "Fix OAuth loop" is linked to a stack of 5 pull requests including 12 of "acme/app"
    When the user searches threads for "#12"
    Then the result for "Fix OAuth loop" shows "Stack of 5 pull requests" as its row in the thread list does

  @desktop @priority-low
  Scenario: Threads matching by title or pull request come before threads matching by message
    Given "Add dark mode" has a message containing "oauth"
    When the user searches threads for "oauth"
    Then "Fix OAuth loop" is listed before "Add dark mode"

  @backlog @desktop
  Scenario: A message match shows who said it and highlights the match
    Given the user wrote "Please add OAuth scopes" in "Add dark mode"
    When the user searches threads for "oauth"
    Then the result for "Add dark mode" shows "You:" and an excerpt with "OAuth" highlighted

  @backlog @desktop
  Scenario: A message match from the agent is attributed to the agent
    Given the agent said "The OAuth client is registered" in "Add dark mode"
    When the user searches threads for "oauth"
    Then the result for "Add dark mode" shows "Agent:" and an excerpt with "OAuth" highlighted

  @backlog @desktop
  Scenario: A search that finds nothing says so once the messages were searched
    When the user searches threads for "zzzzqqq"
    Then the list says "Searching thread messages…" while the messages are searched
    And then says "No threads found"

  # Upstream #38155: a search the server could not answer said nothing matched.
  @backlog @desktop @mobile
  Scenario: A thread search that fails says so instead of finding nothing
    Given no connected environment can answer a search of its messages
    When the user searches threads for "headlamp"
    Then the list says the messages could not be searched
    And does not say that no threads were found
    And changing the search tries again

  @desktop @mobile @backlog-mobile
  Scenario: Searching spans every connected environment
    Given the environment "work" has the thread "Dark mode for admin"
    When the user searches threads for "dark"
    Then "Add dark mode" and "Dark mode for admin" are both found

  @desktop @mobile @backlog-mobile
  Scenario: An offline environment is left out of the search
    Given the environment "work" is offline
    When the user searches threads for "dark"
    Then results from the reachable environments are shown
    And the user can tell "work" was not searched

  @desktop
  Scenario: Moving through search results with the keyboard
    Given the thread search shows three results
    When the user moves down past the last result
    Then the first result is highlighted again
    When the user chooses the highlighted result
    Then that thread opens and the search is cleared

  @desktop
  Scenario: Leaving a search
    Given the user is searching threads
    When the user dismisses the search
    Then the full thread list is shown again

  # Find in thread: searching inside the open thread, not across threads.
  # Upstream #10439: find messages and plans in the current thread
  @desktop
  Scenario: Finding text in the open thread starts at what the user is reading
    Given the open thread mentions "deploy" 30 times
    And the 28th mention is the first one in or below the visible part of the thread
    When the user presses mod+f and types "deploy"
    Then the find bar shows "28/30" and the 28th mention is highlighted
    When the user goes to the next match three times
    Then the find bar shows "1/30"

  # Upstream #10439: find messages and plans in the current thread
  @desktop
  Scenario: Find in thread is offered from the command palette
    When the user chooses "Find in thread" in the command palette
    Then the find bar opens on the open thread

  # Upstream #22352: a phone had no way to open find in thread
  @shared @backlog-desktop @backlog-mobile
  Scenario: Find in thread is the first entry of the thread title's menu
    Given the open thread can be searched
    When the user opens the menu on the thread's title
    Then "Find in thread" is its first entry, even for a client that can only read
    When the user chooses it
    Then the find bar opens on the open thread with the cursor in its field

  # Upstream #22352: find works on the open thread only.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: The sidebar's thread menu does not offer find in thread
    When the user opens a thread's menu in the sidebar
    Then it does not offer "Find in thread"


  # Upstream #10439: find messages and plans in the current thread
  @desktop @priority-low
  Scenario: Going back from the first match wraps to the last
    Given the find bar shows "1/5" for "deploy"
    When the user goes to the previous match
    Then the find bar shows "5/5"

  # Upstream #37204: a screen reader read out every recount of the matches while a reply was being written.
  @backlog @desktop @priority-low
  Scenario: A screen reader hears the match count only when the user searches or steps
    Given a screen reader is running and the user searched the open thread for "the"
    When the agent writes a reply that adds more matches
    Then the new count is shown but not read out
    When the user goes to the next match or searches for another word
    Then the match and the count are read out

  # Upstream #10439: find messages and plans in the current thread
  @desktop
  Scenario: A match in earlier, unloaded history is revealed in the thread
    Given the open thread's earliest turns are not loaded and one of them is collapsed
    When the user goes to a match in that collapsed turn
    Then earlier history loads until the turn is there
    And the turn unfolds and the thread scrolls to the match, in the normal timeline

  # Upstream #10439: find messages and plans in the current thread
  @desktop @priority-low
  Scenario: New matches before the selected one do not move the selection
    Given the find bar shows "3/5" for "deploy"
    When the agent writes "deploy" in a message before the selected match
    Then the selected match stays the one the user was on
    And the count grows to 6

  # Upstream #10439: find messages and plans in the current thread
  @desktop @priority-low
  Scenario: Several quick presses of next all count
    Given the selected match is still loading
    When the user goes to the next match three times
    Then the find bar lands three matches further on

  # Upstream #10439: find messages and plans in the current thread
  @desktop @priority-low
  Scenario: Closing the find bar keeps the reading position
    Given the user went to a match in a turn that was collapsed
    When the user closes the find bar
    Then the thread stays where it is and the turn stays open

  # Upstream #25463: a thread opened with find open shows the match, not the remembered position.
  @desktop
  Scenario: Switching to a thread while finding shows the match
    Given the user is finding "deploy" and last read "t2" far from its matches
    When the user switches to thread "t2"
    Then the thread scrolls to its selected match of "deploy", not to where the user last read

  # Upstream #10439: find messages and plans in the current thread
  @desktop @priority-low
  Scenario: Find starts afresh after switching environments
    Given the user is finding "deploy" in thread "t1" on "home"
    When the user switches to thread "t1" on "work"
    Then the find bar no longer shows the search from "home"

  # Upstream #10439: find messages and plans in the current thread
  @desktop @priority-low
  Scenario: Find in thread explains when the MC is too old for it
    Given the environment's MC cannot search within a thread
    When the user presses mod+f in a thread
    Then the user is told the MC needs updating
    And the command palette does not offer "Find in thread"

  # Upstream #10439: find messages and plans in the current thread
  @desktop @priority-low
  Scenario: Matches follow the text as it is displayed
    Given a message has "**deploy** now" in Markdown
    When the user finds "deploy now"
    Then the message counts as one match

  # Upstream #39295: a match in a wide table was selected but stayed clipped beyond the table's edge.
  @backlog @desktop @mobile
  Scenario: Finding a word in a wide table scrolls the table to it
    Given a message has a table wider than the thread with "quartz" in its last column
    When the user finds "quartz"
    Then the table scrolls sideways until the selected match is in view

  # Upstream #10439: find messages and plans in the current thread
  @backlog @desktop @priority-low
  Scenario: The colours of find matches come from the theme
    Given a theme sets the find match and selected find match colours
    When the user finds text in a thread
    Then the matches use the theme's colours

  # Upstream #34991: in-thread find indexed "(empty response)" for an empty assistant message even
  # when that run rendered an inline HTML page or MCP app.
  @mc @priority-low
  Scenario: In-thread search skips the empty-response placeholder when a run rendered an HTML page or MCP app
    Given a turn has an empty assistant text reply alongside an inline HTML render or MCP app
    When the user searches the thread for "empty response"
    Then that turn is not matched as "(empty response)"

  # Upstream #27109: picking a sidebar search result scrolls the list to that thread.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Selecting a search result brings the thread into view
    When the user chooses a sidebar search result for a thread outside the visible list
    Then the search clears and the list scrolls to the opened thread

  # Upstream #24637: video playback errors are excluded from thread search.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Video playback errors are excluded from thread search
    Given a video has a generated failure description
    When the user searches the thread for words found only in that description
    Then the search returns no match

  # Upstream #37022: show drag preview inside sidebar search results.
  @backlog @desktop @priority-low
  Scenario: Dragging a search result immediately identifies the thread
    Given the user searched for a thread
    When the user starts dragging a match as context
    Then the thread being dragged is identified even within the results

  # Upstream #31545: a thread found by searching offered none of its actions.
  @backlog @desktop
  Scenario: A search result offers the thread's own menu
    Given the user searched for a settled thread whose part of the thread list is folded away
    When the user opens the menu of the result
    Then it offers the actions of that thread's row in the list
    And choosing one acts on the thread that was found

  # Upstream #31593: file mentions of __init__.py keep their name as the label.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: File mentions are searchable by their literal names
    Given a message mentions "pkg/__init__.py"
    When the user searches for "__init__.py"
    Then the message matches with the underscores intact

  # Upstream #34402: keep thread find working with many matches in one row.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Find handles many matches in a single message
    Given one message contains 200000 occurrences of "ab"
    When the user finds "ab" in the thread
    Then all 200000 matches can be visited in order

  @tui @priority-high
  Scenario: Find reaches a match far from the view in a very long message
    Given only line 12000 of a message of 20000 lines contains "needle"
    When the user finds "needle" in the thread
    Then the line with the match is on screen

  # Upstream #36768: pressing Escape while renaming a thread title in the header also closed the
  # open in-thread find bar underneath.
  @backlog @desktop @priority-low
  Scenario: Pressing Escape cancels thread renaming without closing the in-thread find bar
    Given the in-thread find bar is open in the active thread
    And the user is renaming the thread title in the header
    When the user presses Escape
    Then renaming is cancelled and the in-thread find bar remains open
