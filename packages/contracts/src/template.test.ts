import { describe, expect, it } from "bun:test";
import * as Schema from "effect/Schema";

import {
  TEMPLATE_METHODS,
  TEMPLATE_SCHEMA_VERSION,
  TemplateCreateAppInput,
  TemplateCreateAppResult,
  TemplateEntry,
  TemplateInstallInput,
  TemplateManifest,
} from "./template.ts";

const decodeManifest = Schema.decodeUnknownSync(TemplateManifest);
const decodeInstallInput = Schema.decodeUnknownSync(TemplateInstallInput);
const decodeCreateInput = Schema.decodeUnknownSync(TemplateCreateAppInput);
const decodeCreateResult = Schema.decodeUnknownSync(TemplateCreateAppResult);
const decodeEntry = Schema.decodeUnknownSync(TemplateEntry);

const minimal = {
  schemaVersion: TEMPLATE_SCHEMA_VERSION,
  id: "desktop-app",
  name: "Desktop App",
  version: "1.0.0",
  description: "Native desktop application built with Elixir, Ash, and Ljós.",
  stack: {
    summary: "Elixir + Ash + Ljós UI",
  },
};

describe("TemplateManifest", () => {
  it("accepts a manifest with only required fields", () => {
    expect(decodeManifest(minimal)).toEqual(minimal);
  });

  it("accepts full manifest metadata, mise tools/skills, instructions, and options", () => {
    const full = {
      ...minimal,
      category: "desktop" as const,
      tags: ["elixir", "ash", "ljos"],
      author: { name: "HAL-C2", url: "https://github.com/hal-c2" },
      icon: "assets/icon.svg",
      screenshots: [{ path: "assets/preview.png", caption: "Main window" }],
      stack: {
        summary: "Elixir + Ash + Ljós UI",
        runtime: "Elixir 1.20 / OTP 29",
        framework: "Ash Framework",
        ui: "Ljós UI + Ljos.Components",
        libraries: ["ash", "ljos-components"],
      },
      mise: {
        tools: { elixir: "1.20.2-otp-29", erlang: "29.0", rust: "stable" },
        tasks: { check: "mix test" },
        skills: { "phased-delivery": "github:olafura/skills" },
        setupCommands: ["mise trust", "mise install", "mise skills sync"],
      },
      instructions: {
        system: "Build cleanly in small vertical slices.",
        promptPlaceholder: "Describe the desktop app you want to build...",
        examplePrompts: ["A personal recipe book with grocery lists"],
      },
      options: [
        {
          key: "include-ash",
          label: "Include Ash Framework",
          type: "boolean" as const,
          default: true,
        },
        {
          key: "database",
          label: "Database",
          type: "choice" as const,
          choices: [
            { value: "sqlite", label: "SQLite (local file)" },
            { value: "postgres", label: "PostgreSQL" },
          ],
          default: "sqlite",
        },
      ],
      filesDir: "files",
    };

    expect(decodeManifest(full)).toEqual(full);
  });

  it.each(["../escape.svg", "/etc/passwd", "assets/../../escape.svg"])(
    "refuses unsafe package path %s",
    (icon) => {
      expect(() => decodeManifest({ ...minimal, icon })).toThrow();
    },
  );

  it("refuses invalid template ids", () => {
    for (const id of ["Desktop App", "9lives", "../escape", "UPPER"]) {
      expect(() => decodeManifest({ ...minimal, id })).toThrow();
    }
  });

  it("refuses choice options whose default is not in choices", () => {
    expect(() =>
      decodeManifest({
        ...minimal,
        options: [
          {
            key: "db",
            label: "Database",
            type: "choice",
            choices: [{ value: "sqlite", label: "SQLite" }],
            default: "mysql",
          },
        ],
      }),
    ).toThrow();
  });

  it("refuses unsupported schema versions", () => {
    expect(() => decodeManifest({ ...minimal, schemaVersion: 2 })).toThrow();
  });
});

