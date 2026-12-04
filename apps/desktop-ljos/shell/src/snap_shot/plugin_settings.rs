//! The snapshot plugin's settings as the capture controller reads them: the
//! MC's listing of the plugin (`PluginEntry`), with what this device has
//! saved but not yet heard answered laid over it, and the one-time take-over
//! of the device's old `snapShot*` rows.

use serde_json::Map;

use crate::json::Json;

/// Settings saved to the plugin that the MC's listing does not show yet, on
/// one MC. A save is a round trip and the page reads what it just wrote
/// until the listing shows it.
///
/// The MC answers a save and lists the change from different processes, so
/// either can come first. A save the MC took shows what its answer says the
/// MC holds until a listing shows that too: the listing the save set off
/// shows exactly that, and that one listing may have come before the answer,
/// so what the listings showed while the save was out is kept. From that
/// listing on the listing governs: a later change from another client is
/// listed after it, so it is seen and never written back over. A refused
/// save changed nothing, and its keys read the listing at once.
///
/// One save is out at a time, carrying only the keys changed since the last
/// one (the MC merges a save over what it holds): the MC handles requests
/// concurrently, so two saves out at once could land in either order. The
/// next waits for the listing of the one out too, so none of this device's
/// older listings can follow it. That holds across MCs: a save on another MC
/// waits for the one out.
#[derive(Debug, Default)]
pub struct PendingSettings {
    environment: String,
    /// What the page reads in place of the listing.
    values: Map<String, Json>,
    /// What changed since the save that is out was sent: the next save.
    queued: Map<String, Json>,
    sending: Option<Sending>,
    attempt: u64,
}

/// The save out, from when it is sent until a listing shows it.
#[derive(Debug)]
struct Sending {
    environment: String,
    attempt: u64,
    sent: Map<String, Json>,
    /// What the MC holds of the keys sent, once it answered taking them.
    taken: Option<Map<String, Json>>,
    /// What each listing heard before the answer showed of the keys sent.
    heard: Vec<Map<String, Json>>,
    /// The MC dropped the plugin while the save was out.
    dropped: bool,
}

impl Sending {
    fn shown(&self, listed: &Map<String, Json>, taken: &Map<String, Json>) -> bool {
        taken
            .iter()
            .all(|(key, value)| listed.get(key) == Some(value))
    }

    fn of(&self, settings: &Json) -> Map<String, Json> {
        self.sent
            .keys()
            .map(|key| {
                let value = settings.get(key).cloned().unwrap_or(Json::Null);
                (key.clone(), value)
            })
            .collect()
    }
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
    /// What `key` reads on `environment` until the listing shows it.
    pub fn value(&self, environment: &str, key: &str) -> Option<&Json> {
        (self.environment == environment)
            .then(|| self.values.get(key))
            .flatten()
    }

    /// Whether nothing saved is waiting on the MC.
    pub fn is_empty(&self) -> bool {
        self.values.is_empty() && self.queued.is_empty() && self.sending.is_none()
    }

    /// Notes a save of `key` on `environment`, to go with the next save
    /// ([`next`](Self::next)).
    pub fn save(&mut self, environment: &str, key: &str, value: Json) {
        self.on(environment);
        self.values.insert(key.to_owned(), value.clone());
        self.queued.insert(key.to_owned(), value);
    }

    /// Queues the take-over of the device's old rows (`settings`, by the
    /// plugin's key) on `environment`, leaving out a key saved since that
    /// the listing does not show yet, as a later save of a key it carries
    /// replaces it: what the user chose wins. The save that carries it, or
    /// `None` when it carries nothing.
    pub fn take_over(&mut self, environment: &str, settings: &Json) -> Option<u64> {
        self.on(environment);
        let mut took = false;
        for (key, value) in settings.as_object().into_iter().flatten() {
            if !self.values.contains_key(key) {
                self.values.insert(key.clone(), value.clone());
                self.queued.insert(key.clone(), value.clone());
                took = true;
            }
        }
        took.then_some(self.attempt + 1)
    }

    /// The save that carries what was last saved of `key` on
    /// `environment`, while it is unanswered.
    pub fn carrier(&self, environment: &str, key: &str) -> Option<u64> {
        if self.environment != environment {
            return None;
        }
        if self.queued.contains_key(key) {
            return Some(self.attempt + 1);
        }
        self.sending
            .as_ref()
            .filter(|s| s.environment == environment && s.taken.is_none())
            .filter(|s| s.sent.contains_key(key))
            .map(|s| s.attempt)
    }

