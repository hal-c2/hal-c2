import type { EnvironmentTheme } from "@hal-c2/contracts";

import { usesNerdFont } from "../../icons.ts";
import {
  COLOUR_THEME_CHOICES,
  currentColourTheme,
  environmentThemeKey,
  setColourTheme,
  setEnvironmentTheme,
} from "../../theme.ts";
import type { Feature, FeatureKit } from "./kit.ts";

/**
 * How the client looks: its colour theme (the terminal's own by default, the
 * client's own, or one the environment publishes) and
 * whether its icons are Nerd Fonts glyphs, how it writes times and names the effort. The host owns
 * the switch and the repaint (`theme.set`, `theme.repaint`, `icons.nerdFont.set`,
 * `timestampFormat.pick`, `effortDisplay.pick`); this offers them.
 */
export function createAppearanceFeature(kit: FeatureKit): Feature {
  let published: ReadonlyArray<EnvironmentTheme> = [];

  const applyPublished = (theme: EnvironmentTheme) => {
    setEnvironmentTheme(theme);
    kit.dispatch("theme.repaint");
  };

  /** The environment's themes changed: the one in use follows its file, or is let go. */
  const followPublished = (themes: ReadonlyArray<EnvironmentTheme>) => {
    const before = published;
    published = themes;
    const current = currentColourTheme();
    const was = before.find((theme) => environmentThemeKey(theme.id) === current);
    if (!was) return;
    const now = themes.find((theme) => theme.id === was.id);
    if (now) {
      if (JSON.stringify(now) !== JSON.stringify(was)) applyPublished(now);
      return;
    }
    setColourTheme("terminal");
    kit.dispatch("theme.repaint");
    kit.status(`${was.name} is no longer offered: back to the terminal's colours.`, "info");
  };

  const pickTheme = () => {
    // NO_COLOR is not a theme to leave: the environment asked for it.
    if (currentColourTheme() === "none") {
      kit.status("NO_COLOR is set: the client draws without colour.", "info");
      return;
    }
    const options = [
      ...COLOUR_THEME_CHOICES.map((choice) => ({
        label: choice.label,
        description:
          choice.id === "terminal"
            ? "Borrow the terminal's own colours."
            : "The client's own colours, whatever the terminal's palette.",
        value: choice.id as string,
      })),
      ...published.map((theme) => ({
        label: theme.name,
        description: "A theme this environment publishes.",
        value: environmentThemeKey(theme.id),
      })),
    ];
    kit.menu({
      title: "colour theme",
      options,
      index: Math.max(
        0,
        options.findIndex((option) => option.value === currentColourTheme()),
      ),
      onChoose: (id) => {
        const theme = published.find((entry) => environmentThemeKey(entry.id) === id);
        if (theme) {
          applyPublished(theme);
          kit.status(`Theme → ${theme.name}`, "success");
          return;
        }
        kit.dispatch("theme.set", { id });
        const label = COLOUR_THEME_CHOICES.find((choice) => choice.id === id)?.label ?? id;
        kit.status(`Theme → ${label}`, "success");
      },
    });
  };

  const stopThemes = kit.client.subscribeEnvironmentThemes(followPublished);

  return {
    commands: () => [
      {
        id: "timestampFormat.pick",
        title: "Change time format…",
        keywords: "timestamp clock 12-hour 24-hour",
        action: "timestampFormat.pick",
      },
      {
        id: "workingSection.toggle",
        title: kit.store.getState().workingShelf
          ? "Hide the Working section"
          : "Show the Working section",
        keywords: "settings sidebar thread list busy threads fold",
        action: "workingSection.toggle",
      },
      {
        id: "effortDisplay.pick",
        title: "Change effort display…",
        keywords: "reasoning bars word level",
        action: "effortDisplay.pick",
      },
      {
        id: "theme.pick",
        title: "Change theme",
        keywords: "colour appearance colors palette dark",
        action: "theme.pick",
      },
      usesNerdFont()
        ? {
            id: "icons.plain",
            title: "Use plain icons",
            keywords: "nerd font glyphs",
            action: "icons.nerdFont.set",
            payload: { on: false },
          }
        : {
            id: "icons.nerd",
            title: "Use nerd font icons",
            keywords: "glyphs icons font",
            action: "icons.nerdFont.set",
            payload: { on: true },
          },
    ],
    dispatch: (action) => {
      if (action !== "theme.pick") return false;
      pickTheme();
      return true;
    },
    dispose: stopThemes,
  };
}
