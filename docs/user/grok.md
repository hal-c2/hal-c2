# Grok

Grok runs as the `grok` plugin, which ships with HAL-C2. It drives the Grok
CLI you install yourself; HAL-C2 never installs or updates it for you, beyond
offering Grok's own updater when Grok is behind.

To use it:

1. Install the Grok CLI and sign in with `grok login` (or put an xAI API key
   in the instance's environment in Settings › Providers).
2. Turn Grok on in Settings › Providers. It is off by default, and only
   offered where the `grok` command is installed. If your `grok` is not on
   the PATH the MC sees, set its binary path there.

Grok's skills are listed in a thread's composer as Grok itself reports them for
the project's folder. Put the skill at the start of your message: Grok runs one
only from there.

Turning the `grok` plugin off in Settings › Plugins takes Grok out of the model picker, and an instance you set up stays in Settings › Providers marked unavailable, its custom models kept. Threads that ran on Grok stay readable, and sending
in one is refused naming the missing provider until you turn the plugin back
on or switch the thread to another provider. Removing the plugin the same
way keeps its instance settings, so it comes back as it was.
