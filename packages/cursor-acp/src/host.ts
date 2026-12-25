// @effect-diagnostics nodeBuiltinImport:off - a plain Node process, without Effect.
// What Cursor's CLI and editor take from the machine that the SDK leaves to its host.
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

/** The process the SDK runs in; `process` itself, or a stand-in in tests. */
export interface Host {
  env: NodeJS.ProcessEnv;
}

const homeOf = (env: NodeJS.ProcessEnv) => env.HOME || NodeOS.homedir();

/**
 * Whether the user's Cursor CLI config asks for HTTP/1.1, as behind a proxy without
 * HTTP/2: the SDK has the option but never reads the file. A config that is missing,
 * unreadable or malformed asks for nothing.
 */
export const cliUsesHttp1 = (env: NodeJS.ProcessEnv): boolean => {
  const folder =
    env.CURSOR_CONFIG_DIR ||
    (env.XDG_CONFIG_HOME ? NodePath.join(env.XDG_CONFIG_HOME, "cursor") : undefined) ||
    NodePath.join(homeOf(env), ".cursor");
  try {
    const config = JSON.parse(
      NodeFS.readFileSync(NodePath.join(folder, "cli-config.json"), "utf8"),
    );
    return config?.network?.useHttp1ForAgent === true;
  } catch {
    return false;
  }
};

/** The folder whose `.cursor/mcp.json` the SDK loads: the checkout `cwd` is in, or `cwd`. */
const projectRoot = (cwd: string) => {
  for (let folder = NodePath.resolve(cwd); ; folder = NodePath.dirname(folder)) {
    if (NodeFS.existsSync(NodePath.join(folder, ".git"))) return folder;
    if (NodePath.dirname(folder) === folder) return cwd;
  }
};

/**
 * Gives the SDK the variables an editor defines for a project's `.cursor/mcp.json`.
 * The SDK starts that file's servers itself and looks each `${...}` up in `process.env`,
 * leaving one it does not find as literal text. So the lookup answers for the editor's
 * names, and with "" for each `${env:NAME}` of the project's file that is not set.
 *
 * It only ever adds names that had no value: a variable that is set was already the
 * file's to read. They answer a lookup and are not listed, so the commands and servers
 * that inherit the environment do not get them.
 *
 * Returns what to call with a session's folder before its agent is made.
 */
export const makeEditorVariables = (host: Host) => {
  const variables = new Map<string, string>();
  const environment = host.env;
  return (cwd: string) => {
    if (variables.size === 0)
      host.env = new Proxy(environment, {
        get: (env, name) =>
          (typeof name === "string" ? variables.get(name) : undefined) ?? Reflect.get(env, name),
        set: (env, name, value) => {
          variables.delete(String(name));
          return Reflect.set(env, name, value);
        },
      });
    variables.set("workspaceFolder", cwd);
    variables.set("workspaceFolderBasename", NodePath.basename(cwd));
    variables.set("userHome", homeOf(environment));
    variables.set("pathSeparator", NodePath.sep);
    variables.set("/", NodePath.sep);
    let project = "";
    try {
      project = NodeFS.readFileSync(NodePath.join(projectRoot(cwd), ".cursor", "mcp.json"), "utf8");
    } catch {
      // No MCP servers of the project's own.
    }
    for (const [, name = ""] of project.matchAll(/\$\{env:([A-Za-z_][A-Za-z0-9_]*)\}/g))
      if (environment[name] === undefined && !variables.has(name)) variables.set(name, "");
  };
};
