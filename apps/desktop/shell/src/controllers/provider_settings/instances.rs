//! The Providers section's instances: adding one with the wizard, and
//! editing, resetting and deleting one where the MC reads it, its
//! `providerInstances` entry ([`crate::provider::instances`]).
//!
//! Actions (each on the shown environment): `providerSettings.wizardOpen`,
//! `.wizardClose`, `.wizardDriver {driver}`, `.wizardLabel {label}`,
//! `.wizardAccent {color}`, `.wizardInstanceId {instanceId}`, `.wizardField
//! {key, value}`, `.wizardStep {step, label?, instanceId?}` (moving on past
//! Identity needs a valid id; going back always works), `.wizardSubmit
//! {label?, instanceId?}`; `.rename {instanceId, name}`, `.accent
//! {instanceId, color}`, `.field {instanceId, key, value | secret}`, `.secret
//! {instanceId, name, value}` (a driver's own variable, such as Cursor's API
//! key; empty removes it), `.addVariable {instanceId}`, `.variable
//! {instanceId, index, name | value | sensitive | secret}`, `.removeVariable
//! {instanceId, index}`, `.delete {instanceId}` (an added instance), `.reset
//! {instanceId}` (a built-in's own slot); `.addModel {instanceId, slug}`,
//! `.editModel {instanceId, slug}` (opens its draft; empty closes it),
//! `.modelDraft {instanceId, name | options | copyFrom (a built-in model's
//! slug)}`, `.saveModel {instanceId, slug}` (the draft) and `.removeModel
//! {instanceId, slug}`: custom models ([`crate::provider::custom_models`]).
//!
//! Each listed provider also carries: editable (its settings arrived),
//! custom (added, so deletable), resettable, label (its own name, "" for
//! none), placeholder, accentColor, fields [{key, label, description,
//! placeholder, control: text | password | select | switch, options [{value,
//! label}], value (a switch's is `true` or `false`), stored (a secret one the
//! environment holds and does not send), error (why what was typed, its
//! `value`, is not saved), secret}], secrets [{name, label, description, placeholder, stored}],
//! variables [{id (the row's own, whatever its name), name, value, sensitive,
//! redacted, invalid, placeholder, notice (why the row is not saved yet),
//! secret}],
//! pending (added but not yet reported by the environment), takesModels,
//! customModels [{slug, name, options}], modelPresets and copyFrom [{slug,
//! name, options}] (options to start from), modelDraft (null | {slug, name,
//! options}, the model being edited) and modelError.
//!
//! A `secret` is where a sensitive value comes from instead of being held:
//! null, or a `SecretReference` {provider (a `secretProviders` id),
//! reference}. Setting one (null to hold a value again) is the secret source
//! picker; a variable that has one is always sensitive.
//!
//! `wizard`: {step, steps, drivers [{id, label, badge}], registryBadge,
//! driver, driverLabel, accountNote ("" unless one is signed in), label, accentColor, instanceId, instanceIdError ("" until
//! moving on was tried), fields, saving, registry (see [`super::registry`])}.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::{Map, json};

use super::{
    NULL, ProviderSettings, REGISTRY, Saved, Wizard, array_at, at, empty, has, input_bool,
    input_int, input_string, object_at, str_at, toast,
};
use crate::json::Json;
use crate::mc::McError;
use crate::provider::drivers::{self, Field};
use crate::provider::{custom_models, instances};

const STORED_SECRET: &str = "Stored secret, enter a new value to replace";
const STEPS: [&str; 3] = ["Provider", "Identity", "Config"];
/// An agent chosen from the registry is set up by it; it signs in from its
/// card.
const REGISTRY_STEPS: [&str; 2] = ["Provider", "Identity"];

fn steps(driver: &str, manual: bool) -> &'static [&'static str] {
    if driver == REGISTRY && !manual {
        &REGISTRY_STEPS
    } else {
        &STEPS
    }
}

/// A config value as text. A number keeps its JSON digits, so an integer
/// past 2^53 edits (and saves back through `field_value`) unrounded.
fn config_text(value: &Json) -> String {
    match value {
        Json::String(s) => s.clone(),
        Json::Number(n) => n.to_string(),
        Json::Bool(b) => b.to_string(),
        _ => String::new(),
    }
}

/// One setting of a driver's form, owned because it usually comes from the
/// driver's plugin manifest on the MC, not from the static table.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct FormField {
    key: String,
    label: String,
    description: String,
    placeholder: String,
    control: String,
    options: Vec<(String, String)>,
    keep_empty: bool,
    // The manifest declares a boolean: it edits as text (`true`/`false`)
    // and saves as a JSON boolean, the only kind the MC takes for it.
    boolean: bool,
    // The manifest declares a number: it edits as text and saves as a
    // JSON number, the only kind the MC takes for it.
    number: bool,
    // The pattern the manifest declares for the text, as the MC checks it.
    pattern: Option<String>,
    // What the driver does when the setting is not stored.
    default: Option<Json>,
}

impl From<&Field> for FormField {
    fn from(field: &Field) -> Self {
        FormField {
            key: field.key.to_owned(),
            label: field.label.to_owned(),
            description: field.description.to_owned(),
            placeholder: field.placeholder.to_owned(),
            control: field.control.to_owned(),
            options: field
                .options
                .iter()
                .map(|(value, label)| ((*value).to_owned(), (*label).to_owned()))
                .collect(),
            keep_empty: field.keep_empty,
            boolean: false,
            number: false,
            pattern: None,
            default: None,
        }
    }
}

/// The fields a provider entry's `instanceSettings` declare, in order: what
/// the driver's plugin manifest says its instances need, which the MC also
/// validates a save against. Hidden fields are saved, never shown. A number
/// edits as text and saves as a JSON number (`field_value`); a list or an
/// object has no control here, and the MC only takes one declared hidden.
pub(super) fn manifest_fields(entry: &Json) -> Vec<FormField> {
    let mut declared: Vec<(i64, usize, FormField)> = array_at(entry, "instanceSettings")
        .iter()
        .enumerate()
        .filter(|(_, field)| !super::bool_at(field, "hidden") && !str_at(field, "key").is_empty())
        .map(|(index, field)| {
            let control = match str_at(field, "type") {
                "secret" => "password",
                "choice" => "select",
                "boolean" => "switch",
                _ if super::bool_at(field, "secret") => "password",
                _ => "text",
            };
            let order = field
                .get("order")
                .and_then(Json::as_i64)
                .unwrap_or(10_000 + index as i64);
            (
                order,
                index,
                FormField {
                    key: str_at(field, "key").to_owned(),
                    label: {
                        let label = str_at(field, "label");
                        if label.is_empty() {
                            str_at(field, "key").to_owned()
                        } else {
                            label.to_owned()
                        }
                    },
                    description: str_at(field, "description").to_owned(),
                    placeholder: str_at(field, "placeholder").to_owned(),
                    control: control.to_owned(),
                    // A disabled option is not one this form offers: the
                    // MC refuses its value, so it is neither listed nor
                    // picked as the value a select starts on.
                    options: array_at(field, "options")
                        .iter()
                        .filter(|option| !super::bool_at(option, "disabled"))
                        .map(|option| {
                            (
                                str_at(option, "value").to_owned(),
                                str_at(option, "label").to_owned(),
                            )
                        })
                        .collect(),
                    keep_empty: str_at(field, "clearWhenEmpty") == "persist",
                    boolean: str_at(field, "type") == "boolean",
                    number: str_at(field, "type") == "number",
                    pattern: field
                        .get("pattern")
                        .and_then(Json::as_str)
                        .map(String::from),
                    default: field.get("default").filter(|d| !d.is_null()).cloned(),
                },
            )
        })
        .collect();
    declared.sort_by_key(|(order, index, _)| (*order, *index));
    declared.into_iter().map(|(_, _, field)| field).collect()
}

