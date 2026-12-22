//! How a role's colour resolves (desktop-qt's `ThemeStore::color`): a role
//! a palette lacks is read from the older role it renames (`ink` is `text`)
//! or derived from roles it has (`inkSecondary` between `ink` and
//! `inkTertiary`), so themes written before a role existed still draw it in
//! their own colours.

use ljos::prelude::Color;

use super::parse_css_color;
use crate::json::Json;

pub type Palette = serde_json::Map<String, Json>;

/// The other name of a role that has two: a newer one and the one themes
/// already set.
fn renamed(role: &str) -> Option<&'static str> {
    Some(match role {
        "ink" => "text",
        "text" => "ink",
        "inkTertiary" => "textMuted",
        "textMuted" => "inkTertiary",
        "destructive" => "error",
        "error" => "destructive",
        "popover" => "surfaceOverlay",
        "surfaceOverlay" => "popover",
        _ => return None,
    })
}

/// A role derived from others when a palette leaves it out: `a` mixed
/// `amount` of the way to `b`, or a copy of `a` (no `b`).
struct Derivation {
    a: &'static str,
    b: Option<&'static str>,
    amount: f64,
}

fn derivation(role: &str) -> Option<Derivation> {
    let (a, b, amount) = match role {
        "inkSecondary" => ("ink", Some("inkTertiary"), 0.5),
        "borderStrong" => ("border", Some("ink"), 0.12),
        "inset" => ("codeBackground", None, 0.0),
        "inputSurface" => ("surface", None, 0.0),
        "accentText" => ("accent", None, 0.0),
        "selectedText" => ("accentForeground", None, 0.0),
        "diffAddedSurface" => ("canvas", Some("diffAdded"), 0.14),
        "diffRemovedSurface" => ("canvas", Some("diffRemoved"), 0.14),
        _ => return None,
    };
    Some(Derivation { a, b, amount })
}

/// A role a palette names, under either of its names.
fn named(palette: &Palette, role: &str) -> Option<Color> {
    let own = |role: &str| {
        palette
            .get(role)
            .and_then(Json::as_str)
            .and_then(parse_css_color)
    };
    own(role).or_else(|| renamed(role).and_then(own))
}

fn derive(recipe: &Derivation, lookup: impl Fn(&str) -> Option<Color>) -> Option<Color> {
    let first = lookup(recipe.a)?;
    match recipe.b {
        None => Some(first),
        Some(b) => Some(mix(first, lookup(b)?, recipe.amount)),
    }
}

/// A role in one palette alone: named, or derived from what it names.
fn resolve_in(palette: &Palette, role: &str) -> Option<Color> {
    named(palette, role).or_else(|| derive(&derivation(role)?, |r| named(palette, r)))
}

/// A role's colour: the shell's theme file (`shell`) first, then the base
/// theme. A derived role the file leaves out still follows the file when it
/// sets what the role is made of: its own text, say, gives its own secondary
/// ink. `None` where neither has it.
pub fn resolve(shell: &Palette, base: &Palette, light: bool, role: &str) -> Option<Color> {
    if let Some(own) = named(shell, role) {
        return Some(own);
    }
    let destructive_fill = role == "destructiveFill";
    if destructive_fill && let Some(error) = named(shell, "error") {
        return Some(deepened_under_white(error));
    }
    if role == "selectedContentBackground" {
        return resolve_selected_content_background(shell, base, light);
    }
    if role == "unemphasizedSelectedContentBackground" {
        return resolve_unemphasized_selected_background(shell, base, light);
    }
    if let Some(recipe) = derivation(role)
        && (named(shell, recipe.a).is_some() || recipe.b.is_some_and(|b| named(shell, b).is_some()))
        && let Some(derived) = derive(&recipe, |r| resolve(shell, base, light, r))
    {
        return Some(derived);
    }
    if let Some(found) = resolve_in(base, role) {
        return Some(match legible_ratio(role) {
            Some(ratio) => legible(found, ratio, |r| resolve(shell, base, light, r)),
            None => found,
        });
    }
    if destructive_fill && let Some(error) = resolve_in(base, "error") {
        return Some(deepened_under_white(error));
    }
    // What dims the window behind a dialog, when no palette says.
    (role == "scrim").then(|| {
        if light {
            Color::from_rgba8(0x14, 0x16, 0x1a, 82)
        } else {
            Color::from_rgba8(0, 0, 0, 143)
        }
    })
}

