// The MC's side of a project for features/files/: what `project.update` and
// `project.delete` change, and the checkout's files (hal-c2.json, sources). It sits on the environment of environment.ts, so a change
// reaches the client as a fresh shell snapshot, as from the real MC.
import type { ProjectScript } from "@hal-c2/contracts";

import { addProject, change, env, projectNamed, type EnvProject } from "./environment.ts";
import type { World } from "./world.ts";

export type ScriptedProject = EnvProject & {
  scripts?: ProjectScript[];
  defaultThreadEnvMode?: "local" | "worktree" | null;
};

export interface ProjectsMc {
  /** The MC's reason for refusing a project change; null accepts. */
  refusal: string | null;
  /** Every project change the client sent, oldest first. */
  readonly mutations: Array<Record<string, any>>;
  /** Files by `<workspace root>/<relative path>`. */
  readonly files: Map<string, string>;
  /** Paths the MC refuses to read or write, with its reason. */
  readonly unreadable: Map<string, string>;
}

interface ProjectsWorld extends World {
  projectsMc?: ProjectsMc;
}

export const scriptsOf = (ctx: World, title: string): ProjectScript[] =>
  ((projectNamed(ctx, title) as ScriptedProject).scripts ??= []);

/** Set or drop a project's `pinnedAt` or `archivedAt`, as the MC's rows carry them. */
export function mark(project: EnvProject, key: "pinnedAt" | "archivedAt", on: boolean): void {
  if (on) project[key] = "2026-07-15T12:00:00.000Z";
  else delete project[key];
}

/** The projects as the user ordered them, one missing added on the first machine. */
export function listProjects(ctx: World, ...titles: string[]): void {
  change(ctx, ({ machines, projects }) => {
    for (const title of titles) {
      if (!projects.some((project) => project.title === title)) {
        addProject(ctx, title, machines[0]?.label);
      }
    }
    projects.sort((a, b) => titles.indexOf(a.title) - titles.indexOf(b.title));
  });
}

function install(ctx: ProjectsWorld, mc: ProjectsMc): void {
  const fake = ctx.fake!;
  const projectOf = (id: unknown) => {
    const project = env(ctx).projects.find((entry) => entry.id === id);
    if (!project) throw new Error(`unknown project ${String(id)}`);
    return project;
  };
  fake.override("updateProject", async (projectId, fields) => {
    mc.mutations.push({ type: "project.update", projectId, ...fields });
    if (mc.refusal !== null) throw new Error(mc.refusal);
    const project = projectOf(projectId);
    const { pinned, archived, ...rest } = fields;
    change(ctx, () => {
      Object.assign(project, rest);
      if (pinned !== undefined) mark(project, "pinnedAt", pinned);
      if (archived !== undefined) mark(project, "archivedAt", archived);
    });
  });
  // The MC refuses a folder a project already has and names that project, unarchived.
  fake.override("createProject", (async (workspaceRoot: string) => {
    const owner = env(ctx).projects.find((entry) => entry.workspaceRoot === workspaceRoot);
    if (!owner) return "p-new";
    change(ctx, () => mark(owner, "archivedAt", false));
    throw Object.assign(new Error("The folder is already a project."), {
      cause: { detail: { _tag: "WorkspaceInUse", projectId: owner.id } },
    });
  }) as never);
  // The MC drops the project and its threads from the shell; nothing on disk changes.
  fake.override("deleteProject", async (projectId) => {
    mc.mutations.push({ type: "project.delete", projectId });
    if (mc.refusal !== null) throw new Error(mc.refusal);
    const project = projectOf(projectId);
    change(ctx, (next) => {
      next.projects.splice(next.projects.indexOf(project), 1);
      next.threads = next.threads.filter((thread) => thread.projectId !== project.id);
    });
  });
  fake.override("readFile", (async (cwd: string, relativePath: string) => {
    const path = `${cwd}/${relativePath}`;
    const unreadable = mc.unreadable.get(path);
    if (unreadable !== undefined) throw new Error(unreadable);
    const contents = mc.files.get(path);
    return contents === undefined ? null : { contents, truncated: false };
  }) as never);
}

/** The project side of the fake MC, installed on the environment's client before boot. */
export function projectsMc(ctx: ProjectsWorld): ProjectsMc {
  if (ctx.projectsMc) return ctx.projectsMc;
  const mc: ProjectsMc = {
    refusal: null,
    mutations: [],
    files: new Map(),
    unreadable: new Map(),
  };
  ctx.projectsMc = mc;
  // Makes the environment (and its pinned clock) before anything boots.
  env(ctx);
  if (ctx.app) install(ctx, mc);
  else {
    const previous = ctx.prepare;
    ctx.prepare = () => {
      previous?.();
      install(ctx, mc);
    };
  }
  return mc;
}

/** Put a file in a project's checkout. */
export function writeProjectFile(ctx: World, project: string, path: string, contents: string) {
  projectsMc(ctx).files.set(`${projectNamed(ctx, project).workspaceRoot}/${path}`, contents);
}