/// What a field's typed text saves as: a JSON boolean for a boolean field
/// (`true`/`false`, trimmed, any case), a JSON number for a number field
/// (trimmed, finite), and the text itself otherwise. A switch put where its
/// declared default leaves it saves as nothing (null).
fn field_value(field: &FormField, text: &str) -> Json {
    if field.boolean
        && let Some(on) = boolean(text)
    {
        return match &field.default {
            Some(default) if *default == Json::Bool(on) => Json::Null,
            _ => Json::Bool(on),
        };
    }
    if field.number
        && let Ok(value) = text.trim().parse::<Json>()
        && value.is_number()
    {
        return value;
    }
    Json::String(text.to_owned())
}

fn boolean(text: &str) -> Option<bool> {
    match text.trim().to_ascii_lowercase().as_str() {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    }
}

/// Why `field` cannot hold `text`, by the checks the MC would refuse the
/// save with (`HalC2.Plugins.ProviderSettings`); empty text clears it. A
/// secret's reason leaves out what was typed, which its field masks.
fn refusal(field: &FormField, text: &str) -> Option<String> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    let taken = if field.boolean {
        boolean(text).is_some()
    } else if field.number {
        text.parse::<Json>().is_ok_and(|value| value.is_number())
    } else {
        // A pattern this cannot read is the MC's to check.
        field
            .pattern
            .as_deref()
            .and_then(|pattern| fancy_regex::Regex::new(pattern).ok())
            .is_none_or(|pattern| pattern.is_match(text).unwrap_or(true))
    };
    (!taken).then(|| {
        if field.control == "password" {
            format!("{} is not in the form this provider takes.", field.label)
        } else {
            format!("{} cannot be \"{text}\".", field.label)
        }
    })
}

/// The texts typed in a form's fields that show in place of what is stored,
/// by key.
pub(super) type TypedFields = HashMap<String, TypedField>;

/// What was typed in a field and refused, or corrects what was until that is
/// saved.
#[derive(Default)]
pub(super) struct TypedField {
    text: String,
    /// Why it is not saved; empty while it is being.
    why: String,
    /// The edit it is of: a save of an earlier one says nothing about it.
    edit: u64,
    /// It is saved, and the environment's settings with it are still to come.
    saved: bool,
}

/// The ids of the variable rows, so the page can tell one from another
/// whatever they are called: a row keeps its own while the user renames it,
/// and another variable never gets it.
#[derive(Default)]
pub(super) struct RowIds {
    last: Cell<u64>,
    /// Those of the rows that are the environment's, by instance, name, and
    /// how many of that name come before: an environment can hold two.
    held: RefCell<HashMap<(String, String, usize), u64>>,
}

impl RowIds {
    fn next(&self) -> u64 {
        self.last.set(self.last.get() + 1);
        self.last.get()
    }

    fn key(instance_id: &str, rows: &[Json], index: usize) -> (String, String, usize) {
        let name = str_at(&rows[index], "name");
        let before = rows[..index]
            .iter()
            .filter(|row| !edited(row) && str_at(row, "name") == name)
            .count();
        (instance_id.to_owned(), name.to_owned(), before)
    }

    fn of(&self, instance_id: &str, rows: &[Json], index: usize) -> u64 {
        if let Some(id) = rows[index]["id"].as_u64() {
            return id;
        }
        *self
            .held
            .borrow_mut()
            .entry(Self::key(instance_id, rows, index))
            .or_insert_with(|| self.next())
    }

    /// The user edits the environment's row: from here it carries its id.
    fn take(&self, instance_id: &str, rows: &mut [Json], index: usize) {
        rows[index]["id"] = json!(self.of(instance_id, rows, index));
        let key = Self::key(instance_id, rows, index);
        self.held.borrow_mut().remove(&key);
    }

    /// The row is the environment's again.
    fn give(&self, instance_id: &str, rows: &[Json], index: usize) {
        if let Some(id) = rows[index]["id"].as_u64() {
            let key = Self::key(instance_id, rows, index);
            self.held.borrow_mut().insert(key, id);
        }
    }

    pub(super) fn forget(&self) {
        self.held.borrow_mut().clear();
    }
}

/// A driver's form fields: its manifest's, when the MC sent them on a
/// provider entry, and the static table only as the fallback for an MC (or a
/// driver) that declares none at all. A declaration of only hidden fields
/// is still a declaration: its form is empty, not the static table's.
fn form_fields(driver: &str, entry: &Json) -> Vec<FormField> {
    if !array_at(entry, "instanceSettings").is_empty() {
        return manifest_fields(entry);
    }
    drivers::find(driver)
        .map(|d| d.fields.iter().map(FormField::from).collect())
        .unwrap_or_default()
}

/// What the MC sends in place of a secret setting's value
/// (`HalC2.ProviderSecrets`).
const SEALED: &str = "••••••";

/// A driver's settings with `config`'s values, or what was typed over one
/// and is not saved.
fn fields(
    form: &[FormField],
    config: &Map<String, Json>,
    typed: Option<&TypedFields>,
) -> Vec<Json> {
    form.iter()
        .map(|field| {
            let options: Vec<Json> = field
                .options
                .iter()
                .map(|(value, label)| json!({"value": value, "label": label}))
                .collect();
            let stored = config.get(&field.key).unwrap_or(&NULL);
            let secret = if field.control == "password" {
                secret_reference(stored)
            } else {
                None
            };
            let typed = typed.and_then(|typed| typed.get(&field.key));
            let sealed = field.control == "password" && stored.as_str() == Some(SEALED);
            let mut value = match typed {
                Some(typed) => typed.text.clone(),
                None if sealed => String::new(),
                None => config_text(stored),
            };
            if value.is_empty() && field.boolean {
                value = field
                    .default
                    .as_ref()
                    .map_or_else(|| "false".into(), config_text);
            }
            if value.is_empty()
                && let Some((first, _)) = field.options.first()
            {
                value = first.clone();
            }
            json!({
                "key": field.key,
                "label": field.label,
                "description": field.description,
                "placeholder": if sealed { STORED_SECRET } else { field.placeholder.as_str() },
                "control": field.control,
                "options": options,
                "value": value,
                "stored": sealed,
                "error": typed.map(|typed| typed.why.as_str()).unwrap_or_default(),
                "secret": secret.unwrap_or(Json::Null),
            })
        })
        .collect()
}

fn field(driver: &str, entry: &Json, key: &str) -> Option<FormField> {
    form_fields(driver, entry)
        .into_iter()
        .find(|f| f.key == key)
}

/// The variables a driver asks for by name, which the generic rows leave out.
fn dedicated(driver: &str) -> HashSet<&'static str> {
    drivers::find(driver)
        .map(|d| d.variables.iter().map(|v| v.name).collect())
        .unwrap_or_default()
}

/// A `SecretReference` as the picker sets it: both parts, trimmed; None for
/// anything else (null holds a value again).
pub(super) fn secret_reference(value: &Json) -> Option<Json> {
    let provider = str_at(value, "provider").trim();
    let reference = str_at(value, "reference").trim();
    (!provider.is_empty() && !reference.is_empty())
        .then(|| json!({"provider": provider, "reference": reference}))
}

/// An instance's variable rows while they are edited, over the ones the
/// environment holds. A row the user touched carries the number of that edit
/// as `edited` and stays as they left it until it is saved; the others follow
/// the environment. One whose stored secret cannot go with its new name, or
/// into plain text, carries that secret's name as `stored` until it gets a
/// value: until then nothing about it is saved. Once another client changed or
/// removed that secret, `stored` is null: the row waits, and claims nothing the
/// environment holds.
#[derive(Clone, Debug, Default)]
pub(super) struct VariableDraft {
    rows: Vec<Json>,
    // The names the user removed, renamed or saved a row under, with the edit
    // that did: the environment may hold them until that edit is saved, and
    // they are not another client's.
    gone: HashMap<String, u64>,
    // Counts the edits.
    edits: u64,
    // The edit the last save sent carries. One before it that is tried again
    // would put older rows back, so it carries none.
    sent: Rc<Cell<u64>>,
    // Saved up to this edit, and the environment's settings with it are still
    // to come: the rows stand until they do.
    saved: Option<u64>,
}

