// A stand-in for the agent-device CLI and its daemon. As with the real one, the first
// command in AGENT_DEVICE_STATE_DIR starts a daemon of its own, whose port and token land
// in daemon.json there, and `daemon stop` ends it. A command that names a device
// (`--udid` or `--serial`) with `--config` and `--session` holds that device for the
// session, and fails for any other session until the first is closed.
//
// The daemon goes away with its daemon.json, or after two minutes in which nobody asked
// it anything, so none outlives its test for long.
//
// Its record names it as the real one's does (`pid`, `processStartTime`, `stateDir`), and
// `calls.log` in the state directory lists the commands run there that start or stop one. A
// `daemon.lock` there that reads "old" keeps a daemon from starting: the command fails, and
// says so as the real one does.
//
// With FAKE_AGENT_DEVICE_OUTLIVES_STOP set, `daemon stop` fails and the daemon runs on, as
// the one of an MC that crashed does.
//
// With `--json` it is the CLI against a Simlock pool's gateway (`HalC2.Test.FakeSimlock`):
// `open` leases a device there with the token of `--config` and writes the lease down in
// that config's `stateDir`, and errors go to stdout. As with the real one, the environment
// wins over the config.
//
// What tests use to look inside, on the daemon's own port:
//   GET  /fake/sessions  the device each session holds
//   POST /fake/config    shapes later answers: `failRelease` (the devices whose release
//                        fails, with `releaseError`), `hangRelease` (never answers),
//                        `exitOnRelease` (exits instead of answering one) and
//                        `hangHealth` (never says it is healthy)
//   POST /fake/exit      the daemon exits, as a crashed one would, leaving daemon.json
import * as ChildProcess from "node:child_process";
import * as Fs from "node:fs";
import * as Http from "node:http";
import * as Path from "node:path";

const TOKEN = "fake-token";
const args = process.argv.slice(2);
const flag = (name) => (args.includes(name) ? args[args.indexOf(name) + 1] : undefined);
const stateDir = flag("--state-dir") ?? process.env.AGENT_DEVICE_STATE_DIR;
const stateFile = stateDir && Path.join(stateDir, "daemon.json");

const readState = () => {
  try {
    return JSON.parse(Fs.readFileSync(stateFile, "utf8"));
  } catch {
    return undefined;
  }
};

const logCall = () => {
  Fs.mkdirSync(stateDir, { recursive: true });
  Fs.appendFileSync(Path.join(stateDir, "calls.log"), `${args.slice(0, 2).join(" ")}\n`);
};

const locked = () => {
  const lockPath = Path.join(stateDir, "daemon.lock");
  if (!Fs.existsSync(lockPath) || Fs.readFileSync(lockPath, "utf8") !== "old") return undefined;
  return {
    success: false,
    error: {
      code: "COMMAND_FAILED",
      message: "Failed to start daemon",
      hint: `${lockPath} still exists without a daemon. Remove it once no daemon runs.`,
      details: {
        kind: "daemon_startup_failed",
        stateDir,
        lockPath,
        startError: "daemon process 4242 exited before readiness with code 1",
        daemonLogTail:
          "starting\n\u001b[31mdaemon.lock was written by agent-device 0.9.0\u001b[0m\n",
      },
    },
  };
};

