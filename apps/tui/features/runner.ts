// Gherkin runner for the terminal client: `bun run features` (bun test).
//
// Picks scenarios tagged @tui or @shared from the repo's features/, minus
// @dropped; @backlog and @backlog-tui are skipped unless TUI_INCLUDE_BACKLOG=1.
// Choose files with TUI_FEATURES="tui/layout.feature tui/launch.feature" (globs
// relative to features/, default "tui/**"). Steps live in support/steps/ and steps/
// (`*.steps.ts`); see steps.ts for how they are written.
import { describe, test } from "bun:test";
import * as NodeFS from "node:fs";
import type { GherkinDocument, Pickle } from "@cucumber/messages";

// Before anything builds a renderable.
import "./support/compactInspect.ts";
import {
  featureFiles,
  isBacklog,
  isSelected,
  loadSteps,
  readFeature,
  tagsOf,
} from "./scenarios.ts";
import { matchStep, type StepContext, withCleanups } from "./steps.ts";

// A hang guard above the longest chain of process waits in tui/launch.feature
// (launchWorld.ts): a scenario fails by not finishing, never by being slow.
const SCENARIO_TIMEOUT_MS = 90_000;
const includeBacklog = process.env.TUI_INCLUDE_BACKLOG === "1";

function selectedPatterns(): string[] {
  const fromEnv = (process.env.TUI_FEATURES ?? "").split(/[\s,]+/).filter(Boolean);
  if (fromEnv.length > 0) return fromEnv;
  const dashDash = process.argv.indexOf("--");
  const fromArgs = dashDash >= 0 ? process.argv.slice(dashDash + 1) : [];
  return fromArgs.length > 0 ? fromArgs : ["tui/**"];
}

/** Step id → keyword and line, for Cucumber-style failure messages. */
function stepLocations(document: GherkinDocument | undefined) {
  const locations = new Map<string, { keyword: string; line: number }>();
  const visit = (children: ReadonlyArray<any>) => {
    for (const child of children) {
      const node = child.background ?? child.scenario;
      for (const s of node?.steps ?? []) {
        locations.set(s.id, { keyword: s.keyword.trim(), line: s.location.line });
      }
      if (child.rule) visit(child.rule.children);
    }
  };
  visit(document?.feature?.children ?? []);
  return locations;
}

function snippet(text: string): string {
  const pattern = text.replace(/"[^"]*"/g, "{string}").replace(/\b\d+\b/g, "{int}");
  return `step(${JSON.stringify(pattern)}, async (ctx) => {\n    // ...\n  });`;
}

async function runPickle(
  uri: string,
  pickle: Pickle,
  locations: ReturnType<typeof stepLocations>,
): Promise<void> {
  let ctx: StepContext = { tags: tagsOf(pickle), cleanups: [] };
  const runSteps = async () => {
    for (const pickleStep of pickle.steps) {
      const where = locations.get(pickleStep.astNodeIds[0] ?? "");
      const label = `${where?.keyword ?? "*"} ${pickleStep.text}`;
      const match = matchStep(pickleStep.text);
      if (!match) {
        throw new Error(
          `Undefined step: ${label}\n  (features/${uri}:${where?.line ?? "?"})\n\n` +
            `Implement it in apps/tui/features/steps/**/*.steps.ts:\n  ${snippet(pickleStep.text)}`,
        );
      }
      const argument = pickleStep.argument;
      const extra =
        argument?.docString !== undefined
          ? [argument.docString.content]
          : argument?.dataTable !== undefined
            ? [argument.dataTable.rows.map((row) => row.cells.map((cell) => cell.value))]
            : [];
      // Given / When / Then (And inherits): one step text can set up or assert.
      ctx.stepType = pickleStep.type ?? "Unknown";
      try {
        const next = await match.fn(ctx, ...match.args, ...extra);
        if (next && typeof next === "object") ctx = next;
      } catch (error) {
        if (error instanceof Error) {
          // A schema's error reads its message through a getter: assigning to it throws.
          Object.defineProperty(error, "message", {
            value: `${label}\n  (features/${uri}:${where?.line ?? "?"})\n${error.message}`,
          });
        }
        throw error;
      }
    }
  };
  await withCleanups(runSteps, () => (ctx.cleanups ?? []) as Array<() => unknown>);
}

await loadSteps();

for (const uri of featureFiles(selectedPatterns())) {
  const { document, pickles, parseError } = readFeature(uri);
  const locations = stepLocations(document);

  describe(uri, () => {
    if (parseError) {
      test("parses", () => {
        throw new Error(`features/${uri}: ${parseError}`);
      });
      return;
    }
    const seen = new Map<string, number>();
    for (const pickle of pickles) {
      const tags = tagsOf(pickle);
      if (!isSelected(tags)) continue;
      // Outline examples share a name; number the repeats.
      const count = (seen.get(pickle.name) ?? 0) + 1;
      seen.set(pickle.name, count);
      const name = count > 1 ? `${pickle.name} (${count})` : pickle.name;
      const run = () => {
        // Bun reports a scenario when it ends; this names one that never does.
        if (process.env.CI) NodeFS.writeSync(1, `(start) ${uri}: ${name}\n`);
        return runPickle(uri, pickle, locations);
      };
      if (isBacklog(tags) && !includeBacklog) test.skip(name, run);
      else test(name, run, SCENARIO_TIMEOUT_MS);
    }
  });
}