impl VariableDraft {
    fn new(now: Vec<Json>) -> Self {
        VariableDraft {
            rows: now,
            ..VariableDraft::default()
        }
    }

    /// The rows over what the environment holds `now`.
    fn over(&self, now: &[Json]) -> Vec<Json> {
        let mut theirs: Vec<&Json> = now.iter().collect();
        let mut rows: Vec<Json> = self
            .rows
            .iter()
            .filter_map(|row| {
                if edited(row) {
                    return Some(row.clone());
                }
                let name = str_at(row, "name");
                let at = theirs.iter().position(|v| str_at(v, "name") == name)?;
                Some(theirs.remove(at).clone())
            })
            .collect();
        // What an edited row is saved over: the variable of its name, or the
        // secret it waits for a value of.
        let own: HashSet<&str> = self
            .rows
            .iter()
            .filter(|row| edited(row))
            .map(held_name)
            .collect();
        rows.extend(
            theirs
                .into_iter()
                .filter(|v| {
                    let name = str_at(v, "name");
                    !self.gone.contains_key(name) && !own.contains(name)
                })
                .cloned(),
        );
        rows
    }

    fn rebase(&mut self, now: &[Json]) {
        self.rows = self.over(now);
    }

    /// Edits the row at `index`, or removes it.
    fn edit(&mut self, index: usize, payload: Option<&Json>) {
        self.edits += 1;
        let row = &self.rows[index];
        let name = held_name(row).to_owned();
        // Under that name it is the environment's, or was sent to it.
        if !name.is_empty() && (!edited(row) || awaiting(row) || self.gone.contains_key(&name)) {
            self.gone.insert(name.clone(), self.edits);
        }
        let Some(payload) = payload else {
            self.rows.remove(index);
            return;
        };
        self.rows[index] = edit_row(row, payload, self.edits);
        // The stored secret as it was.
        if !edited(&self.rows[index]) {
            self.gone.remove(&name);
        }
        self.claim(index);
    }

    /// The row at `index`, once complete, is the variable of its name: another
    /// row of that name goes, and one waiting to rename the secret held under
    /// it has none left to rename.
    fn claim(&mut self, index: usize) {
        let row = &self.rows[index];
        let name = str_at(row, "name").trim().to_owned();
        if !edited(row) || awaiting(row) || name.is_empty() || invalid(row) {
            return;
        }
        self.release(|stored| stored == name);
        let mut at = 0;
        self.rows.retain(|row| {
            at += 1;
            at - 1 == index || awaiting(row) || str_at(row, "name").trim() != name
        });
    }

    /// The secrets waiting rows are to replace, by the `lost` ones' names, are
    /// not theirs any more.
    fn release(&mut self, lost: impl Fn(&str) -> bool) {
        for row in self.rows.iter_mut().filter(|row| awaiting(row)) {
            let stored = str_at(row, "stored").to_owned();
            if !stored.is_empty() && lost(&stored) {
                row["stored"] = Json::Null;
                self.gone.remove(&stored);
            }
        }
    }

    /// The rows are being saved: another client's variables are told from
    /// theirs by name.
    fn send(&mut self) -> u64 {
        let own = self.rows.iter().filter(|row| edited(row) && !awaiting(row));
        self.gone
            .extend(own.map(|row| (str_at(row, "name").to_owned(), self.edits)));
        self.sent.set(self.edits);
        self.edits
    }

    /// The edits up to `edit` are saved: their rows follow the environment
    /// again, all but the ones that were held back. `ours` hears of each, by
    /// its index. Whether that is every one.
    fn settle(&mut self, edit: u64, ours: impl Fn(&[Json], usize)) -> bool {
        for index in 0..self.rows.len() {
            let row = &mut self.rows[index];
            if !blank(row)
                && !awaiting(row)
                && row["edited"].as_u64().is_some_and(|n| n <= edit)
                && let Some(row) = row.as_object_mut()
            {
                row.remove("edited");
                ours(&self.rows, index);
            }
        }
        self.gone.retain(|_, n| *n > edit);
        self.gone.is_empty() && !self.rows.iter().any(edited)
    }
}

fn edited(row: &Json) -> bool {
    row.get("edited").is_some()
}

/// Whether the row's stored secret waits for a new value.
fn awaiting(row: &Json) -> bool {
    row.get("stored").is_some()
}

/// The name the environment holds the row's variable under.
fn held_name(row: &Json) -> &str {
    str_at(row, if awaiting(row) { "stored" } else { "name" }).trim()
}

/// Whether a save of `sent` leaves variables that read as the ones `held`
/// before it: a secret looks the same whatever its value.
fn reads_as(sent: &[Json], held: &[Json]) -> bool {
    let read = |v: &Json| {
        let secret = secret_reference(at(v, "secret"));
        let sealed = super::bool_at(v, "valueRedacted")
            || super::bool_at(v, "sensitive") && !str_at(v, "value").is_empty();
        let sealed = sealed && secret.is_none();
        let value = if sealed { "" } else { str_at(v, "value") };
        let sensitive = super::bool_at(v, "sensitive");
        (
            str_at(v, "name").to_owned(),
            value.to_owned(),
            sensitive,
            sealed,
            secret,
        )
    };
    sent.iter().map(read).eq(held.iter().map(read))
}

/// What `rows` save as over the environment's `now`; None while one of them
/// has a name the environment cannot use.
fn environment_of(rows: &[Json], now: &[Json]) -> Option<Vec<Json>> {
    let mut environment = Vec::new();
    for row in rows {
        if invalid(row) {
            return None;
        }
        if blank(row) {
            continue;
        }
        if awaiting(row) {
            let stored = str_at(row, "stored");
            environment.extend(now.iter().find(|v| str_at(v, "name") == stored).cloned());
            continue;
        }
        let name = str_at(row, "name").trim();
        // A reference is always sensitive and holds no value of its own.
        if let Some(secret) = secret_reference(at(row, "secret")) {
            environment
                .push(json!({"name": name, "value": "", "sensitive": true, "secret": secret}));
            continue;
        }
        let mut variable = json!({
            "name": name,
            "value": str_at(row, "value"),
            "sensitive": super::bool_at(row, "sensitive"),
        });
        if super::bool_at(row, "valueRedacted") {
            variable["valueRedacted"] = Json::Bool(true);
        }
        environment.push(variable);
    }
    Some(environment)
}

/// The `edit`th edit, of one row: {name | value | sensitive | secret}. A
/// stored secret left as it was is the environment's row again.
fn edit_row(row: &Json, payload: &Json, edit: u64) -> Json {
    let mut row = row.as_object().cloned().unwrap_or_default();
    row.insert("edited".into(), json!(edit));
    // The name the row's stored secret is held under.
    let stored = match row.remove("stored") {
        Some(name) => Some(name),
        None if row.get("valueRedacted") == Some(&Json::Bool(true)) => row.get("name").cloned(),
        None => None,
    };
    let mut entered = false;
    if has(payload, "name") {
        let name = input_string(payload, "name").trim().to_owned();
        row.insert("name".into(), Json::String(name));
    }
    // An empty value replaces no stored secret.
    if has(payload, "value") && (stored.is_none() || !input_string(payload, "value").is_empty()) {
        row.insert("value".into(), Json::String(input_string(payload, "value")));
        entered = true;
    }
    if has(payload, "secret") {
        // Pointing at a secret provider drops a value held before; null
        // holds a value again, asked for anew.
        match secret_reference(at(payload, "secret")) {
            Some(secret) => {
                row.insert("secret".into(), secret);
                row.insert("sensitive".into(), Json::Bool(true));
                row.insert("value".into(), Json::String(String::new()));
                entered = true;
            }
            None => entered |= row.remove("secret").is_some(),
        }
    }
    if has(payload, "sensitive") && row.get("secret").is_none() {
        row.insert(
            "sensitive".into(),
            Json::Bool(input_bool(payload, "sensitive")),
        );
    }
    if let Some(stored) = stored.filter(|_| !entered) {
        let kept = row.get("name") == Some(&stored) && row.get("sensitive") == Some(&json!(true));
        row.insert("valueRedacted".into(), Json::Bool(kept));
        if kept {
            row.remove("edited");
        } else {
            row.insert("stored".into(), stored);
        }
    } else if entered {
        row.insert("valueRedacted".into(), Json::Bool(false));
    }
    Json::Object(row)
}

