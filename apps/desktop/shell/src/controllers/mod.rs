//! The controllers ported so far, each a desktop-qt NativeController.

pub mod alerts;
pub mod archived_threads;
pub mod attachment_viewer;
pub mod aws_settings;
pub mod background_activity;
pub mod client_activity;
pub mod cluster;
pub mod composer;
pub mod computer_notice;
pub mod connection_health;
pub mod connections;
pub mod desktop_update;
pub mod device_settings;
pub mod diagnostics;
pub mod drafts;
pub mod file_actions;
pub mod flows;
pub mod folders;
pub mod git;
pub mod identity;
pub mod keybindings;
pub mod layout;
pub mod licenses;
pub mod limit_recovery;
pub mod load_balancing;
pub mod mc_plugin;
pub mod menus;
pub mod mermaid;
pub mod navigation;
pub mod notice_stack;
pub mod onboarding;
pub mod palette;
pub mod panel;
pub mod plan;
pub mod plugin;
pub mod preview_automation;
pub mod project_actions;
pub mod project_clone;
pub mod project_mcp_configs;
pub mod project_settings;
pub mod projects;
pub mod provider_notice;
pub mod provider_settings;
pub mod provider_update_notice;
pub mod pull_request_list;
pub mod pull_request_thread;
pub mod quit;
pub mod rewind;
pub mod sandbox_settings;
pub mod saved_environments;
pub mod scheduled_tasks;
pub mod secret_settings;
pub mod server_updates;
pub mod settings;
pub mod settings_scope;
pub mod shell_layouts;
pub mod sidebar;
pub mod slack_settings;
pub mod slow_requests;
pub mod snap_shot;
pub mod snooze_options;
pub mod source_control_settings;
pub mod space;
pub mod stage;
pub mod storage_settings;
pub mod store_reclaim;
pub mod templates;
pub mod terminals;
pub mod text_generation;
pub mod theme;
pub mod thread_error;
pub mod thread_find;
pub mod thread_lineage;
pub mod thread_menu;
pub mod thread_notice;
pub mod threads;
pub mod toasts;
pub mod usage;
pub mod usage_costs;
pub mod usage_prices;
pub mod workspace;
pub mod worktree_setup;

use crate::controller::{Registration, Scope};

