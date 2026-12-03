//! The snapshot plugin's settings as the capture controller reads them: the
//! MC's listing of the plugin (`PluginEntry`), with what this device has
//! saved but not yet seen listed laid over it, and the one-time take-over
//! of the device's old `snapShot*` rows.

use serde_json::Map;

use crate::json::Json;

/// Settings saved to the plugin whose listing has yet to show them, on one
/// MC. A save is a round trip and the page reads what it just wrote; once
/// the MC answers, the listing governs again, so a later change from
/// another client is seen and is never written back over.
#[derive(Debug, Default)]
pub struct PendingSettings {
    environment: String,
    /// The newest save; only its answer counts, as it carries every value.
    attempt: u64,
    values: Map<String, Json>,
    /// The listed settings when the newest save was confirmed: a listing
    /// that differs from them is one from after the save.
    confirmed: Option<Json>,
}

impl PendingSettings {
    /// What `key` reads on `environment` while a save of it is out.
    pub fn value(&self, environment: &str, key: &str) -> Option<&Json> {
        (self.environment == environment)
            .then(|| self.values.get(key))
            .flatten()
    }

    /// Whether nothing saved is waiting on `environment`'s listing.
    pub fn is_empty(&self) -> bool {
        self.values.is_empty()
    }

    /// Notes a save of `key` on `environment`, whose listing's settings are
    /// `listed`: the attempt to answer, and the whole settings to send.
    pub fn save(
        &mut self,
        environment: &str,
        key: &str,
        value: Json,
        listed: &Json,
    ) -> (u64, Json) {
        if self.environment != environment {
            self.values.clear();
            self.environment = environment.to_owned();
        }
        self.attempt += 1;
        self.confirmed = None;
        self.values.insert(key.to_owned(), value);
        let mut settings = listed.as_object().cloned().unwrap_or_default();
        for (key, value) in &self.values {
            settings.insert(key.clone(), value.clone());
        }
        (self.attempt, Json::Object(settings))
    }

    /// The MC answered save `attempt` on `environment`, whose listing's
    /// settings are now `listed`. A refusal hands back to the listing at
    /// once; an older attempt's answer says nothing the newest will not.
    pub fn answered(&mut self, environment: &str, attempt: u64, ok: bool, listed: Option<&Json>) {
        if self.environment != environment || attempt != self.attempt || self.values.is_empty() {
            return;
        }
        if !ok {
            self.values.clear();
            return;
        }
        self.confirmed = Some(listed.cloned().unwrap_or(Json::Null));
        self.settle(listed);
    }

    /// `environment`'s listing now says `listed` (`None`: the plugin is not
    /// listed there).
    pub fn listed(&mut self, environment: &str, listed: Option<&Json>) {
        if self.environment == environment {
            self.settle(listed);
        }
    }

    fn settle(&mut self, listed: Option<&Json>) {
        let Some(listed) = listed else {
            self.values.clear();
            return;
        };
        let shown = self
            .values
            .iter()
            .all(|(key, value)| listed.get(key) == Some(value));
        if shown || self.confirmed.as_ref().is_some_and(|at| at != listed) {
            self.values.clear();
            self.confirmed = None;
        }
    }
}

/// Whether the device's old rows go to the plugin `entry` lists, whose saved
/// settings are `saved`: only a plugin that has never been turned on on its
/// MC (nothing it asks for was ever granted) and could be now. One the user
/// turned off keeps its grants, and one whose capture switch was saved off
/// says the user chose, so neither is turned on from here.
///
/// `saved` is the plugin's settings in the MC's settings document
/// (`plugins.snapshot.settings`): what was saved, without the declared
/// defaults the listing fills in, so a saved default is told from none.
pub fn takes_over(entry: &Json, saved: &Json) -> bool {
    let status = entry.get("status").and_then(Json::as_str).unwrap_or("");
    let never_on = entry
        .get("permissions")
        .and_then(Json::as_array)
        .is_none_or(|permissions| {
            !permissions
                .iter()
                .any(|p| p.get("granted").and_then(Json::as_bool) == Some(true))
        });
    let switched_off = saved.get("enabled") == Some(&Json::Bool(false));
    matches!(status, "disabled" | "awaitingConsent") && never_on && !switched_off
}

/// The settings the take-over saves: the listed ones, with each old row's
/// value (`legacy`, by the plugin's key) for a key nothing was saved to
/// (`saved`, as [`takes_over`] reads it). A value saved on the plugin wins,
/// its default included.
pub fn taken_over(entry: &Json, saved: &Json, legacy: &[(&str, Json)]) -> Json {
    let mut settings = entry
        .get("settings")
        .and_then(Json::as_object)
        .cloned()
        .unwrap_or_default();
    for (key, value) in legacy {
        if saved.get(*key).is_none() {
            settings.insert((*key).to_owned(), value.clone());
        }
    }
    Json::Object(settings)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_confirmed_save_hands_back_to_the_listing_once_it_shows() {
        let mut pending = PendingSettings::default();
        let (attempt, sent) = pending.save(
            "a",
            "flash",
            json!(false),
            &json!({"flash": true, "sound": "x"}),
        );
        assert_eq!(sent, json!({"flash": false, "sound": "x"}));
        // Answered before the listing caught up: still read locally.
        pending.answered(
            "a",
            attempt,
            true,
            Some(&json!({"flash": true, "sound": "x"})),
        );
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        pending.listed("a", Some(&json!({"flash": false, "sound": "x"})));
        assert!(pending.is_empty());
        // Another client turns it back on: the listing is read.
        pending.listed("a", Some(&json!({"flash": true, "sound": "x"})));
        assert_eq!(pending.value("a", "flash"), None);
    }

    #[test]
    fn a_refused_save_is_dropped() {
        let mut pending = PendingSettings::default();
        let (attempt, _) = pending.save("a", "enabled", json!(true), &json!({"enabled": false}));
        pending.answered("a", attempt, false, Some(&json!({"enabled": false})));
        assert_eq!(pending.value("a", "enabled"), None);
    }

    #[test]
    fn the_take_over_fills_only_what_was_never_saved() {
        let entry = json!({
            "status": "disabled",
            "settings": {"enabled": false, "flash": true, "sound": "soft-pop", "animations": false},
            "permissions": [{"id": "globalShortcuts", "granted": false}],
        });
        // `flash: true` (its default) and `animations: false` were saved on
        // the plugin; `enabled` and `sound` are only listed defaults.
        let saved = json!({"flash": true, "animations": false});
        assert!(takes_over(&entry, &saved));
        let moved = taken_over(
            &entry,
            &saved,
            &[
                ("enabled", json!(true)),
                ("flash", json!(false)),
                ("sound", json!("camera-shutter")),
                ("animations", json!(true)),
            ],
        );
        assert_eq!(
            moved,
            json!({"enabled": true, "flash": true, "sound": "camera-shutter", "animations": false})
        );
        // Capture saved off is the user's choice, as is a plugin turned off.
        assert!(!takes_over(&entry, &json!({"enabled": false})));
        let turned_off = json!({"status": "disabled", "permissions": [{"id": "globalShortcuts", "granted": true}]});
        assert!(!takes_over(&turned_off, &Json::Null));
        assert!(!takes_over(&json!({"status": "error"}), &Json::Null));
    }
}
