//! Laws ported from apps/mobile-qt's `tst_SidebarProp.cpp` and
//! `tst_SidebarTreeProp.cpp`: the pure sidebar functions that put a dropped
//! row where the user dropped it.

use std::collections::{HashMap, HashSet};

use hal_c2_shell::sidebar_model::{
    Nullable, OrderAssignment, clamp_thread_preview_count, plan_reorder, plan_writable_reorder,
    reorder_projects, spread_order_keys,
};
use proptest::prelude::*;

/// A section of `count` rows as the list shows it: the first `keyed` with
/// spread order keys, in the slots the section sorts them (pinned rows keyed
/// first, active ones unkeyed first).
fn section(pinned: bool, count: usize, keyed: usize) -> (Vec<String>, HashMap<String, Nullable>) {
    let spread = spread_order_keys(keyed);
    let shown: Vec<String> = (0..count).map(|i| format!("e:r{i}")).collect();
    let keys = shown
        .iter()
        .enumerate()
        .map(|(i, key)| {
            let slot = if pinned {
                Some(i)
            } else {
                i.checked_sub(count - keyed)
            };
            (
                key.clone(),
                slot.filter(|s| *s < keyed).map(|s| spread[s].clone()),
            )
        })
        .collect();
    (shown, keys)
}

/// `shown` stably sorted by `after`: keyed rows first when `pinned`, unkeyed
/// first otherwise, keyed ones by key, unkeyed by their place in `shown`.
fn sorted(shown: &[String], after: &HashMap<String, Nullable>, pinned: bool) -> Vec<String> {
    let mut out = shown.to_vec();
    out.sort_by(|left, right| {
        let (l, r) = (&after[left], &after[right]);
        if l.is_some() != r.is_some() {
            let left_first = if pinned { l.is_some() } else { l.is_none() };
            return if left_first {
                std::cmp::Ordering::Less
            } else {
                std::cmp::Ordering::Greater
            };
        }
        match (l, r) {
            (Some(l), Some(r)) => l.cmp(r),
            _ => std::cmp::Ordering::Equal,
        }
    });
    out
}

/// An order key as the MC writes them: 1 to 3 letters, the last past "a".
fn order_key() -> impl Strategy<Value = String> {
    (1usize..=3).prop_flat_map(|length| {
        let digits: Vec<BoxedStrategy<char>> = (0..length)
            .map(|i| {
                let low = if i + 1 == length { 1u8 } else { 0 };
                (low..26u8).prop_map(|d| (b'a' + d) as char).boxed()
            })
            .collect();
        digits.prop_map(|chars| chars.into_iter().collect::<String>())
    })
}

fn move_row(shown: &[String], from: usize, to: usize) -> Vec<String> {
    let mut ordered = shown.to_vec();
    let row = ordered.remove(from);
    ordered.insert(to, row);
    ordered
}

fn apply(keys: &HashMap<String, Nullable>, plan: &[OrderAssignment]) -> HashMap<String, Nullable> {
    let mut after = keys.clone();
    for assignment in plan {
        after.insert(assignment.key.clone(), Some(assignment.order_key.clone()));
    }
    after
}

