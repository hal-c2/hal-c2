//! The MCP app host (`mcp_app::host::Host`) against a model of its
//! documents: any order of reloads, messages from the document showing and
//! from ones it replaced, and the shell's answers, early or late. Nothing a
//! replaced document sends, nor an answer to what it asked, reaches the app
//! or closes it (#30387); each request is answered at most once; the tool
//! call reaches each document once, after it initialized; full screen is
//! only asked for with the user's tap behind it (#18548); and requests in
//! flight stay bounded.

use std::collections::HashSet;

use hal_c2_shell::mcp_app::host::{Effect, Host, MAX_PENDING, Request};
use proptest::prelude::*;
use serde_json::{Map, Value as Json, json};

#[derive(Clone, Debug)]
enum Op {
    Reload,
    /// A message from the document `age` reloads back (0: the one showing).
    Receive {
        age: u8,
        message: Message,
    },
    /// The shell answers request `id`, asked by the document `age` back.
    Answer {
        age: u8,
        id: u8,
        ok: bool,
    },
}

#[derive(Clone, Debug)]
enum Message {
    Initialize { id: u8 },
    Initialized,
    CallTool { id: u8 },
    FullScreen { id: u8, tapped: bool },
    Teardown,
    Size { height: u16 },
}

fn message() -> impl Strategy<Value = Message> {
    prop_oneof![
        (0u8..24).prop_map(|id| Message::Initialize { id }),
        Just(Message::Initialized),
        (0u8..24).prop_map(|id| Message::CallTool { id }),
        (0u8..24, any::<bool>()).prop_map(|(id, tapped)| Message::FullScreen { id, tapped }),
        Just(Message::Teardown),
        (0u16..2000).prop_map(|height| Message::Size { height }),
    ]
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        1 => Just(Op::Reload),
        6 => (0u8..3, message()).prop_map(|(age, message)| Op::Receive { age, message }),
        3 => (0u8..3, 0u8..24, any::<bool>()).prop_map(|(age, id, ok)| Op::Answer { age, id, ok }),
    ]
}

fn wire(message: &Message) -> Json {
    match message {
        Message::Initialize { id } => json!({"jsonrpc": "2.0", "id": id, "method": "ui/initialize",
            "params": {"appCapabilities": {"availableDisplayModes": ["inline", "fullscreen"]}}}),
        Message::Initialized => json!({"jsonrpc": "2.0", "method": "ui/notifications/initialized"}),
        Message::CallTool { id } => json!({"jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": {"name": "add_tax_line", "arguments": {}}}),
        Message::FullScreen { id, .. } => json!({"jsonrpc": "2.0", "id": id,
            "method": "ui/request-display-mode", "params": {"mode": "fullscreen"}}),
        Message::Teardown => {
            json!({"jsonrpc": "2.0", "method": "ui/notifications/request-teardown"})
        }
        Message::Size { height } => {
            json!({"jsonrpc": "2.0", "method": "ui/notifications/size-changed",
            "params": {"height": height}})
        }
    }
}

fn context() -> Map<String, Json> {
    let mut context = Map::new();
    context.insert("theme".into(), json!("light"));
    context.insert("displayMode".into(), json!("inline"));
    context.insert(
        "availableDisplayModes".into(),
        json!(["inline", "fullscreen"]),
    );
    context
}

/// What the model knows of the document showing.
#[derive(Default)]
struct Model {
    generation: u64,
    initialized: bool,
    tool_call_sent: bool,
    /// Requests asked and not answered.
    pending: HashSet<String>,
}

fn method(effect: &Effect) -> Option<&str> {
    match effect {
        Effect::Post(message) => message.get("method").and_then(Json::as_str),
        _ => None,
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(256))]

    #[test]
    fn a_replaced_document_is_never_heard(ops in prop::collection::vec(op(), 1..80)) {
        let mut host = Host::new();
        let mut model = Model::default();
        host.set_tool_call(json!({"cart": "c-1"}), Some(json!({"content": []})));
        let context = context();
        for op in ops {
            match op {
                Op::Reload => {
                    model = Model { generation: host.reload(), ..Model::default() };
                    prop_assert_eq!(host.pending(), 0);
                }
                Op::Receive { age, message } => {
                    let generation = model.generation.saturating_sub(u64::from(age));
                    let stale = generation != model.generation;
                    let tapped = matches!(message, Message::FullScreen { tapped: true, .. });
                    let effects = host.receive(generation, &wire(&message), tapped, &context);
                    if stale {
                        prop_assert!(effects.is_empty(), "a replaced document was heard: {:?}", effects);
                        continue;
                    }
                    for effect in &effects {
                        if let Effect::Ask { id, request } = effect {
                            prop_assert!(model.pending.insert(id.to_string()), "{} asked twice", id);
                            if let Request::DisplayMode { mode } = request {
                                prop_assert!(mode != "fullscreen" || tapped, "full screen without a tap");
                            }
                        }
                        if method(effect) == Some("ui/notifications/tool-input") {
                            prop_assert!(model.initialized || matches!(message, Message::Initialized));
                            prop_assert!(!model.tool_call_sent, "the tool call was sent twice");
                            model.tool_call_sent = true;
                        }
                    }
                    if let Message::FullScreen { tapped: false, .. } = message {
                        let asked = effects.iter().any(|e| matches!(e, Effect::Ask { .. }));
                        prop_assert!(!asked, "full screen was asked for without a tap: {:?}", effects);
                    }
                    if let Message::Teardown = message {
                        prop_assert_eq!(&effects, &vec![Effect::Teardown]);
                    }
                    if let Message::Initialized = message {
                        model.initialized = true;
                        prop_assert!(model.tool_call_sent, "the initialized app has no tool call");
                    }
                }
                Op::Answer { age, id, ok } => {
                    let generation = model.generation.saturating_sub(u64::from(age));
                    let id = json!(id);
                    let result = if ok { Ok(json!({})) } else { Err("no".to_owned()) };
                    let effects = host.answer(generation, &id, result);
                    let expected = generation == model.generation && model.pending.remove(&id.to_string());
                    prop_assert_eq!(effects.len(), usize::from(expected));
                    if let Some(Effect::Post(answer)) = effects.first() {
                        prop_assert_eq!(&answer["id"], &id);
                    }
                }
            }
            prop_assert!(host.pending() <= MAX_PENDING);
            prop_assert_eq!(host.pending(), model.pending.len());
            prop_assert_eq!(host.generation(), model.generation);
        }
    }
}