/// A row just added and left alone, which is not saved.
fn blank(row: &Json) -> bool {
    !awaiting(row)
        && str_at(row, "name").trim().is_empty()
        && str_at(row, "value").is_empty()
        && super::bool_at(row, "sensitive")
        && row.get("valueRedacted").is_none()
        && secret_reference(at(row, "secret")).is_none()
}

fn invalid(row: &Json) -> bool {
    !blank(row) && !instances::valid_variable_name(str_at(row, "name").trim())
}

fn with_environment(instance: Json, environment: Vec<Json>) -> Json {
    let mut instance = instance.as_object().cloned().unwrap_or_default();
    if environment.is_empty() {
        instance.remove("environment");
    } else {
        instance.insert("environment".into(), Json::Array(environment));
    }
    Json::Object(instance)
}

fn with_text(instance: Json, key: &str, value: &str) -> Json {
    let mut instance = instance.as_object().cloned().unwrap_or_default();
    if value.is_empty() {
        instance.remove(key);
    } else {
        instance.insert(key.into(), Json::String(value.into()));
    }
    Json::Object(instance)
}

/// The rows of an instance's environment the generic editor shows.
fn generic_rows(instance: &Json, driver: &str) -> Vec<Json> {
    let own = dedicated(driver);
    array_at(instance, "environment")
        .iter()
        .filter(|v| !own.contains(str_at(v, "name")))
        .cloned()
        .collect()
}

/// A custom model entry's slug: a bare string's, or an object's.
fn entry_slug(value: &Json) -> &str {
    match value {
        Json::String(slug) => slug.trim(),
        other => str_at(other, "slug").trim(),
    }
}

impl ProviderSettings {
    /// An instance's driver: as the environment lists it, else as it is
    /// configured, else a built-in's own slot.
    pub(super) fn driver_of(&self, instance_id: &str) -> String {
        if instance_id.is_empty() {
            return String::new();
        }
        let listed = str_at(&self.provider(instance_id), "driver").to_owned();
        if !listed.is_empty() {
            return listed;
        }
        if let Some(settings) = self.shown_settings() {
            let configured = str_at(
                at(at(&settings, "providerInstances"), instance_id),
                "driver",
            );
            if !configured.is_empty() {
                return configured.to_owned();
            }
        }
        match drivers::find(instance_id) {
            Some(driver) if driver.built_in => instance_id.to_owned(),
            _ => String::new(),
        }
    }

    /// The ids a new instance may not take.
    pub(super) fn taken(&self) -> BTreeSet<String> {
        instances::taken(
            &self.shown_settings().unwrap_or_else(|| json!({})),
            self.providers.as_deref().unwrap_or_default(),
        )
    }

    fn edit_instance(
        &mut self,
        engine: &Engine,
        instance_id: &str,
        change: impl Fn(Json) -> Json + 'static,
        done: Option<Saved>,
    ) {
        let driver = self.driver_of(instance_id);
        if driver.is_empty() {
            return;
        }
        let id = instance_id.to_owned();
        self.save(
            engine,
            move |settings, _| {
                let instance = change(instances::of(&settings, &id, &driver));
                instances::with(settings, &id, instance)
            },
            done,
            "Could not update provider instance",
        );
    }

    /// The instance's variables as the environment holds them.
    fn held_variables(&self, instance_id: &str, driver: &str) -> Vec<Json> {
        let settings = self.shown_settings().unwrap_or_else(|| json!({}));
        generic_rows(&instances::of(&settings, instance_id, driver), driver)
    }

    /// The environment's settings came: the rows saved before them follow
    /// them again. The MC tells of a save before it answers a later one, so
    /// these are the settings with it.
    pub(super) fn settle_variables(&mut self) {
        let ids = &self.row_ids;
        self.variables.retain(|id, draft| {
            !draft
                .saved
                .take()
                .is_some_and(|edit| draft.settle(edit, |rows, at| ids.give(id, rows, at)))
        });
    }

    /// Settings came in which a secret a row waits to replace is gone, or no
    /// longer held: a variable of that name is another client's from here on.
    pub(super) fn release_variables(&mut self) {
        if self.shown_settings().is_none() {
            return;
        }
        let mut drafts = std::mem::take(&mut self.variables);
        for (id, draft) in &mut drafts {
            let held = self.held_variables(id, &self.driver_of(id));
            draft.release(|stored| {
                !held.iter().any(|v| {
                    str_at(v, "name") == stored
                        && super::bool_at(v, "valueRedacted")
                        && secret_reference(at(v, "secret")).is_none()
                })
            });
        }
        self.variables = drafts;
    }

    /// The environment's settings came: the fields saved before them show
    /// what they hold again.
    pub(super) fn settle_fields(&mut self) {
        for typed in self.typed.values_mut() {
            typed.retain(|_, field| !field.saved);
        }
    }

    /// The save of the `edit`th edit of a field that had been refused was
    /// answered. `shows` tells whether it is still to show in the settings.
    fn field_answered(
        &mut self,
        instance_id: &str,
        field: &FormField,
        edit: u64,
        saved: bool,
        shows: bool,
    ) {
        let Some(fields) = self.typed.get_mut(instance_id) else {
            return;
        };
        let Some(typed) = fields.get_mut(&field.key).filter(|t| t.edit == edit) else {
            return;
        };
        if !saved {
            typed.why = format!("{} was not saved.", field.label);
        } else if shows {
            typed.saved = true;
        } else {
            fields.remove(&field.key);
        }
    }

    /// What the environment's settings hold of an instance's field.
    fn held_field(&self, instance_id: &str, driver: &str, key: &str) -> Json {
        let settings = self.shown_settings().unwrap_or_else(|| json!({}));
        let instance = instances::of(&settings, instance_id, driver);
        at(at(&instance, "config"), key).clone()
    }

    /// The rows as edited; they are saved once each is complete.
    fn save_variables(&mut self, engine: &Engine, instance_id: &str, driver: &str) {
        self.publish(engine);
        let now = self.held_variables(instance_id, driver);
        let Some(draft) = self.variables.get_mut(instance_id) else {
            return;
        };
        if environment_of(&draft.rows, &now).is_none() {
            return;
        }
        let edit = draft.send();
        let draft = draft.clone();
        let own = dedicated(driver);
        let of = driver.to_owned();
        let settled = of.clone();
        // What the save was made over, to tell the environment's answer by, and
        // whether it changes what the environment shows; None when a newer
        // save carries the rows.
        let carried = Rc::new(RefCell::new(None::<(Vec<Json>, bool)>));
        let carry = carried.clone();
        let id = instance_id.to_owned();
        self.edit_instance(
            engine,
            instance_id,
            move |instance| {
                // Over the settings being written, so what another client
                // saved since stays.
                carry.take();
                if draft.sent.get() != edit {
                    return instance;
                }
                let now = generic_rows(&instance, &of);
                let Some(environment) = environment_of(&draft.over(&now), &now) else {
                    return instance;
                };
                let shows = !reads_as(&environment, &now);
                carry.replace(Some((now, shows)));
                let mut next: Vec<Json> = array_at(&instance, "environment")
                    .iter()
                    .filter(|v| own.contains(str_at(v, "name")))
                    .cloned()
                    .collect();
                next.extend(environment);
                with_environment(instance, next)
            },
            Some(Box::new(
                move |c: &mut ProviderSettings, engine: &Engine, saved| {
                    // Saved rows show as the environment keeps them (a secret
                    // redacted); one held back stays until it is filled in or
                    // removed.
                    let held = c.held_variables(&id, &settled);
                    if saved
                        && let Some((before, shows)) = carried.take()
                        && let Some(draft) = c.variables.get_mut(&id)
                    {
                        draft.saved = Some(edit);
                        if !shows || held != before {
                            c.settle_variables();
                        }
                    }
                    c.publish(engine);
                },
            )),
        );
    }

