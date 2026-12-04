//! The snapshot plugin's settings as the capture controller reads them: the
//! MC's listing of the plugin (`PluginEntry`), with what this device has
//! saved but not yet heard answered laid over it, and the one-time take-over
//! of the device's old `snapShot*` rows.

use serde_json::Map;

use crate::json::Json;

/// Settings saved to the plugin whose save has yet to be answered, on one
/// MC. A save is a round trip and the page reads what it just wrote until
/// the MC answers; the MC lists a change before it answers the save that
/// made it, so from the answer on the listing governs, and a later change
/// from another client is seen and never written back over.
///
/// One save is out at a time, carrying only the keys changed since the last
/// one (the MC merges a save over what it holds): the MC handles requests
/// concurrently, so two saves out at once could land in either order. That
/// holds across MCs too: a save on another MC waits for the one out.
#[derive(Debug, Default)]
pub struct PendingSettings {
    environment: String,
    /// Every value saved and not yet answered: what the page reads.
    values: Map<String, Json>,
    /// What changed since the save that is out was sent: the next save.
    queued: Map<String, Json>,
    /// The save that is out: its MC, attempt and the keys it carries.
    sending: Option<(String, u64, Vec<String>)>,
    attempt: u64,
}

/// A save to send to `environment` (`plugins.saveSettings` with
/// `settings`), answered as `attempt`.
#[derive(Debug, Clone, PartialEq)]
pub struct Save {
    pub environment: String,
    pub attempt: u64,
    pub settings: Json,
}

impl PendingSettings {
    /// What `key` reads on `environment` while a save of it is out.
    pub fn value(&self, environment: &str, key: &str) -> Option<&Json> {
        (self.environment == environment)
            .then(|| self.values.get(key))
            .flatten()
    }

    /// Whether nothing saved is waiting on an answer.
    pub fn is_empty(&self) -> bool {
        self.values.is_empty()
    }

    /// Notes a save of `key` on `environment`: the save to send now, unless
    /// one is out, when it goes with the next.
    pub fn save(&mut self, environment: &str, key: &str, value: Json) -> Option<Save> {
        if self.environment != environment {
            self.environment = environment.to_owned();
            self.values.clear();
            self.queued.clear();
        }
        self.values.insert(key.to_owned(), value.clone());
        self.queued.insert(key.to_owned(), value);
        self.next()
    }

    /// The MC answered save `attempt` on `environment`, taking it or not:
    /// its keys read the listing again, unless changed since. The save to
    /// send next (on the MC saved to now), if anything changed meanwhile.
    pub fn answered(&mut self, environment: &str, attempt: u64) -> Option<Save> {
        if self
            .sending
            .as_ref()
            .is_none_or(|(on, at, _)| (on.as_str(), *at) != (environment, attempt))
        {
            return None;
        }
        let (_, _, keys) = self.sending.take()?;
        if self.environment == environment {
            for key in keys {
                if !self.queued.contains_key(&key) {
                    self.values.remove(&key);
                }
            }
        }
        self.next()
    }

    /// `environment` no longer lists the plugin: nothing saved there shows,
    /// and nothing queued is sent.
    pub fn unlisted(&mut self, environment: &str) {
        if self.environment == environment {
            self.values.clear();
            self.queued.clear();
        }
    }

    fn next(&mut self) -> Option<Save> {
        if self.sending.is_some() || self.queued.is_empty() {
            return None;
        }
        self.attempt += 1;
        let settings = std::mem::take(&mut self.queued);
        self.sending = Some((
            self.environment.clone(),
            self.attempt,
            settings.keys().cloned().collect(),
        ));
        Some(Save {
            environment: self.environment.clone(),
            attempt: self.attempt,
            settings: Json::Object(settings),
        })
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

/// The settings the take-over saves: each old row's value (`legacy`, by the
/// plugin's key) for a key nothing was saved to (`saved`, as [`takes_over`]
/// reads it), and nothing else. The MC merges a save over what it holds, so
/// a value saved on the plugin, its default included, stays as saved, and
/// a listing older than the document cannot write over it.
pub fn taken_over(saved: &Json, legacy: &[(&str, Json)]) -> Json {
    let mut settings = Map::new();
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
    fn a_save_reads_back_until_answered_then_the_listing_governs() {
        let mut pending = PendingSettings::default();
        let save = pending.save("a", "flash", json!(false)).unwrap();
        // Only the changed key goes: the MC keeps the rest as it holds them.
        assert_eq!(save.settings, json!({"flash": false}));
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        assert_eq!(pending.answered("a", save.attempt), None);
        assert_eq!(pending.value("a", "flash"), None);
    }

    #[test]
    fn one_save_is_out_at_a_time_and_the_next_carries_the_latest() {
        let mut pending = PendingSettings::default();
        let first = pending.save("a", "animations", json!(false)).unwrap();
        assert_eq!(pending.save("a", "animations", json!(true)), None);
        assert_eq!(pending.save("a", "flash", json!(false)), None);
        assert_eq!(pending.value("a", "animations"), Some(&json!(true)));
        // An answer that is not the one out settles nothing.
        assert_eq!(pending.answered("a", first.attempt + 1), None);
        let next = pending.answered("a", first.attempt).unwrap();
        assert_eq!(next.settings, json!({"animations": true, "flash": false}));
        assert_eq!(pending.value("a", "animations"), Some(&json!(true)));
        assert_eq!(pending.answered("a", next.attempt), None);
        assert!(pending.is_empty());
    }

    #[test]
    fn another_mc_starts_afresh_once_the_save_out_is_answered() {
        let mut pending = PendingSettings::default();
        let first = pending.save("a", "flash", json!(false)).unwrap();
        assert_eq!(pending.save("b", "flash", json!(true)), None);
        assert_eq!(pending.value("a", "flash"), None);
        assert_eq!(pending.value("b", "flash"), Some(&json!(true)));
        let other = pending.answered("a", first.attempt).unwrap();
        assert_eq!(other.settings, json!({"flash": true}));
        assert_eq!(pending.value("b", "flash"), Some(&json!(true)));
        pending.answered("b", other.attempt);
        assert!(pending.is_empty());
    }

    #[test]
    fn the_take_over_moves_only_what_was_never_saved() {
        let entry = json!({
            "status": "disabled",
            "settings": {"enabled": false, "flash": false, "sound": "soft-pop", "animations": false},
            "permissions": [{"id": "globalShortcuts", "granted": false}],
        });
        // `flash: true` (its default) and `animations: false` were saved on
        // the plugin, and the listing has yet to show the flash: what the
        // document holds is not sent, so the listing's `false` cannot win.
        let saved = json!({"flash": true, "animations": false});
        assert!(takes_over(&entry, &saved));
        let moved = taken_over(
            &saved,
            &[
                ("enabled", json!(true)),
                ("flash", json!(false)),
                ("sound", json!("camera-shutter")),
                ("animations", json!(true)),
            ],
        );
        assert_eq!(moved, json!({"enabled": true, "sound": "camera-shutter"}));
        // Capture saved off is the user's choice, as is a plugin turned off.
        assert!(!takes_over(&entry, &json!({"enabled": false})));
        let turned_off = json!({"status": "disabled", "permissions": [{"id": "globalShortcuts", "granted": true}]});
        assert!(!takes_over(&turned_off, &Json::Null));
        assert!(!takes_over(&json!({"status": "error"}), &Json::Null));
    }
}
