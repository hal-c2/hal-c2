//! The settings pages that follow the window's route (port of mobile-qt's
//! tst_SettingsRoutesProp): the user moves between settings pages, and the
//! desktop quits and starts again in the same home. The window's page is the
//! one section that shows itself open, also right after a restart, when the
//! route was restored before the controllers activated.

use hal_c2_shell::Launch;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::navigation::{ORIGIN, project, shell, state};

/// A page, and the section its controller publishes `open` on (none for a
/// page these controllers do not follow).
const PAGES: [(&str, &str); 6] = [
    ("/settings/general", ""),
    ("/settings/integrations", "deviceSettings"),
    ("/settings/projects", "projectSettings"),
    ("/settings/source-control", "sourceControlSettings"),
    ("/settings/scheduled-tasks", "scheduledTasks"),
    ("/settings/archived", ""),
];

fn start(dir: &std::path::Path) -> Hub {
    let hub = Hub::with(Launch {
        mc_origin: Some(ORIGIN.into()),
        state_dir: Some(dir.to_owned()),
        ..Launch::default()
    });
    hub.mc.set_ready(&hub.engine, true);
    shell(&hub, &[("a", "env-1")], vec![project("a", "p1")]);
    hub
}

/// Every section is open exactly when the window is on its page.
fn agrees(hub: &Hub, page: usize) -> Result<(), TestCaseError> {
    hub.advance(0);
    for (i, (_, key)) in PAGES.iter().enumerate() {
        if !key.is_empty() {
            prop_assert_eq!(
                hub.published(key)["open"].as_bool().unwrap_or(false),
                i == page,
                "{} on {}",
                key,
                PAGES[page].0
            );
        }
    }
    Ok(())
}

#[derive(Clone, Debug)]
enum Step {
    GoTo(usize),
    Restart,
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(24))]

    /// The open section is the window's page, also after a restart.
    #[test]
    fn the_open_section_is_the_windows_page(steps in proptest::collection::vec(
        prop_oneof![
            2 => (0..PAGES.len()).prop_map(Step::GoTo),
            1 => Just(Step::Restart),
        ],
        1..16,
    )) {
        let dir = state();
        let mut hub = Some(start(dir.path()));
        // A home with no route kept starts at home: no section is open.
        let mut page = None;
        for step in &steps {
            match step {
                Step::GoTo(to) => {
                    hub.as_ref().unwrap().dispatch("settings.navigate", json!({"to": PAGES[*to].0}));
                    page = Some(*to);
                }
                Step::Restart => {
                    drop(hub.take());
                    hub = Some(start(dir.path()));
                }
            }
            let hub = hub.as_ref().unwrap();
            match page {
                Some(page) => agrees(hub, page)?,
                None => {
                    hub.advance(0);
                    for (_, key) in PAGES.iter().filter(|(_, k)| !k.is_empty()) {
                        prop_assert!(!hub.published(key)["open"].as_bool().unwrap_or(false));
                    }
                }
            }
        }
    }
}
