// The scenarios of the repo's features/ that are the terminal client's, and the step files that
// carry them out: shared by the runner and the test that no step is defined twice.
import { Glob } from "bun";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";
import { generateMessages } from "@cucumber/gherkin";
import {
  IdGenerator,
  SourceMediaType,
  type GherkinDocument,
  type Pickle,
} from "@cucumber/messages";

const FEATURES_ROOT = NodePath.resolve(import.meta.dir, "../../../features");

/** The feature files `patterns` name: globs relative to features/, a folder meaning all in it. */
export function featureFiles(patterns: ReadonlyArray<string>): string[] {
  const files = new Set<string>();
  for (const raw of patterns) {
    const pattern = raw.replace(/^(\.\/)?features\//, "");
    // Every folder ("**") leaves no name before the slash: that glob would start at the root.
    const folder = pattern.replace(/\/?\*\*$/, "").replace(/\/$/, "");
    const inFolder = folder === "" ? "**/*.feature" : `${folder}/**/*.feature`;
    const glob = pattern.endsWith(".feature") ? pattern : inFolder;
    for (const file of new Glob(glob).scanSync({ cwd: FEATURES_ROOT })) files.add(file);
  }
  return [...files].toSorted();
}

export interface Feature {
  readonly document: GherkinDocument | undefined;
  /** Its scenarios, an outline's once per example. */
  readonly pickles: ReadonlyArray<Pickle>;
  /** Why it does not parse, or null. */
  readonly parseError: string | null;
}

export function readFeature(uri: string): Feature {
  const source = NodeFS.readFileSync(NodePath.join(FEATURES_ROOT, uri), "utf8");
  const envelopes = generateMessages(source, uri, SourceMediaType.TEXT_X_CUCUMBER_GHERKIN_PLAIN, {
    includeGherkinDocument: true,
    includePickles: true,
    newId: IdGenerator.incrementing(),
  });
  return {
    document: envelopes.find((envelope) => envelope.gherkinDocument)?.gherkinDocument,
    pickles: envelopes.flatMap((envelope) => (envelope.pickle ? [envelope.pickle] : [])),
    parseError: envelopes.find((envelope) => envelope.parseError)?.parseError?.message ?? null,
  };
}

export const tagsOf = (pickle: Pickle) => pickle.tags.map((tag) => tag.name);

/** Whether a scenario is the terminal's to carry, passing yet or not. */
export const isSelected = (tags: ReadonlyArray<string>) =>
  (tags.includes("@tui") || tags.includes("@shared")) && !tags.includes("@dropped");

export const isBacklog = (tags: ReadonlyArray<string>) =>
  tags.includes("@backlog") || tags.includes("@backlog-tui");

/** Registers the steps of every step file. */
export async function loadSteps(): Promise<void> {
  for (const dir of ["support/steps", "steps"]) {
    const cwd = NodePath.join(import.meta.dir, dir);
    if (!NodeFS.existsSync(cwd)) continue;
    const files = [...new Glob("**/*.steps.ts").scanSync({ cwd })].toSorted();
    for (const file of files) await import(NodePath.join(cwd, file));
  }
}
