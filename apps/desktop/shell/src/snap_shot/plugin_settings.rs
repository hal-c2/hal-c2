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
/// either can come first. Every save the MC takes moves the plugin's
/// `settingsRevision` on, and the answer and every listing carry it: the
/// listing at the answer's revision or later shows the save, and an older
/// one, however its values read, does not. A save the MC took shows what
/// its answer says the MC holds until such a listing; from it on the
/// listing governs, so a later change from another client is seen and
/// never written back over. A refused save changed nothing, and its keys
/// read the listing at once.
///
/// One save is out at a time, carrying only the keys changed since the last
/// one (the MC merges a save over what it holds): the MC handles requests
/// concurrently, so two saves out at once could land in either order. The
/// next waits for the listing of the one out too, so none of this device's
/// older listings can follow it. That holds across MCs: a save on another MC
/// waits for the one out. The take-over of the device's old rows goes as a
/// save of its own (`fillMissing`), which the MC takes only for keys it
/// holds nothing for, so a save another client made since cannot be
/// written over.
#[derive(Debug, Default)]
pub struct PendingSettings {
    environment: String,
    /// What the page reads in place of the listing.
    values: Map<String, Json>,
    /// What the take-over fills in: a save of its own.
    filling: Map<String, Json>,
    /// What changed since the save that is out was sent: the next save.
    queued: Map<String, Json>,
    /// Whether [`filling`](Self::filling) goes before
    /// [`queued`](Self::queued): whichever was started first, so the save
    /// named as carrying a key stays the one that does.
    fill_first: bool,
    sending: Option<Sending>,
    attempt: u64,
}

/// The save out, from when it is sent until a listing shows it.
#[derive(Debug)]
struct Sending {
    environment: String,
    attempt: u64,
    sent: Map<String, Json>,
    /// The plugin's settings revision once the MC answered taking the save.
    taken: Option<u64>,
    /// The latest revision a listing showed before the answer.
    heard: Option<u64>,
    /// The MC dropped the plugin while the save was out.
    dropped: bool,
}

/// A save to send to `environment` (`plugins.saveSettings` with
/// `settings`, filling only missing keys when `fill`), answered as
/// `attempt`.
#[derive(Debug, Clone, PartialEq)]
pub struct Save {
    pub environment: String,
    pub attempt: u64,
    pub settings: Json,
    pub fill: bool,
}

/// What the MC holds after taking a save: the plugin's settings and their
/// revision, as its answer (`PluginEntry`) gives them.
pub fn taken(entry: &Json) -> (&Json, u64) {
    (
        entry.get("settings").unwrap_or(&Json::Null),
        revision(entry),
    )
}

