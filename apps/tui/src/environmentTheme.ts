// An environment's published theme as the terminal client paints it.
//
// A theme file names a canvas and an accent (seeds), a palette (`colors`, in
// the desktop's role names), or both: the seeds grow a whole palette and
// `colors` is laid over it. The growing is the desktop's
// (`apps/desktop/shell/src/controllers/theme/color.rs`, `derive`), ported to
// the byte so a theme looks the same in the terminal as in the app; only the
// roles the TUI paints with are kept.
import type { EnvironmentTheme } from "@hal-c2/contracts";

import builtIns from "../../../packages/qml/themes.json" with { type: "json" };
import type { Palette } from "./theme.ts";

/** A colour as the desktop (QColor) keeps one: three 16-bit channels. */
type Rgb = readonly [number, number, number];

const clamp = (value: number, low: number, high: number) => Math.min(high, Math.max(low, value));

function parseRgb(hex: string): Rgb | null {
  const digits = /^#([0-9a-f]{6}|[0-9a-f]{8})$/i.exec(hex)?.[1];
  if (!digits) return null;
  const byte = (at: number) => Number.parseInt(digits.slice(at, at + 2), 16) * 257;
  return [byte(0), byte(2), byte(4)];
}

/** `QColor::fromRgbF`, for channels in 0..=1. */
const fromF = (r: number, g: number, b: number): Rgb =>
  [r, g, b].map((v) => Math.floor(clamp(v, 0, 1) * 65535 + 0.5)) as unknown as Rgb;

const channels = (color: Rgb) => color.map((c) => c / 65535) as unknown as Rgb;

/** A 16-bit channel as the byte Qt reads back (`qt_div_257`). */
const qtByte = (x: number) => (x - (x >> 8) + 0x80) >> 8;

const nameOf = (color: Rgb) =>
  `#${color.map((c) => qtByte(c).toString(16).padStart(2, "0")).join("")}`;

/** `L C H [/ A]` to sRGB, clipped to the gamut (the CSS Color 4 matrices). */
function oklchToHex(body: string): string | null {
  const parts = body.split(/[\s,/]+/).filter(Boolean);
  if (parts.length < 3 || parts.length > 4) return null;
  const number = (text: string, percent: number) => {
    if (text === "none") return 0;
    const digits = text.replace(/%$|deg$/, "");
    const value = digits === "" ? Number.NaN : Number(digits);
    if (!Number.isFinite(value)) return null;
    return text.endsWith("%") ? value * percent : value;
  };
  const l = number(parts[0]!, 0.01);
  const c = number(parts[1]!, 0.004);
  const hue = number(parts[2]!, 1);
  const alpha = parts[3] === undefined ? 1 : number(parts[3], 0.01);
  if (l === null || c === null || hue === null || alpha === null) return null;
  const h = (hue * Math.PI) / 180;
  const [a, b] = [c * Math.cos(h), c * Math.sin(h)];
  const l_ = (l + 0.3963377774 * a + 0.2158037573 * b) ** 3;
  const m_ = (l - 0.1055613458 * a - 0.0638541728 * b) ** 3;
  const s_ = (l - 0.0894841775 * a - 1.291485548 * b) ** 3;
  const gamma = (value: number) => {
    const linear = clamp(value, 0, 1);
    return linear <= 0.0031308 ? 12.92 * linear : 1.055 * linear ** (1 / 2.4) - 0.055;
  };
  const byte = (channel: number) =>
    clamp(Math.round(channel * 255), 0, 255)
      .toString(16)
      .padStart(2, "0");
  const rgb = [
    4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_,
    -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_,
    -0.0041960863 * l_ - 0.7034186147 * m_ + 1.707614701 * s_,
  ];
  return `#${rgb.map((v) => byte(gamma(v))).join("")}${alpha < 1 ? byte(clamp(alpha, 0, 1)) : ""}`;
}

/** `#rgb`, `#rrggbb` (with or without alpha) or `oklch(...)` as `#rrggbb[aa]`; null otherwise. */
export function canonicalColor(css: string): string | null {
  const value = css.trim().toLowerCase();
  const hex = /^#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})$/.exec(value)?.[1];
  if (hex) return hex.length > 4 ? value : `#${[...hex].map((d) => d + d).join("")}`;
  const oklch = /^oklch\((.*)\)$/.exec(value)?.[1];
  return oklch === undefined ? null : oklchToHex(oklch);
}

const linear = (c: number) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);