describe("Template RPC schemas", () => {
  it("exposes expected RPC method names", () => {
    expect(TEMPLATE_METHODS).toEqual({
      list: "templates.list",
      file: "templates.file",
      rescan: "templates.rescan",
      install: "templates.install",
      uninstall: "templates.uninstall",
      createApp: "templates.createApp",
    });
  });

  it("decodes install inputs for zip, attachment, and URL", () => {
    expect(decodeInstallInput({ zipBase64: "UEsDBAo=" })).toEqual({ zipBase64: "UEsDBAo=" });
    expect(decodeInstallInput({ attachmentId: "att-1" })).toEqual({ attachmentId: "att-1" });
    expect(
      decodeInstallInput({ url: "https://example.com/tpl.zip", acceptUnsigned: true }),
    ).toEqual({
      url: "https://example.com/tpl.zip",
      acceptUnsigned: true,
    });
  });

  it("decodes createApp input and result", () => {
    expect(
      decodeCreateInput({
        templateId: "desktop-app",
        name: "Budget Buddy",
        prompt: "Track monthly household expenses with category budgets.",
        options: { "include-ash": true },
        runBootstrap: false,
      }),
    ).toMatchObject({
      templateId: "desktop-app",
      name: "Budget Buddy",
    });

    expect(
      decodeCreateResult({
        projectId: "proj-1",
        workspaceRoot: "/tmp/projects/budget-buddy",
        title: "Budget Buddy",
        templateId: "desktop-app",
        initialPrompt: "Build Budget Buddy...",
        bootstrap: [{ command: "mise trust", status: "skipped", message: null }],
      }),
    ).toMatchObject({ projectId: "proj-1", templateId: "desktop-app" });
  });

  it("decodes a TemplateEntry", () => {
    const entry = decodeEntry({
      id: "desktop-app",
      name: "Desktop App",
      version: "1.0.0",
      description: "Desktop starter",
      category: "desktop",
      tags: ["elixir", "ljos"],
      stack: { summary: "Elixir + Ash + Ljós" },
      options: [],
      source: "bundled",
      bundled: true,
      status: "ready",
      error: null,
      revision: "abc123",
    });
    expect(entry.id).toBe("desktop-app");
  });
});

describe("Bundled templates", () => {
  it("all ship valid template.json manifests matching their directory ids", async () => {
    const fs = await import("node:fs");
    const path = await import("node:path");
    const repoRoot = path.resolve(import.meta.dir, "../../..");
    const listFile = path.join(repoRoot, "apps/server-ex/priv/bundled-templates.txt");
    const ids = fs
      .readFileSync(listFile, "utf8")
      .split(/\r?\n/)
      .map((line) => line.trim())
      .filter((line) => line.length > 0 && !line.startsWith("#"));

    expect(ids.length).toBeGreaterThanOrEqual(7);

    for (const id of ids) {
      const manifestPath = path.join(repoRoot, "templates", id, "template.json");
      const raw = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
      const decoded = decodeManifest(raw);
      expect(decoded.id).toBe(id);
      if (decoded.icon) {
        expect(fs.existsSync(path.join(repoRoot, "templates", id, decoded.icon))).toBe(true);
      }
      if (decoded.filesDir) {
        expect(fs.existsSync(path.join(repoRoot, "templates", id, decoded.filesDir))).toBe(true);
      }
      if (id !== "hal-c2-plugin") {
        const cloudOpt = decoded.options?.find((opt) => opt.key === "cloud-provider");
        expect(cloudOpt?.type).toBe("choice");
        if (cloudOpt?.type === "choice") {
          const values = cloudOpt.choices.map((c) => c.value);
          expect(values).toContain("none");
          expect(values).toContain("fly");
          expect(values).toContain("aws");
          expect(values).toContain("cloudflare");
          const fly = cloudOpt.choices.find((c) => c.value === "fly");
          expect(fly?.instructions).toBeTruthy();
          expect(fly?.miseTools?.flyctl).toBe("latest");
        }
      }
    }
  });

  it("decodes option-specific instructions, miseTools, and skills", () => {
    const decoded = decodeManifest({
      schemaVersion: 1,
      id: "cloud-test",
      name: "Cloud Test",
      version: "1.0.0",
      description: "Test option instructions",
      category: "web",
      stack: { summary: "Elixir + ljos-web" },
      options: [
        {
          key: "cloud-provider",
          label: "Cloud provider",
          type: "choice",
          default: "fly",
          choices: [
            {
              value: "fly",
              label: "Fly.io",
              description: "Deploy on Fly Machines",
              instructions: "Use fly.toml and fly secrets set.",
              miseTools: { flyctl: "latest" },
              skills: { "fly-deploy": "github:example/fly-skill" },
            },
          ],
        },
        {
          key: "use-ash",
          label: "Use Ash",
          type: "boolean",
          default: true,
          instructions: "Use Ash resources.",
          instructionsWhenFalse: "Use plain Ecto.",
        },
        {
          key: "region",
          label: "Preferred region",
          type: "text",
          instructions: "Default deploy region is {{value}}.",
        },
      ],
    });

    expect(decoded.options).toHaveLength(3);
  });
});
