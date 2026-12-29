import { describe, expect, it } from "bun:test";
import {
  EnvironmentId,
  ProjectId,
  CommandId,
  SourceControlDiscoveryResult,
} from "@hal-c2/contracts";
import * as Option from "effect/Option";

import {
  buildAddProjectRemoteSourceReadiness,
  buildProjectCreateCommand,
  findExistingAddProject,
  getAddProjectInitialQuery,
  getCloneDestinationBrowsePath,
  getCloneDestinationPath,
  getCloneDirectoryName,
  getDefaultCloneUrl,
  newProjectHosts,
  normalizePastedCloneUrl,
  refusedFolderOwner,
  repositoryOfPage,
  resolveAddProjectPath,
  sortAddProjectProviderSources,
} from "./projects.ts";
import repositoryPages from "./repositoryPages.fixture.json" with { type: "json" };
import type { EnvironmentProject } from "../state/models.ts";
import {
  ensureBrowseDirectoryPath,
  getBrowseParentPath,
  inferProjectTitleFromPath,
} from "../state/projects.ts";

// The MC has the same rules and reads the same table (clone_address_test.exs).
const { pages: REPOSITORY_PAGES, addresses: CLONE_ADDRESSES } = repositoryPages;

describe("newProjectHosts", () => {
  const host = (kind: string, account: string | null, over: object = {}) => ({
    kind,
    label: kind,
    status: "available",
    auth: { status: "authenticated", account: Option.fromNullishOr(account) },
    ...over,
  });
  const offered = (...sourceControlProviders: unknown[]) =>
    newProjectHosts({
      versionControlSystems: [],
      sourceControlProviders,
    } as unknown as SourceControlDiscoveryResult).map(({ kind, account }) => [kind, account]);

  it("offers the signed-in hosts that say where the repository goes, GitHub first", () => {
    expect(
      offered(
        host("bitbucket", "sam_doe"),
        host("azure-devops", "sam@example.com"),
        host("gitlab", "sam-lab"),
        host("github", "sam"),
      ),
    ).toEqual([
      ["github", "sam"],
      ["gitlab", "sam-lab"],
      ["bitbucket", "sam_doe"],
    ]);
  });

  it("leaves out a host that is missing, signed out or names no account", () => {
    expect(
      offered(
        host("github", "sam", { status: "missing" }),
        host("gitlab", "sam", { auth: { status: "unauthenticated", account: Option.none() } }),
        host("forgejo", null),
        host("bitbucket", "Sam Doe"),
      ),
    ).toEqual([]);
    expect(newProjectHosts(null)).toEqual([]);
  });
});

