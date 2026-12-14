//! The release index property of mobile-qt's tst_MaintenanceProp
//! (`newestReleaseIsTheFirstOnTheChannel`): the newest release on a channel
//! is the first the index lists on it that is a published MC release,
//! whatever else the index lists around it; a release candidate is on
//! neither channel.

use hal_c2_mobile::maintenance::{channel_of, newest_on};
use proptest::prelude::*;
use serde_json::{Value as Json, json};

fn version(minor: u32) -> String {
    format!("1.{minor}.0")
}

/// (minor, kind): 0 stable, 1 nightly, 2 draft, 3 not a release tag (the
/// retired mc-v scheme), 4 a release candidate (a prerelease).
fn releases(made: &[(u32, u8)]) -> Vec<Json> {
    made.iter()
        .map(|&(minor, kind)| {
            let mut tag = format!("v{}", version(minor));
            if kind == 1 {
                tag += &format!("-nightly.20261030.{minor}");
            }
            if kind == 3 {
                tag = format!("mc-v{}", version(minor));
            }
            if kind == 4 {
                tag += "-rc.1";
            }
            json!({"tag_name": tag, "draft": kind == 2, "prerelease": kind == 4})
        })
        .collect()
}

proptest! {
    #[test]
    fn newest_on_takes_the_first_published_mc_release_on_the_channel(
        made in prop::collection::vec((0u32..9, 0u8..5), 0..12),
        nightly: bool,
    ) {
        let expected = made.iter().find(|(_, kind)| *kind == u8::from(nightly)).map(|&(minor, _)| {
            if nightly {
                format!("{}-nightly.20261030.{minor}", version(minor))
            } else {
                version(minor)
            }
        });
        let channel = if nightly { "nightly" } else { "stable" };
        let found = newest_on(&releases(&made), channel);
        prop_assert_eq!(&found, &expected);
        if let Some(found) = found {
            prop_assert_eq!(channel_of(&found), channel);
        }
    }
}