/// The settings revision a listing (`PluginEntry`) shows; 0 from an MC that
/// does not count them.
pub fn revision(entry: &Json) -> u64 {
    entry
        .get("settingsRevision")
        .and_then(Json::as_u64)
        .unwrap_or(0)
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
        self.values.is_empty()
            && self.filling.is_empty()
            && self.queued.is_empty()
            && self.sending.is_none()
    }

    /// Notes a save of `key` on `environment`, to go with the next save
    /// ([`next_save`](Self::next_save)).
    ///
    /// A key the take-over is filling stays in its fill: the MC fills only
    /// what it holds nothing for, so whichever lands first, what the user
    /// saved wins.
    pub fn save(&mut self, environment: &str, key: &str, value: Json) {
        self.on(environment);
        if self.queued.is_empty() {
            self.fill_first = !self.filling.is_empty();
        }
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
        let started = self.filling.is_empty();
        let mut took = false;
        for (key, value) in settings.as_object().into_iter().flatten() {
            if !self.values.contains_key(key) {
                self.values.insert(key.clone(), value.clone());
                self.filling.insert(key.clone(), value.clone());
                took = true;
            }
        }
        if !took {
            return None;
        }
        if started {
            self.fill_first = self.queued.is_empty();
        }
        Some(self.attempt + 1 + u64::from(!self.fill_first && !self.queued.is_empty()))
    }

    /// The save that carries what was last saved of `key` on
    /// `environment`, while it is unanswered.
    pub fn carrier(&self, environment: &str, key: &str) -> Option<u64> {
        if self.environment != environment {
            return None;
        }
        if self.queued.contains_key(key) {
            return Some(self.attempt + 1 + u64::from(self.fill_first && !self.filling.is_empty()));
        }
        if self.filling.contains_key(key) {
            return Some(self.attempt + 1 + u64::from(!self.fill_first && !self.queued.is_empty()));
        }
        self.sending
            .as_ref()
            .filter(|s| s.environment == environment && s.taken.is_none())
            .filter(|s| s.sent.contains_key(key))
            .map(|s| s.attempt)
    }

    /// Whether save `attempt` on `environment` is still to be answered:
    /// out, or queued to go.
    pub fn waiting(&self, environment: &str, attempt: u64) -> bool {
        let queued = u64::from(!self.filling.is_empty()) + u64::from(!self.queued.is_empty());
        (self.environment == environment
            && attempt > self.attempt
            && attempt <= self.attempt + queued)
            || self.sending.as_ref().is_some_and(|s| {
                (s.environment.as_str(), s.attempt) == (environment, attempt) && s.taken.is_none()
            })
    }

    /// The MC answered save `attempt` on `environment`: `taken` holds the
    /// plugin's settings as the MC holds them after taking it and their
    /// revision ([`taken`]), `None` when it refused it.
    pub fn answered(&mut self, environment: &str, attempt: u64, taken: Option<(&Json, u64)>) {
        let Some(mut sending) = self.sending.take_if(|s| {
            (s.environment.as_str(), s.attempt) == (environment, attempt) && s.taken.is_none()
        }) else {
            return;
        };
        let shows = !sending.dropped && self.environment == environment;
        let refused = taken.is_none();
        let Some((settings, revision)) = taken.filter(|_| shows) else {
            if self.environment == environment {
                self.settle(&sending.sent, refused);
            }
            return;
        };
        if sending.heard.is_some_and(|heard| heard >= revision) {
            self.settle(&sending.sent, false);
            return;
        }
        for (key, value) in &sending.sent {
            if !self.queued.contains_key(key) {
                let held = settings.get(key).unwrap_or(value);
                self.values.insert(key.clone(), held.clone());
            }
        }
        sending.taken = Some(revision);
        self.sending = Some(sending);
    }

    /// `environment` listed the plugin at settings revision `revision`;
    /// told of every listing, in the order the MC sent them. Whether it
    /// settled the save out, so what reads the settings may have changed
    /// and the next save may go.
    pub fn listed(&mut self, environment: &str, revision: u64) -> bool {
        let Some(sending) = self
            .sending
            .as_mut()
            .filter(|s| s.environment == environment)
        else {
            return false;
        };
        match sending.taken {
            None => {
                sending.heard = sending.heard.max(Some(revision));
                false
            }
            Some(taken) if revision >= taken => {
                let sent = std::mem::take(&mut sending.sent);
                self.sending = None;
                self.settle(&sent, false);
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
            self.filling.clear();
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

    /// The save to send now, once the save out is answered and listed: the
    /// take-over's fill and what is queued, whichever was started first.
    pub fn next_save(&mut self) -> Option<Save> {
        if self.sending.is_some() {
            return None;
        }
        let fill = !self.filling.is_empty() && (self.fill_first || self.queued.is_empty());
        let sent = if fill {
            std::mem::take(&mut self.filling)
        } else if !self.queued.is_empty() {
            std::mem::take(&mut self.queued)
        } else {
            return None;
        };
        self.attempt += 1;
        self.sending = Some(Sending {
            environment: self.environment.clone(),
            attempt: self.attempt,
            sent: sent.clone(),
            taken: None,
            heard: None,
            dropped: false,
        });
        Some(Save {
            environment: self.environment.clone(),
            attempt: self.attempt,
            settings: Json::Object(sent),
            fill,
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
        self.filling.clear();
        self.queued.clear();
        self.sending.take_if(|s| s.taken.is_some());
    }

    /// The keys of a save the listing governs again, unless saved since: a
    /// key queued reads as queued; one the take-over's fill carries reads
    /// the fill's value once the save is `refused`, as nothing the MC took
    /// stands in front of it. A taken save's key goes to the listing even
    /// while the fill carries it: the MC holds the key, so the fill will
    /// not write it.
    fn settle(&mut self, keys: &Map<String, Json>, refused: bool) {
        for key in keys.keys() {
            if self.queued.contains_key(key) {
                continue;
            }
            match self.filling.get(key) {
                Some(value) if refused => {
                    self.values.insert(key.clone(), value.clone());
                }
                _ => {
                    self.values.remove(key);
                }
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
/// reads it), and nothing else. A value saved on the plugin, its default
/// included, stays as saved; one saved after `saved` was read the MC keeps
/// too, as the take-over fills only what it holds nothing for.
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
        let save = pending.next_save().unwrap();
        // Only the changed key goes: the MC keeps the rest as it holds them.
        assert_eq!(save.settings, json!({"flash": false}));
        assert!(!save.fill);
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        // Answered first: what the MC holds shows until a listing does.
        let held = json!({"flash": false, "sound": "x"});
        pending.answered("a", save.attempt, Some((&held, 4)));
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        assert!(!pending.listed("a", 3));
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        assert!(pending.listed("a", 4));
        assert_eq!(pending.value("a", "flash"), None);
        assert!(pending.is_empty());
    }

    #[test]
    fn a_listing_heard_before_the_answer_settles_the_save() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let save = pending.next_save().unwrap();
        pending.listed("a", 1);
        // Another client's change, listed after this save's.
        pending.listed("a", 2);
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        pending.answered("a", save.attempt, Some((&json!({"flash": false}), 1)));
        assert_eq!(pending.value("a", "flash"), None);
        assert!(pending.is_empty());
    }

    #[test]
    fn an_older_listing_heard_before_the_answer_does_not_settle_the_save() {
        // A listing from before the save, showing what the save sets, then
        // an older one: neither is the save's own, so the answer keeps what
        // the MC holds until that listing comes.
        let mut pending = PendingSettings::default();
        pending.save("a", "enabled", json!(true));
        let save = pending.next_save().unwrap();
        pending.listed("a", 6);
        pending.listed("a", 5);
        pending.answered("a", save.attempt, Some((&json!({"enabled": true}), 7)));
        assert_eq!(pending.value("a", "enabled"), Some(&json!(true)));
        assert!(!pending.listed("a", 6));
        assert_eq!(pending.value("a", "enabled"), Some(&json!(true)));
        assert!(pending.listed("a", 7));
        assert!(pending.is_empty());
    }

    #[test]
    fn a_refused_save_reads_the_listing_at_once() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let save = pending.next_save().unwrap();
        pending.answered("a", save.attempt, None);
        assert!(pending.is_empty());
    }

    #[test]
    fn one_save_is_out_at_a_time_and_the_next_carries_the_latest() {
        let mut pending = PendingSettings::default();
        pending.save("a", "animations", json!(false));
        let first = pending.next_save().unwrap();
        pending.save("a", "animations", json!(true));
        pending.save("a", "flash", json!(false));
        assert_eq!(pending.next_save(), None);
        assert_eq!(pending.value("a", "animations"), Some(&json!(true)));
        assert_eq!(pending.carrier("a", "animations"), Some(first.attempt + 1));
        // An answer that is not the one out settles nothing.
        pending.answered("a", first.attempt + 1, Some((&json!({}), 9)));
        assert_eq!(pending.next_save(), None);
        pending.answered("a", first.attempt, Some((&json!({"animations": false}), 1)));
        // The next waits for the listing of the one answered.
        assert_eq!(pending.next_save(), None);
        assert_eq!(pending.value("a", "animations"), Some(&json!(true)));
        pending.listed("a", 1);
        let next = pending.next_save().unwrap();
        assert_eq!(next.settings, json!({"animations": true, "flash": false}));
        assert_eq!(pending.value("a", "animations"), Some(&json!(true)));
        pending.answered("a", next.attempt, None);
        assert!(pending.is_empty());
    }

    #[test]
    fn another_mc_starts_afresh_once_the_save_out_is_answered() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let first = pending.next_save().unwrap();
        pending.save("b", "flash", json!(true));
        assert_eq!(pending.next_save(), None);
        assert_eq!(pending.value("a", "flash"), None);
        assert_eq!(pending.value("b", "flash"), Some(&json!(true)));
        pending.answered("a", first.attempt, Some((&json!({"flash": false}), 1)));
        let other = pending.next_save().unwrap();
        assert_eq!(other.settings, json!({"flash": true}));
        assert_eq!(pending.value("b", "flash"), Some(&json!(true)));
        pending.answered("b", other.attempt, Some((&json!({"flash": true}), 3)));
        pending.listed("b", 3);
        assert!(pending.is_empty());
    }

    #[test]
    fn the_take_over_fills_first_and_gives_way_to_what_the_user_saves() {
        let mut pending = PendingSettings::default();
        let carrier = pending.take_over("a", &json!({"enabled": true, "flash": true}));
        pending.save("a", "flash", json!(false));
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        // The take-over fills what the MC holds nothing for, on its own.
        let fill = pending.next_save().unwrap();
        assert_eq!(carrier, Some(fill.attempt));
        assert!(fill.fill);
        assert_eq!(fill.settings, json!({"enabled": true, "flash": true}));
        assert_eq!(pending.carrier("a", "flash"), Some(fill.attempt + 1));
        // Capture switched off while the take-over is out goes after it.
        pending.save("a", "enabled", json!(false));
        assert!(pending.waiting("a", fill.attempt));
        assert!(pending.waiting("a", fill.attempt + 1));
        // Another client saved the switch on the MC first: the fill kept it.
        pending.answered("a", fill.attempt, Some((&json!({"enabled": true}), 2)));
        assert!(!pending.waiting("a", fill.attempt));
        assert_eq!(pending.value("a", "enabled"), Some(&json!(false)));
        pending.listed("a", 2);
        let save = pending.next_save().unwrap();
        assert!(!save.fill);
        assert_eq!(save.settings, json!({"enabled": false, "flash": false}));
        // Nothing left to take: the carrier is none.
        assert_eq!(pending.take_over("a", &json!({"enabled": true})), None);
    }

    #[test]
    fn the_fill_and_the_saves_go_in_the_order_they_were_started() {
        let mut pending = PendingSettings::default();
        pending.save("a", "sound", json!("x"));
        let first = pending.next_save().unwrap();
        // A fill started after a save goes after it.
        pending.save("a", "animations", json!(false));
        assert_eq!(
            pending.take_over("a", &json!({"flash": false})),
            Some(first.attempt + 2)
        );
        // A key saved over the fill goes in the save, after the fill.
        pending.save("a", "flash", json!(true));
        assert_eq!(pending.carrier("a", "flash"), Some(first.attempt + 1));
        assert_eq!(pending.value("a", "flash"), Some(&json!(true)));
        pending.answered("a", first.attempt, None);
        let save = pending.next_save().unwrap();
        assert!(!save.fill);
        assert_eq!(save.settings, json!({"animations": false, "flash": true}));
        pending.answered("a", save.attempt, None);
        let fill = pending.next_save().unwrap();
        assert!(fill.fill);
        assert_eq!(fill.settings, json!({"flash": false}));
        // A save started after the fill goes after it, and a key saved
        // over the fill goes in that save.
        pending.answered("a", fill.attempt, None);
        pending.take_over("a", &json!({"flash": false}));
        pending.save("a", "flash", json!(true));
        assert_eq!(pending.carrier("a", "flash"), Some(fill.attempt + 2));
        assert!(pending.next_save().unwrap().fill);
    }

    #[test]
    fn a_refused_save_gives_way_to_the_fill_that_carries_its_key() {
        let mut pending = PendingSettings::default();
        pending.save("a", "sound", json!("x"));
        let first = pending.next_save().unwrap();
        // A save queued behind the one out, then a fill, then the user's
        // flash added to the save that goes first.
        pending.save("a", "animations", json!(false));
        pending.take_over("a", &json!({"flash": true}));
        pending.save("a", "flash", json!(false));
        pending.answered("a", first.attempt, None);
        let save = pending.next_save().unwrap();
        assert_eq!(save.settings, json!({"animations": false, "flash": false}));
        // The MC refuses it: flash reads what the fill still carries, and
        // a key nothing carries reads the listing.
        pending.answered("a", save.attempt, None);
        assert_eq!(pending.value("a", "flash"), Some(&json!(true)));
        assert_eq!(pending.value("a", "animations"), None);
        let fill = pending.next_save().unwrap();
        assert!(fill.fill);
        pending.answered("a", fill.attempt, None);
        assert!(pending.is_empty());
    }

    #[test]
    fn a_taken_save_gives_its_key_to_the_listing_while_the_fill_carries_it() {
        let mut pending = PendingSettings::default();
        pending.save("a", "sound", json!("x"));
        let first = pending.next_save().unwrap();
        // A save queued before the take-over starts goes first, with the
        // user's flash added to it.
        pending.save("a", "animations", json!(false));
        pending.take_over("a", &json!({"flash": true}));
        pending.save("a", "flash", json!(false));
        pending.answered("a", first.attempt, None);
        let save = pending.next_save().unwrap();
        assert!(!save.fill);
        // The MC takes it at revision 1: flash reads what the MC holds,
        // then the listing, which shows another device's flash at 2.
        let held = json!({"animations": false, "flash": false});
        pending.answered("a", save.attempt, Some((&held, 1)));
        assert_eq!(pending.value("a", "flash"), Some(&json!(false)));
        assert!(pending.listed("a", 1));
        assert_eq!(pending.value("a", "flash"), None);
        let fill = pending.next_save().unwrap();
        assert!(fill.fill);
        pending.listed("a", 2);
        assert_eq!(pending.value("a", "flash"), None);
    }

    #[test]
    fn a_dropped_plugin_shows_nothing_its_save_left() {
        let mut pending = PendingSettings::default();
        pending.save("a", "flash", json!(false));
        let save = pending.next_save().unwrap();
        pending.unlisted("a");
        assert_eq!(pending.value("a", "flash"), None);
        // Its answer is still awaited: nothing else goes before it.
        assert!(pending.waiting("a", save.attempt));
        pending.save("a", "sound", json!("x"));
        pending.take_over("a", &json!({"flash": true}));
        assert_eq!(pending.next_save(), None);
        pending.unlisted("a");
        pending.answered("a", save.attempt, Some((&json!({"flash": false}), 1)));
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