describe("add project shared logic", () => {
  it("resolves initial browse paths from settings", () => {
    expect(getAddProjectInitialQuery("")).toBe("~/");
    expect(getAddProjectInitialQuery("/work")).toBe("/work/");
    expect(getAddProjectInitialQuery("C:\\work")).toBe("C:\\work\\");
  });

  it("derives the clone folder name from the repository name with owner", () => {
    expect(getCloneDirectoryName("owner/repo")).toBe("repo");
    expect(getCloneDirectoryName("org/project/repo")).toBe("repo");
    expect(getCloneDirectoryName("repo")).toBe("repo");
    expect(getCloneDirectoryName("owner/repo/")).toBe("repo");
    expect(getCloneDirectoryName("")).toBe("");
    expect(getCloneDirectoryName(null)).toBe("");
  });

  it("routes owner/repository shorthand to GitHub over HTTPS", () => {
    expect(normalizePastedCloneUrl("imputnet/helium")).toBe(
      "https://github.com/imputnet/helium.git",
    );
    expect(normalizePastedCloneUrl("  hal-c2/hal-c2  ")).toBe(
      "https://github.com/hal-c2/hal-c2.git",
    );
  });

  it("keeps explicit clone URLs and local paths unchanged", () => {
    expect(normalizePastedCloneUrl("https://gitlab.com/group/project.git")).toBe(
      "https://gitlab.com/group/project.git",
    );
    expect(normalizePastedCloneUrl("git@github.com:owner/repo.git")).toBe(
      "git@github.com:owner/repo.git",
    );
    expect(normalizePastedCloneUrl("group/subgroup/project")).toBe("group/subgroup/project");
    expect(normalizePastedCloneUrl("/srv/git/repo.git")).toBe("/srv/git/repo.git");
  });

  it("uses HTTPS for repositories selected through a provider", () => {
    expect(
      getDefaultCloneUrl({
        provider: "github",
        url: "https://github.com/imputnet/helium",
        sshUrl: "git@github.com:imputnet/helium.git",
      }),
    ).toBe("https://github.com/imputnet/helium");
    expect(
      getDefaultCloneUrl({
        provider: "forgejo",
        url: "https://forgejo.example.test:8443/owner/repo.git",
        sshUrl: "ssh://git@forgejo.example.test:2222/owner/repo.git",
      }),
    ).toBe("https://forgejo.example.test:8443/owner/repo.git");
  });

  it("preserves existing clone transport behavior for other providers", () => {
    expect(
      getDefaultCloneUrl({
        provider: "gitlab",
        url: "https://gitlab.com/group/project.git",
        sshUrl: "git@gitlab.com:group/project.git",
      }),
    ).toBe("git@gitlab.com:group/project.git");
  });

  it("names the repository of a branch or file page", () => {
    for (const [page, repository] of REPOSITORY_PAGES) {
      expect(repositoryOfPage(page!)).toBe(repository!);
      expect(getCloneDirectoryName(page!)).toBe("shop");
    }
  });

  it("leaves an address git may clone as it is", () => {
    for (const address of CLONE_ADDRESSES) expect(repositoryOfPage(address!)).toBe(address!);
  });

  it("derives the clone folder name from any pasted clone URL", () => {
    expect(getCloneDirectoryName("https://github.com/owner/repo.git")).toBe("repo");
    expect(getCloneDirectoryName("https://github.com/owner/repo")).toBe("repo");
    expect(getCloneDirectoryName("https://github.com/owner/repo/")).toBe("repo");
    expect(getCloneDirectoryName("git@github.com:owner/repo.git")).toBe("repo");
    expect(getCloneDirectoryName("ssh://git@github.com:22/owner/repo.git")).toBe("repo");
    expect(getCloneDirectoryName("https://user@bitbucket.org/owner/repo.git")).toBe("repo");
    expect(getCloneDirectoryName("https://dev.azure.com/org/project/_git/repo")).toBe("repo");
    expect(getCloneDirectoryName("https://github.com/owner/repo.git?ref=main#readme")).toBe("repo");
    expect(getCloneDirectoryName("/srv/git/repo.git")).toBe("repo");
    expect(getCloneDirectoryName("C:\\src\\repo.git")).toBe("repo");
    expect(getCloneDirectoryName("git@github.com:repo.git")).toBe("repo");
    expect(getCloneDirectoryName("  https://github.com/owner/repo.git  ")).toBe("repo");
  });

  it("keeps a numeric repository name that sits on a path", () => {
    expect(getCloneDirectoryName("https://github.com/acme/123.git")).toBe("123");
    expect(getCloneDirectoryName("https://github.com/acme/123")).toBe("123");
    expect(getCloneDirectoryName("git@github.com:acme/123.git")).toBe("123");
  });

  it("proposes no clone folder for a link that names no repository", () => {
    expect(getCloneDirectoryName("https://github.com/")).toBe("");
    expect(getCloneDirectoryName("https://github.com")).toBe("");
    expect(getCloneDirectoryName("git@github.com:")).toBe("");
    expect(getCloneDirectoryName("ssh://git@github.com:22")).toBe("");
    expect(getCloneDirectoryName("https://")).toBe("");
  });

  it("proposes the clone destination inside the selected directory", () => {
    expect(getCloneDestinationPath("~/Projects/", "repo")).toBe("~/Projects/repo");
    expect(getCloneDestinationPath("~/Projects", "repo")).toBe("~/Projects/repo");
    expect(getCloneDestinationPath("C:\\work\\", "repo")).toBe("C:\\work\\repo");
    expect(getCloneDestinationPath("~/Projects/", null)).toBe("~/Projects/");
    expect(getCloneDestinationPath("~/Projects/", "")).toBe("~/Projects/");
  });

  it("keeps pinned clone destinations anchored to the browsed directory", () => {
    expect(
      getCloneDestinationBrowsePath({
        browseDirectoryPath: "~/Projects/",
        selectedDirectoryName: "work",
        cloneDirectoryName: "repo",
        caseSensitive: true,
      }),
    ).toBe("~/Projects/work/repo");
    expect(
      getCloneDestinationBrowsePath({
        browseDirectoryPath: "~/Projects/",
        selectedDirectoryName: "repo",
        cloneDirectoryName: "repo",
        caseSensitive: true,
      }),
    ).toBe("~/Projects/repo/");
    expect(
      getCloneDestinationBrowsePath({
        browseDirectoryPath: "C:\\Projects\\",
        selectedDirectoryName: "Repo",
        cloneDirectoryName: "repo",
        caseSensitive: false,
      }),
    ).toBe("C:\\Projects\\Repo\\");
  });

  it("rejects unsupported windows paths on non-windows environments", () => {
    expect(
      resolveAddProjectPath({
        rawPath: "C:\\repo",
        platform: "MacIntel",
        currentProjectCwd: null,
      }),
    ).toEqual({
      ok: false,
      error: "Windows-style paths are only supported on Windows environments.",
    });
  });

  it("resolves relative paths from the active project cwd", () => {
    expect(
      resolveAddProjectPath({
        rawPath: "../next",
        platform: "Linux",
        currentProjectCwd: "/work/current",
      }),
    ).toEqual({ ok: true, path: "/work/next" });
  });

  it("leaves the spaces after a typed path to the MC, which knows which folder is there", () => {
    const resolve = (rawPath: string, currentProjectCwd: string | null = null) =>
      resolveAddProjectPath({ rawPath, platform: "Linux", currentProjectCwd });
    expect(resolve("/work/notes ")).toEqual({ ok: true, path: "/work/notes " });
    expect(resolve("  /work/notes")).toEqual({ ok: true, path: "/work/notes" });
    expect(resolve("./notes ", "/work/current ")).toEqual({
      ok: true,
      path: "/work/current /notes ",
    });
    expect(resolve(". ")).toEqual({
      ok: false,
      error: "Relative paths require an active project in this environment.",
    });
    for (const blank of ["", "   "]) {
      expect(resolve(blank)).toEqual({ ok: false, error: "Enter a project path." });
    }
  });

  it("browses a folder whose name ends in a space as itself", () => {
    expect(ensureBrowseDirectoryPath("/work/notes ")).toBe("/work/notes /");
    expect(ensureBrowseDirectoryPath("  ")).toBe("");
    expect(getBrowseParentPath("/work/notes /app/")).toBe("/work/notes /");
  });

  it("titles a project by its folder without the spaces around it", () => {
    expect(inferProjectTitleFromPath("/work/notes ")).toBe("notes");
  });

  it("tells whose folder it is when the MC refuses it as another project's", () => {
    const refusal = (detail: unknown) => ({ message: "in use", cause: { detail } });
    expect(refusedFolderOwner(refusal({ _tag: "WorkspaceInUse", projectId: "p1" }))).toBe("p1");
    expect(refusedFolderOwner(refusal({ _tag: "Other", projectId: "p1" }))).toBeNull();
    expect(refusedFolderOwner(refusal(undefined))).toBeNull();
    expect(refusedFolderOwner(new Error("offline"))).toBeNull();
    expect(refusedFolderOwner(null)).toBeNull();
  });

  it("marks authenticated source control providers as ready", () => {
    const discovery: SourceControlDiscoveryResult = {
      versionControlSystems: [],
      sourceControlProviders: [
        {
          kind: "github",
          label: "GitHub",
          status: "available",
          installHint: "Install gh",
          version: Option.some("1.0.0"),
          detail: Option.none(),
          auth: {
            status: "authenticated",
            account: Option.some("octo"),
            host: Option.some("github.com"),
            detail: Option.none(),
          },
        },
        {
          kind: "gitlab",
          label: "GitLab",
          status: "available",
          installHint: "Install glab",
          version: Option.some("1.0.0"),
          detail: Option.none(),
          auth: {
            status: "unauthenticated",
            account: Option.none(),
            host: Option.none(),
            detail: Option.some("Run glab auth login"),
          },
        },
      ],
    };

    const readiness = buildAddProjectRemoteSourceReadiness(discovery);
    expect(readiness.url.ready).toBe(true);
    expect(readiness.github.ready).toBe(true);
    expect(readiness.gitlab).toEqual({
      ready: false,
      hint: "GitLab is not authenticated. Open Source Control settings for setup guidance. Run glab auth login",
    });
    expect(sortAddProjectProviderSources(readiness)[0]).toBe("github");
  });

  it("finds existing projects by normalized path in the target environment", () => {
    const env = EnvironmentId.make("env");
    const other = EnvironmentId.make("other");
    const projects: EnvironmentProject[] = [
      {
        environmentId: other,
        id: ProjectId.make("same-path-other-env"),
        title: "Other",
        workspaceRoot: "/repo",
        createdAt: "2026-01-01T00:00:00.000Z",
        updatedAt: "2026-01-01T00:00:00.000Z",
        repositoryIdentity: null,
        defaultModelSelection: null,
        scripts: [],
      },
      {
        environmentId: env,
        id: ProjectId.make("project"),
        title: "Repo",
        workspaceRoot: "/repo/",
        createdAt: "2026-01-01T00:00:00.000Z",
        updatedAt: "2026-01-01T00:00:00.000Z",
        repositoryIdentity: null,
        defaultModelSelection: null,
        scripts: [],
      },
    ];

    expect(findExistingAddProject({ projects, environmentId: env, path: "/repo" })?.id).toBe(
      "project",
    );
    expect(findExistingAddProject({ projects, environmentId: env, path: "/repo " })).toBeFalsy();
  });

  it("builds the V2 project.create mutation", () => {
    expect(
      buildProjectCreateCommand({
        commandId: CommandId.make("command"),
        projectId: ProjectId.make("project"),
        workspaceRoot: "/work/repo",
      }),
    ).toMatchObject({
      type: "project.create",
      commandId: "command",
      projectId: "project",
      title: "repo",
      workspaceRoot: "/work/repo",
      createWorkspaceRootIfMissing: true,
      defaultModelSelection: null,
    });
  });
});
