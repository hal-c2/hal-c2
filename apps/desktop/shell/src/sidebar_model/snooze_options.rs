//! The snooze choices the user keeps: the MC's `snoozeOptions` setting
//! (`SnoozeOptions` in packages/contracts settings.ts, kept to its shape and
//! cap by apps/server-ex HalC2.Settings.SnoozeOptions), shared by every
//! client of the environment. Each is a span from now or a time on a day;
//! [`super::snooze_presets`] turns them into wake times. No key means the five
//! defaults, so a reset removes it.
//!
//! ```ignore
//! let options = snooze_options::read(settings.get("snoozeOptions"));
//! let typed = snooze_options::parse("Tomorrow at 21:00");
//! assert_eq!(snooze_options::label(&typed.unwrap()), "Tomorrow at 21:00");
//! ```

use serde_json::{Value, json};

/// How many snooze options an environment keeps. The MC refuses a longer list.
pub const MAX: usize = 8;
/// The longest span: thirty days.
pub const MAX_MINUTES: u32 = 30 * 24 * 60;

/// The days a set-time option names, as the setting writes them.
pub const DAYS: [&str; 9] = [
    "today",
    "tomorrow",
    "monday",
    "tuesday",
    "wednesday",
    "thursday",
    "friday",
    "saturday",
    "sunday",
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SnoozeOption {
    /// `minutes` from now.
    After { minutes: u32 },
    /// At `hour`:`minute` on `day` (one of [`DAYS`]): its next occurrence.
    At { day: String, hour: u32, minute: u32 },
}

/// The options an environment starts with, and what a reset brings back.
pub fn defaults() -> Vec<SnoozeOption> {
    let at = |day: &str, hour| SnoozeOption::At {
        day: day.into(),
        hour,
        minute: 0,
    };
    vec![
        SnoozeOption::After { minutes: 60 },
        SnoozeOption::After { minutes: 180 },
        at("today", 18),
        at("tomorrow", 9),
        at("monday", 9),
    ]
}

/// One option as the setting holds it; `None` when a client cannot read it.
fn decode(value: &Value) -> Option<SnoozeOption> {
    match value.get("kind")?.as_str()? {
        "after" => {
            let minutes = u32::try_from(value.get("minutes")?.as_u64()?).ok()?;
            (1..=MAX_MINUTES)
                .contains(&minutes)
                .then_some(SnoozeOption::After { minutes })
        }
        "at" => {
            let day = value.get("day")?.as_str()?;
            let time = value.get("time")?.as_str()?;
            let (hour, minute) = time.split_once(':')?;
            let two = |s: &str| s.len() == 2 && s.bytes().all(|b| b.is_ascii_digit());
            if !DAYS.contains(&day) || !two(hour) || !two(minute) {
                return None;
            }
            let (hour, minute) = (hour.parse().ok()?, minute.parse().ok()?);
            (hour < 24 && minute < 60).then(|| SnoozeOption::At {
                day: day.into(),
                hour,
                minute,
            })
        }
        _ => None,
    }
}

/// The options `value` (the setting, absent when `None`) holds, read as
/// leniently as the TypeScript clients read them (`readSnoozeOptions` in
/// packages/contracts): entries a client cannot read are dropped and at most
/// [`MAX`] are kept; no list, or one with nothing readable in it (an empty
/// one, which the MC refuses but an older MC or a hand-edited file may hold,
/// included), is the defaults.
pub fn read(value: Option<&Value>) -> Vec<SnoozeOption> {
    let Some(Value::Array(entries)) = value else {
        return defaults();
    };
    let options: Vec<SnoozeOption> = entries.iter().filter_map(decode).take(MAX).collect();
    if options.is_empty() {
        return defaults();
    }
    options
}

/// The option as the setting writes it.
pub fn to_json(option: &SnoozeOption) -> Value {
    match option {
        SnoozeOption::After { minutes } => json!({"kind": "after", "minutes": minutes}),
        SnoozeOption::At { day, hour, minute } => {
            json!({"kind": "at", "day": day, "time": format!("{hour:02}:{minute:02}")})
        }
    }
}

/// `after:<minutes>` or `at:<day>:<HH:MM>`: one option's menu id, as the
/// TypeScript clients name it.
pub fn id(option: &SnoozeOption) -> String {
    match option {
        SnoozeOption::After { minutes } => format!("after:{minutes}"),
        SnoozeOption::At { day, hour, minute } => format!("at:{day}:{hour:02}:{minute:02}"),
    }
}

fn unit_phrase(count: u32, unit: &str) -> String {
    format!("{count} {unit}{}", if count == 1 { "" } else { "s" })
}

/// How a span reads: "In 1 hour", "In 90 minutes", "In 2 days".
pub fn after_label(minutes: u32) -> String {
    if minutes.is_multiple_of(24 * 60) {
        format!("In {}", unit_phrase(minutes / (24 * 60), "day"))
    } else if minutes.is_multiple_of(60) {
        format!("In {}", unit_phrase(minutes / 60, "hour"))
    } else {
        format!("In {}", unit_phrase(minutes, "minute"))
    }
}

pub fn capitalize(word: &str) -> String {
    let mut chars = word.chars();
    chars
        .next()
        .map(|first| first.to_uppercase().chain(chars).collect())
        .unwrap_or_default()
}

/// How an option reads in settings: "In 2 hours", "Monday at 18:00".
pub fn label(option: &SnoozeOption) -> String {
    match option {
        SnoozeOption::After { minutes } => after_label(*minutes),
        SnoozeOption::At { day, hour, minute } => {
            format!("{} at {hour:02}:{minute:02}", capitalize(day))
        }
    }
}

/// Reads an option as the user types it, the way [`label`] writes it: "In 2
/// hours", "45m", "Tomorrow at 21:00", "monday 18:00". `None` when it is not
/// one, or past the longest span (`parseSnoozeOption` in client-runtime).
pub fn parse(text: &str) -> Option<SnoozeOption> {
    let input = text.trim().to_lowercase();
    let words: Vec<&str> = input.split_whitespace().collect();
    // A span: "[in] <n><unit>" or "[in] <n> <unit>".
    let span = match words.as_slice() {
        ["in", rest @ ..] => rest.concat(),
        rest => rest.concat(),
    };
    let digits = span.bytes().take_while(u8::is_ascii_digit).count();
    if digits > 0 && digits < span.len() && span[digits..].bytes().all(|b| b.is_ascii_lowercase()) {
        let unit = match &span[digits..] {
            "m" | "min" | "mins" | "minute" | "minutes" => 1,
            "h" | "hour" | "hours" => 60,
            "d" | "day" | "days" => 24 * 60,
            _ => return None,
        };
        let minutes = span[..digits].parse::<u32>().ok()?.checked_mul(unit)?;
        return (1..=MAX_MINUTES)
            .contains(&minutes)
            .then_some(SnoozeOption::After { minutes });
    }
    // A time on a day: "<day> [at] H:MM".
    let (day, time) = match words.as_slice() {
        [day, "at", time] | [day, time] => (*day, *time),
        _ => return None,
    };
    let (hour, minute) = time.split_once(':')?;
    let numeric = |s: &str, max_len| {
        !s.is_empty() && s.len() <= max_len && s.bytes().all(|b| b.is_ascii_digit())
    };
    if !DAYS.contains(&day) || !numeric(hour, 2) || minute.len() != 2 || !numeric(minute, 2) {
        return None;
    }
    let (hour, minute): (u32, u32) = (hour.parse().ok()?, minute.parse().ok()?);
    (hour < 24 && minute < 60).then(|| SnoozeOption::At {
        day: day.into(),
        hour,
        minute,
    })
}
