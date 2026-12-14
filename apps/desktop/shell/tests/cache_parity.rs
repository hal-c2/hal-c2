//! Port of desktop-qt's tst_LocalCache.cpp `aCopyWithARowItCannotReadIsDropped`,
//! which tests/cache.rs had no counterpart for.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::cache::{self, Cursor, Entity, LocalCache, Thread, ThreadUpdate};
use serde_json::{Map, Value, json};

fn fields(value: Value) -> Map<String, Value> {
    value.as_object().cloned().unwrap_or_default()
}

fn entity(kind: &str, id: &str, run: Option<i64>) -> Entity {
    Entity {
        kind: kind.into(),
        id: id.into(),
        fields: fields(json!({"id": id, "text": id})),
        run,
    }
}

fn copy(key: &str, offset: i64) -> ThreadUpdate {
    ThreadUpdate {
        key: key.into(),
        cursor: Cursor {
            handle: "log-1".into(),
            offset,
            floor: None,
        },
        replace: true,
        put: vec![
            entity("run", "run-1", None),
            entity("turn-item", "a", Some(1)),
            entity("turn-item", "b", Some(1)),
        ],
        gone: vec![],
    }
}

fn load(cache: &LocalCache, key: &str) -> Thread {
    let found = Rc::new(RefCell::new(None));
    let slot = found.clone();
    cache.load_thread(key, move |thread| *slot.borrow_mut() = Some(thread));
    cache.drain();
    found.borrow_mut().take().expect("drain runs the reply")
}

fn ids(thread: &Thread) -> Vec<String> {
    let mut found: Vec<String> = thread.entities.iter().map(|e| e.id.clone()).collect();
    found.sort();
    found
}

#[test]
fn a_copy_with_a_row_it_cannot_read_is_dropped() {
    let dir = tempfile::tempdir().unwrap();
    let key = "env-a:thread-1";
    let other = "env-a:thread-2";
    {
        let cache = LocalCache::open(Some(dir.path()));
        cache.store_thread(copy(key, 10));
        cache.store_thread(copy(other, 10));
        cache.drain();
    }
    let db = rusqlite::Connection::open(dir.path().join(cache::FILE)).unwrap();
    db.execute_batch(
        "UPDATE entities SET json = '{\"id\": \"a\", \"text' \
         WHERE thread = 'env-a:thread-1' AND id = 'a'",
    )
    .unwrap();
    drop(db);

    let cache = LocalCache::open(Some(dir.path()));
    assert!(!load(&cache, key).found());
    cache.drain();

    // Gone from the file, not only skipped.
    let db = rusqlite::Connection::open(dir.path().join(cache::FILE)).unwrap();
    let (threads, entities): (i64, i64) = db
        .query_row(
            "SELECT (SELECT count(*) FROM threads WHERE key = 'env-a:thread-1'), \
             (SELECT count(*) FROM entities WHERE thread = 'env-a:thread-1')",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!((threads, entities), (0, 0));
    drop(db);

    // The other thread's copy is untouched, and a snapshot makes a copy again.
    assert_eq!(load(&cache, other).cursor.offset, 10);
    cache.store_thread(copy(key, 14));
    assert_eq!(ids(&load(&cache, key)), ["a", "b", "run-1"]);
}