    pub(super) fn handle_instance(
        &mut self,
        engine: &Engine,
        action: &str,
        payload: &Json,
    ) -> bool {
        if action.starts_with("providerSettings.wizard") {
            if !self.handle_wizard(engine, action, payload) {
                return false;
            }
            self.publish(engine);
            return true;
        }
        let instance_id = str_at(payload, "instanceId").to_owned();
        let driver = self.driver_of(&instance_id);
        match action {
            "providerSettings.rename" => {
                let name = input_string(payload, "name").trim().to_owned();
                self.edit_instance(
                    engine,
                    &instance_id,
                    move |instance| with_text(instance, "displayName", &name),
                    None,
                );
            }
            "providerSettings.accent" => {
                let color = instances::accent(&input_string(payload, "color"));
                self.edit_instance(
                    engine,
                    &instance_id,
                    move |instance| with_text(instance, "accentColor", &color),
                    None,
                );
            }
            "providerSettings.field" => {
                let entry = self.provider(&instance_id);
                let Some(found) = field(&driver, &entry, &input_string(payload, "key")) else {
                    return true;
                };
                let value = input_string(payload, "value");
                self.field_edits += 1;
                let edit = self.field_edits;
                let refused = self.typed.entry(instance_id.clone()).or_default();
                let was_refused = refused.remove(&found.key).is_some();
                let why = (!has(payload, "secret"))
                    .then(|| refusal(&found, &value))
                    .flatten();
                let is_refused = why.is_some();
                // What corrects a refused text stands until it is saved too.
                let stands = was_refused && !has(payload, "secret");
                if is_refused || stands {
                    refused.insert(
                        found.key.clone(),
                        TypedField {
                            text: value.clone(),
                            why: why.unwrap_or_default(),
                            edit,
                            saved: false,
                        },
                    );
                }
                if is_refused || was_refused {
                    self.publish(engine);
                }
                if is_refused {
                    return true;
                }
                let typed = if has(payload, "secret") {
                    if found.control != "password" {
                        return true;
                    }
                    secret_reference(at(payload, "secret")).unwrap_or(Json::Null)
                } else {
                    field_value(&found, &value)
                };
                let key = found.key.clone();
                let keep_empty = found.keep_empty && !found.boolean && !found.number;
                // What the save was made over, and what it left of the field.
                let carried = Rc::new(RefCell::new((Json::Null, Json::Null)));
                let carry = carried.clone();
                let id = instance_id.clone();
                let done: Saved = Box::new(move |c: &mut ProviderSettings, engine, saved| {
                    let (before, after) = carried.take();
                    let after = if found.control == "password" && !config_text(&after).is_empty() {
                        json!(SEALED)
                    } else {
                        after
                    };
                    let shows = before != after && c.held_field(&id, &driver, &found.key) == before;
                    c.field_answered(&id, &found, edit, saved, shows);
                    c.publish(engine);
                });
                self.edit_instance(
                    engine,
                    &instance_id,
                    move |instance| {
                        let before = at(at(&instance, "config"), &key).clone();
                        let mut instance = instances::with_config(instance, &key, &typed);
                        if keep_empty && value.trim().is_empty() {
                            let mut config = object_at(&instance, "config");
                            config.insert(key.clone(), Json::String(String::new()));
                            instance["config"] = Json::Object(config);
                        }
                        carry.replace((before, at(at(&instance, "config"), &key).clone()));
                        instance
                    },
                    stands.then_some(done),
                );
            }
            "providerSettings.secret" => {
                // nextProviderEnvironmentWithFieldValue: the trimmed value, or none.
                let name = input_string(payload, "name");
                let Some(variable) = drivers::find(&driver)
                    .and_then(|d| d.variables.iter().rfind(|v| v.name == name))
                else {
                    return true;
                };
                let value = input_string(payload, "value").trim().to_owned();
                let sensitive = variable.sensitive;
                self.edit_instance(
                    engine,
                    &instance_id,
                    move |instance| {
                        let mut next: Vec<Json> = array_at(&instance, "environment")
                            .iter()
                            .filter(|v| at(v, "name").as_str() != Some(name.as_str()))
                            .cloned()
                            .collect();
                        if !value.is_empty() {
                            next.push(
                                json!({"name": name, "value": value, "sensitive": sensitive}),
                            );
                        }
                        with_environment(instance, next)
                    },
                    None,
                );
            }
            "providerSettings.addVariable"
            | "providerSettings.variable"
            | "providerSettings.removeVariable" => {
                if driver.is_empty() {
                    return true;
                }
                let now = self.held_variables(&instance_id, &driver);
                let draft = self
                    .variables
                    .entry(instance_id.clone())
                    .or_insert_with(|| VariableDraft::new(now.clone()));
                draft.rebase(&now);
                if action == "providerSettings.addVariable" {
                    draft.rows.push(json!({
                        "id": self.row_ids.next(), "name": "", "value": "", "sensitive": true,
                        "edited": draft.edits,
                    }));
                    self.publish(engine);
                    return true;
                }
                let index = if has(payload, "index") {
                    input_int(payload, "index")
                } else {
                    -1
                };
                if index < 0 || index as usize >= draft.rows.len() {
                    return true;
                }
                let index = index as usize;
                let change = action != "providerSettings.removeVariable";
                if !edited(&draft.rows[index]) {
                    self.row_ids.take(&instance_id, &mut draft.rows, index);
                }
                draft.edit(index, change.then_some(payload));
                if change && draft.rows.get(index).is_some_and(|row| !edited(row)) {
                    self.row_ids.give(&instance_id, &draft.rows, index);
                }
                self.save_variables(engine, &instance_id, &driver);
            }
            "providerSettings.delete" => {
                let built_in = drivers::find(&driver).is_some_and(|d| d.built_in);
                if driver.is_empty() || (built_in && instance_id == driver) {
                    return true;
                }
                let name = self.instance_name(&instance_id, &driver);
                super::confirm(
                    engine,
                    &self.me,
                    &format!("Delete {name}?"),
                    "Its saved settings, including any custom binary path, will be removed.",
                    "Delete",
                    move |c, engine| c.delete_instance(engine, &instance_id, &driver),
                );
            }
            // The id typed for a new custom model.
            "providerSettings.modelSlug" => {
                self.model_error.remove(&instance_id);
                self.model_slug
                    .insert(instance_id, input_string(payload, "slug"));
                self.publish(engine);
            }
            "providerSettings.addModel"
            | "providerSettings.saveModel"
            | "providerSettings.removeModel" => {
                self.change_model(engine, action, &instance_id, &driver, payload);
            }
            "providerSettings.editModel" => {
                let slug = input_string(payload, "slug");
                self.model_error.remove(&instance_id);
                self.model_draft.remove(&instance_id);
                let saved = self.saved_models(&instance_id, &driver);
                for model in custom_models::read(&saved).as_array().into_iter().flatten() {
                    if str_at(model, "slug") == slug {
                        self.model_draft.insert(instance_id.clone(), model.clone());
                    }
                }
                self.publish(engine);
            }
            "providerSettings.modelDraft" => {
                let models = self.provider(&instance_id);
                let Some(Json::Object(draft)) = self.model_draft.get_mut(&instance_id) else {
                    return true;
                };
                if has(payload, "name") {
                    draft.insert("name".into(), Json::String(input_string(payload, "name")));
                }
                if has(payload, "options") {
                    let options = at(payload, "options")
                        .as_array()
                        .cloned()
                        .unwrap_or_default();
                    draft.insert("options".into(), Json::Array(options));
                }
                let source = input_string(payload, "copyFrom");
                let copyable = custom_models::copyable(array_at(&models, "models"), &driver);
                for model in copyable.as_array().into_iter().flatten() {
                    if !source.is_empty() && str_at(model, "slug") == source {
                        draft.insert("options".into(), at(model, "options").clone());
                    }
                }
                self.model_error.remove(&instance_id);
                self.publish(engine);
            }
            "providerSettings.reset" => {
                let built_in = drivers::find(&driver).is_some_and(|d| d.built_in);
                if !built_in || instance_id != driver {
                    return true;
                }
                let name = self.instance_name(&instance_id, &driver);
                let mut description =
                    "Its saved settings, including any custom binary path, will be removed."
                        .to_owned();
                // The MC runs only Codex and Claude without being told to
                // (`HalC2.Acp.enabled?/1`).
                let off = !matches!(driver.as_str(), "codex" | "claudeAgent");
                if off && super::bool_at(&self.provider(&instance_id), "enabled") {
                    description += &format!(" {name} is off by default, so it will be turned off.");
                }
                super::confirm(
                    engine,
                    &self.me,
                    &format!("Reset {name} to its defaults?"),
                    &description,
                    "Reset",
                    move |c, engine| c.reset_instance(engine, &driver),
                );
            }
            _ => return false,
        }
        true
    }

