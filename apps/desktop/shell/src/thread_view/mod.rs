//! A thread's content as the desktop shows it: desktop-qt's TimelineModel
//! (the conversation's rows), TimelineSummary, AgentsModel (the Agents
//! tab), ThreadPreviews (the browser tabs), DiffModel and ThreadDiff (the
//! diff panel), FileTreeModel and WorkspaceFiles (the files panel),
//! ThreadPullRequests (the Pull requests tab) and PullRequestReview (a
//! review tab), in Rust.
//!
//! Each model is a pure core that takes MC frames and replies and records
//! its row changes, and a thin `QmlObject` over it that is the model QML
//! binds (`ItemModel`) and forwards those changes as Ljós's row signals.

pub mod agents;
pub mod cache;
pub mod command_label;
pub mod diff;
pub mod file_render;
pub mod file_tree;
pub mod find_text;
pub mod preview_history;
pub mod previews;
pub mod pull_request_links;
pub mod pull_request_review;
pub mod pull_requests;
pub mod rows;
pub mod run_stop;
pub mod summary;
pub mod thread_diff;
pub mod time;
pub mod timeline;
pub mod timeline_model;
pub mod turn_agents;
pub mod workspace_files;

use ljos::prelude::Engine;

/// Registers the thread view's types in `HalC2.Shell`, so the bricks can
/// name them (and make the creatable ones, `TimelineModel {}`).
pub fn register(engine: &Engine) {
    engine.register_module(ljos::module!("HalC2.Shell" 1.0 => [
        timeline_model::TimelineModel,
        agents::AgentsModel,
        turn_agents::TurnAgentsObject,
        diff::DiffModel,
        file_tree::FileTreeModel,
        previews::ThreadPreviews,
        pull_requests::ThreadPullRequests,
        pull_request_review::PullRequestReview,
        pull_request_links::LinkPreviews,
        pull_request_links::ThreadLinks,
        thread_diff::ThreadDiff,
        workspace_files::TextLinesModel,
        workspace_files::WorkspaceFiles,
    ]));
}

#[cfg(test)]
mod agents_tests;
#[cfg(test)]
mod timeline_prop;
#[cfg(test)]
mod timeline_tests;
