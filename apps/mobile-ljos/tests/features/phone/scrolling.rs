//! The phone's long thread, every turn loaded (timeline/scrolling-and-links,
//! mobile-qt's ScrollingSteps): nothing earlier is offered at its top.

use ljos::prelude::Value as Lv;

use crate::harness::Steps;
use crate::phone::PhoneWorld;
use crate::steps::local_cache::every_turn_loaded;
use crate::steps::stream::{read, sent_since};
use crate::world::World;
use crate::{expect, fail};

/// The frames sent before the step that is checked.
#[derive(Default)]
struct Sent(usize);

fn real(world: &World, item: ljos::ObjectId, name: &str) -> f64 {
    match PhoneWorld::read(world, item, name) {
        Lv::Real(r) => r,
        Lv::Int(n) => f64::from(n),
        _ => 0.0,
    }
}

pub fn register(steps: &mut Steps) {
    steps.step("every turn of the thread is loaded", |world, _, _| {
        world.open()?;
        let sent = every_turn_loaded(world)?;
        world.part::<Sent>().0 = sent;
        Ok(())
    });
    steps.step("no way to load earlier turns is offered", |world, _, _| {
        expect!(
            !read(world, |t| t.has_earlier())?,
            "the thread still has earlier turns"
        );
        // The phone's rows, up to their top.
        let list = world.item("timelineRows")?;
        let (width, height) = (real(world, list, "width"), real(world, list, "height"));
        let (x, y) = match world.engine().invoke_by_name(
            list,
            "mapToItem",
            &[Lv::Null, Lv::from(width / 2.0), Lv::from(height / 2.0)],
        ) {
            Ok(Lv::Point(point)) => (point.x, point.y),
            other => fail!("no point for the rows: {other:?}"),
        };
        let mut tries = 0;
        // At the top of what is loaded, as the brick reads it (originY,
        // which earlier rows move above zero).
        let at_top = |w: &World| {
            PhoneWorld::flag(w, list, "atYBeginning")
                || real(w, list, "contentY") <= real(w, list, "originY") + 1.0
        };
        while !at_top(world) {
            tries += 1;
            expect!(
                tries <= 30,
                "the view never reached the top; it is at {} from {} of {}",
                real(world, list, "contentY"),
                real(world, list, "originY"),
                real(world, list, "contentHeight")
            );
            world.wheel(x, y, 8.0)?;
            world.advance(50)?;
        }
        world.sync()?;
        let from = world.part::<Sent>().0;
        let asked = sent_since(world, from, "more");
        expect!(
            asked.is_empty(),
            "the MC was asked for earlier turns there are none of"
        );
        expect!(
            !world
                .find("loadingEarlier")
                .is_some_and(|item| PhoneWorld::flag(world, item, "visible")),
            "the thread says earlier turns are loading"
        );
        Ok(())
    });
}