/// The contrast a role needs with every surface it is drawn on (WCAG AA): a
/// control's outline 3:1, the hint in an empty field 4.5:1. A palette that
/// asks for less is stepped towards its ink ([`legible`]); only theme.json,
/// which the user writes for this machine, has the last word.
pub fn legible_ratio(role: &str) -> Option<f64> {
    match role {
        "input" => Some(3.0),
        "placeholder" => Some(4.5),
        _ => None,
    }
}

/// The surfaces fields and buttons sit on, or are filled with.
const CONTROL_SURFACES: [&str; 6] = [
    "canvas",
    "surface",
    "surfaceRaised",
    "popover",
    "sidebar",
    "inputSurface",
];

/// `color` mixed towards the theme's ink, no further than it takes to read at
/// `ratio` on each of the [`CONTROL_SURFACES`].
fn legible(color: Color, ratio: f64, lookup: impl Fn(&str) -> Option<Color>) -> Color {
    let (Some(ink), Some(canvas)) = (lookup("ink"), lookup("canvas")) else {
        return color;
    };
    let canvas = over(canvas, canvas);
    let surfaces = CONTROL_SURFACES.map(|role| lookup(role).map_or(canvas, |s| over(s, canvas)));
    let reads = |candidate: Color| {
        surfaces
            .iter()
            .all(|&surface| contrast_ratio(over(candidate, surface), surface) >= ratio)
    };
    (0..=50)
        .map(|step| mix(color, ink, f64::from(step) / 50.0))
        .find(|&candidate| reads(candidate))
        .unwrap_or(ink)
}

/// A see-through colour as it looks on an opaque one; `below`'s own alpha is
/// left out.
fn over(color: Color, below: Color) -> Color {
    let ([r, g, b, a], under) = (color.to_rgba_f(), below.to_rgba_f());
    let at = |top: f64, i: usize| top * a + under[i] * (1.0 - a);
    Color::from_rgba_f(at(r, 0), at(g, 1), at(b, 2), 1.0)
}

/// Emphasized sidebar / list selection fill: the theme's accent, deepened
/// when its paired `selectedText` is light and needs more contrast to clear
/// WCAG AA (4.5:1), matching AppKit's `selectedContentBackgroundColor`.
fn resolve_selected_content_background(
    shell: &Palette,
    base: &Palette,
    light: bool,
) -> Option<Color> {
    let shell_sets_accent = named(shell, "accent").is_some();
    if !shell_sets_accent && let Some(own) = named(base, "selectedContentBackground") {
        return Some(own);
    }
    let accent = resolve(shell, base, light, "accent")?;
    let foreground = resolve(shell, base, light, "selectedText")
        .unwrap_or_else(|| Color::from_rgba8(255, 255, 255, 255));
    if contrast_ratio(accent, foreground) >= 4.5 {
        return Some(accent);
    }
    if relative_luminance(foreground) > 0.5 {
        Some(deepened_for(accent, foreground))
    } else {
        Some(lightened_for(accent, foreground))
    }
}

/// Unemphasized selection fill (inactive window): neutral subtle tint over
/// the sidebar surface (10% ink in light, 12% in dark), matching AppKit's
/// `unemphasizedSelectedContentBackgroundColor`.
fn resolve_unemphasized_selected_background(
    shell: &Palette,
    base: &Palette,
    light: bool,
) -> Option<Color> {
    let shell_overrides = named(shell, "sidebar").is_some()
        || named(shell, "canvas").is_some()
        || named(shell, "ink").is_some();
    if !shell_overrides && let Some(own) = named(base, "unemphasizedSelectedContentBackground") {
        return Some(own);
    }
    let surface =
        resolve(shell, base, light, "sidebar").or_else(|| resolve(shell, base, light, "canvas"))?;
    let ink = resolve(shell, base, light, "ink")?;
    let amount = if light { 0.10 } else { 0.12 };
    Some(mix(surface, ink, amount))
}