    /// A wizard action; false for one this does not know.
    fn handle_wizard(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        if action == "providerSettings.wizardOpen" {
            // A wizard that is saving is not replaced: its save is still on
            // its way, and a second wizard would add the same id again, closing
            // as added over an instance it never wrote.
            if self.followed.is_empty() || self.wizard.as_ref().is_some_and(|w| w.saving) {
                return true;
            }
            self.wizards += 1;
            self.wizard = Some(Wizard::new(self.wizards));
            // An empty query lists the registry's compatible agents.
            self.search_registry(engine, String::new());
            return true;
        }
        // The built-in instance of a driver is named for it, so its entry
        // carries the manifest fields the wizard shows; read it before the
        // wizard is borrowed.
        let wizard_driver = self
            .wizard
            .as_ref()
            .map(|w| w.driver.clone())
            .unwrap_or_default();
        let wizard_entry = self.provider(&wizard_driver);
        let Some(wizard) = self.wizard.as_mut().filter(|w| !w.saving) else {
            return true;
        };
        match action {
            "providerSettings.wizardClose" => self.wizard = None,
            "providerSettings.wizardDriver" => {
                let driver = input_string(payload, "driver");
                if drivers::find(&driver).is_some() && driver != REGISTRY {
                    wizard.driver = driver;
                    wizard.manual = false;
                    wizard.attempted = false;
                }
            }
            "providerSettings.wizardLabel" => {
                let driver = wizard.driver.clone();
                wizard
                    .identity
                    .entry(driver)
                    .or_default()
                    .insert("label".into(), Json::String(input_string(payload, "label")));
            }
            "providerSettings.wizardAccent" => {
                let driver = wizard.driver.clone();
                wizard.identity.entry(driver).or_default().insert(
                    "accentColor".into(),
                    Json::String(input_string(payload, "color")),
                );
            }
            "providerSettings.wizardInstanceId" => {
                let driver = wizard.driver.clone();
                wizard.identity.entry(driver).or_default().insert(
                    "instanceId".into(),
                    Json::String(input_string(payload, "instanceId").trim().to_owned()),
                );
            }
            "providerSettings.wizardField" => {
                let key = input_string(payload, "key");
                let Some(found) = field(&wizard.driver, &wizard_entry, &key) else {
                    return true;
                };
                let current = wizard
                    .config
                    .get(&wizard.driver)
                    .cloned()
                    .unwrap_or_default();
                let value = input_string(payload, "value");
                let refused = wizard
                    .refused_fields
                    .entry(wizard.driver.clone())
                    .or_default();
                refused.remove(&found.key);
                if let Some(why) = refusal(&found, &value) {
                    refused.insert(
                        found.key,
                        TypedField {
                            text: value,
                            why,
                            ..TypedField::default()
                        },
                    );
                    return true;
                }
                let config = instances::with_config(
                    json!({"config": current}),
                    &found.key,
                    &field_value(&found, &value),
                );
                let mut config = object_at(&config, "config");
                // As when editing an instance: a `persist` field cleared
                // keeps its key, set empty, instead of losing it.
                if found.keep_empty && !found.boolean && !found.number && value.trim().is_empty() {
                    config.insert(found.key.clone(), Json::String(String::new()));
                }
                wizard.config.insert(wizard.driver.clone(), config);
            }
            "providerSettings.wizardStep" | "providerSettings.wizardSubmit" => {
                self.wizard_move(engine, action == "providerSettings.wizardSubmit", payload);
            }
            _ => return false,
        }
        true
    }

    fn wizard_move(&mut self, engine: &Engine, submit: bool, payload: &Json) {
        let mut ids = self.taken();
        // resolveAcpRegistryWizardNavigation: moving on from Provider needs an agent.
        let chosen = self.registry_selection_error().is_empty();
        let Some(wizard) = self.wizard.as_mut() else {
            return;
        };
        ids.extend(wizard.refused.iter().cloned());
        let driver = wizard.driver.clone();
        // The wizard keeps a label or id being typed to itself and hands it over here.
        let identity = wizard.identity.entry(driver.clone()).or_default();
        if has(payload, "label") {
            identity.insert("label".into(), Json::String(input_string(payload, "label")));
        }
        if has(payload, "instanceId") {
            identity.insert(
                "instanceId".into(),
                Json::String(input_string(payload, "instanceId").trim().to_owned()),
            );
        }
        let identity = Json::Object(identity.clone());
        let driver_label = drivers::find(&driver).map(|d| d.label).unwrap_or_default();
        let label = match identity.get("label") {
            Some(label) => label.as_str().unwrap_or_default().to_owned(),
            None => driver_label.to_owned(),
        };
        let id = match identity.get("instanceId") {
            Some(id) => id.as_str().unwrap_or_default().to_owned(),
            None => drivers::derive_id(&driver, &label, &ids),
        };
        let valid = drivers::validate_id(&id, &ids).is_empty();
        if !chosen && (submit || input_int(payload, "step") > 0) {
            wizard.attempted = true;
            wizard.step = 0;
            return;
        }
        if !submit {
            // resolveWizardNavigation: moving on past Identity needs a valid id.
            let last = steps(&driver, wizard.manual).len() as i64 - 1;
            let target = input_int(payload, "step").clamp(0, last);
            if wizard.step <= 1 && target > 1 && !valid {
                wizard.attempted = true;
                wizard.step = 1;
            } else {
                wizard.step = target;
            }
            return;
        }
        wizard.attempted = true;
        if !valid {
            wizard.step = 1;
            return;
        }
        if wizard
            .refused_fields
            .get(&driver)
            .is_some_and(|refused| !refused.is_empty())
        {
            wizard.step = steps(&driver, wizard.manual).len() as i64 - 1;
            return;
        }
        let mut instance = json!({"driver": driver, "enabled": true});
        if !label.trim().is_empty() {
            instance["displayName"] = Json::String(label.trim().to_owned());
        }
        let accent = instances::accent(str_at(&identity, "accentColor"));
        if !accent.is_empty() {
            instance["accentColor"] = Json::String(accent);
        }
        if let Some(config) = wizard.config.get(&driver).filter(|c| !c.is_empty()) {
            instance["config"] = Json::Object(config.clone());
        }
        wizard.saving = true;
        let wizard_id = wizard.id;
        let saved_id = id.clone();
        // An add, not an edit: an id another client added since this one
        // last read the settings is refused, never written over (#2272). The
        // check runs on each read, a stale write's re-read included, and the
        // MC's versioned write makes it hold at the version written.
        let refused = Rc::new(Cell::new(false));
        let refusing = refused.clone();
        self.save_or_refuse(
            engine,
            Rc::new(move |settings, _| {
                if instances::taken(&settings, &[]).contains(&saved_id) {
                    refusing.set(true);
                    return Err(format!(
                        "An instance named '{saved_id}' already exists. Choose another ID."
                    ));
                }
                Ok(instances::with(settings, &saved_id, instance.clone()))
            }),
            Some(Box::new(
                move |c: &mut ProviderSettings, engine: &Engine, saved| {
                    let Some(wizard) = c.wizard.as_mut().filter(|w| w.id == wizard_id) else {
                        return;
                    };
                    if !saved && refused.get() {
                        // Back to Identity with what was typed, the id shown as taken.
                        wizard.refused.insert(id.clone());
                        wizard
                            .identity
                            .entry(wizard.driver.clone())
                            .or_default()
                            .insert("instanceId".into(), Json::String(id.clone()));
                        wizard.step = 1;
                        wizard.attempted = true;
                    }
                    if saved {
                        c.wizard = None;
                        toast(
                            engine,
                            "success",
                            "Provider instance added",
                            &format!("{driver_label} instance '{id}' was added."),
                        );
                    } else {
                        wizard.saving = false;
                    }
                    c.publish(engine);
                },
            )),
            "Could not add provider instance",
        );
    }

