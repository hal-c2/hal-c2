# Muse Code

HAL-C2 can run Muse Code with your existing Muse installation and login. Muse Code support is in
beta and stays off until you enable it.

Muse Code runs as the `muse` plugin, which ships with HAL-C2. Turning that
plugin off in Settings › Plugins takes Muse Code out of the model picker, and an instance you set up stays in Settings › Providers marked unavailable, its custom models kept. Threads that ran on Muse Code stay readable, and sending in one is
refused naming the missing provider until you turn the plugin back on or
switch the thread to another provider. Its instances keep their settings, so
they come back as they were.

## Set up Muse Code

1. Install Muse Code on the machine running your environment.
2. Run `muse login` on that machine.
3. Open **Settings › Providers**, enable Muse Code, and refresh its status.

If `muse` is not on the server's `PATH`, set Muse Code's **Binary path** to the executable.
HAL-C2 cannot tell whether Muse Code is signed in. If Muse Code shows a warning and no models,
run `muse login` on that machine and refresh again.

## Models and reasoning

The model picker lists the models from Muse's catalog. Each model offers the reasoning levels Muse
reports for it under **Reasoning**, with Muse's default preselected.

## Permissions

Muse Code supports **Supervised** and **Full access**. **Auto-accept edits** and **Auto** are not
offered, and there is no plan mode. In **Supervised**, Muse Code asks before running commands and
changing files; answer its approvals and questions in the conversation.

## In a thread

- Send a message while Muse Code is working to steer the running turn.
- Stop a turn to interrupt Muse Code.
- Subagents and workflows can go on after a turn completes. They stay listed as background work,
  ask for approval in the thread, and end when you stop the thread.
- When a workflow or command Muse Code left running ends, it may go on by itself. That work is a turn
  in the thread, which you can steer or stop like any other.
- Send `/compact` to compact the conversation.
- Muse Code can use HAL-C2's tools, such as delegating work to another provider.

## Limitations

- A Muse Code thread cannot rewind its conversation to an earlier turn.
- Forking a Muse Code thread starts the fork from a summary of the earlier conversation instead of
  Muse Code's own session.
- Muse Code does not write thread titles, commit messages, or pull request text. Choose another
  provider for generated text.