fn mix(from: Color, to: Color, amount: f64) -> Color {
    let (f, t) = (from.to_rgba_f(), to.to_rgba_f());
    let at = |i: usize| f[i] + (t[i] - f[i]) * amount;
    Color::from_rgba_f(at(0), at(1), at(2), at(3))
}

fn relative_luminance(color: Color) -> f64 {
    let channel = |c: f64| {
        if c <= 0.04045 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    };
    let [r, g, b, _] = color.to_rgba_f();
    0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
}

/// Black or white ink, whichever has higher WCAG contrast on `fill`.
pub(super) fn contrast_ink(fill: Color) -> Color {
    let dark = Color::from_rgba8(0x11, 0x11, 0x11, 0xff);
    let light = Color::from_rgba8(0xff, 0xff, 0xff, 0xff);
    if contrast_ratio(fill, dark) >= contrast_ratio(fill, light) {
        dark
    } else {
        light
    }
}

fn contrast_ratio(a: Color, b: Color) -> f64 {
    let la = relative_luminance(a);
    let lb = relative_luminance(b);
    let (hi, lo) = if la >= lb { (la, lb) } else { (lb, la) };
    (hi + 0.05) / (lo + 0.05)
}

fn deepened_for(color: Color, foreground: Color) -> Color {
    let [r, g, b, _] = color.to_rgba_f();
    let (hue, saturation, mut lightness) = to_hsl(r, g, b);
    let mut fill = Color::from_rgba_f(r, g, b, 1.0);
    while lightness > 0.0 && contrast_ratio(fill, foreground) < 4.5 {
        lightness = (lightness - 0.01).max(0.0);
        let [nr, ng, nb] = from_hsl(hue, saturation, lightness);
        fill = Color::from_rgba_f(nr, ng, nb, 1.0);
    }
    fill
}

fn lightened_for(color: Color, foreground: Color) -> Color {
    let [r, g, b, _] = color.to_rgba_f();
    let (hue, saturation, mut lightness) = to_hsl(r, g, b);
    let mut fill = Color::from_rgba_f(r, g, b, 1.0);
    while lightness < 1.0 && contrast_ratio(fill, foreground) < 4.5 {
        lightness = (lightness + 0.01).min(1.0);
        let [nr, ng, nb] = from_hsl(hue, saturation, lightness);
        fill = Color::from_rgba_f(nr, ng, nb, 1.0);
    }
    fill
}

/// `color` deepened until white text on it reads at 4.5:1 (WCAG AA): what a
/// destructive button is filled with when no palette names destructiveFill.
pub(crate) fn deepened_under_white(color: Color) -> Color {
    deepened_for(color, Color::from_rgba8(255, 255, 255, 255))
}

/// Hue (0..1, 0 for a grey), saturation and lightness.
fn to_hsl(r: f64, g: f64, b: f64) -> (f64, f64, f64) {
    let (max, min) = (r.max(g).max(b), r.min(g).min(b));
    let lightness = (max + min) / 2.0;
    let delta = max - min;
    if delta == 0.0 {
        return (0.0, 0.0, lightness);
    }
    let saturation = delta / (1.0 - (2.0 * lightness - 1.0).abs());
    let sector = if max == r {
        ((g - b) / delta).rem_euclid(6.0)
    } else if max == g {
        (b - r) / delta + 2.0
    } else {
        (r - g) / delta + 4.0
    };
    (sector / 6.0, saturation, lightness)
}

