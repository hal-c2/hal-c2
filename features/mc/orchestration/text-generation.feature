# Sources:
#   https://github.com/pingdotgg/t3code/pull/39720
#   https://github.com/pingdotgg/t3code/pull/39684
#   https://github.com/pingdotgg/t3code/pull/26056
#   https://github.com/pingdotgg/t3code/pull/37565
#   https://github.com/pingdotgg/t3code/pull/37499
#   https://github.com/pingdotgg/t3code/pull/36496
#   https://github.com/pingdotgg/t3code/pull/38540
#   https://github.com/pingdotgg/t3code/pull/38464
#   https://github.com/pingdotgg/t3code/pull/38619
#   https://github.com/pingdotgg/t3code/pull/36222
#   https://github.com/pingdotgg/t3code/pull/33147
#   https://github.com/pingdotgg/t3code/pull/22442
#   https://github.com/pingdotgg/t3code/pull/27191
#   https://github.com/pingdotgg/t3code/pull/25025
#   https://github.com/pingdotgg/t3code/pull/21882
#   https://github.com/pingdotgg/t3code/pull/18291
#   https://github.com/pingdotgg/t3code/pull/24857
#   https://github.com/pingdotgg/t3code/pull/19813
#   https://github.com/pingdotgg/t3code/pull/15615
#   https://github.com/pingdotgg/t3code/pull/17058
#   https://github.com/pingdotgg/t3code/pull/18781
#   https://github.com/pingdotgg/t3code/pull/19386
#   https://github.com/pingdotgg/t3code/pull/19394
#   https://github.com/pingdotgg/t3code/pull/29819
#   https://github.com/pingdotgg/t3code/pull/29653
#   https://github.com/pingdotgg/t3code/pull/30078
#   https://github.com/pingdotgg/t3code/pull/29607
#   https://github.com/pingdotgg/t3code/pull/30331
#   https://github.com/pingdotgg/t3code/pull/29656
#   https://github.com/pingdotgg/t3code/pull/33741
#   https://github.com/pingdotgg/t3code/pull/25743
#   https://github.com/hal-c2/hal-c2/pull/3406
#   apps/server-ex/lib/hal_c2/text_generation.ex (model selection, fallback, thread titles,
#     branch names, output normalization)
#   apps/server-ex/lib/hal_c2/text_generation/prompts.ex, style.ex
#   apps/server/src/textGeneration/ (TextGeneration.ts, TextGenerationPolicy.ts,
#     ThreadTitleLinks.ts, ThreadTitleContext.ts, PiTextGeneration.ts,
#     AntigravityTextGeneration.ts)
#   apps/server/src/textGeneration/TextGenerationUtils.ts (JSON title unwrapping, CLI-not-on-PATH message)
#   apps/server/src/textGeneration/ThreadTitleContext.ts (title context caps, user-first selection, markers, attachments)
#   apps/server/src/textGeneration/ClaudeTextGeneration.ts, CodexTextGeneration.ts, CursorTextGeneration.ts,
#     OpenCodeTextGeneration.ts (per-provider isolation, model lookup, CLI failure text)
#   apps/server/src/textGeneration/ClaudeTextGeneration.test.ts (config dir, slash-command text, thinking setting,
#     custom alias, verbose output reading and rejection)
#   packages/shared/src/assistantCitations.ts (assistantCitationsToPlainText)
#   apps/server/src/textGeneration/TextGenerationPrompts.ts (staged patch cap)
#   apps/server/src/sourceControl/PrTemplateDetection.ts (template lookup order, size cap, plain files only)
#   apps/server/src/sourceControl/SourceControlProviderRegistry.ts, GitHubSourceControlProvider.ts, GitLabSourceControlProvider.ts (resolveLink)
#   apps/server-ex/lib/hal_c2/git_actions.ex (Style.policy, Style.pr_template for commits and PRs)
#   apps/server-ex/lib/hal_c2/settings.ex (project-scoped textGenerationModelSelection,
#     sourceControlWriterModelSelection, sourceControlWritingStyle)
#   The commit flow and writing style instructions are covered in
#   source-control/commit-and-generated-messages.feature; here only who writes and PR templates.
#   https://github.com/pingdotgg/t3code/pull/26272
#   https://github.com/pingdotgg/t3code/pull/28918
#   https://github.com/pingdotgg/t3code/pull/35212
#   https://github.com/pingdotgg/t3code/pull/35391
#   https://github.com/pingdotgg/t3code/pull/22881
Feature: Generated titles, branch names and source control text
  The engine asks a coding agent for short structured text: a thread's title from
  its first message, a branch name for a new worktree, and commit and pull request
  text. It never gives that agent tools.

  Background:
    Given an MC with a project "demo"

  @mc
  Scenario: Titles use the text generation model
    Given the text generation model is "claude-haiku-4-5" on "claudeAgent"
    When a title is generated for "Fix the login redirect loop"
    Then "claudeAgent" writes it with "claude-haiku-4-5"

  @mc
  Scenario: The default text generation model
    Given no text generation model is chosen
    Then titles are written by "gpt-6-luna" on "codex" with low reasoning effort

  # Upstream #21882: settings name the title model but cannot say how titles are written.
  @mc
  Scenario: Thread title instructions are given to the title writer
    Given the project "demo" has the thread title instructions "Start with the ticket number"
    When a title is generated for "Fix ABC-12 login redirect loop"
    Then the title writer is asked to follow "Start with the ticket number"
    And with no instructions set the title request is unchanged

  # Upstream #37565: the built-in length limits for titles won over the user's own title instructions.
  @backlog @mc
  Scenario: Thread title instructions win over the built-in title rules
    Given the thread title instructions are "Title every thread: owner, what it does, then model and effort"
    When a title is generated
    Then the title writer is told to follow the instructions where they conflict with the built-in word and character limits
    And commit, pull request and branch texts are asked for as before

  # Upstream #21882: thread title instructions are set in the text generation settings.
  @desktop @mobile @tui @backlog-desktop @backlog-mobile
  Scenario: Thread title instructions are set under text generation
    When the user sets thread title instructions in the text generation settings
    Then new and regenerated titles follow them
    And a project can override them, and restoring defaults clears them

  @mc
  Scenario: Branch names use the source control writer when it is usable
    Given the source control writer is "claudeAgent" and the text model is "codex"
    When a branch name is generated
    Then "claudeAgent" writes it

  @mc
  Scenario Outline: Source control text uses the source control writer
    Given the source control writer is "claudeAgent" and the text model is "codex"
    When <text> is generated
    Then "claudeAgent" writes it

    Examples:
      | text                                |
      | a commit message                    |
      | a pull request title and body       |
      | a branch name                       |

  @mc
  Scenario: A project's own model choices override the environment's
    Given the environment's source control writer is "codex"
    And project "demo" overrides the source control writer with "claudeAgent"
    When a commit message is generated for "demo"
    Then "claudeAgent" writes it

  @mc
  Scenario: An unusable writer falls back to the text model
    Given the source control writer is a disabled provider and the text model is "codex"
    When a branch name is generated
    Then "codex" writes it

  @mc
  Scenario Outline: An unusable text model falls back to the first usable provider with its default model
    Given the text model's provider cannot be used and only <provider> is installed and enabled
    When a title is generated
    Then <provider> writes it with <model>

    Examples:
      | provider      | model              |
      | "codex"       | "gpt-6-luna"       |
      | "claudeAgent" | "claude-haiku-5-5" |
      | "cursor"      | "composer-2"       |
      | "grok"        | "grok-build"       |
      | "opencode"    | "opencode/big-pickle" |

  # Upstream #18781: Claude's default writer moved from Haiku 4.5 to Haiku 5.5.
  @mc
  Scenario: Claude falls back to writing with Haiku 5.5
    Given the text model's provider cannot be used and only "claudeAgent" is installed and enabled
    When a title is generated
    Then "claudeAgent" writes it with "claude-haiku-5-5"

  # Upstream #22442: many OpenCode users have no access to "openai/gpt-5", so the default moved
  # to OpenCode's own model.
  @mc @plugin-opencode
  Scenario: OpenCode writes with Big Pickle by default
    Given the text model's provider cannot be used and only "opencode" is installed and enabled
    When a title is generated
    Then "opencode" writes it with "opencode/big-pickle"
    And a text generation model the user saved for OpenCode is kept

  # Upstream #29607: Codex, the default writer, was still asked when it was missing or signed out,
  # so every title silently stayed the cut first message.
  @mc @priority-high
  Scenario Outline: A writer that is <state> hands the title to the next usable provider
    Given the text model is "codex" and Codex is <state>
    And "claudeAgent" is installed, signed in and enabled
    When a title is generated
    Then "claudeAgent" writes it

    Examples:
      | state         |
      | not installed |
      | signed out    |

  # Upstream #29607: providers still being checked at startup keep the selection.
  @mc @priority-low
  Scenario: A writer still being checked keeps the title
    Given the text model is "codex" and Codex's check has not finished
    When a title is generated
    Then "codex" writes it

  # Upstream #29607: an installed provider whose check failed could be picked ahead of a healthy one.
  @mc @priority-low
  Scenario: The fallback skips a provider whose check failed
    Given the text model's provider cannot be used
    And "claudeAgent" is installed but its version check failed, and "cursor" is healthy
    When a title is generated
    Then "cursor" writes it

  @mc
  Scenario: A saved Haiku 4.5 text model is kept
    Given the text generation model was saved as "claude-haiku-4-5" on "claudeAgent"
    When a title is generated
    Then "claudeAgent" writes it with "claude-haiku-4-5"

  @mc
  Scenario: The fallback uses the thread's custom model where the built-in default could be refused
    Given no usable text generation model is chosen
    And the default thread model is "router/claude-guarded", a custom model of the Claude instance text falls back to
    When a commit message is generated
    Then "claudeAgent" writes it with "router/claude-guarded" and that model's options
    But when the default thread model is a built-in one the fallback still uses "claude-haiku-5-5"

  @mc
  Scenario: No usable provider at all
    Given no provider that can write text is installed and enabled
    When a title is generated
    Then it fails with "No text generation provider is available. Install Claude Code or Codex, or enable another provider."

  @mc
  Scenario: A writing CLI missing from PATH is named in the failure
    Given the text model is "codex" and the codex CLI is not on PATH
    When a title is generated
    Then it fails saying the codex CLI is required but not available on PATH

  @mc
  Scenario Outline: The writing agent gets no tools
    When <provider> writes a title
    Then it runs <how>

    Examples:
      | provider      | how                                                              |
      | "claudeAgent" | as a one-shot prompt with a JSON answer schema and no tools      |
      | "codex"       | as a one-shot exec in a read-only sandbox                        |
      | "opencode"    | as one prompt in an empty folder with every tool request refused |

  # Legacy: apps/server/src/textGeneration/ClaudeTextGeneration.ts (disableAllHooks, --strict-mcp-config, temp folder)
  @mc @priority-high
  Scenario: Claude writes in an empty folder with no hooks, commands or MCP servers
    When "claudeAgent" writes a title
    Then it runs in a new temporary folder that is removed afterwards
    And the user's hooks, slash commands and MCP servers are not loaded

  @mc
  Scenario: Codex writes without the user's MCP servers, plugins or apps
    Given the user's Codex configuration enables the MCP server "augmenter"
    When "codex" writes a branch name for a prompt that asks to call "augmenter"
    Then "augmenter" is not started and nothing reaches it
    And the branch name is still written, in a Codex home with no MCP servers, when Codex cannot list them

  # Upstream #38464: Codex runs that write text identified themselves as the Codex CLI, chat turns as the app.
  @backlog @mc @plugin-codex @priority-low
  Scenario: Codex names the same client when it writes text as when it chats
    Given the text model is on Codex
    When a title is generated
    Then the model provider sees the same client name from that run as from a Codex thread

  # Legacy: apps/server/src/textGeneration/ClaudeTextGeneration.test.ts ("runs Claude text generation with the configured CLAUDE_CONFIG_DIR")
  @mc @priority-high
  Scenario: Claude writes with the home of the instance chosen for text generation
    Given the text model is on a Claude instance with its own home folder
    When a title is generated
    Then Claude is run with that instance's home as its configuration folder

  # Legacy: apps/server/src/textGeneration/ClaudeTextGeneration.test.ts ("generates branch names from skill prompts without executable capabilities")
  @mc
  Scenario: A message that looks like a slash command is text for the writer, not a command
    Given a first message "/call-script"
    When a branch name is generated
    Then the writer is given "/call-script" as text to name
    And no script or skill runs

  # Upstream #36222: some models took the first message as their own task, and answered it or tried
  # to read files instead of naming the branch.
  @mc @backlog
  Scenario: A branch name request names the work instead of doing it
    Given a first message "Run the test suite and tell me which tests fail and why."
    When a branch name is generated
    Then the writer is told the message describes work for another agent
    And it is told not to answer it, start the work, read files or run commands
    And it is told to name the branch from the message and its attachments

  # Legacy: apps/server/src/textGeneration/ClaudeTextGeneration.test.ts ("forwards Claude thinking settings without passing unsupported effort")
  @mc
  Scenario: A model's thinking choice is passed as a setting and unsupported effort is left out
    Given the text model has a thinking switch turned off and an effort chosen
    And the model does not take an effort option
    When a commit message is generated
    Then Claude is run with thinking turned off in its settings
    And no effort option is passed

  # Legacy: apps/server/src/textGeneration/ClaudeTextGeneration.test.ts ("keeps a configured custom alias opaque to the Claude CLI")
  @mc
  Scenario: A custom model alias is passed to Claude unchanged
    Given the text model is a custom alias the user configured
    When a title is generated
    Then Claude is run with the alias exactly as configured

  # Legacy: apps/server/src/textGeneration/ClaudeTextGeneration.test.ts (verbose output rejection cases)
  @mc
  Scenario Outline: Claude output without a final structured result gives no title
    When "claudeAgent" writes a title and its output is <output>
    Then no title is written

    Examples:
      | output                                                                   |
      | an empty list of messages                                                |
      | messages with no final result                                            |
      | a final result whose title is not text                                   |
      | a final result with no answer after an earlier result that had one       |

  # Legacy: apps/server/src/textGeneration/ClaudeTextGeneration.test.ts (verbose output with init, assistant and rate-limit messages)
  @mc
  Scenario: A title is read from Claude's final result among other messages
    When "claudeAgent" writes a title and its output holds start-up, assistant and rate-limit messages before the result
    Then the title is taken from the final result

  # Legacy: apps/server/src/textGeneration/CursorTextGeneration.ts (plan mode, temp folder, sandbox.json refusal)
  @mc @priority-high
  Scenario: Cursor writes in plan mode in an empty folder
    When "cursor" writes a title
    Then it runs in plan mode in a new temporary folder
    And it is stopped if it does not answer in 3 minutes

  # Legacy: apps/server/src/textGeneration/CursorTextGeneration.ts (the SDK loads sandbox.json on its own)
  @mc @priority-high
  Scenario: Cursor does not write text when the user's sandbox file would loosen isolation
    Given the user has a custom "~/.cursor/sandbox.json"
    When "cursor" is asked to write a title
    Then it fails saying Cursor text generation cannot enforce workspace isolation with that file and to use another provider

  # Legacy: apps/server/src/textGeneration/AntigravityTextGeneration.ts (global hooks and MCP refusal, tool work refused)
  @mc @plugin-antigravity @priority-high
  Scenario Outline: Antigravity does not write text where its own configuration could act first
    Given the Antigravity profile <config>
    When "antigravity" is asked to write a title
    Then it fails saying text generation is unavailable for that profile and to select another system model

    Examples:
      | config                              |
      | has global hooks                    |
      | has MCP servers configured          |

  # Legacy: apps/server/src/textGeneration/AntigravityTextGeneration.ts (default mode, tool and file requests stop the run)
  @mc @plugin-antigravity @priority-high
  Scenario Outline: Antigravity is stopped when it reaches for a tool or a file
    When "antigravity" writes a title and asks to <reach>
    Then the run is stopped and text generation fails

    Examples:
      | reach         |
      | run a command |
      | read a file   |

  # Legacy: apps/server/src/textGeneration/PiTextGeneration.ts (no tools, no extensions), OpenCodeTextGeneration.ts (provider/model format)
  @mc @priority-high
  Scenario Outline: A writing model that is not a provider/model pair is refused
    Given the text model is "sonnet" on a <provider> instance
    When a title is generated
    Then it fails saying the model must use the provider/model format

    Examples:
      | provider   |
      | "opencode" |
      | "pi"       |

  # Legacy: apps/server/src/textGeneration/CodexTextGeneration.ts (model slug lookup before exec)
  @mc
  Scenario: A Codex family name is written with the family's first installed model
    Given the text model names a Codex model family rather than a model Codex lists
    And Codex lists a built-in model of that family
    When a title is generated
    Then Codex is run with that listed model
    And a name that matches no listed model is passed to Codex as written

  # Upstream #30078: ChatGPT accounts whose catalog leaves out gpt-6-luna, the default, failed
  # every title, commit message and branch name.
  @mc @plugin-codex @priority-high
  Scenario: Codex writes with a model the account lists when the default is not listed
    Given the text model is the built-in "gpt-6-luna" on Codex
    And the Codex account lists neither "gpt-6-luna" nor a model of its family
    When a title is generated
    Then Codex is run with the instance's default model, or else the first current model it lists
    And it is run with the default reasoning effort and no service tier

  # Upstream #30078: an account that lists the requested model keeps it, and a custom model is sent as is.
  @mc @plugin-codex @priority-low
  Scenario Outline: Codex keeps a text model <kind>
    Given the text model is <model> on Codex
    And <listing>
    When a title is generated
    Then Codex is run with <model>

    Examples:
      | kind                      | model             | listing                                    |
      | its account lists         | "gpt-6-luna"      | the Codex account lists "gpt-6-luna"       |
      | the user typed themselves | "my-proxy-model"  | the Codex account does not list it         |

  # Legacy: apps/server/src/textGeneration/ClaudeTextGeneration.ts, CodexTextGeneration.ts (exit code failure text)
  @mc
  Scenario Outline: A writing CLI that fails says what it printed
    When "<provider>" writes a title and its CLI exits with code 1 <printing>
    Then it fails naming the operation and saying "<message>"

    Examples:
      | provider      | printing           | message                                |
      | claudeAgent   | after printing "x" | Claude CLI command failed: x           |
      | claudeAgent   | with no output     | Claude CLI command failed with code 1. |
      | codex         | after printing "x" | Codex CLI command failed: x            |
      | codex         | with no output     | Codex CLI command failed with code 1.  |

  @mc @plugin-claude @priority-low
  Scenario: A failed Claude writer shows the error Claude reported, not a wrapper's notice
    Given the claude command runs through a wrapper that prints a notice on its error output
    When a title is generated and Claude's result reports "API Error: 400 Model blocked by guardrail"
    Then it fails saying "API Error: 400 Model blocked by guardrail"
    And the wrapper's notice is not the failure shown

  # Upstream #30331: an error result carrying a list of errors and no result text fell through
  # to the whole result JSON.
  @mc @plugin-claude @priority-low
  Scenario: A failed Claude writer shows the errors Claude listed
    When a pull request description is generated and Claude's result ends in an error listing "Failed to provide valid structured output after 5 attempts"
    Then it fails saying "Failed to provide valid structured output after 5 attempts"
    And neither the result JSON nor Claude's diagnostic entries are shown

  # Legacy: apps/server/src/textGeneration/TextGenerationUtils.ts (normalizeCliError), TextGenerationPrompts.test.ts
  @mc
  Scenario: A failure that is not the CLI's own output does not show its details
    When a commit message is generated and the writer's process fails with an error that holds an access token
    Then the failure says "Failed to generate a commit message"
    And the token is not in the failure

  # Legacy: apps/server/src/textGeneration/CursorTextGeneration.ts (run status checks, credential lookup), CursorTextGeneration.test.ts
  @mc
  Scenario Outline: A Cursor run that did not finish well gives no title even if it printed one
    When "cursor" writes a title and the run ends <ending> after printing a valid title
    Then it fails with "<message>"

    Examples:
      | ending            | message                                    |
      | with an error     | Cursor SDK request finished with an error. |
      | cancelled         | Cursor SDK request was cancelled.          |

  @mc
  Scenario: A renamed Cursor instance gives the same ending
    When the Cursor instance "Work Cursor" writes a title and the run ends with an error after printing a valid title
    Then it fails with "Cursor SDK request finished with an error."

  # Upstream #26056: one reply Cursor did not write as asked lost the commit message.
  @mc @backlog @plugin-cursor @priority-low
  Scenario: Cursor is asked once more when its text cannot be read
    Given "cursor" answers its first request for a commit message with text that is not in the asked form
    When the commit message is generated
    Then "cursor" is asked once more in a new session and its second answer is used
    But a second unreadable answer fails, and both tries together stop after 3 minutes
    And a run that ended with an error or a usage limit is not asked again

  # Legacy: apps/server/src/textGeneration/CursorTextGeneration.ts (requires a key or sign-in), CursorTextGeneration.test.ts
  @mc
  Scenario: Cursor is not asked to write text without a sign-in or key
    Given Cursor is not signed in and has no API key
    When "cursor" is asked to write a title
    Then it fails saying to sign in with Cursor or add CURSOR_API_KEY in provider settings
    And Cursor is not called

  # Legacy: apps/server/src/textGeneration/CursorTextGeneration.test.ts ("resolves the browser credential for every request after an account change")
  @mc
  Scenario: Cursor writes with the account that is signed in now
    Given Cursor wrote a title while one account was signed in
    When the user signs in with another account and a title is generated
    Then Cursor is called with the other account's credential

  # Legacy: apps/server/src/textGeneration/CursorTextGeneration.ts (timeouts of 5 seconds on cancel and dispose)
  @mc
  Scenario: A Cursor run that times out is cancelled and its resources released
    Given a Cursor title run does not finish within 3 minutes
    Then the Cursor run is cancelled
    And the SDK's resources are released even if they only become available late

  # Legacy: apps/server/src/textGeneration/OpenCodeTextGeneration.ts (image parts only), OpenCodeTextGeneration.test.ts
  @mc
  Scenario: Only images are sent with a title request to OpenCode
    Given a message with an image and a PDF attached
    When "opencode" writes a title
    Then the writer receives the message and the image
    And the PDF is not sent

  # Legacy: apps/server/src/textGeneration/OpenCodeTextGeneration.ts (warm server, idle TTL), OpenCodeTextGeneration.test.ts
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own; a status
  # check or a title starts one of its own, so no server is shared or kept warm (#1299).
  @dropped @mc @priority-low
  Scenario: OpenCode's server is kept warm between requests and closed when idle
    Given OpenCode writes text on a server the MC started
    When two commit messages are generated one after the other
    Then both use the same server
    When the server has been idle for a while
    Then it is closed
    And the next request starts a new one

  # Legacy: apps/server/src/textGeneration/OpenCodeTextGeneration.ts (configured server URL, auth), OpenCodeTextGeneration.test.ts
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, so it
  # writes no text on a server elsewhere (#1299).
  @dropped @mc @priority-low
  Scenario: A configured OpenCode server is used as is and never closed by the MC
    Given OpenCode is set up with the URL of a server the user runs
    When commit messages are generated
    Then they use that server without starting another
    And it is not closed when idle
    And a password that is only in the MC's environment is not sent to it
    And the password saved in the OpenCode settings is

  # Legacy: apps/server/src/textGeneration/OpenCodeTextGeneration.ts (connection check before the session), OpenCodeTextGeneration.test.ts
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, so it
  # writes no text on a server elsewhere (#1299).
  @dropped @mc @priority-low
  Scenario: An OpenCode server that is too old is refused before a session is created
    Given a configured OpenCode server older than the supported version
    When a commit message is generated
    Then it fails saying the version is too old and which version to upgrade to
    And no session is created

  # Legacy: apps/server/src/textGeneration/AntigravityTextGeneration.ts (rejects a helper that writes files in its temporary workspace)
  @mc @plugin-antigravity @priority-high
  Scenario: Antigravity that left files in its temporary folder does not give a title
    When "antigravity" writes a title and leaves a file in its working folder
    Then it fails saying Antigravity wrote files during text generation
    And the folder and the session it made are removed

  # Upstream #27191: Antigravity creates empty skill folders when its session starts, and a valid
  # title was refused as a file write because of them.
  @mc @plugin-antigravity @priority-high
  Scenario Outline: The empty skill folders Antigravity makes on start are not taken for written files
    Given Antigravity makes empty ".agents/skills" and ".gemini/skills" folders in its working folder when it starts
    When "antigravity" writes a <text> and leaves <left>
    Then <outcome>

    Examples:
      | text           | left                                      | outcome                                                  |
      | title          | only those empty folders                  | the title is used                                        |
      | commit message | only those empty folders                  | the commit message is used                               |
      | title          | a file inside ".agents/skills"            | it fails saying Antigravity wrote files during text generation |
      | title          | a folder Antigravity does not make on start | it fails saying Antigravity wrote files during text generation |

  # Legacy: apps/server/src/textGeneration/GrokTextGeneration.ts, GrokTextGeneration.test.ts
  @mc @priority-low
  Scenario Outline: Grok's answer must hold the JSON that was asked for
    When "grok" writes a title and answers <answer>
    Then <outcome>

    Examples:
      | answer                                           | outcome                                |
      | a JSON object inside conversational text         | the object is used                     |
      | nothing                                          | no title is written                    |
      | text that holds no valid JSON                    | no title is written                    |

  # Legacy: apps/server/src/textGeneration/CodexTextGeneration.ts (image inputs by attachment id)
  @mc @priority-high
  Scenario: Codex gets each attached image as an image input and skips missing ones
    Given a message with two images attached and one of them no longer stored
    When "codex" writes a title
    Then Codex receives the stored image as an image input
    And the missing one is left out without failing

  # Upstream #29819: OpenCode 2 text generation attached every image, so on an external server, or
  # with a missing or SVG image, the title failed while the turn worked.
  @mc @plugin-opencode @priority-low
  Scenario Outline: OpenCode writes a title sending only the images it can open
    Given OpenCode 2 runs on <server>
    And a message with a stored PNG, a PNG no longer stored and an SVG image attached
    When "opencode" writes a title
    Then <files>
    And the title is written

    Examples:
      | server                     | files                                         |
      | a server HAL-C2 manages    | only the stored PNG is attached as a file     |

    # Dropped: the MC drives OpenCode over ACP on stdio, each request in a process of its own, so it
    # writes no text on a server elsewhere (#1299).
    @dropped
    Examples:
      | server                     | files                                         |
      | an external server         | no image is attached as a file                |

  # Upstream #39684: a text-only model refused the image, and the thread kept its raw first message
  # as title.
  @backlog @mc @plugin-claude
  Scenario Outline: Claude writes a <text> without the images when the model refuses them
    Given the text model is a custom Claude model that refuses images
    And a message with an image attached
    When "claudeAgent" writes a <text>
    Then it is asked again once, with the message's text alone
    And the <text> is written
    But a model that takes images is given them

    Examples:
      | text        |
      | title       |
      | branch name |

  # Upstream #29653: shortening long context for commit, pull request, branch and title writers
  # could cut an emoji in half, which Grok refused outright.
  @mc
  Scenario Outline: Context cut for a writer does not split an emoji
    Given <what> has an emoji where its cut falls
    When <writer> is written
    Then the writer receives the text cut before the emoji or after it, not through it

    Examples:
      | what                                   | writer             |
      | the staged patch                       | a commit message   |
      | a thread's first message, at its start | a thread title     |
      | a thread's first message, at its end   | a thread title     |

  @mc
  Scenario: A very large change is cut before the commit writer sees it
    Given the staged change is far larger than the writer's prompt limit
    When a commit message is generated
    Then the writer receives only the first 40,000 characters of the staged patch

  @mc
  Scenario: A writing agent that does not answer in time is stopped
    Given the writing agent does not answer within 3 minutes
    Then text generation fails and the agent's process is stopped

  @mc
  Scenario Outline: Titles are cleaned up
    When the writing agent answers the title <raw>
    Then the title is <title>

    Examples:
      | raw                                  | title                                        |
      | "  Fix login loop  "                 | "Fix login loop"                             |
      | a first line and a second line       | the first line                               |
      | wrapped in quotes or backticks       | the text without the quotes                  |
      | with runs of spaces and tabs         | the text with single spaces                  |
      | 200 characters long                  | the first 117 characters followed by "..."   |
      | empty                                | "New thread"                                 |

  # Upstream #37499: a title that began or ended with a quoted word lost one of its quotes.
  @backlog @mc
  Scenario Outline: Only quotes around a whole title are taken off
    When the writing agent answers the title <answer>
    Then the thread's title reads <kept>

    Examples:
      | answer                           | kept                             |
      | Rename "foo" to "bar"            | Rename "foo" to "bar"            |
      | "Open in" menu ignores Finder    | "Open in" menu ignores Finder    |
      | "Fix login redirect"             | Fix login redirect               |

  @mc
  Scenario: A title the writer wraps in a JSON object is unwrapped
    When the writing agent answers the title as a JSON object with a "title" field
    Then the title is the text of that field

  @mc
  Scenario: The agent can ask for the title to be refined later
    When the writing agent answers a title and says it needs refinement
    Then the title result says it needs refinement

  @mc
  Scenario: A long thread gives the title writer only its recent context
    Given a thread whose messages together run past 8,000 characters
    When a title is generated for that thread
    Then the writer is given at most 8,000 characters of messages
    And each message is cut to 2,000 characters

  # Upstream #24857: a fork's first title came from its one follow-up, with no context.
  @mc
  Scenario: A forked thread's title is written from the history it inherits
    Given "Sidebar re-renders" was forked, and the fork's first message is "ok now do the same for mobile"
    When a title is generated for the fork
    Then the writer is given the source's title and its messages up to the fork point, across forks of forks
    And it is asked for the inherited subject together with the fork's new direction

  # Upstream #24857: forked threads get titles from the history they inherit.
  @mc
  Scenario: A fork whose source is gone is titled from its own messages
    Given a forked thread whose source thread was deleted
    When a title is generated for the fork
    Then the writer is given only the fork's own messages

  # Upstream #24857: a source that has nothing left to inherit adds no "fork of" framing.
  @mc
  Scenario: A fork whose source no longer holds what it inherited is titled from what it holds
    Given a forked thread whose source rolled back everything the fork inherited
    When a title is generated for the fork
    Then the writer is not told the thread is a fork
    And the writer is given the fork's messages

  # Upstream #24857: a fork nobody has written to has no new direction to add.
  @mc
  Scenario: A fork with no messages of its own yet is titled from the history it holds
    Given "Sidebar re-renders" was forked and the fork has no messages of its own
    When a title is generated for the fork
    Then the writer is not told the thread is a fork
    And the writer is given the history the fork holds

  @mc
  Scenario: A title leaves out the messages the thread took back
    Given "Sidebar re-renders" rolled a turn back and cancelled a queued message
    When a title is generated for it
    Then the writer is given only the messages the thread still shows

  # Legacy: apps/server/src/textGeneration/ThreadTitleContext.ts (formatThreadTitleContext), ThreadTitleContext.test.ts
  @mc @priority-high
  Scenario: Long assistant output cannot push out what the user asked
    Given a thread whose assistant replies are each far longer than 2,000 characters
    And the user changed the scope of the task in a late message
    When a title is generated for that thread
    Then the first user message and the user's later messages are all in the context
    And the assistant replies take only the space the user's messages left

  # Legacy: apps/server/src/textGeneration/ThreadTitleContext.ts (OMITTED and TRUNCATED markers)
  @mc @priority-high
  Scenario: A cut message keeps both of its ends and says it was cut
    Given a user message longer than the space it is given
    When a title is generated for that thread
    Then the writer sees the start and the end of the message with "[Content truncated]" between them
    And when messages were left out the context begins with "[Earlier content truncated]"

  # Legacy: apps/server/src/textGeneration/ThreadTitleContext.ts (system and reasoning roles dropped)
  @mc @priority-high
  Scenario: Reasoning traces and system notes are not part of a title's context
    Given a thread with user messages, assistant replies, reasoning traces and system notes
    When a title is generated for that thread
    Then only the user and assistant messages are given to the writer
    And each is labelled "USER:" or "ASSISTANT:"

  # Legacy: apps/server/src/textGeneration/ThreadTitleContext.ts (attachment names, first plus last three)
  @mc @priority-high
  Scenario: Attachments are named and at most four are sent
    Given a thread whose first message has an image and whose later messages have five more
    When a title is generated for that thread
    Then each message lists its attachments by name as "[Attachments: ...]"
    And the writer receives the first message's image and the three most recent ones

  # Legacy: apps/server/src/textGeneration/ThreadTitleContext.ts (assistantCitationsToPlainText), packages/shared/src/assistantCitations.ts
  @mc
  Scenario: A quoted reply the user commented on is given to the title writer as plain text
    Given a user message that cites part of an assistant reply and adds a comment
    When a title is generated for that thread
    Then the writer sees the cited words followed by "Comment:" and the comment
    And no citation link syntax is in the context

  @mc
  Scenario: GitHub links in a message give the title writer context
    When a title is generated for a message linking a github.com pull request and an issue
    Then the writer is given each linked item's title and the start of its body

  # Upstream #29656: a link followed by a colon, or wrapped in bold markers, kept them on its path and
  # was never looked up.
  @mc
  Scenario Outline: A linked pull request written as <written> gives the title writer context
    When a title is generated for a message holding <written>
    Then the writer is given the title of "acme/app#12" and the start of its body

    Examples:
      | written                                                          |
      | "Review https://github.com/acme/app/pull/12: the tests fail"     |
      | "**https://github.com/acme/app/pull/12**"                        |

  @mc
  Scenario: At most two linked items are looked up, each within 3 seconds
    When a title is generated for a message linking four github.com issues and one is slow
    Then only the first two are looked up
    And a lookup that takes longer than 3 seconds is reported as unavailable

  @mc
  Scenario: Links to other hosts are never looked up
    When a title is generated for a message linking a pull request on another host
    Then no credentials are used to look it up

  # Legacy: apps/server/src/sourceControl/SourceControlProviderRegistry.ts (resolveLink), GitHubSourceControlProvider.ts, GitLabSourceControlProvider.ts (resolveLink)
  # Legacy: apps/server/src/textGeneration/ThreadTitleLinks.ts (resolveThreadTitleLinks)
  @mc
  Scenario Outline: Only a link to a pull request, merge request or issue is looked up
    When a title is generated for a message linking <link>
    Then <outcome>

    Examples:
      | link                                                       | outcome                                                    |
      | a github.com repository page                               | nothing is looked up                                       |
      | a gitlab.com merge request or issue in a nested group      | its title and description are looked up                    |
      | a gitlab.com merge request in the older link form          | its title and description are looked up                    |
      | a github.com pull request over plain http                  | nothing is looked up                                       |
      | a github.com pull request whose link carries a user name   | nothing is looked up                                       |
      | a github.com pull request number that is zero              | nothing is looked up                                       |

  # Legacy: apps/server/src/textGeneration/ThreadTitleLinks.ts (providers select supported links before the budget)
  @mc
  Scenario: Links that cannot be looked up do not use up the two lookups
    When a title is generated for a message linking a repository page, a pull request on another host and then two github.com issues
    Then both issues are looked up

  @mc
  Scenario: Attached images go to the title writer
    When a title is generated for a message with an image attachment
    Then the writer receives the image

  # Upstream #38619: Claude was told an image's name and size but never given the image, so titles were generic.
  @backlog @mc @plugin-claude
  Scenario: Claude writes a title from what an attached image shows
    Given the text model is on Claude
    When a title is generated for "fix this" with a screenshot of a broken login button
    Then Claude is given the screenshot itself along with the message

  @mc
  Scenario Outline: Branch names are made safe
    When the writing agent answers the branch <raw>
    Then the branch fragment is <fragment>

    Examples:
      | raw                          | fragment                 |
      | "Fix Login Loop"             | "fix-login-loop"         |
      | "feature/'quoted' name"      | "feature/quoted-name"    |
      | "a//b--c"                    | "a/b-c"                  |
      | "--leading and trailing--"   | "leading-and-trailing"   |
      | 100 letters                  | the first 64 letters     |
      | "!!!"                        | "update"                 |

  # Upstream #38540: letters such as ł, ø and ı split a word or vanished from a generated branch name.
  @backlog @mc @priority-low
  Scenario Outline: A branch name keeps words with Latin letters that have no plain form
    When the writing agent answers the branch "<raw>"
    Then the branch fragment is "<fragment>"

    Examples:
      | raw                            | fragment                       |
      | Napraw błąd w żółtym przycisku | napraw-blad-w-zoltym-przycisku |
      | Tilføj søgning på forsiden     | tilfoj-sogning-pa-forsiden     |
      | Ø                              | o                              |

  # Upstream #15615. A suggested namespace such as fix/ is kept instead of nested under
  # feature/; only a name with no namespace gets feature/. Only a short list of leading words
  # (feat, fix, chore, docs, ...) is a namespace: a slash after any other word is part of the name.
  @mc @priority-low
  Scenario Outline: A generated branch keeps the namespace the writer chose
    Given the repository has the branches <existing>
    When the writing agent answers the branch <raw> for a new branch
    Then the new branch is <branch>

    Examples:
      | existing                 | raw                          | branch                          |
      | "main"                   | "fix/calendar-filter"        | "fix/calendar-filter"           |
      | "main"                   | "calendar-filter"            | "feature/calendar-filter"       |
      | "main" and "fix"         | "fix/calendar-filter"        | "fix-2/calendar-filter"         |
      | "main" and "fix/calendar-filter" | "fix/calendar-filter" | "fix/calendar-filter-2"         |
      | "main"                   | "add login/logout page"      | "feature/add-login-logout-page" |

  @mc @plugin-pi
  Scenario: Pi can write titles and branch names
    Given the text model is on a "pi" instance
    When a title is generated
    Then "pi" writes it

  @mc @plugin-antigravity
  Scenario: Antigravity can write titles and branch names
    Given the text model is on an "antigravity" instance
    When a title is generated
    Then "antigravity" writes it

  # Upstream #39720: text was written at Antigravity's default thinking level whatever the user had
  # saved.
  @backlog @mc @plugin-antigravity
  Scenario: Antigravity writes text at the thinking level saved with the text model
    Given the text model is an Antigravity model saved with the thinking level "Low"
    And Antigravity starts that model at "High"
    When a title is generated
    Then Antigravity writes it at "Low"
    But a saved level the model does not offer or refuses leaves it at "High", and the title is still written

  # Upstream #36496: an empty MCP configuration file that Antigravity itself creates turned its title writing off.
  @backlog @mc @plugin-antigravity @priority-low
  Scenario Outline: Whether Antigravity writes titles follows what its MCP configuration holds
    Given the text model is on an "antigravity" instance whose MCP configuration file <content>
    When a title is generated
    Then <result>

    Examples:
      | content            | result                          |
      | is empty           | "antigravity" writes it         |
      | names an MCP server | "antigravity" does not write it |
      | is not valid JSON  | "antigravity" does not write it |

  @mc
  Scenario: A pull request follows the repository's template
    Given the project follows pull request templates
    And the base branch has ".github/pull_request_template.md"
    When pull request text is generated
    Then the writer is given that template for the body

  @mc
  Scenario Outline: No template is given when none can be chosen
    Given <situation>
    When pull request text is generated
    Then the writer is given no template

    Examples:
      | situation                                                            |
      | the project does not follow pull request templates                   |
      | the base branch has two templates in ".github/PULL_REQUEST_TEMPLATE" |
      | the template exists only in the working copy, not the base branch    |

  # Legacy: apps/server/src/sourceControl/PrTemplateDetection.ts (TEMPLATE_PATHS, TEMPLATE_DIRECTORIES)
  @mc @priority-high
  Scenario Outline: The first template in the usual places is the one used
    Given the base branch has <templates>
    When pull request text is generated
    Then the writer is given <chosen> for the body

    Examples:
      | templates                                                                            | chosen                                      |
      | ".github/pull_request_template.md" and "docs/pull_request_template.md"               | ".github/pull_request_template.md"          |
      | "PULL_REQUEST_TEMPLATE.md" and "docs/PULL_REQUEST_TEMPLATE.md"                       | "PULL_REQUEST_TEMPLATE.md"                  |
      | only one markdown file in ".github/PULL_REQUEST_TEMPLATE"                            | that file                                   |
      | a file in ".github/PULL_REQUEST_TEMPLATE" and "pull_request_template.md"             | "pull_request_template.md"                  |

  # Upstream #25025: GitHub accepts text templates and any capitalisation of their names.
  @mc
  Scenario Outline: A text or differently capitalised template is found
    Given the base branch has only <template>
    When pull request text is generated
    Then the writer is given that template for the body

    Examples:
      | template                                         |
      | ".github/Pull_Request_Template.md"               |
      | ".github/pull_request_template.txt"              |
      | one text file in ".github/PULL_REQUEST_TEMPLATE" |

  # Upstream #25025
  @mc @priority-low
  Scenario: The exact spelling of a template's name wins over another capitalisation
    Given the base branch has ".github/pull_request_template.md" and ".github/PULL_REQUEST_TEMPLATE.MD"
    When pull request text is generated
    Then the writer is given ".github/pull_request_template.md" for the body

  # Legacy: apps/server/src/sourceControl/PrTemplateDetection.ts (readTemplateBlob, parseTemplateTreeEntries)
  @mc @priority-high
  Scenario: A very long template is cut and says so
    Given the base branch has a pull request template of 20,000 characters
    When pull request text is generated
    Then the writer is given the first 8,000 bytes of it followed by "[truncated]"

  # Legacy: apps/server/src/sourceControl/PrTemplateDetection.ts (parseTemplateTreeEntries, readTemplateBlob)
  @mc @priority-high
  Scenario Outline: A template that is not a plain file in the base branch is passed over
    Given the base branch has <entry> at ".github/pull_request_template.md"
    When pull request text is generated
    Then the writer is given no template from that path

    Examples:
      | entry                  |
      | a symbolic link        |
      | an empty file          |
      | a file with only blank lines |

  # Legacy: apps/server/src/git/GitManager.ts (runPrStep: templates are read for GitHub only)
  @mc
  Scenario: Templates are followed only on a host that has them
    Given the project follows pull request templates
    And the base branch has ".github/pull_request_template.md"
    And the project's remote is on Forgejo, Azure DevOps or Bitbucket
    When pull request text is generated
    Then the writer is given no template

  # Upstream #19813: GitLab merge requests follow the repository's default merge request template.
  @mc
  Scenario: A GitLab merge request follows the repository's default template
    Given the project follows pull request templates
    And the project's remote is on GitLab
    And the base branch has ".gitlab/merge_request_templates/default.md"
    When pull request text is generated
    Then the writer is given that template for the body
    And no other template in ".gitlab/merge_request_templates" is used in its place

  # Upstream #18291: generated pull requests said tests were not run because the writer saw only the diff.
  @mc
  Scenario: Pull request text generated from a thread knows what the thread checked
    Given a thread ran "mix test" and it passed
    When pull request text is generated for that thread's branch
    Then the writer is given a short account of the thread's visible history with the check and its result
    And turns that were rolled back are left out of it

  # #3406's review: what a message's reference captured (a terminal's output, a review comment)
  # reached the writer, whose words are published, as if it were the thread's own work.
  @mc
  Scenario: Pull request text from a thread is not given what its messages attached
    Given a thread ran "mix test" and it passed, asked about a terminal excerpt
    When pull request text is generated for that thread's branch
    Then the writer is given the excerpt's marker but not what it captured

  # Upstream #18291: the agent usually runs the checks and creates the PR in the same turn.
  @mc
  Scenario: Pull request text knows the checks the running turn has already finished
    Given a thread's only turn is still running and has run "mix test" and it passed
    When pull request text is generated for that thread's branch
    Then the writer is given a short account of the thread's visible history with the check and its result

  # Upstream #18291: generated pull requests include the thread's context, such as the checks it ran.
  @mc
  Scenario: Pull request text from a thread needs permission to read the thread
    Given a client that may write to source control but may not read threads
    When it asks for pull request text for a thread
    Then the request is refused
    But committing and pushing for that thread are still allowed

  # Upstream #33147: a model API, not a coding agent, can write titles, commits and transcript cleanup.
  @backlog @mc @shared
  Scenario Outline: A text generator writes <text> without starting an agent
    Given the user added an OpenAI-compatible text generator for their Ollama server
    And chose it to write <text>
    When <text> is written
    Then the server's model writes it directly, with no agent session

    Examples:
      | text                   |
      | thread titles          |
      | commit messages        |
      | the transcript cleanup |

  # Upstream #33147: a review guide needs to read the checkout, which a text generator cannot.
  @backlog @mc
  Scenario: A review guide falls back from a text generator to a coding agent
    Given the source control writer is an Anthropic text generator
    When a review guide is written
    Then Codex or Claude writes it
    And with neither ready the user is told a review guide needs one of them

  # Upstream #33147: text generators write text only.
  @backlog @shared
  Scenario: A text generator is never offered to run a thread
    Given the user added an Anthropic text generator
    Then it is offered in the text generation, source control and cleanup pickers
    And it is not offered as a provider in the composer or for a new thread
  # Upstream #33741: falling back to another provider for titles and commit messages ignored the
  # project's provider settings.
  @mc
  Scenario: Text generation does not fall back to a provider the project turned off
    Given the project "shop" turns Codex off
    And the text generation provider cannot run
    When the MC writes a commit message for "shop"
    Then it falls back to a provider "shop" allows, never Codex
  # Upstream #25743: a writer that echoed the schema key answered {"title":"title"}, and the
  # thread was renamed "title".
  @mc
  Scenario: A title of just the word "title" is not used
    Given a thread with the seed title "$implement Issue #140"
    When the writing agent answers the title as a JSON object whose "title" field is "Title"
    Then the title writing fails
    And the thread keeps the title "$implement Issue #140"
  # Upstream #26272: slow title generations after a restart took every background worker, so
  # recovered turns stayed on Working for minutes.
  @mc
  Scenario: Slow title generations do not hold up other background work
    Given five title generations are slow after the MC restarted
    When a recovered turn needs its background work done
    Then that work runs without waiting for the title generations

  # Upstream #28918: with every built-in provider disabled and only a custom instance enabled,
  # text generation still ran through the disabled default.
  @mc
  Scenario: Text generation falls back to an enabled custom provider instance
    Given every built-in provider is disabled
    And only the custom instance "customClaude" of Claude is enabled
    When a branch name is generated
    Then "customClaude" writes it
  # Upstream #35212: PR template discovery only checked uppercase PULL_REQUEST_TEMPLATE/
  # directories, missing lowercase pull_request_template/ directories on case-sensitive systems.
  @mc @plugin-github
  Scenario Outline: Pull request templates in a lowercase pull_request_template directory are found
    Given a GitHub repository has a template file at "<path>"
    And following change request templates is on
    When the MC generates a pull request description
    Then the writer follows the template from "<path>"

    Examples:
      | path                                      |
      | .github/pull_request_template/feature.md  |
      | pull_request_template/feature.md          |
      | docs/pull_request_template/feature.md     |

  # Upstream #35391: falling back from an unavailable text-generation provider always chose
  # the fallback driver's built-in default model instead of keeping the thread default's custom
  # model on that fallback instance.
  @mc
  Scenario: Text-generation fallback prefers the thread default's custom model when usable
    Given the primary text-generation provider is unavailable
    And the fallback provider instance is ready and the thread default targets one of its custom models
    When the MC falls back to generate a commit message or title
    Then it uses that custom model with its saved options when enabled and within usage limits
    And if that custom model's usage window is exhausted it falls back to the instance's driver default model

  # Upstream #22881: pull request description generation discovered GitHub and GitLab templates
  # but ignored Azure DevOps template locations (.azuredevops, .vsts, docs, and repo root).
  @mc
  Scenario: Pull request description generation reads Azure DevOps pull request templates
    Given an Azure DevOps repository commits a pull request template under ".azuredevops", ".vsts", "docs" or the repository root
    When the MC generates a pull request description for a branch in that repository
    Then the committed Azure DevOps pull request template is supplied to description generation