    /// What the user calls the instance.
    fn instance_name(&self, instance_id: &str, driver: &str) -> String {
        let reported = str_at(&self.provider(instance_id), "displayName").to_owned();
        if !reported.is_empty() {
            return reported;
        }
        let settings = self.shown_settings().unwrap_or_else(|| json!({}));
        let instance = instances::of(&settings, instance_id, driver);
        let saved = str_at(&instance, "displayName");
        if !saved.is_empty() {
            return saved.to_owned();
        }
        drivers::find(driver)
            .map_or(instance_id, |d| d.label)
            .to_owned()
    }

    fn reset_instance(&mut self, engine: &Engine, driver: &str) {
        self.variables.remove(driver);
        self.typed.remove(driver);
        let driver = driver.to_owned();
        self.save(
            engine,
            move |settings, _| {
                let settings = instances::with(settings, &driver, json!({}));
                let mut providers = object_at(&settings, "providers");
                providers.remove(&driver);
                let mut root = settings.as_object().cloned().unwrap_or_default();
                root.insert("providers".into(), Json::Object(providers));
                Json::Object(root)
            },
            None,
            "Could not reset provider instance",
        );
    }

    fn delete_instance(&mut self, engine: &Engine, instance_id: &str, driver: &str) {
        let agent_id = self
            .shown_settings()
            .map(|settings| {
                let instance = instances::of(&settings, instance_id, driver);
                str_at(at(&instance, "config"), "agentId").trim().to_owned()
            })
            .unwrap_or_default();
        let environment = self.followed.clone();
        let registry = driver == REGISTRY;
        self.variables.remove(instance_id);
        self.typed.remove(instance_id);
        let id = instance_id.to_owned();
        self.save(
            engine,
            move |settings, _| instances::with(settings, &id, json!({})),
            Some(Box::new(
                move |c: &mut ProviderSettings, _engine: &Engine, saved| {
                    if !saved || !registry || agent_id.is_empty() {
                        return;
                    }
                    // The environment decides from its own settings whether another
                    // instance still runs the agent.
                    c.mc.call(
                        &environment,
                        "server.uninstallAcpRegistryManagedBinary",
                        json!({"agentId": agent_id}),
                        Box::new(|engine, result: Result<Json, McError>| {
                            if let Err(error) = result {
                                toast(
                                    engine,
                                    "warning",
                                    "Provider deleted, but managed files remain",
                                    &super::error_text(&error, "Managed binary cleanup failed."),
                                );
                            }
                        }),
                    );
                },
            )),
            "Could not delete provider instance",
        );
    }

    /// The instance's saved `config.customModels`.
    fn saved_models(&self, instance_id: &str, driver: &str) -> Json {
        let settings = self.shown_settings().unwrap_or_else(|| json!({}));
        at(
            at(&instances::of(&settings, instance_id, driver), "config"),
            "customModels",
        )
        .clone()
    }

    fn change_model(
        &mut self,
        engine: &Engine,
        action: &str,
        instance_id: &str,
        driver: &str,
        payload: &Json,
    ) {
        if driver.is_empty() {
            return;
        }
        let slug = input_string(payload, "slug").trim().to_owned();
        let saved = self.saved_models(instance_id, driver);
        let (refused, stored) = match action {
            "providerSettings.addModel" => (
                custom_models::refusal(
                    &slug,
                    array_at(&self.provider(instance_id), "models"),
                    &saved,
                ),
                Json::String(slug.clone()),
            ),
            "providerSettings.saveModel" => {
                let draft = self.model_draft.get(instance_id).unwrap_or(&NULL);
                if str_at(draft, "slug") != slug {
                    return;
                }
                let options = array_at(draft, "options");
                (
                    custom_models::problem(options),
                    custom_models::setting(&slug, str_at(draft, "name"), options),
                )
            }
            _ => (String::new(), Json::Null),
        };
        if !refused.is_empty() {
            self.model_error.insert(instance_id.to_owned(), refused);
            self.publish(engine);
            return;
        }
        self.model_error.remove(instance_id);
        let add = action == "providerSettings.addModel";
        let replace = action == "providerSettings.saveModel";
        // What was typed stays until it is saved, and what the user has moved
        // on to by then is theirs to keep.
        let typed = self.model_slug.get(instance_id).cloned();
        let edited = self.model_draft.get(instance_id).cloned();
        if add {
            // A filter would keep the new model out of sight.
            self.model_filter.remove(instance_id);
        } else if !replace && edited.as_ref().is_some_and(|d| str_at(d, "slug") == slug) {
            self.model_draft.remove(instance_id);
        }
        if !add && !replace && self.model_added.get(instance_id) == Some(&slug) {
            self.model_added.remove(instance_id);
        }
        self.publish(engine);
        let (id, added) = (instance_id.to_owned(), slug.clone());
        let done: Saved = Box::new(move |c: &mut ProviderSettings, engine: &Engine, saved| {
            if !saved {
                return;
            }
            if add {
                if c.model_slug.get(&id) == typed.as_ref() {
                    c.model_slug.remove(&id);
                }
                c.model_added.insert(id, added);
            } else if replace && c.model_draft.get(&id) == edited.as_ref() {
                c.model_draft.remove(&id);
            }
            c.publish(engine);
        });
        self.edit_instance(
            engine,
            instance_id,
            move |instance| {
                let mut next = Vec::new();
                let mut listed = false;
                for value in array_at(at(&instance, "config"), "customModels") {
                    if entry_slug(value) != slug {
                        next.push(value.clone());
                    } else if replace {
                        next.push(stored.clone());
                    } else if add {
                        // Another client added it first, perhaps with options.
                        next.push(value.clone());
                        listed = true;
                    }
                }
                if add && !listed {
                    next.push(stored.clone());
                }
                // An emptied list stays stored: it overrides the driver's own
                // `providers` entry.
                let mut config = object_at(&instance, "config");
                config.insert("customModels".into(), Json::Array(next));
                let mut instance = instance.as_object().cloned().unwrap_or_default();
                instance.insert("config".into(), Json::Object(config));
                Json::Object(instance)
            },
            Some(done),
        );
    }