fn from_hsl(hue: f64, saturation: f64, lightness: f64) -> [f64; 3] {
    let chroma = (1.0 - (2.0 * lightness - 1.0).abs()) * saturation;
    let sector = hue * 6.0;
    let x = chroma * (1.0 - (sector.rem_euclid(2.0) - 1.0).abs());
    let (r, g, b) = match sector as u32 {
        0 => (chroma, x, 0.0),
        1 => (x, chroma, 0.0),
        2 => (0.0, chroma, x),
        3 => (0.0, x, chroma),
        4 => (x, 0.0, chroma),
        _ => (chroma, 0.0, x),
    };
    let m = lightness - chroma / 2.0;
    [r + m, g + m, b + m]
}

#[cfg(test)]
mod tests {
    use super::{Palette, contrast_ratio, resolve};
    use crate::json::Json;
    use ljos::prelude::Color;

    fn palette(pairs: &[(&str, &str)]) -> Palette {
        pairs
            .iter()
            .map(|(k, v)| ((*k).to_owned(), Json::String((*v).to_owned())))
            .collect()
    }

    fn hex(color: Option<Color>) -> Option<[u8; 4]> {
        color.map(Color::to_rgba8)
    }

    #[test]
    fn a_renamed_role_reads_its_old_name() {
        let base = palette(&[("text", "#102030"), ("error", "#ff0000")]);
        let none = Palette::new();
        assert_eq!(
            hex(resolve(&none, &base, false, "ink")),
            Some([0x10, 0x20, 0x30, 255])
        );
        assert_eq!(
            hex(resolve(&none, &base, false, "destructive")),
            Some([255, 0, 0, 255])
        );
    }

    #[test]
    fn a_derived_role_follows_the_file_that_sets_what_it_is_made_of() {
        let base = palette(&[("ink", "#000000"), ("inkTertiary", "#000000")]);
        let shell = palette(&[("ink", "#ffffff")]);
        // Half way from the file's ink to the base's tertiary ink.
        let [r, ..] = hex(resolve(&shell, &base, false, "inkSecondary")).unwrap();
        assert!((127..=128).contains(&r), "{r}");
        // A file that sets none of it leaves the base's.
        assert_eq!(
            hex(resolve(&Palette::new(), &base, false, "inkSecondary")),
            Some([0, 0, 0, 255])
        );
    }

    #[test]
    fn a_destructive_fill_reads_white_text_at_aa() {
        let base = palette(&[("error", "#ff6b6b")]);
        let [r, g, b, a] = hex(resolve(&Palette::new(), &base, false, "destructiveFill")).unwrap();
        assert_eq!(a, 255);
        assert!(r < 0xff && g < 0x6b && b < 0x6b, "{r} {g} {b}");
    }

    #[test]
    fn selected_content_background_clears_aa_and_unemphasized_stays_neutral() {
        // Glass light: #007aff with white text is ~4.0:1, so selectedContentBackground
        // deepens slightly to clear 4.5:1 while keeping its blue hue.
        let glass_light = palette(&[
            ("sidebar", "#f0f0f2"),
            ("ink", "#1d1d1f"),
            ("accent", "#007aff"),
            ("accentForeground", "#ffffff"),
        ]);
        let none = Palette::new();
        let selected = resolve(&glass_light, &none, true, "selectedContentBackground").unwrap();
        let selected_text = resolve(&glass_light, &none, true, "selectedText").unwrap();
        assert!(
            contrast_ratio(selected, selected_text) >= 4.5,
            "contrast was {}",
            contrast_ratio(selected, selected_text)
        );
        let unemphasized = resolve(
            &glass_light,
            &none,
            true,
            "unemphasizedSelectedContentBackground",
        )
        .unwrap();
        assert_ne!(selected.to_rgba8(), unemphasized.to_rgba8());
        assert!(
            contrast_ratio(
                unemphasized,
                resolve(&glass_light, &none, true, "ink").unwrap()
            ) >= 4.5
        );

        // An accent that already clears 4.5:1 keeps its exact value.
        let standard_light = palette(&[
            ("sidebar", "#efefec"),
            ("ink", "#16181c"),
            ("accent", "#1d4ed8"),
            ("accentForeground", "#ffffff"),
        ]);
        assert_eq!(
            hex(resolve(
                &standard_light,
                &none,
                true,
                "selectedContentBackground"
            )),
            Some([0x1d, 0x4e, 0xd8, 255])
        );

        // Explicit theme override wins over derivation.
        let explicit = palette(&[
            ("selectedContentBackground", "#112233"),
            ("unemphasizedSelectedContentBackground", "#445566"),
        ]);
        assert_eq!(
            hex(resolve(
                &explicit,
                &standard_light,
                false,
                "selectedContentBackground"
            )),
            Some([0x11, 0x22, 0x33, 255])
        );
        assert_eq!(
            hex(resolve(
                &explicit,
                &standard_light,
                false,
                "unemphasizedSelectedContentBackground"
            )),
            Some([0x44, 0x55, 0x66, 255])
        );
    }