proptest! {
    /// "planReorder's keys sort the shown rows as ordered, past the hidden ones"
    #[test]
    fn plan_reorder_keys_sort_the_shown_rows_as_ordered(
        pinned in any::<bool>(),
        count in 1usize..7,
        keyed_seed in any::<usize>(),
        hidden in proptest::collection::vec(order_key(), 0..4),
        from_seed in any::<usize>(),
        to_seed in any::<usize>(),
    ) {
        let keyed = keyed_seed % (count + 1);
        let (shown, mut keys) = section(pinned, count, keyed);
        let mut used: HashSet<String> = keys.values().flatten().cloned().collect();
        for (i, key) in hidden.into_iter().enumerate() {
            prop_assume!(!used.contains(&key));
            used.insert(key.clone());
            keys.insert(format!("e:h{i}"), Some(key));
        }
        let ordered = move_row(&shown, from_seed % count, to_seed % count);
        let moved = &shown[from_seed % count];

        let plan = plan_reorder(&ordered, &keys, moved);
        let mut assigned = HashSet::new();
        for assignment in &plan {
            prop_assert!(assigned.insert(assignment.key.clone()), "{} assigned twice", assignment.key);
        }
        let after = apply(&keys, &plan);
        // No two rows share a key.
        let mut seen = HashSet::new();
        for key in after.values().flatten() {
            prop_assert!(seen.insert(key.clone()), "two rows hold {key}");
        }
        prop_assert_eq!(sorted(&shown, &after, pinned), ordered);
    }

    /// "planWritableReorder writes only the writable rows, and what it
    /// writes sorts as dropped"
    #[test]
    fn plan_writable_reorder_writes_only_writable_rows(
        pinned in any::<bool>(),
        count in 1usize..7,
        keyed_seed in any::<usize>(),
        writable_flags in proptest::collection::vec(any::<bool>(), 6),
        every_row in any::<bool>(),
        from_seed in any::<usize>(),
        to_seed in any::<usize>(),
    ) {
        let keyed = keyed_seed % (count + 1);
        let (shown, keys) = section(pinned, count, keyed);
        let writable: HashSet<String> = if every_row {
            shown.iter().cloned().collect()
        } else {
            shown.iter().zip(&writable_flags).filter(|(_, w)| **w).map(|(k, _)| k.clone()).collect()
        };
        let ordered = move_row(&shown, from_seed % count, to_seed % count);
        let moved = &shown[from_seed % count];

        let planned = plan_writable_reorder(&ordered, &keys, moved, &writable, !pinned);
        if every_row {
            // With every row writable it is plan_reorder.
            prop_assert_eq!(planned.clone(), Some(plan_reorder(&ordered, &keys, moved)));
        }
        let Some(planned) = planned else { return Ok(()) };
        for assignment in &planned {
            prop_assert!(writable.contains(&assignment.key), "wrote {}", assignment.key);
        }
        let after = apply(&keys, &planned);
        prop_assert_eq!(sorted(&shown, &after, pinned), ordered);
    }

    /// "the dragged folder lands above the target when dragged up, below it
    /// when dragged down" and the folder laws of `reorderProjects`.
    #[test]
    fn reorder_projects_keeps_the_folders_and_groups_the_dragged_ones(
        count in 0usize..8,
        dragged_flags in proptest::collection::vec(any::<bool>(), 8),
        target_flags in proptest::collection::vec(any::<bool>(), 8),
        shuffle in any::<u64>(),
    ) {
        let mut order: Vec<String> = (0..count).map(|i| format!("k{i}")).collect();
        // A deterministic shuffle of the stored order.
        let mut state = shuffle | 1;
        for i in (1..order.len()).rev() {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            order.swap(i, (state % (i as u64 + 1)) as usize);
        }
        let pick = |flags: &[bool]| -> Vec<String> {
            order.iter().enumerate().filter(|(i, _)| flags[*i]).map(|(_, k)| k.clone()).collect()
        };
        let dragged = pick(&dragged_flags);
        let target = pick(&target_flags);

        let next = reorder_projects(&order, &dragged, &target);

        // The folders stay, once each.
        let mut a = next.clone();
        let mut b = order.clone();
        a.sort();
        b.sort();
        prop_assert_eq!(a, b);
        // The others keep their order.
        let rest = |v: &[String]| -> Vec<String> {
            v.iter().filter(|k| !dragged.contains(k)).cloned().collect()
        };
        prop_assert_eq!(rest(&next), rest(&order));
        let subset = dragged.iter().all(|k| target.contains(k));
        if dragged.is_empty() || target.is_empty() || subset {
            prop_assert_eq!(&next, &order);
        }
        let disjoint = !dragged.iter().any(|k| target.contains(k));
        if !dragged.is_empty() && !target.is_empty() && disjoint {
            // The dragged folders sit together, in their order, next to a
            // target folder.
            let at: Vec<usize> = dragged.iter().map(|k| next.iter().position(|n| n == k).unwrap()).collect();
            prop_assert!(at.windows(2).all(|w| w[1] == w[0] + 1), "dragged folders are apart: {next:?}");
            let in_order: Vec<String> = order.iter().filter(|k| dragged.contains(k)).cloned().collect();
            prop_assert_eq!(&dragged, &in_order);
            // Beside the target's first folder: after it when the drag came
            // from above it (a dragged folder preceded it), before it otherwise.
            let (first, last) = (at[0], at[at.len() - 1]);
            let anchor = order.iter().position(|k| target.contains(k)).unwrap();
            let downward = dragged.iter().any(|k| order.iter().position(|o| o == k).unwrap() < anchor);
            let landed = next.iter().position(|n| *n == order[anchor]).unwrap();
            if downward {
                prop_assert_eq!(first, landed + 1, "not dropped after {}: {:?}", &order[anchor], &next);
            } else {
                prop_assert_eq!(last + 1, landed, "not dropped before {}: {:?}", &order[anchor], &next);
            }
        }
    }

    /// "clampThreadPreviewCount": saturates to 1..15, as `std::clamp` does.
    #[test]
    fn the_preview_count_clamps_to_one_through_fifteen(count in -1000i64..1000) {
        let clamped = clamp_thread_preview_count(count);
        prop_assert_eq!(clamped, count.clamp(1, 15));
    }
}