    /// What an entry shows of the instance's configuration.
    pub(super) fn configuration(
        &self,
        result: &mut Map<String, Json>,
        instance_id: &str,
        driver: &str,
    ) {
        let found = drivers::find(driver);
        let custom = !(found.is_some_and(|d| d.built_in) && instance_id == driver);
        let settings = self.shown_settings();
        result.insert("editable".into(), Json::Bool(settings.is_some()));
        result.insert("custom".into(), Json::Bool(custom));
        result.insert(
            "placeholder".into(),
            Json::String(found.map_or(driver, |d| d.label).to_owned()),
        );
        result.insert("pending".into(), Json::Bool(false));
        let instance = settings
            .as_ref()
            .map(|s| instances::of(s, instance_id, driver))
            .unwrap_or_else(|| json!({}));
        let resettable = settings.as_ref().is_some_and(|s| {
            !custom
                && (at(s, "providerInstances").get(instance_id).is_some()
                    || !empty(at(at(s, "providers"), driver)))
        });
        result.insert("resettable".into(), Json::Bool(resettable));
        result.insert("label".into(), json!(str_at(&instance, "displayName")));
        result.insert(
            "accentColor".into(),
            json!(instances::accent(str_at(&instance, "accentColor"))),
        );
        result.insert(
            "fields".into(),
            Json::Array(fields(
                &form_fields(driver, &self.provider(instance_id)),
                &object_at(&instance, "config"),
                self.typed.get(instance_id),
            )),
        );
        let environment = array_at(&instance, "environment");
        let secrets: Vec<Json> = found
            .map(|d| d.variables)
            .unwrap_or_default()
            .iter()
            .map(|variable| {
                let stored = environment
                    .iter()
                    .any(|v| at(v, "name").as_str() == Some(variable.name));
                json!({
                    "name": variable.name,
                    "label": variable.label,
                    "description": variable.description,
                    "placeholder": variable.placeholder,
                    "stored": stored,
                })
            })
            .collect();
        result.insert("secrets".into(), Json::Array(secrets));
        let rows = match self.variables.get(instance_id) {
            Some(draft) => draft.over(&generic_rows(&instance, driver)),
            None => generic_rows(&instance, driver),
        };
        let variables: Vec<Json> = rows
            .iter()
            .enumerate()
            .map(|(index, row)| {
                let secret = secret_reference(at(row, "secret"));
                let redacted = secret.is_none() && super::bool_at(row, "valueRedacted");
                json!({
                    "id": self.row_ids.of(instance_id, &rows, index),
                    "name": str_at(row, "name"),
                    "value": if redacted || secret.is_some() { "" } else { str_at(row, "value") },
                    "sensitive": secret.is_some() || super::bool_at(row, "sensitive"),
                    "redacted": redacted,
                    "invalid": invalid(row),
                    "placeholder": if redacted { STORED_SECRET } else { "value" },
                    "notice": if awaiting(row) { "Enter a new value to rename it or make it plain text." } else { "" },
                    "secret": secret.unwrap_or(Json::Null),
                })
            })
            .collect();
        result.insert("variables".into(), Json::Array(variables));
        // Antigravity takes no custom models.
        let takes_models = driver != "antigravity";
        result.insert("takesModels".into(), Json::Bool(takes_models));
        result.insert(
            "customModels".into(),
            if takes_models {
                custom_models::read(at(at(&instance, "config"), "customModels"))
            } else {
                json!([])
            },
        );
        result.insert("modelPresets".into(), custom_models::presets(driver));
        result.insert(
            "copyFrom".into(),
            custom_models::copyable(array_at(&self.provider(instance_id), "models"), driver),
        );
        result.insert(
            "modelDraft".into(),
            self.model_draft
                .get(instance_id)
                .cloned()
                .unwrap_or(Json::Null),
        );
        result.insert(
            "modelError".into(),
            json!(
                self.model_error
                    .get(instance_id)
                    .cloned()
                    .unwrap_or_default()
            ),
        );
    }

    /// Instances added on the shown environment that it has yet to list.
    pub(super) fn pending_entries(&self, engine: &Engine) -> Vec<Json> {
        let (Some(settings), Some(_)) = (self.shown_settings(), &self.providers) else {
            return Vec::new();
        };
        let mut result = Vec::new();
        for (id, instance) in object_at(&settings, "providerInstances") {
            if !empty(&self.provider(&id)) {
                continue;
            }
            let driver = str_at(&instance, "driver");
            if driver.is_empty() {
                continue;
            }
            let mut provider = Map::new();
            provider.insert("instanceId".into(), Json::String(id.clone()));
            provider.insert("driver".into(), Json::String(driver.into()));
            super::insert_defined(&mut provider, "displayName", at(&instance, "displayName"));
            provider.insert(
                "enabled".into(),
                Json::Bool(at(&instance, "enabled").as_bool().unwrap_or(true)),
            );
            provider.insert("installed".into(), Json::Bool(true));
            let mut row = self.entry(engine, &Json::Object(provider));
            row.insert("headline".into(), json!("Checking provider status"));
            row.insert(
                "detail".into(),
                json!("Waiting for the server to report installation and authentication details."),
            );
            row.insert("pending".into(), Json::Bool(true));
            row.insert("account".into(), Json::Null);
            result.push(Json::Object(row));
        }
        result
    }

    pub(super) fn wizard_entry(&self, engine: &Engine) -> Json {
        let Some(wizard) = self.wizard.as_ref().filter(|_| self.open) else {
            return Json::Null;
        };
        // The ACP Registry is added by searching it.
        let choices: Vec<Json> = drivers::all()
            .iter()
            .filter(|d| d.id != REGISTRY)
            .map(|d| json!({"id": d.id, "label": d.label, "badge": d.badge}))
            .collect();
        let Some(driver) = drivers::find(&wizard.driver) else {
            return Json::Null;
        };
        let identity = wizard
            .identity
            .get(driver.id)
            .cloned()
            .map(Json::Object)
            .unwrap_or_else(|| json!({}));
        let label = match identity.get("label") {
            Some(label) => label.as_str().unwrap_or_default().to_owned(),
            None => driver.label.to_owned(),
        };
        let mut taken = self.taken();
        taken.extend(wizard.refused.iter().cloned());
        let id = match identity.get("instanceId") {
            Some(id) => id.as_str().unwrap_or_default().to_owned(),
            None => drivers::derive_id(driver.id, &label, &taken),
        };
        let config = wizard.config.get(driver.id).cloned().unwrap_or_default();
        // Claude and Codex keep one account per home folder, so a second
        // instance is often a second sign-in to the same account.
        let signed_in = matches!(driver.id, "codex" | "claudeAgent")
            && self.providers.iter().flatten().any(|provider| {
                str_at(provider, "driver") == driver.id
                    && str_at(at(provider, "auth"), "status") == "authenticated"
            });
        let account_note = if signed_in {
            format!(
                "{} already has a {} account signed in. You can still add another.",
                self.label(engine, &self.followed),
                driver.label
            )
        } else {
            String::new()
        };
        json!({
            "step": wizard.step,
            "steps": steps(driver.id, wizard.manual),
            "registry": self.registry_entry(),
            "registryBadge": drivers::find(REGISTRY).map(|d| d.badge).unwrap_or_default(),
            "drivers": choices,
            "driver": driver.id,
            "driverLabel": driver.label,
            "accountNote": account_note,
            "label": label,
            "accentColor": str_at(&identity, "accentColor"),
            "instanceId": id,
            "instanceIdError": if wizard.attempted { drivers::validate_id(&id, &taken) } else { String::new() },
            "fields": fields(&form_fields(driver.id, &self.provider(driver.id)), &config, wizard.refused_fields.get(driver.id)),
            "saving": wizard.saving,
        })
    }
}