    #[test]
    fn every_built_in_theme_outlines_controls_and_shows_hints_legibly() {
        let themes: crate::json::Json =
            serde_json::from_str(include_str!("../../../../../packages/qml/themes.json")).unwrap();
        let mut palettes = vec![
            ("standard light", true, &themes["standard"]["light"]),
            ("standard dark", false, &themes["standard"]["dark"]),
        ];
        for theme in themes["builtIn"].as_array().unwrap() {
            let id = theme["id"].as_str().unwrap();
            palettes.push((id, theme["appearance"] != "dark", &theme["colors"]));
            if let Some(dark) = theme["variants"].get("dark") {
                palettes.push((id, false, dark));
            }
        }
        assert!(palettes.len() > 2);
        let none = Palette::new();
        for (id, light, colors) in palettes {
            let base = colors.as_object().unwrap();
            for role in ["input", "placeholder"] {
                let drawn = resolve(&none, base, light, role).unwrap();
                let ratio = super::legible_ratio(role).unwrap();
                for surface in super::CONTROL_SURFACES {
                    let below = resolve(&none, base, light, surface).unwrap();
                    let got = contrast_ratio(super::over(drawn, below), below);
                    assert!(got >= ratio, "{id}: {role} on {surface} is {got:.2}:1");
                }
            }
        }
    }

    #[test]
    fn a_legible_role_keeps_what_reads_and_what_theme_json_says() {
        let base = palette(&[
            ("canvas", "#ffffff"),
            ("ink", "#000000"),
            ("input", "#767676"),
            ("placeholder", "#bbbbbb"),
        ]);
        let none = Palette::new();
        // It reads already, so it is drawn as authored.
        assert_eq!(
            hex(resolve(&none, &base, true, "input")),
            Some([0x76, 0x76, 0x76, 255])
        );
        assert_ne!(
            hex(resolve(&none, &base, true, "placeholder")),
            Some([0xbb, 0xbb, 0xbb, 255])
        );
        let file = palette(&[("placeholder", "#bbbbbb")]);
        assert_eq!(
            hex(resolve(&file, &base, true, "placeholder")),
            Some([0xbb, 0xbb, 0xbb, 255])
        );
        // On a canvas of the file's own, the base's outline is solved for it.
        let dark = palette(&[("canvas", "#101010"), ("ink", "#f0f0f0")]);
        let grey = palette(&[
            ("canvas", "#ffffff"),
            ("ink", "#000000"),
            ("input", "#303030"),
        ]);
        let drawn = resolve(&dark, &grey, false, "input").unwrap();
        let canvas = resolve(&dark, &grey, false, "canvas").unwrap();
        assert!(contrast_ratio(drawn, canvas) >= 3.0);
    }

    #[test]
    fn the_scrim_has_a_default_per_appearance() {
        let none = Palette::new();
        assert_eq!(
            hex(resolve(&none, &none, true, "scrim")),
            Some([0x14, 0x16, 0x1a, 82])
        );
        assert_eq!(
            hex(resolve(&none, &none, false, "scrim")),
            Some([0, 0, 0, 143])
        );
        assert_eq!(resolve(&none, &none, false, "nothing"), None);
    }
}