    /// Whether save `attempt` on `environment` is still to be answered:
    /// out, or queued to go next.
    pub fn waiting(&self, environment: &str, attempt: u64) -> bool {
        let queued = self.environment == environment
            && !self.queued.is_empty()
            && attempt == self.attempt + 1;
        queued
            || self.sending.as_ref().is_some_and(|s| {
                (s.environment.as_str(), s.attempt) == (environment, attempt) && s.taken.is_none()
            })
    }

    /// The MC answered save `attempt` on `environment`: `taken` holds the
    /// plugin's settings as the MC holds them after taking it, `None` when
    /// it refused it.
    pub fn answered(&mut self, environment: &str, attempt: u64, taken: Option<&Json>) {
        let Some(mut sending) = self.sending.take_if(|s| {
            (s.environment.as_str(), s.attempt) == (environment, attempt) && s.taken.is_none()
        }) else {
            return;
        };
        let shows = !sending.dropped && self.environment == environment;
        let Some(taken) = taken.filter(|_| shows) else {
            if self.environment == environment {
                self.settle(&sending.sent);
            }
            return;
        };
        let taken: Map<String, Json> = sending
            .sent
            .iter()
            .map(|(key, value)| (key.clone(), taken.get(key).unwrap_or(value).clone()))
            .collect();
        if sending
            .heard
            .iter()
            .any(|heard| sending.shown(heard, &taken))
        {
            self.settle(&taken);
            return;
        }
        for (key, value) in &taken {
            if !self.queued.contains_key(key) {
                self.values.insert(key.clone(), value.clone());
            }
        }
        sending.heard.clear();
        sending.taken = Some(taken);
        self.sending = Some(sending);
    }

    /// `environment` listed the plugin with `settings`; told of every
    /// listing, in the order the MC sent them. Whether it settled the save
    /// out, so what reads the settings may have changed and the next save
    /// may go.
    pub fn listed(&mut self, environment: &str, settings: &Json) -> bool {
        let Some(sending) = self
            .sending
            .as_mut()
            .filter(|s| s.environment == environment)
        else {
            return false;
        };
        let listed = sending.of(settings);
        match &sending.taken {
            None => {
                if sending.heard.last() != Some(&listed) {
                    sending.heard.push(listed);
                }
                false
            }
            Some(taken) if sending.shown(&listed, taken) => {
                let keys = taken.clone();
                self.sending = None;
                self.settle(&keys);
                true
            }
            Some(_) => false,
        }
    }

    /// `environment` no longer lists the plugin: nothing saved there shows,
    /// and nothing queued is sent.
    pub fn unlisted(&mut self, environment: &str) {
        if self.environment == environment {
            self.values.clear();
            self.queued.clear();
        }
        if let Some(sending) = self.sending.as_mut()
            && sending.environment == environment
        {
            if sending.taken.is_some() {
                self.sending = None;
            } else {
                sending.dropped = true;
            }
        }
    }

    /// The save to send now: what is queued, once the save out is answered
    /// and listed.
    pub fn next(&mut self) -> Option<Save> {
        if self.sending.is_some() || self.queued.is_empty() {
            return None;
        }
        self.attempt += 1;
        let sent = std::mem::take(&mut self.queued);
        self.sending = Some(Sending {
            environment: self.environment.clone(),
            attempt: self.attempt,
            sent: sent.clone(),
            taken: None,
            heard: Vec::new(),
            dropped: false,
        });
        Some(Save {
            environment: self.environment.clone(),
            attempt: self.attempt,
            settings: Json::Object(sent),
        })
    }

    /// Saves on another MC start afresh there. The save out, unanswered,
    /// still holds the next back; answered, nothing waits on its listing.
    fn on(&mut self, environment: &str) {
        if self.environment == environment {
            return;
        }
        self.environment = environment.to_owned();
        self.values.clear();
        self.queued.clear();
        self.sending.take_if(|s| s.taken.is_some());
    }