function luminance(color: Rgb): number {
  const [r, g, b] = channels(color).map(linear) as unknown as Rgb;
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

function contrast(a: Rgb, b: Rgb): number {
  const [la, lb] = [luminance(a), luminance(b)];
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
}

interface Oklch {
  l: number;
  c: number;
  h: number;
}

function toOklch(color: Rgb): Oklch {
  const [r, g, b] = channels(color).map(linear) as unknown as Rgb;
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  const a = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s;
  const bb = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s;
  let hue = (Math.atan2(bb, a) * 180) / Math.PI;
  if (hue < 0) hue += 360;
  return { l: 0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s, c: Math.hypot(a, bb), h: hue };
}

const fromOklch = ({ l, c, h }: Oklch): Rgb =>
  parseRgb(oklchToHex(`${l.toFixed(5)} ${c.toFixed(5)} ${h.toFixed(3)}`) ?? "") ?? [0, 0, 0];

/** `base` moved lighter or darker until it reads against `against`. */
function solve(base: Oklch, against: Rgb, ratio: number, lighter: boolean): Rgb {
  const tone = { ...base };
  let color = fromOklch(tone);
  for (let step = 0; step < 60 && contrast(color, against) < ratio; step++) {
    tone.l = clamp(tone.l + (lighter ? 0.015 : -0.015), 0, 1);
    color = fromOklch(tone);
  }
  return color;
}

/** Where white and black text read equally well: a canvas darker than this is a dark one. */
const DARK_BELOW = 0.179;

/**
 * `color` (bytes) made lighter on a dark background or darker on a light one until it reads
 * on it; null when it already does.
 */
export function readableOn(
  color: readonly [number, number, number],
  background: readonly [number, number, number],
): readonly [number, number, number] | null {
  const [text, behind] = [color, background].map((c) => c.map((v) => v * 257) as unknown as Rgb);
  if (contrast(text!, behind!) >= 4.5) return null;
  const solved = solve(toOklch(text!), behind!, 4.5, luminance(behind!) < DARK_BELOW);
  return solved.map(qtByte) as unknown as Rgb;
}

type Appearance = "light" | "dark";

const palettesOf = (pair: Record<Appearance, Record<string, string>>) => (appearance: Appearance) =>
  Object.fromEntries(
    Object.entries(pair[appearance]).flatMap(([role, css]) => {
      const colour = canonicalColor(css);
      return colour === null ? [] : [[role, colour]];
    }),
  );
const defaultsOf = palettesOf(builtIns.defaults as Record<Appearance, Record<string, string>>);
const fixedOf = palettesOf(builtIns.fixed as Record<Appearance, Record<string, string>>);

/**
 * The desktop's palette grown from a canvas and an accent (`derive_palette`),
 * in its role names, for the roles the TUI paints with; null when either is
 * not a colour. Surfaces step away from the canvas, text is solved for
 * contrast against it, and the status colours are the canvas appearance's
 * defaults.
 */
export function derivePalette(canvasCss: string, accentCss: string): Record<string, string> | null {
  const canvasHex = canonicalColor(canvasCss);
  const accentHex = canonicalColor(accentCss);
  const canvas = canvasHex === null ? null : parseRgb(canvasHex);
  const accent = accentHex === null ? null : parseRgb(accentHex);
  if (canvas === null || accent === null) return null;
  // Follows the canvas picked, not an appearance.
  const dark = luminance(canvas) < DARK_BELOW;
  const base = toOklch(canvas);
  const tone = toOklch(accent);
  const hue = tone.c < 0.02 ? base.h : tone.h;
  const tint = clamp(tone.c * 0.22, 0.008, 0.045);
  const pick = (darkValue: number, lightValue: number) => (dark ? darkValue : lightValue);
  const surface = (delta: number, chroma: number) =>
    fromOklch({ l: clamp(base.l + (dark ? delta : -delta), 0.05, 0.98), c: chroma, h: hue });
  const text = solve(
    { l: dark ? 0.95 : 0.2, c: Math.min(tone.c * 0.25, 0.035), h: hue },
    canvas,
    7,
    dark,
  );
  const [t, c] = [channels(text), channels(canvas)];
  let textMuted = fromF(
    t[0] * 0.65 + c[0] * 0.35,
    t[1] * 0.65 + c[1] * 0.35,
    t[2] * 0.65 + c[2] * 0.35,
  );
  if (contrast(textMuted, canvas) < 4.5) textMuted = text;
  // The companion action turns off the accent's hue.
  const action = fromOklch({
    l: clamp(tone.l + pick(0.06, -0.02), 0.35, 0.85),
    c: Math.max(tone.c * 0.9, 0.06),
    h: (hue + 50) % 360,
  });
  const appearance = dark ? "dark" : "light";
  return {
    ...defaultsOf(appearance),
    canvas: nameOf(canvas),
    text: nameOf(text),
    textMuted: nameOf(textMuted),
    border: nameOf(surface(pick(0.16, 0.12), Math.min(tone.c * 0.35, 0.07))),
    accent: nameOf(accent),
    sidebarRowSelected: nameOf(surface(0.14, tint)),
    messageAction: nameOf(action),
    success: fixedOf(appearance).success!,
  };
}

/**
 * Each TUI palette role and the desktop role it is painted as. Code has no
 * desktop role: its colours come from the status and accent roles, as the
 * terminal palette takes them from its ANSI slots.
 */
const TUI_ROLES = {
  text: "text",
  bg: "canvas",
  dim: "textMuted",
  faint: "border",
  accent: "accent",
  error: "errorForeground",
  success: "success",
  warning: "warning",
  selectedBg: "sidebarRowSelected",
  keyword: "messageAction",
  string: "success",
  number: "warning",
  function: "accent",
  type: "accent",
} as const satisfies Record<keyof Palette, string>;

/**
 * The TUI's palette for a published theme, as `#rrggbb` per role: grown from
 * its seeds (else the defaults of its appearance), with its own `colors` laid
 * over them.
 */
export function environmentThemePalette(
  theme: Pick<EnvironmentTheme, "appearance" | "canvas" | "accent" | "colors">,
): Record<keyof Palette, string> {
  const grown =
    theme.canvas !== undefined && theme.accent !== undefined
      ? derivePalette(theme.canvas, theme.accent)
      : null;
  const roles: Record<string, string> = grown ?? {
    ...defaultsOf(theme.appearance),
    success: fixedOf(theme.appearance).success!,
  };
  for (const [role, css] of Object.entries(theme.colors ?? {})) {
    const colour = canonicalColor(css);
    if (colour !== null) roles[role] = colour;
  }
  // The terminal paints opaque cells: alpha is dropped.
  return Object.fromEntries(
    Object.entries(TUI_ROLES).map(([tui, role]) => [tui, roles[role]!.slice(0, 7)]),
  ) as Record<keyof Palette, string>;
}
