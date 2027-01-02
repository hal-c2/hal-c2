import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { memoryColourTheme, type ColourThemeStore } from "../colourThemeSetting.ts";
import type { PaletteCommand } from "../paletteState.ts";
import type { TuiSettingsExtraGroup } from "../settingsState.ts";
import { createAppearanceFeature } from "./appearance.ts";
import { createArchiveFeature } from "./archive.ts";
import { createAttachmentsFeature } from "./attachments.ts";
import { createContextFeature } from "./context.ts";
import { createConversationFeature } from "./conversation.ts";
import { createEditorFeature, type EditorOptions } from "./editor.ts";
import { createExtensionStatusFeature } from "./extensionStatus.ts";
import { createIssueTrackerFeature } from "./issueTracker.ts";
import { createMergeBackFeature } from "./mergeBack.ts";
import { createPlannerFeature } from "./planner.ts";
import { createReviewsFeature } from "./reviews.ts";
import { createKeysFeature } from "./keys.ts";
import { createPlansFeature, type PlansOptions } from "./plans.ts";
import { createReachFeature } from "./reach.ts";
import { createRelativesFeature } from "./relatives.ts";
import { createRepositoryFeature } from "./repository.ts";
import { createScriptPreviewsFeature } from "./scriptPreviews.ts";
import { createSecretCardFeature } from "./secretCard.ts";
import { createServerFeature } from "./server.ts";
import { createTokenEconomizerFeature } from "./tokenEconomizer.ts";
import { createThreadTitlesFeature } from "./threadTitles.ts";
import type { Feature, FeatureKit } from "./kit.ts";
import { createWorkspaceFeature } from "./workspace.ts";

export interface FeatureOptions extends Partial<EditorOptions>, Partial<PlansOptions> {
  /** This device's theme choice; host passes its own. */
  readonly colourTheme?: ColourThemeStore | undefined;
  readonly saveKeymap?: ((action: string, chord: string) => void) | undefined;
  readonly resetKeymap?: (() => string | null) | undefined;
  readonly tellsKeysApart?: (() => boolean) | undefined;
  readonly onKeyReporting?: ((changed: () => void) => () => void) | undefined;
}

/**
 * The feature areas that talk to the user through the picker, the one-line
 * question and the status line (see kit.ts). The host routes actions it does
 * not know to `dispatch` and lists `commands` in the palette.
 */
export function createFeatures(
  base: Omit<FeatureKit, "track">,
  options: FeatureOptions,
): {
  readonly dispatch: (action: string, payload: unknown) => boolean;
  readonly commands: () => PaletteCommand[];
  readonly settingsGroups: () => TuiSettingsExtraGroup[];
  readonly sync: () => void;
  readonly settled: () => Promise<void>;
  readonly dispose: () => void;
} {
  const pending = new Set<Promise<unknown>>();
  const kit: FeatureKit = {
    ...base,
    track: (promise) => {
      pending.add(promise);
      const done = () => pending.delete(promise);
      promise.then(done, done);
      return promise;
    },
  };
  const downloadsDir = options.downloadsDir ?? NodePath.join(NodeOS.homedir(), "Downloads");
  const features: Feature[] = [
    createKeysFeature(kit, options),
    createArchiveFeature(kit),
    createConversationFeature(kit),
    createThreadTitlesFeature(kit),
    createMergeBackFeature(kit),
    createRelativesFeature(kit),
    createPlansFeature(kit, { downloadsDir }),
    createExtensionStatusFeature(kit),
    createAttachmentsFeature(kit, { downloadsDir }),
    createServerFeature(kit),
    createWorkspaceFeature(kit),
    createScriptPreviewsFeature(kit),
    createRepositoryFeature(kit),
    createIssueTrackerFeature(kit),
    createTokenEconomizerFeature(kit),
    createPlannerFeature(kit),
    createReviewsFeature(kit),
    createAppearanceFeature(kit, options.colourTheme ?? memoryColourTheme()),
    createContextFeature(kit),
    createReachFeature(kit),
    createSecretCardFeature(kit),
    createEditorFeature(kit, {
      env: options.env ?? {},
      runEditor: options.runEditor ?? (() => Promise.reject(new Error("no editor runner"))),
    }),
  ];
  return {
    dispatch: (action, payload) => features.some((feature) => feature.dispatch(action, payload)),
    commands: () => features.flatMap((feature) => [...(feature.commands?.() ?? [])]),
    settingsGroups: () => features.flatMap((feature) => [...(feature.settingsGroups?.() ?? [])]),
    sync: () => {
      for (const feature of features) feature.sync?.();
    },
    settled: async () => {
      while (pending.size > 0) await Promise.allSettled(pending);
    },
    dispose: () => {
      for (const feature of features) feature.dispose?.();
    },
  };
}
