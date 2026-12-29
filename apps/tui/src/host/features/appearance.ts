import type { EnvironmentTheme, ServerSettings } from "@hal-c2/contracts";

import { usesNerdFont } from "../../icons.ts";
import {
  COLOUR_THEME_CHOICES,
  currentColourTheme,
  environmentThemeKey,
  setColourTheme,
  setEnvironmentTheme,
} from "../../theme.ts";
import { defaultThemeToApply, type ColourThemeStore } from "../colourThemeSetting.ts";
import { DEFAULT_PROJECT_ORDER, PROJECT_ORDERS } from "../projectFoldersSetting.ts";
import { payloadField, type Feature, type FeatureKit } from "./kit.ts";

/**
 * How the client looks: its colour theme (the terminal's own by default, the
 * client's own, or one the environment publishes) and
 * whether its icons are Nerd Fonts glyphs, how it writes times and names the effort. The host owns
 * the switch and the repaint (`theme.set`, `theme.repaint`, `icons.nerdFont.set`,
 * `timestampFormat.pick`, `effortDisplay.pick`); this offers them.
 *
 * The environment's default theme (`hal-c2 theme set`) is applied once per set,
 * when connected or on the next connection; the user's later pick then stays.
 * Only this machine's default counts, not another machine's in the cluster.
 */
export function createAppearanceFeature(kit: FeatureKit, saved: ColourThemeStore): Feature {
  let published: ReadonlyArray<EnvironmentTheme> = [];
  let settings: ServerSettings | null = null;

  const applyPublished = (theme: EnvironmentTheme) => {
    setEnvironmentTheme(theme);
    kit.dispatch("theme.repaint");
  };

  const adoptDefault = () => {
    if (!settings || currentColourTheme() === "none") return;
    const next = defaultThemeToApply({
      defaultTheme: settings.defaultTheme,
      defaultThemeSetAt: settings.defaultThemeSetAt,
      applied: saved.load().applied,
      published,
    });
    if (!next) return;
    saved.save({ pick: environmentThemeKey(next.theme.id), applied: next.generation });
    applyPublished(next.theme);
    kit.status(`Theme → ${next.theme.name} (set by this environment)`, "info");
  };

  /** The environment's themes changed: the one in use follows its file, or is let go. */
  const followPublished = (themes: ReadonlyArray<EnvironmentTheme>) => {
    const before = published;
    published = themes;
    const current = currentColourTheme();
    const was = before.find((theme) => environmentThemeKey(theme.id) === current);
    if (!was) {
      // A published theme picked before a restart is painted once it is offered.
      const { pick } = saved.load();
      const picked = themes.find((theme) => environmentThemeKey(theme.id) === pick);
      if (picked && current !== pick && current !== "none") applyPublished(picked);
      return;
    }
    const now = themes.find((theme) => theme.id === was.id);
    if (now) {
      if (JSON.stringify(now) !== JSON.stringify(was)) applyPublished(now);
      return;
    }
    setColourTheme("terminal");
    kit.dispatch("theme.repaint");
    kit.status(`${was.name} is no longer offered: back to the terminal's colours.`, "info");
  };

  /** What the user can pick; none under NO_COLOR, which the environment asked for. */
  const themes = () =>
    currentColourTheme() === "none"
      ? []
      : [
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

  const chooseTheme = (id: string) => {
    const theme = published.find((entry) => environmentThemeKey(entry.id) === id);
    if (theme) {
      saved.save({ ...saved.load(), pick: id });
      applyPublished(theme);
      kit.status(`Theme → ${theme.name}`, "success");
      return;
    }
    kit.dispatch("theme.set", { id });
    const label = COLOUR_THEME_CHOICES.find((choice) => choice.id === id)?.label ?? id;
    kit.status(`Theme → ${label}`, "success");
  };

  const pickTheme = () => {
    const options = themes();
    if (options.length === 0) {
      kit.status("NO_COLOR is set: the client draws without colour.", "info");
      return;
    }
    kit.menu({
      title: "colour theme",
      options,
      index: Math.max(
        0,
        options.findIndex((option) => option.value === currentColourTheme()),
      ),
      onChoose: chooseTheme,
    });
  };

  const setProjectOrder = (value: unknown) => {
    const order = PROJECT_ORDERS.find((entry) => entry.value === value);
    if (!order) return;
    kit.store.setProjectOrder(order.value);
    kit.status(`Project order → ${order.label}`, "success");
  };

  const stopThemes = kit.client.subscribeEnvironmentThemes(
    (themes) => {
      followPublished(themes);
      adoptDefault();
    },
    (next) => {
      settings = next;
      adoptDefault();
    },
  );

  return {
    commands: () => [
      {
        id: "timestampFormat.pick",
        title: "Change time format…",
        keywords: "timestamp clock 12-hour 24-hour",
        action: "timestampFormat.pick",
      },
      {
        id: "projectFolders.toggle",
        title: `Turn ${kit.store.getState().projectFolders ? "off" : "on"} Boring sidebar (group by project)`,
        keywords: "settings thread list folders projects",
        action: "projectFolders.toggle",
      },
      // Folders by project have an order, and no Working section to show or hide.
      ...(kit.store.getState().projectFolders
        ? [
            {
              id: "projectOrder.pick",
              title: "Change project order…",
              keywords: "settings thread list folders sort projects",
              action: "projectOrder.pick",
            },
            ...(kit.store.getState().projectOrder === DEFAULT_PROJECT_ORDER
              ? []
              : [
                  {
                    id: "projectOrder.reset",
                    title: "Restore the default project order",
                    keywords: "settings thread list folders sort reset defaults",
                    action: "projectOrder.set",
                    payload: { order: DEFAULT_PROJECT_ORDER },
                  },
                ]),
          ]
        : [
            {
              id: "workingSection.toggle",
              title: kit.store.getState().workingShelf
                ? "Hide the Working section"
                : "Show the Working section",
              keywords: "settings sidebar thread list busy threads fold",
              action: "workingSection.toggle",
            },
          ]),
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
        options: () =>
          themes().map(({ label, value }) => ({
            title: label,
            action: "theme.choose",
            payload: { id: value },
          })),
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
    dispatch: (action, payload) => {
      if (action === "theme.choose") {
        chooseTheme((payload as { id: string }).id);
        return true;
      }
      if (action === "projectOrder.pick") {
        const { projectOrder } = kit.store.getState();
        kit.menu({
          title: "project order",
          options: PROJECT_ORDERS,
          index: PROJECT_ORDERS.findIndex(({ value }) => value === projectOrder),
          onChoose: setProjectOrder,
        });
        return true;
      }
      if (action === "projectOrder.set") {
        setProjectOrder(payloadField(payload, "order"));
        return true;
      }
      if (action !== "theme.pick") return false;
      pickTheme();
      return true;
    },
    dispose: stopThemes,
  };
}