const serve = () => {
  const sessions = {};
  let fake = {};
  let asked = Date.now();

  const command = ({ command, session, device }) => {
    if (command === "close") {
      if (!(session in sessions))
        return { error: { message: "No such session", data: { code: "SESSION_NOT_FOUND" } } };
      if (fake.failRelease?.includes(sessions[session]))
        return { error: { message: fake.releaseError ?? "The runner is stuck" } };
      delete sessions[session];
      return { result: { ok: true } };
    }
    const holder = Object.keys(sessions).find((name) => sessions[name] === device);
    if (holder && holder !== session)
      return { error: { message: `Device ${device} is in use by session ${holder}` } };
    if (device) sessions[session] = device;
    return { result: { ok: true } };
  };

  const server = Http.createServer(async (request, response) => {
    asked = Date.now();
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const body = chunks.length ? JSON.parse(Buffer.concat(chunks)) : {};
    const json = (value, status = 200) => {
      response.writeHead(status, { "content-type": "application/json", connection: "close" });
      response.end(JSON.stringify(value));
    };
    if (request.url === "/health") return fake.hangHealth ? undefined : json({ ok: true });
    if (request.url === "/fake/sessions") return json(sessions);
    if (request.url === "/fake/config") return json((fake = { ...fake, ...body }));
    if (request.url === "/fake/exit") return response.end("bye", () => process.exit(0));
    if (request.url !== "/rpc") return json({}, 404);
    if (request.headers.authorization !== `Bearer ${TOKEN}`)
      return json({ error: { message: "Unauthorized" } }, 401);
    if (body.params.command === "close" && fake.hangRelease) return;
    if (body.params.command === "close" && fake.exitOnRelease) process.exit(1);
    const answer = command(body.params);
    json(answer, answer.error?.data ? 404 : 200);
  });

  server.listen(0, "127.0.0.1", () => {
    const { port } = server.address();
    const processStartTime = ChildProcess.execFileSync(
      "ps",
      ["-o", "lstart=", "-p", `${process.pid}`],
      { encoding: "utf8" },
    ).trim();
    const state = {
      httpPort: port,
      token: TOKEN,
      version: "0.21.12",
      pid: process.pid,
      processStartTime,
      stateDir,
    };
    Fs.writeFileSync(`${stateFile}.new`, JSON.stringify(state));
    Fs.renameSync(`${stateFile}.new`, stateFile);
    setInterval(() => {
      if (readState()?.httpPort !== port || Date.now() - asked > 120_000) process.exit(0);
    }, 1_000);
  });
};

const post = (base, path, body, token = TOKEN) =>
  fetch(base + path, {
    method: "POST",
    headers: { authorization: `Bearer ${token}` },
    body: JSON.stringify(body),
  });

if (args[0] === "fake-serve") {
  serve();
} else if (args[0] === "daemon") {
  logCall();
  if (process.env.FAKE_AGENT_DEVICE_OUTLIVES_STOP) process.exit(1);
  const state = readState();
  if (state) await post(`http://127.0.0.1:${state.httpPort}`, "/fake/exit", {}).catch(() => {});
  Fs.rmSync(stateFile, { force: true });
} else if (flag("--config") && args.includes("--json")) {
  const config = JSON.parse(Fs.readFileSync(flag("--config"), "utf8"));
  const base = process.env.AGENT_DEVICE_DAEMON_BASE_URL ?? config.daemonBaseUrl;
  const token = process.env.AGENT_DEVICE_DAEMON_AUTH_TOKEN ?? config.daemonAuthToken;
  const params = { command: args[0], platform: flag("--platform"), device: flag("--device") };
  const answer = await (await post(base, "/rpc", { params }, token)).json();
  if (answer.error) {
    console.log(JSON.stringify(answer));
    process.exit(1);
  }
  if (answer.leaseId) {
    const dir = Path.join(config.stateDir, "remote-connections");
    Fs.mkdirSync(dir, { recursive: true });
    const lease = JSON.stringify({ leaseId: answer.leaseId });
    Fs.writeFileSync(Path.join(dir, `${flag("--session")}.json`), lease);
  }
  console.log("{}");
} else if (flag("--config")) {
  const config = JSON.parse(Fs.readFileSync(flag("--config"), "utf8"));
  const params = {
    command: args[0],
    session: flag("--session"),
    device: flag("--udid") ?? flag("--serial"),
  };
  const answer = await (await post(config.daemonBaseUrl, "/rpc", { params })).json();
  if (answer.error) {
    console.error(answer.error.message);
    process.exit(1);
  }
  console.log("ok");
} else {
  logCall();
  const refusal = locked();
  if (refusal) {
    console.log(JSON.stringify(refusal));
    process.exit(1);
  }
  if (!readState()) {
    ChildProcess.spawn(process.execPath, [process.argv[1], "fake-serve"], {
      detached: true,
      stdio: "ignore",
    }).unref();
  }
  console.log("[]");
}
