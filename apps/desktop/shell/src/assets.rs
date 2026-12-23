//! The files the shell's QML loads besides QML and JavaScript: the
//! terminal's symbol font, the provider icons, the device bodies' models, a
//! shipped layout's animation.
//! The pack names the QML by key (`file:///HalC2/Bricks/TerminalSplits.qml`),
//! where a release has no file, so a path a brick gives relative to itself
//! names none either. build.rs builds these in, and [`install`] gives each
//! the address the pack's QML resolves it to.

use ljos::ComponentSource;
use ljos::prelude::{Engine, Platform};

/// (key, bytes), the key as the pack's: the path under the QML directory.
const FILES: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/assets.rs"));

/// The file extensions an `Image` shows.
const PICTURES: [&str; 7] = ["png", "jpg", "jpeg", "gif", "bmp", "svg", "webp"];

/// Makes each built-in file what its address loads: for a `FontLoader` and
/// a model, Ljós's platform; for an `Image`, its picture store. A file of
/// the user's that replaces a brick resolves from the user's directory, so
/// these stand only for the bricks as built.
pub fn install(engine: &Engine) {
    // A pack carries no addresses, so its QML has the ones an empty source
    // gives a key; an empty one is had without decoding the pack again.
    let pack = ljos::MapSource::new();
    let platform = Platform::of(engine);
    let images = ljos_quick::ImageStore::of(engine);
    for (key, bytes) in FILES {
        let url = url(&pack, key);
        platform.register_resource(&url, *bytes);
        let picture = key
            .rsplit_once('.')
            .is_some_and(|(_, e)| PICTURES.iter().any(|p| e.eq_ignore_ascii_case(p)));
        if picture {
            images.register_resource(url, *bytes);
        }
    }
}

/// The address a file `key` has beside the pack's QML: the pack's address
/// of a component file named as it is (`.qml` or `.ljos`), with its own
/// extension.
fn url(pack: &impl ComponentSource, key: &str) -> String {
    let (stem, ext) = key.rsplit_once('.').unwrap_or((key, ""));
    beside(&pack.url(stem), ext)
}

/// `component`, a component file's address, with `ext` for its extension.
fn beside(component: &str, ext: &str) -> String {
    let base = [".qml", ".ljos"]
        .iter()
        .find_map(|e| component.strip_suffix(e))
        .unwrap_or(component);
    format!("{base}.{ext}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_bricks_files_are_built_in() {
        let keys: Vec<&str> = FILES.iter().map(|(k, _)| *k).collect();
        for key in [
            "HalC2/Bricks/fonts/SymbolsNerdFontMono-Regular.woff2",
            "HalC2/Bricks/icons/antigravity.png",
            "HalC2/Bricks/models/phone.glb",
            "dashboard/cat-playing.json",
        ] {
            assert!(keys.contains(&key), "{key} is not among {keys:?}");
        }
        // Nor what only lies beside them.
        assert!(!keys.contains(&"dashboard/theme.json"));
    }

    #[test]
    fn a_file_has_the_address_its_brick_resolves_it_to() {
        let font = "HalC2/Bricks/fonts/SymbolsNerdFontMono-Regular.woff2";
        let installed = url(&ljos::MapSource::new(), font);
        assert_eq!(
            installed,
            "file:///HalC2/Bricks/fonts/SymbolsNerdFontMono-Regular.woff2"
        );
        // What install stands the pack's addresses with is what they are.
        assert_eq!(url(&crate::pack(), font), installed);
        assert_eq!(
            crate::pack().url("HalC2/Bricks/TerminalSplits"),
            ljos::MapSource::new().url("HalC2/Bricks/TerminalSplits")
        );
    }

    #[test]
    fn a_file_beside_a_ljos_brick_keeps_its_own_extension() {
        for component in [
            "file:///HalC2/Bricks/icons/antigravity.qml",
            "file:///HalC2/Bricks/icons/antigravity.ljos",
        ] {
            assert_eq!(
                beside(component, "png"),
                "file:///HalC2/Bricks/icons/antigravity.png"
            );
        }
    }
}
