// The MC of this checkout on a scratch home, for scenarios about what only the MC can
// prove, such as its output window. It runs from the build the MC's own tests use, with
// nothing reaching a real model or registry; `HAL_C2_MC_HOME` keeps it off any real state.
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

const SERVER_DIR = NodePath.resolve(import.meta.dir, "../../../server-ex");

// The test config leaves the MC's services to each test; this is the one that wants them all.
const BOOT = [
  "Application.put_env(:hal_c2, :start_mc, true)",
  // The test config ignores `HAL_C2_MC_HOME` and keeps state in the checkout, shared by
  // every run: this MC gets the scratch home itself.
  'Application.put_env(:hal_c2, :home, {:mc, System.fetch_env!("HAL_C2_MC_HOME")})',
  "{:ok, _} = Application.ensure_all_started(:hal_c2)",
  "Mix.Tasks.HalC2.Server.announce()",
  // Each line of stdin is base64 Elixir (`RealMc.eval`); none when stdin is closed.
  'Enum.each(IO.stream(:stdio, :line), fn line -> {value, _} = line |> String.trim() |> Base.decode64!() |> Code.eval_string(); IO.puts("@@eval " <> Base.encode64(JSON.encode!(value))) end)',
  "Process.sleep(:infinity)",
].join("; ");

export interface RealMc {
  readonly origin: string;
  readonly accessToken: string;
  /** Its scratch home, removed by `stop`. */
  readonly home: string;
  /** Runs Elixir inside the MC and gives back its value as JSON. */
  readonly eval: (code: string) => Promise<unknown>;
  /** Stops the process it started, by pid, and removes the home. */
  readonly stop: () => Promise<void>;
}

function freePort(): number {
  const probe = Bun.listen({
    hostname: "127.0.0.1",
    port: 0,
    socket: { data() {} },
  });
  const { port } = probe;
  probe.stop(true);
  return port;
}

/** What the MC finds in its environment: this one's, minus what points at real state. */
function mcEnv(home: string, port: number, extra: Record<string, string>) {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (value === undefined || key.startsWith("HAL_C2_") || key.startsWith("XDG_")) continue;
    env[key] = value;
  }
  return {
    ...env,
    MIX_ENV: "test",
    SHELL: "/bin/sh",
    HAL_C2_MC_HOME: home,
    HAL_C2_MC_PORT: String(port),
    ...extra,
  };
}

// What mix says when the checkout lacks the MC's deps or a build it can compile.
const MISSING_BUILD =
  /Unchecked dependencies|dependency is not available|[Cc]ould not compile|Compilation error/;

export async function startRealMc(
  options: { readonly env?: Record<string, string> } = {},
): Promise<RealMc> {
  const home = NodeFS.mkdtempSync(NodePath.join(process.env.TMPDIR ?? NodeOS.tmpdir(), "tui-mc-"));
  const port = freePort();
  const mix = Bun.which("mix") ? ["mix"] : ["mise", "exec", "--", "mix"];
  const proc = Bun.spawn([...mix, "run", "--no-start", "-e", BOOT], {
    cwd: SERVER_DIR,
    env: mcEnv(home, port, options.env ?? {}),
    stdin: "pipe",
    stdout: "pipe",
    stderr: NodeFS.openSync(NodePath.join(home, "mc.stderr"), "w"),
  });

  const stop = async () => {
    proc.kill("SIGTERM");
    await proc.exited;
    NodeFS.rmSync(home, { recursive: true, force: true });
  };

  // Its announcement says the MC is listening; the pipe is read to the end after that.
  // Answers to `eval`, oldest first; the MC answers in the order it was asked.
  const waiting: Array<{ resolve: (value: unknown) => void; reject: (error: Error) => void }> = [];
  const announced = new Promise<string | null>((resolve) => {
    void (async () => {
      let text = "";
      let pending = "";
      for await (const part of proc.stdout.pipeThrough(new TextDecoderStream())) {
        text += part;
        const token = /\/ws\?(?:[^\s&]*&)*token=([^\s&]+)/.exec(text)?.[1];
        if (token) resolve(token);
        const lines = (pending + part).split("\n");
        pending = lines.pop() ?? "";
        for (const line of lines) {
          const answer = /^@@eval (\S*)$/.exec(line)?.[1];
          if (answer !== undefined) {
            waiting.shift()?.resolve(JSON.parse(Buffer.from(answer, "base64").toString("utf8")));
          }
        }
      }
      resolve(null);
      for (const each of waiting.splice(0)) each.reject(new Error("The MC stopped."));
    })();
  });
  const accessToken = await announced;
  if (accessToken === null) {
    const stderr = NodeFS.readFileSync(NodePath.join(home, "mc.stderr"), "utf8");
    await stop();
    // A checkout without the MC's deps or test build fails every scenario that starts one.
    const hint = MISSING_BUILD.test(stderr)
      ? `\nThe MC runs from the test build of ${SERVER_DIR}: run \`mix deps.get && MIX_ENV=test mix compile\` there first.`
      : "";
    throw new Error(`The MC did not start:\n${stderr}${hint}`);
  }
  const evaluate = (code: string) =>
    new Promise<unknown>((resolve, reject) => {
      waiting.push({ resolve, reject });
      proc.stdin.write(`${Buffer.from(code, "utf8").toString("base64")}\n`);
      proc.stdin.flush();
    });
  return { origin: `http://127.0.0.1:${port}`, accessToken, home, eval: evaluate, stop };
}