/// Every controller the shell runs, as NativeControllerRegistrar lists them.
pub fn registrations() -> Vec<Registration> {
    vec![
        Registration::new::<alerts::AlertController>("alerts", &[], Scope::Shared),
        Registration::new::<archived_threads::ArchivedThreads>(
            "archivedThreads",
            &["archivedThreads"],
            Scope::Window,
        ),
        Registration::new::<attachment_viewer::AttachmentViewer>(
            "attachmentViewer",
            &["attachmentViewer"],
            Scope::Window,
        ),
        Registration::new::<aws_settings::AwsSettings>(
            "awsSettings",
            &["awsSettings"],
            Scope::Window,
        ),
        Registration::new::<background_activity::BackgroundActivity>(
            "backgroundActivity",
            &["backgroundActivity"],
            Scope::Window,
        ),
        Registration::new::<client_activity::ClientActivity>("clientActivity", &[], Scope::Window),
        Registration::new::<cluster::Cluster>("cluster", &["cluster"], Scope::Window),
        Registration::new::<composer::Composer>(
            "composer",
            &["turn", "composer", "modelPicker", "composerStash"],
            Scope::Window,
        ),
        Registration::new::<connection_health::ConnectionHealth>(
            "connectionHealth",
            &["connection"],
            Scope::Shared,
        ),
        Registration::new::<connections::Connections>(
            "connections",
            &["connections"],
            Scope::Window,
        ),
        Registration::new::<saved_environments::SavedEnvironments>(
            "savedEnvironments",
            &["savedEnvironments"],
            Scope::Shared,
        ),
        Registration::new::<desktop_update::DesktopUpdate>(
            "desktopUpdate",
            &["desktopUpdate"],
            Scope::Shared,
        ),
        Registration::new::<device_settings::DeviceSettings>(
            "deviceSettings",
            &["deviceSettings"],
            Scope::Window,
        ),
        Registration::new::<diagnostics::Diagnostics>(
            "diagnostics",
            &["diagnostics"],
            Scope::Window,
        ),
        Registration::new::<drafts::DraftController>("drafts", &["landing"], Scope::Window),
        Registration::new::<file_actions::FileActions>("fileActions", &[], Scope::Window),
        Registration::new::<flows::Flows>("flows", &["flows"], Scope::Window),
        Registration::new::<folders::Folders>("folders", &["folders"], Scope::Window),
        Registration::new::<git::Git>("git", &["git"], Scope::Window),
        Registration::new::<identity::Identity>(
            "identity",
            &["projectIcons", "projectIconPicker", "environmentIcons"],
            Scope::Window,
        ),
        Registration::new::<keybindings::KeybindingController>("keybindings", &[], Scope::Window),
        Registration::new::<layout::Layout>("layout", &["layout"], Scope::Window),
        Registration::new::<licenses::Licenses>("licenses", &["licenses"], Scope::Window),
        Registration::new::<limit_recovery::LimitRecovery>(
            "limitRecovery",
            &["limitRecovery"],
            Scope::Window,
        ),
        Registration::new::<load_balancing::LoadBalancing>(
            "loadBalancing",
            &["loadBalancing"],
            Scope::Window,
        ),
        Registration::new::<mc_plugin::McPlugin>("mcPlugins", &["mcPlugins"], Scope::Shared),
        Registration::new::<menus::Menus>("menus", &["menu", "confirmation"], Scope::Window),
        Registration::new::<mermaid::Mermaid>("mermaid", &[], Scope::Shared),
        Registration::new::<navigation::Navigation>(
            "navigation",
            &["route", navigation::SETTINGS_ROUTE],
            Scope::Window,
        ),
        Registration::new::<notice_stack::NoticeStack>(
            "noticeStack",
            &["noticeStack"],
            Scope::Window,
        ),
        Registration::new::<onboarding::Onboarding>("onboarding", &["onboarding"], Scope::Window),
        Registration::new::<palette::Palette>("palette", &[], Scope::Window),
        Registration::new::<panel::RightPanel>("panel", &["panel"], Scope::Window),
        Registration::new::<plan::Plan>("plan", &[], Scope::Window),
        Registration::new::<plugin::Plugin>("plugins", &["plugins"], Scope::Shared),
        Registration::new::<preview_automation::PreviewAutomation>(
            "previewAutomation",
            &[],
            Scope::Shared,
        ),
        Registration::new::<project_actions::ProjectActions>(
            "projectActions",
            &["projectActions"],
            Scope::Window,
        ),
        Registration::new::<project_clone::ProjectClone>("projectClones", &[], Scope::Window),
        Registration::new::<project_mcp_configs::ProjectMcpConfigs>(
            "projectMcpConfigs",
            &["projectMcpConfigs"],
            Scope::Window,
        ),
        Registration::new::<project_settings::ProjectSettings>(
            "projectSettings",
            &["projectSettings"],
            Scope::Window,
        ),
        Registration::new::<projects::Projects>("projects", &["projectRemoval"], Scope::Window),
        Registration::new::<provider_notice::ProviderNotice>(
            "providerNotice",
            &["providerNotice"],
            Scope::Window,
        ),
        Registration::new::<provider_settings::ProviderSettings>(
            "providerSettings",
            &["providerSettings"],
            Scope::Window,
        ),
        Registration::new::<provider_update_notice::ProviderUpdateNotice>(
            "providerUpdateNotice",
            &["providerUpdates"],
            Scope::Shared,
        ),
        Registration::new::<pull_request_list::PullRequestList>(
            "pullRequestList",
            &["pullRequestList"],
            Scope::Window,
        ),
        Registration::new::<pull_request_thread::PullRequestThread>(
            "pullRequestThread",
            &["pullRequestThread"],
            Scope::Window,
        ),
        Registration::new::<quit::QuitController>("quit", &["quitHint"], Scope::Shared),
        Registration::new::<rewind::Rewind>("rewind", &["rewind"], Scope::Window),
        Registration::new::<sandbox_settings::SandboxSettings>(
            "sandboxSettings",
            &["sandboxSettings"],
            Scope::Window,
        ),
        Registration::new::<secret_settings::SecretSettings>(
            "secretSettings",
            &["secretSettings"],
            Scope::Window,
        ),
        Registration::new::<scheduled_tasks::ScheduledTasks>(
            "scheduledTasks",
            &["scheduledTasks"],
            Scope::Window,
        ),
        Registration::new::<server_updates::ServerUpdates>(
            "serverUpdates",
            &["serverUpdates"],
            Scope::Shared,
        ),
        Registration::new::<settings::SettingsController>("settings", &[], Scope::Shared),
        Registration::new::<settings_scope::SettingsScopeController>(
            "settingsScope",
            &["settingsScope"],
            Scope::Window,
        ),
        Registration::new::<sidebar::Sidebar>(
            "sidebar",
            &["sidebar", "customSnooze"],
            Scope::Window,
        ),
        Registration::new::<slack_settings::SlackSettings>(
            "slackSettings",
            &["slackSettings"],
            Scope::Window,
        ),
        Registration::new::<slow_requests::SlowRequests>(
            "slowRequests",
            &["slowRequests"],
            Scope::Window,
        ),
        Registration::new::<snap_shot::SnapShot>("snapShot", &["snapShot"], Scope::Shared),
        Registration::new::<snooze_options::SnoozeOptions>(
            "snoozeOptions",
            &["snoozeOptions"],
            Scope::Window,
        ),
        Registration::new::<source_control_settings::SourceControlSettings>(
            "sourceControlSettings",
            &["sourceControlSettings"],
            Scope::Window,
        ),
        Registration::new::<space::Space>("space", &["space"], Scope::Window),
        Registration::new::<stage::Stage>("stage", &["stage"], Scope::Window),
        Registration::new::<storage_settings::StorageSettings>(
            "storageSettings",
            &["storageSettings"],
            Scope::Window,
        ),
        Registration::new::<store_reclaim::StoreReclaim>(
            "storeReclaim",
            &["storeReclaim"],
            Scope::Window,
        ),
        Registration::new::<templates::AppTemplates>(
            "appTemplates",
            &["appTemplates"],
            Scope::Window,
        ),
        Registration::new::<terminals::Terminals>("terminals", &[], Scope::Window),
        Registration::new::<text_generation::TextGeneration>(
            "textGeneration",
            &["textGeneration"],
            Scope::Window,
        ),
        Registration::new::<theme::Themes>("theme", &["theme"], Scope::Window),
        Registration::new::<computer_notice::ComputerNotice>(
            "threadComputer",
            &["threadComputer"],
            Scope::Window,
        ),
        Registration::new::<thread_error::ThreadError>(
            "threadError",
            &["threadError"],
            Scope::Window,
        ),
        Registration::new::<thread_find::ThreadFind>("threadFind", &["threadFind"], Scope::Window),
        Registration::new::<thread_lineage::ThreadLineage>(
            "threadLineage",
            &["lineage"],
            Scope::Window,
        ),
        Registration::new::<thread_menu::ThreadMenu>("threadMenu", &[], Scope::Window),
        Registration::new::<thread_notice::ThreadNotice>(
            "threadNotice",
            &["threadNotice"],
            Scope::Window,
        ),
        Registration::new::<threads::ThreadStore>("threads", &[], Scope::Window),
        Registration::new::<toasts::Toasts>("toasts", &["toasts"], Scope::Window),
        Registration::new::<usage::Usage>("usage", &["usage", "usageModel"], Scope::Window),
        Registration::new::<usage_prices::UsagePrices>(
            "usagePrices",
            &["usagePrices"],
            Scope::Window,
        ),
        Registration::new::<workspace::Workspace>("workspace", &["workspace"], Scope::Window),
        Registration::new::<worktree_setup::WorktreeSetup>(
            "worktreeSetup",
            &["worktreeSetup"],
            Scope::Window,
        ),
    ]
}
