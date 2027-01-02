# Pi

HAL-C2 can use your existing Pi coding agent installation while keeping Pi's models, auth,
extensions, skills, context files, and native session history.

Pi runs as the `pi` plugin, which ships with HAL-C2. Turning that plugin off
in Settings › Plugins takes Pi out of the model picker, and an instance you set up stays in Settings › Providers marked unavailable, its custom models kept. Threads
that ran on Pi stay readable, and sending in one is refused naming the missing
provider until you turn the plugin back on or switch the thread to another
provider. Its instances keep their settings, so they come back as they were.

## Set Up Pi

1. Install Pi 0.80.5 or newer on the machine running the HAL-C2 server.
2. Run Pi once in a terminal and finish the provider login or API-key setup you normally use.
3. Open HAL-C2 Settings, enable Pi, and refresh the provider.

If `pi` is not on the server's `PATH`, set Pi's binary path to the executable. Provider environment
variables and launch arguments are also available for installations that need a custom agent
directory, endpoint, or model configuration. HAL-C2 rejects launch arguments that change Pi's
execution mode or select a session because HAL-C2 owns those parts of the process lifecycle.

## What Carries Over

HAL-C2 discovers the models reported by Pi and exposes their supported thinking levels. The
thinking picker marks Pi's current configured level as the default without overriding it. Threads
use Pi's native session files for resume, rollback, and forks within the same Pi instance. Forks
preserve the native conversation through the selected turn in the destination workspace.
If a Pi extension moves Pi's conversation back on its own, the turns Pi left behind show as
rolled back and can no longer be reverted to; their file changes stay in place.
Switching providers uses portable conversation context. Extension
dialogs appear in the HAL-C2 composer, and the composer context meter follows Pi's own usage
reporting while a response streams and after it settles.

Pi can also write thread titles and commit messages. It does so without its extensions, so a model
that only an extension provides is not used for them. A thinking level chosen for this needs Pi
0.84.3 or newer. When HAL-C2 cannot tell which version is installed, it leaves the choice out and Pi
writes with the thinking level of its own settings.

Pi skills appear in the composer's `$` menu. This includes user skills and project skills that Pi
loads for the current workspace; selecting one uses Pi's native skill expansion.

Pi loads its normal user and project extensions. Blocking `select`, `confirm`, `input`, and `editor`
dialogs work in HAL-C2. Notifications appear in the work log. A status an extension sets shows above
the prompt in the terminal client, until the extension clears it or Pi's session ends. Other Pi
terminal decoration, such as titles and widgets, does not have a HAL-C2 equivalent.

## Permission Modes

HAL-C2 applies the composer permission mode through Pi's blocking tool hook:

- **Supervised** asks before commands, file changes, and extension tools. Read-only tools continue.
- **Auto-accept edits** allows Pi's edit and write tools, but asks before commands and extension
  tools.
- **Full access** allows tools without HAL-C2 approval prompts.

The **Auto** option is not shown for Pi because Pi does not expose an AI approval reviewer.
Threads that already stored Auto before Pi support was added behave and display as Supervised.

Changing the mode restarts the Pi provider session and resumes the same native conversation. The
policy covers Pi tool calls; it is not an operating-system sandbox, and code that a trusted Pi
extension runs outside a tool call remains governed by Pi's own extension trust model.

HAL-C2's `delegate_task` tool creates durable child threads in the shared subagent UI. If the user
installs Pi's example `subagent` extension, HAL-C2 also shows its task progress and results in that
UI. Pi runs those children without a session, so they cannot be opened or resumed as HAL-C2
threads.

## Troubleshooting

- If Pi is unavailable, confirm that the configured binary runs on the server machine, then refresh
  the provider in Settings.
- If no models appear, open Pi directly and confirm its authentication and model configuration.
- If discovery cannot complete, HAL-C2 keeps Pi available with the `Pi default` model. Start a
  thread to let the interactive Pi session handle any startup prompt.
- If a project extension is missing, approve the project in Pi, then start a fresh provider session.
- If a project skill is missing from the `$` menu, approve the project in Pi and refresh the provider.
- The context meter appears once Pi reports usage for the thread. Some model providers only
  report usage when a response completes, so the meter can wait for the first reply.
