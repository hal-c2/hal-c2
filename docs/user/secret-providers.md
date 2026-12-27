# Secret providers

A secret provider lets a provider's credentials stay in your vault instead of in
HAL-C2's settings. Settings keep only a reference such as `op://vault/item/field`,
and the environment reads the value when it starts the provider. 1Password is the
provider supported today.

## Set one up

1. Install the 1Password CLI (`op`) on the machine the environment runs on, and
   sign in to it there.
2. Open **Settings > Connections > Secrets** and add a 1Password provider with a
   name and your account's sign-in address (for example `team.1password.com`).
   The account stays hidden until you click it.

Adding, editing and removing secret providers needs a session that may change the
environment's settings and use its terminal. Other sessions see the list read only.
In the terminal client, Secrets is its own section of Settings.

## Use a reference

Under **Settings > Providers**, sensitive fields and sensitive environment variables
have a secret source picker: choose the provider and enter the reference. This
includes the Antigravity API key and the OpenCode server password. Saving a
reference removes any value stored earlier for that field.

The environment reads each reference once, in the background, and keeps what it
read. Until the read finishes, for example while 1Password is locked, instances that
need it show as unavailable with "Reading secrets…". To pick up a rotated secret,
refresh providers in Settings: only instances whose values changed restart.

## When an agent asks for a secret

An agent that needs a token, password or sign-in code can ask for it on a card in the
thread. Enter the value there rather than in a message: it stays out of the chat, and
the agent gets only the path of a private file its commands can read. The file is
removed after 24 hours, or when HAL-C2 next starts if it was not running then. Close
the card to go on without it. A card also closes when its turn ends, and an answer sent
after that is not kept.

A value you paste into a message stays in the thread's history, even when the agent
then moves it to a private file. In the terminal client the value is visible while
you type it. Projects whose agents run in a sandbox cannot use these files, so the
agent asks you to run that step in a terminal.