    /// The keys of a save the listing governs again, unless saved since.
    fn settle(&mut self, keys: &Map<String, Json>) {
        for key in keys.keys() {
            if !self.queued.contains_key(key) {
                self.values.remove(key);
            }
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
    fn a_save_reads_back_until_the_listing_shows_it() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let save = pending.next().unwrap();
        // Only the changed key goes: the MC keeps the rest as it holds them.
        assert_eq!(save.settings, json!({"flash": false}));
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        // Answered first: what the MC holds shows until a listing does.
        pending.answered(
            "a",
            save.attempt,
            Some(&json!({"flash": false, "sound": "x"})),
        );
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        pending.listed("a", &json!({"flash": true}));
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        pending.listed("a", &json!({"flash": false}));
        assert_eq!(pending.value("a", "flash"), None);
        assert!(pending.is_empty());
    }

    #[test]
    fn a_listing_heard_before_the_answer_settles_the_save() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let save = pending.next().unwrap();
        pending.listed("a", &json!({"flash": false}));
        // Another client's change, listed after this save's.
        pending.listed("a", &json!({"flash": true}));
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        pending.answered("a", save.attempt, Some(&json!({"flash": false})));
        assert_eq!(pending.value("a", "flash"), None);
        assert!(pending.is_empty());
    }

    #[test]
    fn a_refused_save_reads_the_listing_at_once() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let save = pending.next().unwrap();
        pending.answered("a", save.attempt, None);
        assert!(pending.is_empty());
    }

    #[test]
    fn one_save_is_out_at_a_time_and_the_next_carries_the_latest() {
        let mut pending = PendingSettings::default();
        pending.save("a", "animations", json!(false));
        let first = pending.next().unwrap();
        pending.save("a", "animations", json!(true));
        pending.save("a", "flash", json!(false));
        assert_eq!(pending.next(), None);
        assert_eq!(pending.value("a", "animations"), Some(&json!(true)));
        assert_eq!(pending.carrier("a", "animations"), Some(first.attempt + 1));
        // An answer that is not the one out settles nothing.
        pending.answered("a", first.attempt + 1, Some(&json!({})));
        assert_eq!(pending.next(), None);
        pending.answered("a", first.attempt, Some(&json!({"animations": false})));
        // The next waits for the listing of the one answered.
        assert_eq!(pending.next(), None);
        assert_eq!(pending.value("a", "animations"), Some(&json!(true)));
        pending.listed("a", &json!({"animations": false, "flash": true}));
        let next = pending.next().unwrap();
        assert_eq!(next.settings, json!({"animations": true, "flash": false}));
        assert_eq!(pending.value("a", "animations"), Some(&json!(true)));
        pending.answered("a", next.attempt, None);
        assert!(pending.is_empty());
    }

    #[test]
    fn another_mc_starts_afresh_once_the_save_out_is_answered() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let first = pending.next().unwrap();
        pending.save("b", "flash", json!(true));
        assert_eq!(pending.next(), None);
        assert_eq!(pending.value("a", "flash"), None);
        assert_eq!(pending.value("b", "flash"), Some(&json!(true)));
        pending.answered("a", first.attempt, Some(&json!({"flash": false})));
        let other = pending.next().unwrap();
        assert_eq!(other.settings, json!({"flash": true}));
        assert_eq!(pending.value("b", "flash"), Some(&json!(true)));
        pending.answered("b", other.attempt, Some(&json!({"flash": true})));
        pending.listed("b", &json!({"flash": true}));
        assert!(pending.is_empty());
    }

    #[test]
    fn the_take_over_gives_way_to_what_the_user_saves() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let carrier = pending.take_over("a", &json!({"enabled": true, "flash": true}));
        let save = pending.next().unwrap();
        assert_eq!(carrier, Some(save.attempt));
        assert_eq!(save.settings, json!({"enabled": true, "flash": false}));
        // Capture switched off while the take-over is out goes after it.
        pending.save("a", "enabled", json!(false));
        assert!(pending.waiting("a", save.attempt));
        pending.answered(
            "a",
            save.attempt,
            Some(&json!({"enabled": true, "flash": false})),
        );
        assert!(!pending.waiting("a", save.attempt));
        assert_eq!(pending.value("a", "enabled"), Some(&json!(false)));
        pending.listed("a", &json!({"enabled": true, "flash": false}));
        assert_eq!(pending.next().unwrap().settings, json!({"enabled": false}));
        // Nothing left to take: the carrier is none.
        assert_eq!(pending.take_over("a", &json!({"enabled": true})), None);
    }

    #[test]
    fn a_dropped_plugin_shows_nothing_its_save_left() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let save = pending.next().unwrap();
        pending.unlisted("a");
        assert_eq!(pending.value("a", "flash"), None);
        // Its answer is still awaited: nothing else goes before it.
        assert!(pending.waiting("a", save.attempt));
        pending.save("a", "sound", json!("x"));
        assert_eq!(pending.next(), None);
        pending.unlisted("a");
        pending.answered("a", save.attempt, Some(&json!({"flash": false})));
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
