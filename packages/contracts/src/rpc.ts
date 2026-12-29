import { SecretReference, SecretSourceCheckResult } from "./secretReference.ts";
import { OrchestrationDispatchCommandError } from "./orchestration.ts";
import * as Schema from "effect/Schema";
import * as Rpc from "effect/unstable/rpc/Rpc";
import * as RpcGroup from "effect/unstable/rpc/RpcGroup";
import { FolderPath, NonNegativeInt } from "./baseSchemas.ts";
import {
  McpAppCallToolInput,
  McpAppCallToolResult,
  McpAppReadResourceInput,
  McpAppReadResourceResult,
  McpAppRequestError,
  McpAppToolInfo,
  McpAppToolInfoInput,
  McpAppUpdateModelContextInput,
} from "./mcpApps.ts";
import {
  ProviderAuthCancelInput,
  ProviderAuthCompleteInput,
  ProviderAuthState,
  ProviderAuthStartInput,
  ProviderAuthRespondInput,
  ProviderChatGptMoveInput,
  ProviderInstallCancelInput,
  ProviderInstallState,
  ProviderSetupError,
  ProviderSetupInput,
} from "./providerSetup.ts";

import {
  AcpRegistryAcceptUrlAuthInput,
  AcpRegistryAcceptUrlAuthResult,
  AcpRegistryDeleteSessionInput,
  AcpRegistryDeleteSessionResult,
  AcpRegistryDisableProviderInput,
  AcpRegistryDisableProviderResult,
  AcpRegistryImportSessionInput,
  AcpRegistryImportSessionResult,
  AcpRegistryListSessionsInput,
  AcpRegistryListSessionsResult,
  AcpRegistryListProvidersInput,
  AcpRegistryListProvidersResult,
  AcpRegistryLogoutInput,
  AcpRegistryLogoutResult,
  AcpRegistryManagedBinaryUninstallInput,
  AcpRegistryManagedBinaryUninstallResult,
  AcpRegistryOperationError,
  AcpRegistryPrepareInput,
  AcpRegistryPrepareResult,
  AcpRegistrySearchInput,
  AcpRegistrySearchResult,
  AcpRegistrySetProviderInput,
  AcpRegistrySetProviderResult,
} from "./acpRegistry.ts";
import { ExternalLauncherError, LaunchEditorInput } from "./editor.ts";
import {
  AuthAccessStreamError,
  AuthAccessStreamEvent,
  EnvironmentAuthorizationError,
} from "./auth.ts";
import {
  BackgroundPolicySnapshot,
  ClientActivityReportInput,
  HostPowerSnapshot,
} from "./background.ts";
import {
  FilesLocalPathError,
  FilesLocalPathInput,
  FilesLocalPathResult,
  FilesystemBrowseInput,
  FilesystemBrowseResult,
  FilesystemBrowseError,
} from "./filesystem.ts";
import {
  AgentSessionImportInput,
  AgentSessionImportProjectChangedError,
  AgentSessionImportProjectNotFoundError,
  AgentSessionImportResult,
  AgentSessionScanInput,
  AgentSessionScanResult,
  AgentSessionScanError,
} from "./agentSessions.ts";
import {
  AssetAccessError,
  AssetCreateUrlInput,
  AssetCreateUrlResult,
  AttachmentCreateUploadUrlInput,
  AttachmentCreateUploadUrlResult,
  AttachmentDeleteInput,
  AttachmentUploadSigningKeyError,
} from "./assets.ts";
import {
  PersistChatAttachmentsError,
  PersistChatAttachmentsInput,
  PersistChatAttachmentsResult,
} from "./chatAttachment.ts";
import {
  OrchestrationGetFullThreadDiffError,
  OrchestrationGetTurnDiffError,
} from "./checkpointDiff.ts";
import {
  WorktreeSetupCancelInput,
  WorktreeSetupCancelResult,
  WorktreeSetupRetryInput,
  WorktreeSetupRetryResult,
  WorktreeSetupStreamEvent,
  WorktreeSetupSubscribeInput,
} from "./worktreeSetup.ts";
import {
  GitActionProgressEvent,
  VcsSwitchRefInput,
  VcsSwitchRefResult,
  GitCommandError,
  VcsCreateRefInput,
  VcsCreateRefResult,
  VcsCreateWorktreeInput,
  VcsCreateWorktreeResult,
  VcsInitInput,
  VcsListRefsInput,
  VcsListRefsResult,
  GitManagerServiceError,
  GitPreparePullRequestThreadInput,
  GitPreparePullRequestThreadResult,
  VcsPullInput,
  GitPullRequestRefInput,
  VcsPullResult,
  VcsRemoveWorktreeInput,
  GitResolvePullRequestResult,
  GitRunStackedActionInput,
  VcsStatusInput,
  VcsStatusResult,
  VcsStatusStreamEvent,
} from "./git.ts";
import {
  ReviewBranchCommitsInput,
  ReviewBranchCommitsResult,
  ReviewCommitDiffInput,
  ReviewCommitDiffResult,
  ReviewCommitError,
  ReviewCommitLinkInput,
  ReviewCommitLinkResult,
  ReviewDiffFileContentsInput,
  ReviewDiffFileContentsResult,
  ReviewDiffPreviewError,
  ReviewDiffPreviewInput,
  ReviewDiffPreviewResult,
} from "./review.ts";
import { KeybindingsConfigError } from "./keybindings.ts";
import {
  OrchestrationSearchThreadsError,
  OrchestrationSearchThreadsInput,
  OrchestrationSearchThreadsResult,
} from "./orchestration.ts";
import {
  ProviderUploadFeedbackError,
  ProviderUploadFeedbackInput,
  ProviderUploadFeedbackResult,
} from "./provider.ts";
import { ProviderInstanceId, ProviderInstanceMutation } from "./providerInstance.ts";
import {
  PullRequestActionInput,
  PullRequestActivity,
  PullRequestCommentInput,
  PullRequestCommentUpdateInput,
  PullRequestDetail,
  PullRequestPreview,
  PullRequestChecks,
  PullRequestDiffFileContentsInput,
  PullRequestDiffFileContentsResult,
  PullRequestFilesViewedResult,
  PullRequestInvalidateInput,
  PullRequestChangeBreakdown,
  PullRequestListInput,
  PullRequestListResult,
  PullRequestListStatsInput,
  PullRequestListStatsResult,
  PullRequestOperationError,
  PullRequestReactionInput,
  PullRequestRef,
  PullRequestReportStateInput,
  PullRequestRoutingResult,
  PullRequestRoutingIdentityInput,
  PullRequestRoutingIdentityResult,
  PullRequestStack,
  PullRequestLinkedThreadsResult,
  PullRequestSummary,
  PullRequestReviewerCandidateList,
  PullRequestReviewerCandidatesInput,
  PullRequestReviewerRequestInput,
  PullRequestLabelCandidateList,
  PullRequestReferenceCandidateList,
  PullRequestReferenceCandidatesInput,
  PullRequestLabelChangeInput,
  PullRequestSetFilesViewedInput,
  PullRequestSubmitReviewInput,
  PullRequestThreadCommentsInput,
  PullRequestThreadCommentsResult,
  PullRequestThreadReplyInput,
  PullRequestThreadResolutionInput,
  PullRequestUnavailableError,
  PullRequestUpdateInput,
} from "./pullRequest.ts";
import {
  ClusterError,
  ClusterInvite,
  ClusterInviteInput,
  ClusterJoinInput,
  ClusterReconnectInput,
  ClusterRemoveInput,
  ClusterStatus,
  ClusterSwitchInput,
  ClusterUpdateResult,
} from "./cluster.ts";
import { InvalidPushRegistration, PushRegistrationInput } from "./push.ts";
import {
  ORCHESTRATION_V2_WS_METHODS,
  OrchestrationGetWorkflowScriptError,
  OrchestrationV2DispatchCommandError,
  OrchestrationV2GetShellSnapshotError,
  OrchestrationV2GetThreadProjectionError,
  OrchestrationV2RpcSchemas,
  OrchestrationV2SearchThreadError,
  OrchestrationV2ThreadLaunchError,
} from "./orchestrationV2.ts";
import {
  ProjectListEntriesError,
  ProjectListEntriesInput,
  ProjectListEntriesResult,
  ProjectListIgnoredFilesInput,
  ProjectListIgnoredFilesResult,
  ProjectReadFileError,
  ProjectReadFileInput,
  ProjectReadFileResult,
  ProjectSearchContentsError,
  ProjectSearchContentsInput,
  ProjectSearchContentsResult,
  ProjectSearchEntriesError,
  ProjectSearchEntriesInput,
  ProjectSearchEntriesResult,
  ProjectWriteFileError,
  ProjectWriteFileInput,
  ProjectWriteFileResult,
} from "./project.ts";
import {
  TerminalAttachInput,
  TerminalAttachStreamEvent,
  TerminalClearInput,
  TerminalCloseInput,
  TerminalError,
  TerminalEvent,
  TerminalListResult,
  TerminalMetadataStreamEvent,
  TerminalOpenInput,
  TerminalResizeInput,
  TerminalRestartInput,
  TerminalSessionSnapshot,
  TerminalThreadInput,
  TerminalWriteInput,
} from "./terminal.ts";
import {
  DiscoveredLocalServerList,
  ConfiguredLocalServerUrls,
  PreviewCloseInput,
  PreviewError,
  PreviewEvent,
  PreviewForwardError,
  PreviewForwardInput,
  PreviewForwardResult,
  PreviewStopLocalServerError,
  PreviewStopLocalServerInput,
  PreviewListInput,
  PreviewListResult,
  PreviewNavigateInput,
  PreviewOpenInput,
  PreviewRefreshInput,
  PreviewReportStatusInput,
  PreviewResizeInput,
  PreviewSessionSnapshot,
} from "./preview.ts";
import {
  DeviceActionInput,
  DeviceCloseInput,
  DeviceConfigureInput,
  DeviceDetail,
  DeviceDetailInput,
  DeviceEasAccount,
  DeviceEasAccountInput,
  DeviceError,
  DeviceListInput,
  SshDeviceHostConfig,
  DeviceHostSummary,
  DeviceOpenInput,
  DeviceServiceState,
  DeviceSession,
  DeviceShutdownInput,
  DeviceSimlockIdentity,
  DeviceSimlockIdentityInput,
} from "./device.ts";
import {
  PreviewAutomationError,
  PreviewAutomationHost,
  PreviewAutomationHostFocus,
  PreviewAutomationResponse,
  PreviewAutomationStreamEvent,
} from "./previewAutomation.ts";
import {
  ServerConfigStreamEvent,
  DesktopUpdateCommitInput,
  ServerConfig,
  ServerProviderUpdateError,
  ServerProviderUpdateInput,
  ServerLifecycleStreamEvent,
  ServerRemoveKeybindingInput,
  ServerRemoveKeybindingResult,
  ServerProviderUpdatedPayload,
  ServerPrepareTriageError,
  ServerPrepareTriageInput,
  ServerPrepareTriageResult,
  ServerSelfUpdateError,
  ServerSelfUpdateInput,
  ServerSelfUpdateProgressEvent,
  ServerSelfUpdateResult,
  ServerTraceDiagnosticsResult,
  ServerProcessDiagnosticsResult,
  ServerOpenShellOperationError,
  ServerOpenShellOperationInput,
  OpenShellOperationState,
  ServerOpenShellStatus,
  ServerOpenShellStatusError,
  ServerProcessResourceHistoryInput,
  ServerProcessResourceHistoryResult,
  ServerSignalProcessInput,
  ServerSignalProcessResult,
  ServerUpsertKeybindingInput,
  ServerUpsertKeybindingResult,
} from "./server.ts";
import {
  DesktopUpdateControlMessage,
  DesktopUpdateStatusReport,
  HostResourcesSnapshot,
  ResourceTelemetryHistory,
  ResourceTelemetryHistoryInput,
  ResourceTelemetryRetryResult,
  ResourceTelemetrySnapshot,
} from "./resourceTelemetry.ts";
import {
  UsageLimitSourceError,
  ProviderConsumeResetCreditInput,
  ProviderConsumeResetCreditResult,
} from "./providerUsageLimits.ts";
import { UsagePricing, UsageReadError, UsageSummary, UsageSummaryInput } from "./usage.ts";
import {
  ServerSettings,
  ServerSettingsError,
  ServerSettingsPatch,
  StoreReclaimError,
  StoreSpaceStatus,
} from "./settings.ts";
import {
  ScheduledTaskDeleteInput,
  ScheduledTaskDeleteResult,
  ScheduledTaskError,
  ScheduledTaskListInput,
  ScheduledTaskListResult,
  ScheduledTaskRunNowInput,
  ScheduledTaskRunNowResult,
  ScheduledTaskSetEnabledInput,
  ScheduledTaskUpsertInput,
  ScheduledTaskMutationResult,
  ScheduledTaskWebhookDeliveriesResult,
  ScheduledTaskWebhookInput,
  ScheduledTaskWebhookUrlResult,
  ScheduledTaskRotateWebhookTokenInput,
} from "./scheduledTask.ts";
import { MermaidRenderInput, MermaidRenderResult } from "./mermaid.ts";
import {
  SpaceBlockDeleteInput,
  SpaceBlockDeleteResult,
  SpaceBlockInsertInput,
  SpaceBlockMoveInput,
  SpaceBlockResult,
  SpaceBlockEditTableInput,
  SpaceBlockResolveConflictInput,
  SpaceBlockSetCheckedInput,
  SpaceBlockUpdateInput,
  SpaceCommentAddInput,
  SpaceCommentRef,
  SpaceImageAddInput,
  SpaceImageDeleteResult,
  SpaceImageGenerateInput,
  SpaceImageGenerationError,
  SpaceImageProvidersResult,
  SpaceImageRef,
  SpaceImageResult,
  SpaceCommentResult,
  SpaceCreateInput,
  SpaceDeckAgentResult,
  SpaceDeckAskAgentInput,
  SpaceDeckCreateFromPageInput,
  SpaceDeckCreateInput,
  SpaceDeckAgentRef,
  SpaceDeckDeleteResult,
  SpaceDeckPublishInput,
  SpaceDeckPublishResult,
  SpaceDeckRef,
  SpaceDeckRenameInput,
  SpaceDeckResult,
  SpaceDeckUnpublishResult,
  SpaceDeleteInput,
  SpaceDeleteResult,
  SpaceDeadLinksInput,
  SpaceDeadLinksResult,
  SpaceError,
  SpaceListInput,
  SpaceListResult,
  SpacePageCreateFromThreadInput,
  SpacePageCreateInput,
  SpacePageDeleteResult,
  SpacePageExportMarkdownResult,
  SpacePageHistoryInput,
  SpacePageHistoryResult,
  SpacePageLinksResult,
  SpacePagePublishInput,
  SpacePagePublishResult,
  SpacePageUnpublishResult,
  SpacePageImportMarkdownInput,
  SpacePageCopyInput,
  SpacePageOpenFileInput,
  SpacePageOpenFileResult,
  SpaceFilesListResult,
  SpaceFilesProjectInput,
  SpaceFileOpenInput,
  SpaceFileOpenResult,
  SpaceFilesScanInput,
  SpaceFilesScanResult,
  SpacePageMoveInput,
  SpacePageRef,
  SpacePresenceStreamEvent,
  SpacePresenceSubscribeInput,
  SpacePresenceUpdateInput,
  SpacePresenceUpdateResult,
  SpacePageRenameInput,
  SpacePageResult,
  SpacePageScheduleSetEnabledInput,
  SpacePageScheduleSetInput,
  SpacePageVersionContent,
  SpacePageVersionRef,
  SpacePageAskAgentInput,
  SpacePageAgentRef,
  SpacePageAgentTarget,
  SpacePageAgentTargetInput,
  SpacePageAgentResult,
  SpacePageDismissAgentResult,
  SpaceRenameInput,
  SpaceResult,
  SpaceSearchInput,
  SpaceSearchResult,
  SpaceBlockVisualizeInput,
  SpaceChartError,
  SpaceSlideDeleteInput,
  SpaceSlideDeleteResult,
  SpaceSlideInsertInput,
  SpaceSlideMoveInput,
  SpaceSlideResult,
  SpaceSlideUpdateInput,
  SpaceTextGenerationError,
} from "./space.ts";
import {
  FlowAck,
  FlowCreateInput,
  FlowDeleteInput,
  FlowDuplicateInput,
  FlowEdgeConnectInput,
  FlowEdgeConnectResult,
  FlowEdgeDisconnectInput,
  FlowEdgeRefused,
  FlowGrantInput,
  FlowHeld,
  FlowIdResult,
  FlowMermaidInput,
  FlowMermaidResult,
  FlowNodeAddInput,
  FlowNodeAddResult,
  FlowNodeMoveInput,
  FlowNodeRemoveInput,
  FlowNodeResetInput,
  FlowNodeTypesInput,
  FlowNodeTypesResult,
  FlowNodeTypeUnknown,
  FlowNodeUpdateInput,
  FlowNotFound,
  FlowRenameInput,
  FlowResetInput,
  FlowRevokeInput,
  FlowRunCancelInput,
  FlowRunDecideInput,
  FlowRunNowInput,
  FlowRunNowResult,
  FlowRunValueInput,
  FlowRunValueResult,
  FlowSetEnabledInput,
  FlowSetKeepTriggerValuesInput,
} from "./flow.ts";
import {
  ProjectCloneActionInput,
  ProjectCloneActionResult,
  ProjectCloneListEvent,
  ProjectCloneStartInput,
  ProjectCloneStartResult,
  ProjectCloneSubscribeInput,
} from "./projectClone.ts";
import {
  SourceControlCloneRepositoryInput,
  SourceControlCloneRepositoryResult,
  SourceControlDiscoveryResult,
  SourceControlPublishRepositoryInput,
  SourceControlPublishRepositoryResult,
  SourceControlRepositoryError,
  SourceControlRepositoryInfo,
  SourceControlRepositoryLookupInput,
} from "./sourceControl.ts";
import { VcsError } from "./vcs.ts";
import {
  Project,
  ProjectCreateNewError,
  ProjectCreateNewInput,
  ProjectCreateNewResult,
  ProjectMutation,
  ProjectMutationError,
} from "./project.ts";

export const WS_METHODS = {
  // Project registry methods
  projectsList: "projects.list",
  projectsAdd: "projects.add",
  projectsRemove: "projects.remove",
  projectsListEntries: "projects.listEntries",
  projectsListIgnoredFiles: "projects.listIgnoredFiles",
  projectsReadFile: "projects.readFile",
  projectsSearchContents: "projects.searchContents",
  projectsSearchEntries: "projects.searchEntries",
  projectsWriteFile: "projects.writeFile",
  projectsMutate: "projects.mutate",
  projectsCreateNew: "projects.createNew",

  // Shell methods
  shellOpenInEditor: "shell.openInEditor",

  // Filesystem methods
  filesystemBrowse: "filesystem.browse",
  filesLocalPath: "files.localPath",
  agentSessionsScan: "agentSessions.scan",
  agentSessionsImport: "agentSessions.import",
  assetsCreateUrl: "assets.createUrl",
  assetsPersistChatAttachments: "assets.persistChatAttachments",
  attachmentsCreateUploadUrl: "attachments.createUploadUrl",
  attachmentsDelete: "attachments.delete",

  // Provider methods
  // MCP Apps methods
  mcpAppsCallTool: "mcpApps.callTool",
  mcpAppsToolInfo: "mcpApps.toolInfo",
  mcpAppsReadResource: "mcpApps.readResource",
  mcpAppsUpdateModelContext: "mcpApps.updateModelContext",

  providerUploadFeedback: "provider.uploadFeedback",
  providerAuthStart: "provider.auth.start",
  providerConsumeResetCredit: "provider.consumeResetCredit",
  providerAuthComplete: "provider.auth.complete",
  providerAuthRespond: "provider.auth.respond",
  providerAuthCancel: "provider.auth.cancel",
  providerAuthLogout: "provider.auth.logout",
  providerAuthSubscribe: "provider.auth.subscribe",
  providerChatGptMove: "provider.chatgpt.move",
  providerInstallStart: "provider.install.start",
  providerInstallCancel: "provider.install.cancel",
  providerInstallSubscribe: "provider.install.subscribe",
  providerInstallRemove: "provider.install.remove",

  // VCS methods
  vcsPull: "vcs.pull",
  vcsRefreshStatus: "vcs.refreshStatus",
  vcsListRefs: "vcs.listRefs",
  vcsCreateWorktree: "vcs.createWorktree",
  vcsRemoveWorktree: "vcs.removeWorktree",
  vcsCreateRef: "vcs.createRef",
  vcsSwitchRef: "vcs.switchRef",
  vcsInit: "vcs.init",

  // Git workflow methods
  gitRunStackedAction: "git.runStackedAction",
  gitResolvePullRequest: "git.resolvePullRequest",
  gitPreparePullRequestThread: "git.preparePullRequestThread",

  // Review methods
  reviewGetDiffPreview: "review.getDiffPreview",
  reviewGetDiffFileContents: "review.getDiffFileContents",
  reviewGetBranchCommits: "review.getBranchCommits",
  reviewGetCommitDiff: "review.getCommitDiff",
  reviewGetCommitLink: "review.getCommitLink",

  // Terminal methods
  terminalOpen: "terminal.open",
  terminalAttach: "terminal.attach",
  terminalWrite: "terminal.write",
  terminalResize: "terminal.resize",
  terminalClear: "terminal.clear",
  terminalRestart: "terminal.restart",
  terminalClose: "terminal.close",
  terminalList: "terminal.list",

  // Preview methods
  previewOpen: "preview.open",
  previewNavigate: "preview.navigate",
  previewResize: "preview.resize",
  previewRefresh: "preview.refresh",
  previewClose: "preview.close",
  previewList: "preview.list",
  previewForward: "preview.forward",
  previewStopLocalServer: "preview.stopLocalServer",
  previewReportStatus: "preview.reportStatus",
  previewAutomationConnect: "previewAutomation.connect",
  previewAutomationRespond: "previewAutomation.respond",
  previewAutomationFocusHost: "previewAutomation.focusHost",

  // Device methods
  deviceConfigure: "device.configure",
  deviceList: "device.list",
  deviceTestHost: "device.testHost",
  deviceEasAccount: "device.easAccount",
  deviceSimlockIdentity: "device.simlockIdentity",
  deviceOpen: "device.open",
  deviceClose: "device.close",
  deviceShutdown: "device.shutdown",
  deviceDetail: "device.detail",
  deviceAction: "device.action",

  // Server meta
  serverProbe: "server.probe",
  serverGetConfig: "server.getConfig",
  serverRefreshProviders: "server.refreshProviders",
  serverCheckSecretSource: "server.checkSecretSource",
  serverUpdateProvider: "server.updateProvider",
  serverUpdateServer: "server.updateServer",
  serverUpdateServerWithProgress: "server.updateServerWithProgress",
  serverCommitDesktopUpdate: "server.commitDesktopUpdate",
  serverUpsertKeybinding: "server.upsertKeybinding",
  serverRemoveKeybinding: "server.removeKeybinding",
  serverGetSettings: "server.getSettings",
  serverUpdateSettings: "server.updateSettings",
  serverDiscoverSourceControl: "server.discoverSourceControl",
  serverSearchAcpRegistry: "server.searchAcpRegistry",
  serverPrepareAcpRegistryAgent: "server.prepareAcpRegistryAgent",
  serverUninstallAcpRegistryManagedBinary: "server.uninstallAcpRegistryManagedBinary",
  serverAcceptAcpRegistryUrlAuth: "server.acceptAcpRegistryUrlAuth",
  serverPrepareTriage: "server.prepareTriage",
  serverListAcpRegistrySessions: "server.listAcpRegistrySessions",
  serverImportAcpRegistrySession: "server.importAcpRegistrySession",
  serverDeleteAcpRegistrySession: "server.deleteAcpRegistrySession",
  serverListAcpRegistryProviders: "server.listAcpRegistryProviders",
  serverSetAcpRegistryProvider: "server.setAcpRegistryProvider",
  serverDisableAcpRegistryProvider: "server.disableAcpRegistryProvider",
  serverLogoutAcpRegistry: "server.logoutAcpRegistry",
  serverGetTraceDiagnostics: "server.getTraceDiagnostics",
  serverGetProcessDiagnostics: "server.getProcessDiagnostics",
  serverGetOpenShellStatus: "server.getOpenShellStatus",
  serverRunOpenShellOperation: "server.runOpenShellOperation",
  serverSubscribeOpenShellOperation: "server.subscribeOpenShellOperation",
  serverGetHostResources: "server.getHostResources",
  serverGetProcessResourceHistory: "server.getProcessResourceHistory",
  serverGetResourceTelemetryHistory: "server.getResourceTelemetryHistory",
  serverRetryResourceTelemetry: "server.retryResourceTelemetry",
  serverSignalProcess: "server.signalProcess",
  serverReportClientActivity: "server.reportClientActivity",
  serverReportHostPowerState: "server.reportHostPowerState",
  serverReportDesktopUpdateStatus: "server.reportDesktopUpdateStatus",
  serverGetBackgroundPolicy: "server.getBackgroundPolicy",
  serverReclaimStoreSpace: "server.reclaimStoreSpace",
  serverDismissStoreReclaim: "server.dismissStoreReclaim",
  serverGetUsageSummary: "server.getUsageSummary",
  serverRefreshUsageRates: "server.refreshUsageRates",

  // Scheduled tasks
  scheduledTasksList: "scheduledTasks.list",
  scheduledTasksSubscribe: "scheduledTasks.subscribe",
  scheduledTasksUpsert: "scheduledTasks.upsert",
  scheduledTasksSetEnabled: "scheduledTasks.setEnabled",
  scheduledTasksDelete: "scheduledTasks.delete",
  scheduledTasksRunNow: "scheduledTasks.runNow",
  scheduledTasksListWebhookDeliveries: "scheduledTasks.listWebhookDeliveries",
  scheduledTasksWebhookUrl: "scheduledTasks.webhookUrl",
  scheduledTasksRotateWebhookToken: "scheduledTasks.rotateWebhookToken",

  // Spaces and their pages (read through the `spaces` and `space:<id>` streams)
  spaceList: "space.list",
  spaceCreate: "space.create",
  spaceRename: "space.rename",
  spaceDelete: "space.delete",
  spacePageCreate: "space.page.create",
  spacePageRename: "space.page.rename",
  spacePageMove: "space.page.move",
  spacePageTrash: "space.page.trash",
  spacePageRestore: "space.page.restore",
  spacePageDelete: "space.page.delete",
  spacePagePublish: "space.page.publish",
  spacePageUnpublish: "space.page.unpublish",
  spacePageExportMarkdown: "space.page.exportMarkdown",
  spacePageImportMarkdown: "space.page.importMarkdown",
  spacePageCopy: "space.page.copy",
  spacePageOpenFile: "space.page.openFile",
  spacePageSyncFile: "space.page.syncFile",
  spaceFilesList: "space.files.list",
  spaceFilesOpen: "space.files.open",
  spaceFilesScan: "space.files.scan",
  spacePageCreateFromThread: "space.page.createFromThread",
  spacePageHistory: "space.page.history",
  spacePageVersion: "space.page.version",
  spacePageRestoreVersion: "space.page.restoreVersion",
  spaceSearch: "space.search",
  spacePageLinks: "space.page.links",
  spaceLinksDead: "space.links.dead",
  spacePageAskAgent: "space.page.askAgent",
  spacePageAgentTarget: "space.page.agentTarget",
  spacePageStopAgent: "space.page.stopAgent",
  spacePageDismissAgent: "space.page.dismissAgent",
  spacePageScheduleSet: "space.page.schedule.set",
  spacePageScheduleSetEnabled: "space.page.schedule.setEnabled",
  spacePageScheduleRunNow: "space.page.schedule.runNow",
  spacePageScheduleRemove: "space.page.schedule.remove",
  spaceBlockInsert: "space.block.insert",
  spaceBlockUpdate: "space.block.update",
  spaceBlockResolveConflict: "space.block.resolveConflict",
  spaceBlockSetChecked: "space.block.setChecked",
  spaceBlockEditTable: "space.block.editTable",
  spaceBlockMove: "space.block.move",
  spaceBlockDelete: "space.block.delete",
  spaceBlockVisualize: "space.block.visualize",
  spaceCommentAdd: "space.comment.add",
  spaceCommentResolve: "space.comment.resolve",
  spaceCommentReopen: "space.comment.reopen",
  spaceDeckCreate: "space.deck.create",
  spaceDeckCreateFromPage: "space.deck.createFromPage",
  spaceDeckRename: "space.deck.rename",
  spaceDeckTrash: "space.deck.trash",
  spaceDeckRestore: "space.deck.restore",
  spaceDeckDelete: "space.deck.delete",
  spaceDeckPublish: "space.deck.publish",
  spaceDeckUnpublish: "space.deck.unpublish",
  spaceDeckAskAgent: "space.deck.askAgent",
  spaceDeckStopAgent: "space.deck.stopAgent",
  spaceDeckDismissAgent: "space.deck.dismissAgent",
  spaceSlideInsert: "space.slide.insert",
  spaceSlideUpdate: "space.slide.update",
  spaceSlideMove: "space.slide.move",
  spaceSlideDelete: "space.slide.delete",
  spaceImageAdd: "space.image.add",
  spaceImageGenerate: "space.image.generate",
  spaceImageTrash: "space.image.trash",
  spaceImageRestore: "space.image.restore",
  spaceImageDelete: "space.image.delete",
  spaceImageProviders: "space.image.providers",
  spacePresenceUpdate: "space.presence.update",

  // Flows: graphs of nodes (read through the `flows` and `flow:<id>` streams)
  flowNodeTypes: "flow.nodeTypes",
  flowCreate: "flow.create",
  flowRename: "flow.rename",
  flowDelete: "flow.delete",
  flowSetEnabled: "flow.setEnabled",
  flowSetKeepTriggerValues: "flow.setKeepTriggerValues",
  flowNodeAdd: "flow.node.add",
  flowNodeUpdate: "flow.node.update",
  flowNodeMove: "flow.node.move",
  flowNodeRemove: "flow.node.remove",
  flowEdgeConnect: "flow.edge.connect",
  flowEdgeDisconnect: "flow.edge.disconnect",
  flowRunNow: "flow.runNow",
  flowRunCancel: "flow.run.cancel",
  flowRunDecide: "flow.run.decide",
  flowRunValue: "flow.run.value",
  flowMermaid: "flow.mermaid",
  // A plugin's flows: the way back from the user's changes, and a copy of their own
  flowNodeReset: "flow.node.reset",
  flowReset: "flow.reset",
  flowDuplicate: "flow.duplicate",
  flowGrant: "flow.grant",
  flowRevoke: "flow.revoke",

  // Mermaid diagrams, drawn by the MC for every client
  mermaidRender: "mermaid.render",

  // The cluster of this person's machines (MCs only)
  clusterStatus: "cluster.status",
  clusterInvite: "cluster.invite",
  clusterJoin: "cluster.join",
  clusterRemove: "cluster.remove",
  clusterSwitch: "cluster.switch",
  clusterReconnect: "cluster.reconnect",
  clusterUpdate: "cluster.update",

  // Agent push to the calling client's UnifiedPush endpoint (MCs only)
  registerPush: "hal-c2.registerPush",
  unregisterPush: "hal-c2.unregisterPush",

  // Pull request methods
  pullRequestsList: "pullRequests.list",
  pullRequestsListStats: "pullRequests.listStats",
  pullRequestsSummary: "pullRequests.summary",
  pullRequestsRouting: "pullRequests.routing",
  pullRequestsRoutingIdentity: "pullRequests.routingIdentity",
  pullRequestsStack: "pullRequests.stack",
  pullRequestsLinkedThreads: "pullRequests.linkedThreads",
  pullRequestsDetail: "pullRequests.detail",
  pullRequestsPreview: "pullRequests.preview",
  pullRequestsChecks: "pullRequests.checks",
  pullRequestsActivity: "pullRequests.activity",
  pullRequestsThreadComments: "pullRequests.threadComments",
  pullRequestsChangeBreakdown: "pullRequests.changeBreakdown",
  pullRequestsDiffFileContents: "pullRequests.diffFileContents",
  pullRequestsFilesViewed: "pullRequests.filesViewed",
  pullRequestsSetFilesViewed: "pullRequests.setFilesViewed",
  pullRequestsRunAction: "pullRequests.runAction",
  pullRequestsUpdate: "pullRequests.update",
  pullRequestsComment: "pullRequests.comment",
  pullRequestsUpdateComment: "pullRequests.updateComment",
  pullRequestsSubmitReview: "pullRequests.submitReview",
  pullRequestsReplyToThread: "pullRequests.replyToThread",
  pullRequestsSetThreadResolution: "pullRequests.setThreadResolution",
  pullRequestsSetReaction: "pullRequests.setReaction",
  pullRequestsInvalidate: "pullRequests.invalidate",
  pullRequestsReportState: "pullRequests.reportState",
  pullRequestsSubscribeRefreshes: "pullRequests.subscribeRefreshes",
  pullRequestsReviewerCandidates: "pullRequests.reviewerCandidates",
  pullRequestsRequestReviewers: "pullRequests.requestReviewers",
  pullRequestsLabelCandidates: "pullRequests.labelCandidates",
  pullRequestsReferenceCandidates: "pullRequests.referenceCandidates",
  pullRequestsSetLabels: "pullRequests.setLabels",

  // Source control methods
  sourceControlLookupRepository: "sourceControl.lookupRepository",
  sourceControlCloneRepository: "sourceControl.cloneRepository",
  sourceControlPublishRepository: "sourceControl.publishRepository",
  projectCloneStart: "projectClone.start",
  projectCloneCancel: "projectClone.cancel",
  projectCloneRetry: "projectClone.retry",
  subscribeProjectClones: "subscribeProjectClones",

  // Streaming subscriptions
  subscribeVcsStatus: "subscribeVcsStatus",
  subscribeWorktreeSetup: "subscribeWorktreeSetup",
  subscribeSpacePresence: "subscribeSpacePresence",
  worktreeSetupCancel: "worktreeSetup.cancel",
  worktreeSetupRetry: "worktreeSetup.retry",
  subscribeTerminalEvents: "subscribeTerminalEvents",
  subscribeTerminalMetadata: "subscribeTerminalMetadata",
  subscribePreviewEvents: "subscribePreviewEvents",
  subscribeDiscoveredLocalServers: "subscribeDiscoveredLocalServers",
  subscribeDeviceState: "subscribeDeviceState",
  subscribeServerConfig: "subscribeServerConfig",
  subscribeServerLifecycle: "subscribeServerLifecycle",
  subscribeAuthAccess: "subscribeAuthAccess",
  subscribeBackgroundPolicy: "subscribeBackgroundPolicy",
  subscribeResourceTelemetry: "subscribeResourceTelemetry",
  subscribeDesktopUpdateControl: "subscribeDesktopUpdateControl",
} as const;

const WsServerUpsertKeybindingRpc = Rpc.make(WS_METHODS.serverUpsertKeybinding, {
  payload: ServerUpsertKeybindingInput,
  success: ServerUpsertKeybindingResult,
  error: Schema.Union([KeybindingsConfigError, EnvironmentAuthorizationError]),
});

const WsServerRemoveKeybindingRpc = Rpc.make(WS_METHODS.serverRemoveKeybinding, {
  payload: ServerRemoveKeybindingInput,
  success: ServerRemoveKeybindingResult,
  error: Schema.Union([KeybindingsConfigError, EnvironmentAuthorizationError]),
});

const WsServerProbeRpc = Rpc.make(WS_METHODS.serverProbe, {
  payload: Schema.Struct({}),
  success: Schema.Struct({}),
  error: EnvironmentAuthorizationError,
});

const WsServerGetConfigRpc = Rpc.make(WS_METHODS.serverGetConfig, {
  payload: Schema.Struct({}),
  success: ServerConfig,
  error: Schema.Union([KeybindingsConfigError, ServerSettingsError, EnvironmentAuthorizationError]),
});

const WsServerRefreshProvidersRpc = Rpc.make(WS_METHODS.serverRefreshProviders, {
  payload: Schema.Struct({
    /**
     * When supplied, only refresh this specific provider instance. When
     * omitted, refresh all configured instances — the legacy `refresh()`
     * behaviour retained for transports that still dispatch untargeted
     * refreshes.
     */
    instanceId: Schema.optional(ProviderInstanceId),
    cwd: Schema.optional(FolderPath),
    /** Explicit user request: bypass HAL-C2-owned caches and rediscover models.
     * Background status refreshes must not open agent sessions. */
    refreshModels: Schema.optional(Schema.Boolean),
    /** The user opened a model picker: check the model manifest for new models, and read
     * providers again only when it changed. Answers no providers (a changed list arrives
     * as any other change does), so send it only to servers with `modelCatalogRefresh`. */
    modelCatalogOnly: Schema.optional(Schema.Boolean),
    /** The user checked for updates: read every provider's newest release again, past the
     * MC's hour of cache, without probing the providers. Answers once they are read, so
     * send it only to servers with `providerVersionCheck`. */
    latestVersionsOnly: Schema.optional(Schema.Boolean),
    /** Read secret references again; unlocking a vault can prompt on the host, so only
     * explicit user refreshes ask. */
    reloadSecrets: Schema.optional(Schema.Boolean),
  }),
  success: ServerProviderUpdatedPayload,
  error: Schema.Union([EnvironmentAuthorizationError, ProviderSetupError]),
});

const WsServerCheckSecretSourceRpc = Rpc.make(WS_METHODS.serverCheckSecretSource, {
  payload: Schema.Struct({ source: SecretReference }),
  success: SecretSourceCheckResult,
  error: EnvironmentAuthorizationError,
});

const WsServerUpdateProviderRpc = Rpc.make(WS_METHODS.serverUpdateProvider, {
  payload: ServerProviderUpdateInput,
  success: ServerProviderUpdatedPayload,
  error: Schema.Union([ServerProviderUpdateError, EnvironmentAuthorizationError]),
});

const ProviderSetupRpcError = Schema.Union([ProviderSetupError, EnvironmentAuthorizationError]);

const WsProviderConsumeResetCreditRpc = Rpc.make(WS_METHODS.providerConsumeResetCredit, {
  payload: ProviderConsumeResetCreditInput,
  success: ProviderConsumeResetCreditResult,
  error: Schema.Union([ProviderSetupError, UsageLimitSourceError, EnvironmentAuthorizationError]),
});

const WsProviderAuthStartRpc = Rpc.make(WS_METHODS.providerAuthStart, {
  payload: ProviderAuthStartInput,
  success: ProviderAuthState,
  error: ProviderSetupRpcError,
});

const WsProviderAuthRespondRpc = Rpc.make(WS_METHODS.providerAuthRespond, {
  payload: ProviderAuthRespondInput,
  success: ProviderAuthState,
  error: ProviderSetupRpcError,
});

const WsProviderAuthCompleteRpc = Rpc.make(WS_METHODS.providerAuthComplete, {
  payload: ProviderAuthCompleteInput,
  success: ProviderAuthState,
  error: ProviderSetupRpcError,
});

const WsProviderChatGptMoveRpc = Rpc.make(WS_METHODS.providerChatGptMove, {
  payload: ProviderChatGptMoveInput,
  success: ProviderChatGptMoveInput,
  error: ProviderSetupRpcError,
});

const WsProviderAuthCancelRpc = Rpc.make(WS_METHODS.providerAuthCancel, {
  payload: ProviderAuthCancelInput,
  success: ProviderAuthState,
  error: ProviderSetupRpcError,
});

const WsProviderAuthLogoutRpc = Rpc.make(WS_METHODS.providerAuthLogout, {
  payload: ProviderSetupInput,
  success: ProviderAuthState,
  error: ProviderSetupRpcError,
});

const WsProviderAuthSubscribeRpc = Rpc.make(WS_METHODS.providerAuthSubscribe, {
  payload: ProviderSetupInput,
  success: ProviderAuthState,
  error: ProviderSetupRpcError,
  stream: true,
});

const WsProviderInstallStartRpc = Rpc.make(WS_METHODS.providerInstallStart, {
  payload: ProviderSetupInput,
  success: ProviderInstallState,
  error: ProviderSetupRpcError,
});

const WsProviderInstallCancelRpc = Rpc.make(WS_METHODS.providerInstallCancel, {
  payload: ProviderInstallCancelInput,
  success: ProviderInstallState,
  error: ProviderSetupRpcError,
});

const WsProviderInstallSubscribeRpc = Rpc.make(WS_METHODS.providerInstallSubscribe, {
  payload: ProviderSetupInput,
  success: ProviderInstallState,
  error: ProviderSetupRpcError,
  stream: true,
});

const WsProviderInstallRemoveRpc = Rpc.make(WS_METHODS.providerInstallRemove, {
  payload: ProviderSetupInput,
  success: ProviderInstallState,
  error: ProviderSetupRpcError,
});

const WsServerUpdateServerRpc = Rpc.make(WS_METHODS.serverUpdateServer, {
  payload: ServerSelfUpdateInput,
  success: ServerSelfUpdateResult,
  error: Schema.Union([ServerSelfUpdateError, EnvironmentAuthorizationError]),
});

const WsServerUpdateServerWithProgressRpc = Rpc.make(WS_METHODS.serverUpdateServerWithProgress, {
  payload: ServerSelfUpdateInput,
  success: ServerSelfUpdateProgressEvent,
  error: Schema.Union([ServerSelfUpdateError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsServerCommitDesktopUpdateRpc = Rpc.make(WS_METHODS.serverCommitDesktopUpdate, {
  payload: DesktopUpdateCommitInput,
  success: ServerSelfUpdateResult,
  error: Schema.Union([ServerSelfUpdateError, EnvironmentAuthorizationError]),
});

const WsServerGetSettingsRpc = Rpc.make(WS_METHODS.serverGetSettings, {
  payload: Schema.Struct({}),
  success: ServerSettings,
  error: Schema.Union([ServerSettingsError, EnvironmentAuthorizationError]),
});

const WsServerUpdateSettingsRpc = Rpc.make(WS_METHODS.serverUpdateSettings, {
  payload: Schema.Struct({
    patch: ServerSettingsPatch,
    providerInstanceMutation: Schema.optionalKey(ProviderInstanceMutation),
  }),
  success: ServerSettings,
  error: Schema.Union([ServerSettingsError, EnvironmentAuthorizationError]),
});

const WsServerDiscoverSourceControlRpc = Rpc.make(WS_METHODS.serverDiscoverSourceControl, {
  payload: Schema.Struct({}),
  success: SourceControlDiscoveryResult,
  error: EnvironmentAuthorizationError,
});

const WsServerSearchAcpRegistryRpc = Rpc.make(WS_METHODS.serverSearchAcpRegistry, {
  payload: AcpRegistrySearchInput,
  success: AcpRegistrySearchResult,
  error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
});

const WsServerPrepareAcpRegistryAgentRpc = Rpc.make(WS_METHODS.serverPrepareAcpRegistryAgent, {
  payload: AcpRegistryPrepareInput,
  success: AcpRegistryPrepareResult,
  error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
});

const WsServerUninstallAcpRegistryManagedBinaryRpc = Rpc.make(
  WS_METHODS.serverUninstallAcpRegistryManagedBinary,
  {
    payload: AcpRegistryManagedBinaryUninstallInput,
    success: AcpRegistryManagedBinaryUninstallResult,
    error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
  },
);

const WsServerAcceptAcpRegistryUrlAuthRpc = Rpc.make(WS_METHODS.serverAcceptAcpRegistryUrlAuth, {
  payload: AcpRegistryAcceptUrlAuthInput,
  success: AcpRegistryAcceptUrlAuthResult,
  error: EnvironmentAuthorizationError,
});

const WsServerPrepareTriageRpc = Rpc.make(WS_METHODS.serverPrepareTriage, {
  payload: ServerPrepareTriageInput,
  success: ServerPrepareTriageResult,
  error: Schema.Union([ServerPrepareTriageError, EnvironmentAuthorizationError]),
});

const WsServerListAcpRegistrySessionsRpc = Rpc.make(WS_METHODS.serverListAcpRegistrySessions, {
  payload: AcpRegistryListSessionsInput,
  success: AcpRegistryListSessionsResult,
  error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
});

const WsServerImportAcpRegistrySessionRpc = Rpc.make(WS_METHODS.serverImportAcpRegistrySession, {
  payload: AcpRegistryImportSessionInput,
  success: AcpRegistryImportSessionResult,
  error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
});

const WsServerDeleteAcpRegistrySessionRpc = Rpc.make(WS_METHODS.serverDeleteAcpRegistrySession, {
  payload: AcpRegistryDeleteSessionInput,
  success: AcpRegistryDeleteSessionResult,
  error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
});

const WsServerListAcpRegistryProvidersRpc = Rpc.make(WS_METHODS.serverListAcpRegistryProviders, {
  payload: AcpRegistryListProvidersInput,
  success: AcpRegistryListProvidersResult,
  error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
});

const WsServerSetAcpRegistryProviderRpc = Rpc.make(WS_METHODS.serverSetAcpRegistryProvider, {
  payload: AcpRegistrySetProviderInput,
  success: AcpRegistrySetProviderResult,
  error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
});

const WsServerDisableAcpRegistryProviderRpc = Rpc.make(
  WS_METHODS.serverDisableAcpRegistryProvider,
  {
    payload: AcpRegistryDisableProviderInput,
    success: AcpRegistryDisableProviderResult,
    error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
  },
);

const WsServerLogoutAcpRegistryRpc = Rpc.make(WS_METHODS.serverLogoutAcpRegistry, {
  payload: AcpRegistryLogoutInput,
  success: AcpRegistryLogoutResult,
  error: Schema.Union([AcpRegistryOperationError, EnvironmentAuthorizationError]),
});

const WsServerGetTraceDiagnosticsRpc = Rpc.make(WS_METHODS.serverGetTraceDiagnostics, {
  payload: Schema.Struct({}),
  success: ServerTraceDiagnosticsResult,
  error: EnvironmentAuthorizationError,
});

const WsServerGetProcessDiagnosticsRpc = Rpc.make(WS_METHODS.serverGetProcessDiagnostics, {
  payload: Schema.Struct({}),
  success: ServerProcessDiagnosticsResult,
  error: EnvironmentAuthorizationError,
});

const WsServerGetOpenShellStatusRpc = Rpc.make(WS_METHODS.serverGetOpenShellStatus, {
  payload: Schema.Struct({}),
  success: ServerOpenShellStatus,
  error: Schema.Union([ServerOpenShellStatusError, EnvironmentAuthorizationError]),
});

const WsServerRunOpenShellOperationRpc = Rpc.make(WS_METHODS.serverRunOpenShellOperation, {
  payload: ServerOpenShellOperationInput,
  success: OpenShellOperationState,
  error: Schema.Union([ServerOpenShellOperationError, EnvironmentAuthorizationError]),
});

// The operation running or last run, at once and on every step: the openShell shape.
const WsServerSubscribeOpenShellOperationRpc = Rpc.make(
  WS_METHODS.serverSubscribeOpenShellOperation,
  {
    payload: Schema.Struct({}),
    success: OpenShellOperationState,
    error: EnvironmentAuthorizationError,
    stream: true,
  },
);

const WsServerGetHostResourcesRpc = Rpc.make(WS_METHODS.serverGetHostResources, {
  payload: Schema.Struct({}),
  success: HostResourcesSnapshot,
  error: EnvironmentAuthorizationError,
});

const WsServerGetProcessResourceHistoryRpc = Rpc.make(WS_METHODS.serverGetProcessResourceHistory, {
  payload: ServerProcessResourceHistoryInput,
  success: ServerProcessResourceHistoryResult,
  error: EnvironmentAuthorizationError,
});

const WsServerGetResourceTelemetryHistoryRpc = Rpc.make(
  WS_METHODS.serverGetResourceTelemetryHistory,
  {
    payload: ResourceTelemetryHistoryInput,
    success: ResourceTelemetryHistory,
    error: EnvironmentAuthorizationError,
  },
);

const WsServerRetryResourceTelemetryRpc = Rpc.make(WS_METHODS.serverRetryResourceTelemetry, {
  payload: Schema.Struct({}),
  success: ResourceTelemetryRetryResult,
  error: EnvironmentAuthorizationError,
});

const WsServerGetUsageSummaryRpc = Rpc.make(WS_METHODS.serverGetUsageSummary, {
  payload: UsageSummaryInput,
  success: UsageSummary,
  error: Schema.Union([EnvironmentAuthorizationError, UsageReadError]),
});

/**
 * Refetches the model rate table ahead of its daily TTL, so a model released
 * since the last fetch gets priced. The next usage summary uses the new table.
 */
const WsServerRefreshUsageRatesRpc = Rpc.make(WS_METHODS.serverRefreshUsageRates, {
  payload: Schema.Struct({}),
  success: UsagePricing,
  error: EnvironmentAuthorizationError,
});

const WsServerSignalProcessRpc = Rpc.make(WS_METHODS.serverSignalProcess, {
  payload: ServerSignalProcessInput,
  success: ServerSignalProcessResult,
  error: EnvironmentAuthorizationError,
});

const ClusterRpcError = Schema.Union([ClusterError, EnvironmentAuthorizationError]);

const WsClusterStatusRpc = Rpc.make(WS_METHODS.clusterStatus, {
  payload: Schema.Struct({}),
  success: ClusterStatus,
  error: ClusterRpcError,
});

const WsClusterInviteRpc = Rpc.make(WS_METHODS.clusterInvite, {
  payload: ClusterInviteInput,
  success: ClusterInvite,
  error: ClusterRpcError,
});

/** Joins the MC to the cluster of the machine the invite is from; answers the new status. */
const WsClusterJoinRpc = Rpc.make(WS_METHODS.clusterJoin, {
  payload: ClusterJoinInput,
  success: ClusterStatus,
  error: ClusterRpcError,
});

/** Stops every member admitting `id`; answers the new status. */
const WsClusterRemoveRpc = Rpc.make(WS_METHODS.clusterRemove, {
  payload: ClusterRemoveInput,
  success: ClusterStatus,
  error: ClusterRpcError,
});

/**
 * Switches the member `id` off, kept but cut off from every member with its threads gone
 * from the sidebar, or back on; answers the new status.
 */
const WsClusterSwitchRpc = Rpc.make(WS_METHODS.clusterSwitch, {
  payload: ClusterSwitchInput,
  success: ClusterStatus,
  error: ClusterRpcError,
});

/** Tries the member `id` again at once and often, after it was found offline; answers the status. */
const WsClusterReconnectRpc = Rpc.make(WS_METHODS.clusterReconnect, {
  payload: ClusterReconnectInput,
  success: ClusterStatus,
  error: ClusterRpcError,
});

/**
 * Has every connected member on another HAL-C2 version update to the one this MC runs,
 * taking the release from it. Fails with `not_a_release` on an MC run from a checkout.
 */
const WsClusterUpdateRpc = Rpc.make(WS_METHODS.clusterUpdate, {
  payload: Schema.Struct({}),
  success: ClusterUpdateResult,
  error: ClusterRpcError,
});

/**
 * Registers the calling client's UnifiedPush endpoint for agent alerts, replacing what its
 * session registered before. Revoking the client drops it.
 */
const WsRegisterPushRpc = Rpc.make(WS_METHODS.registerPush, {
  payload: PushRegistrationInput,
  success: Schema.Struct({}),
  error: Schema.Union([InvalidPushRegistration, EnvironmentAuthorizationError]),
});

/** Drops the calling client's push registration, if it has one. */
const WsUnregisterPushRpc = Rpc.make(WS_METHODS.unregisterPush, {
  payload: Schema.Struct({}),
  success: Schema.Struct({}),
  error: EnvironmentAuthorizationError,
});

const WsServerReportClientActivityRpc = Rpc.make(WS_METHODS.serverReportClientActivity, {
  payload: ClientActivityReportInput,
  error: EnvironmentAuthorizationError,
});

const WsServerReportHostPowerStateRpc = Rpc.make(WS_METHODS.serverReportHostPowerState, {
  payload: HostPowerSnapshot,
  error: EnvironmentAuthorizationError,
});

// The desktop app that started the MC reports its updater; nobody else may.
const WsServerReportDesktopUpdateStatusRpc = Rpc.make(WS_METHODS.serverReportDesktopUpdateStatus, {
  payload: DesktopUpdateStatusReport,
  success: Schema.Struct({}),
  error: Schema.Union([ServerSelfUpdateError, EnvironmentAuthorizationError]),
});

// Restarts the MC through its background service, as an update does; the store's
// status follows on the MC's `storeSpace` watch.
const WsServerReclaimStoreSpaceRpc = Rpc.make(WS_METHODS.serverReclaimStoreSpace, {
  payload: Schema.Struct({}),
  success: Schema.Struct({}),
  error: Schema.Union([StoreReclaimError, EnvironmentAuthorizationError]),
});

const WsServerDismissStoreReclaimRpc = Rpc.make(WS_METHODS.serverDismissStoreReclaim, {
  payload: Schema.Struct({}),
  success: Schema.Struct({ status: Schema.NullOr(StoreSpaceStatus) }),
  error: EnvironmentAuthorizationError,
});

const WsServerGetBackgroundPolicyRpc = Rpc.make(WS_METHODS.serverGetBackgroundPolicy, {
  payload: Schema.Struct({}),
  success: BackgroundPolicySnapshot,
  error: EnvironmentAuthorizationError,
});

const PullRequestRpcError = Schema.Union([
  PullRequestUnavailableError,
  PullRequestOperationError,
  EnvironmentAuthorizationError,
]);

const WsPullRequestsListRpc = Rpc.make(WS_METHODS.pullRequestsList, {
  payload: PullRequestListInput,
  success: PullRequestListResult,
  error: PullRequestRpcError,
});

/**
 * The line counts for rows already on the page. Its own call because on GitHub the pair costs
 * 40-60% of the listing read that answers everything else on the row, so the rows arrive first
 * and their stats a moment later.
 */
const WsPullRequestsListStatsRpc = Rpc.make(WS_METHODS.pullRequestsListStats, {
  payload: PullRequestListStatsInput,
  success: PullRequestListStatsResult,
  error: PullRequestRpcError,
});

const WsPullRequestsRoutingRpc = Rpc.make(WS_METHODS.pullRequestsRouting, {
  payload: PullRequestRef,
  success: PullRequestRoutingResult,
  error: PullRequestRpcError,
});

const WsPullRequestsRoutingIdentityRpc = Rpc.make(WS_METHODS.pullRequestsRoutingIdentity, {
  payload: PullRequestRoutingIdentityInput,
  success: PullRequestRoutingIdentityResult,
  error: PullRequestRpcError,
});

const WsPullRequestsSummaryRpc = Rpc.make(WS_METHODS.pullRequestsSummary, {
  payload: PullRequestRef,
  success: PullRequestSummary,
  error: PullRequestRpcError,
});

const WsPullRequestsStackRpc = Rpc.make(WS_METHODS.pullRequestsStack, {
  payload: PullRequestRef,
  success: Schema.NullOr(PullRequestStack),
  error: PullRequestRpcError,
});

const WsPullRequestsLinkedThreadsRpc = Rpc.make(WS_METHODS.pullRequestsLinkedThreads, {
  payload: PullRequestRef,
  success: PullRequestLinkedThreadsResult,
  error: PullRequestRpcError,
});

const WsPullRequestsDetailRpc = Rpc.make(WS_METHODS.pullRequestsDetail, {
  payload: PullRequestRef,
  success: PullRequestDetail,
  error: PullRequestRpcError,
});

const WsPullRequestsPreviewRpc = Rpc.make(WS_METHODS.pullRequestsPreview, {
  payload: PullRequestRef,
  success: PullRequestPreview,
  error: PullRequestRpcError,
});

const WsPullRequestsChecksRpc = Rpc.make(WS_METHODS.pullRequestsChecks, {
  payload: PullRequestRef,
  success: Schema.NullOr(PullRequestChecks),
  error: PullRequestRpcError,
});

const WsPullRequestsActivityRpc = Rpc.make(WS_METHODS.pullRequestsActivity, {
  payload: PullRequestRef,
  success: PullRequestActivity,
  error: PullRequestRpcError,
});

const WsPullRequestsThreadCommentsRpc = Rpc.make(WS_METHODS.pullRequestsThreadComments, {
  payload: PullRequestThreadCommentsInput,
  success: PullRequestThreadCommentsResult,
  error: PullRequestRpcError,
});

const WsPullRequestsChangeBreakdownRpc = Rpc.make(WS_METHODS.pullRequestsChangeBreakdown, {
  payload: PullRequestRef,
  success: PullRequestChangeBreakdown,
  error: PullRequestRpcError,
});

const WsPullRequestsDiffFileContentsRpc = Rpc.make(WS_METHODS.pullRequestsDiffFileContents, {
  payload: PullRequestDiffFileContentsInput,
  success: PullRequestDiffFileContentsResult,
  error: PullRequestRpcError,
});

const WsPullRequestsFilesViewedRpc = Rpc.make(WS_METHODS.pullRequestsFilesViewed, {
  payload: PullRequestRef,
  success: PullRequestFilesViewedResult,
  error: PullRequestRpcError,
});

const WsPullRequestsSetFilesViewedRpc = Rpc.make(WS_METHODS.pullRequestsSetFilesViewed, {
  payload: PullRequestSetFilesViewedInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsRunActionRpc = Rpc.make(WS_METHODS.pullRequestsRunAction, {
  payload: PullRequestActionInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsUpdateRpc = Rpc.make(WS_METHODS.pullRequestsUpdate, {
  payload: PullRequestUpdateInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsCommentRpc = Rpc.make(WS_METHODS.pullRequestsComment, {
  payload: PullRequestCommentInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsUpdateCommentRpc = Rpc.make(WS_METHODS.pullRequestsUpdateComment, {
  payload: PullRequestCommentUpdateInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsSubmitReviewRpc = Rpc.make(WS_METHODS.pullRequestsSubmitReview, {
  payload: PullRequestSubmitReviewInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsReplyToThreadRpc = Rpc.make(WS_METHODS.pullRequestsReplyToThread, {
  payload: PullRequestThreadReplyInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsSetThreadResolutionRpc = Rpc.make(WS_METHODS.pullRequestsSetThreadResolution, {
  payload: PullRequestThreadResolutionInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsSetReactionRpc = Rpc.make(WS_METHODS.pullRequestsSetReaction, {
  payload: PullRequestReactionInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsInvalidateRpc = Rpc.make(WS_METHODS.pullRequestsInvalidate, {
  payload: PullRequestInvalidateInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsReportStateRpc = Rpc.make(WS_METHODS.pullRequestsReportState, {
  payload: PullRequestReportStateInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsSubscribeRefreshesRpc = Rpc.make(WS_METHODS.pullRequestsSubscribeRefreshes, {
  payload: Schema.Struct({}),
  success: NonNegativeInt,
  error: EnvironmentAuthorizationError,
  stream: true,
});

/**
 * Read on its own rather than as part of the detail: the people who may be asked are only wanted
 * once somebody opens the menu, and reading them with every change request would spend a request
 * per host on a list nobody looked at.
 */
const WsPullRequestsReviewerCandidatesRpc = Rpc.make(WS_METHODS.pullRequestsReviewerCandidates, {
  payload: PullRequestReviewerCandidatesInput,
  success: PullRequestReviewerCandidateList,
  error: PullRequestRpcError,
});

const WsPullRequestsRequestReviewersRpc = Rpc.make(WS_METHODS.pullRequestsRequestReviewers, {
  payload: PullRequestReviewerRequestInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsPullRequestsReferenceCandidatesRpc = Rpc.make(WS_METHODS.pullRequestsReferenceCandidates, {
  payload: PullRequestReferenceCandidatesInput,
  success: PullRequestReferenceCandidateList,
  error: PullRequestRpcError,
});

/** Read when the label menu opens, for the same reason the reviewer candidates are. */
const WsPullRequestsLabelCandidatesRpc = Rpc.make(WS_METHODS.pullRequestsLabelCandidates, {
  payload: PullRequestRef,
  success: PullRequestLabelCandidateList,
  error: PullRequestRpcError,
});

const WsPullRequestsSetLabelsRpc = Rpc.make(WS_METHODS.pullRequestsSetLabels, {
  payload: PullRequestLabelChangeInput,
  success: Schema.Void,
  error: PullRequestRpcError,
});

const WsSourceControlLookupRepositoryRpc = Rpc.make(WS_METHODS.sourceControlLookupRepository, {
  payload: SourceControlRepositoryLookupInput,
  success: SourceControlRepositoryInfo,
  error: Schema.Union([SourceControlRepositoryError, EnvironmentAuthorizationError]),
});

const WsSourceControlCloneRepositoryRpc = Rpc.make(WS_METHODS.sourceControlCloneRepository, {
  payload: SourceControlCloneRepositoryInput,
  success: SourceControlCloneRepositoryResult,
  error: Schema.Union([SourceControlRepositoryError, EnvironmentAuthorizationError]),
});

// Clone-backed project creation. `start` returns once the project exists and
// the clone is running; progress arrives on the subscription.
const WsProjectCloneStartRpc = Rpc.make(WS_METHODS.projectCloneStart, {
  payload: ProjectCloneStartInput,
  success: ProjectCloneStartResult,
  error: Schema.Union([
    SourceControlRepositoryError,
    OrchestrationDispatchCommandError,
    EnvironmentAuthorizationError,
  ]),
});

const WsProjectCloneCancelRpc = Rpc.make(WS_METHODS.projectCloneCancel, {
  payload: ProjectCloneActionInput,
  success: ProjectCloneActionResult,
  error: EnvironmentAuthorizationError,
});

const WsProjectCloneRetryRpc = Rpc.make(WS_METHODS.projectCloneRetry, {
  payload: ProjectCloneActionInput,
  success: ProjectCloneActionResult,
  error: Schema.Union([SourceControlRepositoryError, EnvironmentAuthorizationError]),
});

const WsSubscribeProjectClonesRpc = Rpc.make(WS_METHODS.subscribeProjectClones, {
  payload: ProjectCloneSubscribeInput,
  success: ProjectCloneListEvent,
  error: EnvironmentAuthorizationError,
  stream: true,
});

const WsSourceControlPublishRepositoryRpc = Rpc.make(WS_METHODS.sourceControlPublishRepository, {
  payload: SourceControlPublishRepositoryInput,
  success: SourceControlPublishRepositoryResult,
  error: Schema.Union([SourceControlRepositoryError, EnvironmentAuthorizationError]),
});

const WsProjectsSearchEntriesRpc = Rpc.make(WS_METHODS.projectsSearchEntries, {
  payload: ProjectSearchEntriesInput,
  success: ProjectSearchEntriesResult,
  error: Schema.Union([ProjectSearchEntriesError, EnvironmentAuthorizationError]),
});

const WsProjectsSearchContentsRpc = Rpc.make(WS_METHODS.projectsSearchContents, {
  payload: ProjectSearchContentsInput,
  success: ProjectSearchContentsResult,
  error: Schema.Union([ProjectSearchContentsError, EnvironmentAuthorizationError]),
});

const WsProjectsListEntriesRpc = Rpc.make(WS_METHODS.projectsListEntries, {
  payload: ProjectListEntriesInput,
  success: ProjectListEntriesResult,
  error: Schema.Union([ProjectListEntriesError, EnvironmentAuthorizationError]),
});

const WsProjectsListIgnoredFilesRpc = Rpc.make(WS_METHODS.projectsListIgnoredFiles, {
  payload: ProjectListIgnoredFilesInput,
  success: ProjectListIgnoredFilesResult,
  error: Schema.Union([ProjectListEntriesError, EnvironmentAuthorizationError]),
});

const WsProjectsReadFileRpc = Rpc.make(WS_METHODS.projectsReadFile, {
  payload: ProjectReadFileInput,
  success: ProjectReadFileResult,
  error: Schema.Union([ProjectReadFileError, EnvironmentAuthorizationError]),
});

const WsProjectsWriteFileRpc = Rpc.make(WS_METHODS.projectsWriteFile, {
  payload: ProjectWriteFileInput,
  success: ProjectWriteFileResult,
  error: Schema.Union([ProjectWriteFileError, EnvironmentAuthorizationError]),
});

const WsProjectsMutateRpc = Rpc.make(WS_METHODS.projectsMutate, {
  payload: ProjectMutation,
  success: Project,
  error: Schema.Union([ProjectMutationError, EnvironmentAuthorizationError]),
});

// Makes a folder with a first commit in the MC's projects directory, then the project.
const WsProjectsCreateNewRpc = Rpc.make(WS_METHODS.projectsCreateNew, {
  payload: ProjectCreateNewInput,
  success: ProjectCreateNewResult,
  error: Schema.Union([ProjectCreateNewError, EnvironmentAuthorizationError]),
});

const WsShellOpenInEditorRpc = Rpc.make(WS_METHODS.shellOpenInEditor, {
  payload: LaunchEditorInput,
  error: Schema.Union([ExternalLauncherError, EnvironmentAuthorizationError]),
});

const WsFilesystemBrowseRpc = Rpc.make(WS_METHODS.filesystemBrowse, {
  payload: FilesystemBrowseInput,
  success: FilesystemBrowseResult,
  error: Schema.Union([FilesystemBrowseError, EnvironmentAuthorizationError]),
});

// Answered by the client's own MC: where a file on a cluster member is on its machine.
const WsFilesLocalPathRpc = Rpc.make(WS_METHODS.filesLocalPath, {
  payload: FilesLocalPathInput,
  success: FilesLocalPathResult,
  error: Schema.Union([FilesLocalPathError, EnvironmentAuthorizationError]),
});

const WsAgentSessionsScanRpc = Rpc.make(WS_METHODS.agentSessionsScan, {
  payload: AgentSessionScanInput,
  success: AgentSessionScanResult,
  error: Schema.Union([AgentSessionScanError, EnvironmentAuthorizationError]),
});

const WsAgentSessionsImportRpc = Rpc.make(WS_METHODS.agentSessionsImport, {
  payload: AgentSessionImportInput,
  success: AgentSessionImportResult,
  error: Schema.Union([
    AgentSessionImportProjectChangedError,
    AgentSessionImportProjectNotFoundError,
    AgentSessionScanError,
    EnvironmentAuthorizationError,
  ]),
});

const WsAssetsCreateUrlRpc = Rpc.make(WS_METHODS.assetsCreateUrl, {
  payload: AssetCreateUrlInput,
  success: AssetCreateUrlResult,
  error: Schema.Union([AssetAccessError, EnvironmentAuthorizationError]),
});

const WsAssetsPersistChatAttachmentsRpc = Rpc.make(WS_METHODS.assetsPersistChatAttachments, {
  payload: PersistChatAttachmentsInput,
  success: PersistChatAttachmentsResult,
  error: Schema.Union([PersistChatAttachmentsError, EnvironmentAuthorizationError]),
});

const WsAttachmentsCreateUploadUrlRpc = Rpc.make(WS_METHODS.attachmentsCreateUploadUrl, {
  payload: AttachmentCreateUploadUrlInput,
  success: AttachmentCreateUploadUrlResult,
  error: Schema.Union([AttachmentUploadSigningKeyError, EnvironmentAuthorizationError]),
});

const WsAttachmentsDeleteRpc = Rpc.make(WS_METHODS.attachmentsDelete, {
  payload: AttachmentDeleteInput,
  error: EnvironmentAuthorizationError,
});

const WsMcpAppsCallToolRpc = Rpc.make(WS_METHODS.mcpAppsCallTool, {
  payload: McpAppCallToolInput,
  success: McpAppCallToolResult,
  error: Schema.Union([McpAppRequestError, EnvironmentAuthorizationError]),
});

const WsMcpAppsToolInfoRpc = Rpc.make(WS_METHODS.mcpAppsToolInfo, {
  payload: McpAppToolInfoInput,
  success: McpAppToolInfo,
  error: Schema.Union([McpAppRequestError, EnvironmentAuthorizationError]),
});

const WsMcpAppsUpdateModelContextRpc = Rpc.make(WS_METHODS.mcpAppsUpdateModelContext, {
  payload: McpAppUpdateModelContextInput,
  error: Schema.Union([McpAppRequestError, EnvironmentAuthorizationError]),
});

const WsMcpAppsReadResourceRpc = Rpc.make(WS_METHODS.mcpAppsReadResource, {
  payload: McpAppReadResourceInput,
  success: McpAppReadResourceResult,
  error: Schema.Union([McpAppRequestError, EnvironmentAuthorizationError]),
});

const WsProviderUploadFeedbackRpc = Rpc.make(WS_METHODS.providerUploadFeedback, {
  payload: ProviderUploadFeedbackInput,
  success: ProviderUploadFeedbackResult,
  error: Schema.Union([ProviderUploadFeedbackError, EnvironmentAuthorizationError]),
});

const WsSubscribeVcsStatusRpc = Rpc.make(WS_METHODS.subscribeVcsStatus, {
  payload: VcsStatusInput,
  success: VcsStatusStreamEvent,
  error: Schema.Union([GitManagerServiceError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsVcsPullRpc = Rpc.make(WS_METHODS.vcsPull, {
  payload: VcsPullInput,
  success: VcsPullResult,
  error: Schema.Union([GitCommandError, EnvironmentAuthorizationError]),
});

const WsVcsRefreshStatusRpc = Rpc.make(WS_METHODS.vcsRefreshStatus, {
  payload: VcsStatusInput,
  success: VcsStatusResult,
  error: Schema.Union([GitManagerServiceError, EnvironmentAuthorizationError]),
});

const WsSubscribeWorktreeSetupRpc = Rpc.make(WS_METHODS.subscribeWorktreeSetup, {
  payload: WorktreeSetupSubscribeInput,
  success: WorktreeSetupStreamEvent,
  error: EnvironmentAuthorizationError,
  stream: true,
});

const WsSubscribeSpacePresenceRpc = Rpc.make(WS_METHODS.subscribeSpacePresence, {
  payload: SpacePresenceSubscribeInput,
  success: SpacePresenceStreamEvent,
  error: EnvironmentAuthorizationError,
  stream: true,
});

const WsWorktreeSetupCancelRpc = Rpc.make(WS_METHODS.worktreeSetupCancel, {
  payload: WorktreeSetupCancelInput,
  success: WorktreeSetupCancelResult,
  error: EnvironmentAuthorizationError,
});

const WsWorktreeSetupRetryRpc = Rpc.make(WS_METHODS.worktreeSetupRetry, {
  payload: WorktreeSetupRetryInput,
  success: WorktreeSetupRetryResult,
  error: EnvironmentAuthorizationError,
});

const WsGitRunStackedActionRpc = Rpc.make(WS_METHODS.gitRunStackedAction, {
  payload: GitRunStackedActionInput,
  success: GitActionProgressEvent,
  error: Schema.Union([GitManagerServiceError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsGitResolvePullRequestRpc = Rpc.make(WS_METHODS.gitResolvePullRequest, {
  payload: GitPullRequestRefInput,
  success: GitResolvePullRequestResult,
  error: Schema.Union([GitManagerServiceError, EnvironmentAuthorizationError]),
});

const WsGitPreparePullRequestThreadRpc = Rpc.make(WS_METHODS.gitPreparePullRequestThread, {
  payload: GitPreparePullRequestThreadInput,
  success: GitPreparePullRequestThreadResult,
  error: Schema.Union([GitManagerServiceError, EnvironmentAuthorizationError]),
});

const WsVcsListRefsRpc = Rpc.make(WS_METHODS.vcsListRefs, {
  payload: VcsListRefsInput,
  success: VcsListRefsResult,
  error: Schema.Union([GitCommandError, EnvironmentAuthorizationError]),
});

const WsVcsCreateWorktreeRpc = Rpc.make(WS_METHODS.vcsCreateWorktree, {
  payload: VcsCreateWorktreeInput,
  success: VcsCreateWorktreeResult,
  error: Schema.Union([GitCommandError, EnvironmentAuthorizationError]),
});

const WsVcsRemoveWorktreeRpc = Rpc.make(WS_METHODS.vcsRemoveWorktree, {
  payload: VcsRemoveWorktreeInput,
  error: Schema.Union([GitCommandError, EnvironmentAuthorizationError]),
});

const WsVcsCreateRefRpc = Rpc.make(WS_METHODS.vcsCreateRef, {
  payload: VcsCreateRefInput,
  success: VcsCreateRefResult,
  error: Schema.Union([GitCommandError, EnvironmentAuthorizationError]),
});

const WsVcsSwitchRefRpc = Rpc.make(WS_METHODS.vcsSwitchRef, {
  payload: VcsSwitchRefInput,
  success: VcsSwitchRefResult,
  error: Schema.Union([GitCommandError, EnvironmentAuthorizationError]),
});

const WsVcsInitRpc = Rpc.make(WS_METHODS.vcsInit, {
  payload: VcsInitInput,
  error: Schema.Union([VcsError, EnvironmentAuthorizationError]),
});

/**
 * Ephemeral live diff preview for compact/mobile surfaces.
 * Not the persisted HAL-C2 Review model. Future review sessions should use
 * review.open* + review.getSnapshot.
 */
const WsReviewGetDiffPreviewRpc = Rpc.make(WS_METHODS.reviewGetDiffPreview, {
  payload: ReviewDiffPreviewInput,
  success: ReviewDiffPreviewResult,
  error: Schema.Union([ReviewDiffPreviewError, EnvironmentAuthorizationError]),
});

const WsReviewGetDiffFileContentsRpc = Rpc.make(WS_METHODS.reviewGetDiffFileContents, {
  payload: ReviewDiffFileContentsInput,
  success: ReviewDiffFileContentsResult,
  // A `commit` file is refused as `review.getCommitDiff` is.
  error: Schema.Union([ReviewCommitError, EnvironmentAuthorizationError]),
});

const WsReviewGetBranchCommitsRpc = Rpc.make(WS_METHODS.reviewGetBranchCommits, {
  payload: ReviewBranchCommitsInput,
  success: ReviewBranchCommitsResult,
  error: Schema.Union([ReviewDiffPreviewError, EnvironmentAuthorizationError]),
});

const WsReviewGetCommitDiffRpc = Rpc.make(WS_METHODS.reviewGetCommitDiff, {
  payload: ReviewCommitDiffInput,
  success: ReviewCommitDiffResult,
  error: Schema.Union([ReviewCommitError, EnvironmentAuthorizationError]),
});

const WsReviewGetCommitLinkRpc = Rpc.make(WS_METHODS.reviewGetCommitLink, {
  payload: ReviewCommitLinkInput,
  success: ReviewCommitLinkResult,
  error: Schema.Union([ReviewDiffPreviewError, EnvironmentAuthorizationError]),
});

const WsTerminalOpenRpc = Rpc.make(WS_METHODS.terminalOpen, {
  payload: TerminalOpenInput,
  success: TerminalSessionSnapshot,
  error: Schema.Union([TerminalError, EnvironmentAuthorizationError]),
});

const WsTerminalAttachRpc = Rpc.make(WS_METHODS.terminalAttach, {
  payload: TerminalAttachInput,
  success: TerminalAttachStreamEvent,
  error: Schema.Union([TerminalError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsTerminalWriteRpc = Rpc.make(WS_METHODS.terminalWrite, {
  payload: TerminalWriteInput,
  error: Schema.Union([TerminalError, EnvironmentAuthorizationError]),
});

const WsTerminalResizeRpc = Rpc.make(WS_METHODS.terminalResize, {
  payload: TerminalResizeInput,
  error: Schema.Union([TerminalError, EnvironmentAuthorizationError]),
});

const WsTerminalClearRpc = Rpc.make(WS_METHODS.terminalClear, {
  payload: TerminalClearInput,
  error: Schema.Union([TerminalError, EnvironmentAuthorizationError]),
});

const WsTerminalRestartRpc = Rpc.make(WS_METHODS.terminalRestart, {
  payload: TerminalRestartInput,
  success: TerminalSessionSnapshot,
  error: Schema.Union([TerminalError, EnvironmentAuthorizationError]),
});

const WsTerminalCloseRpc = Rpc.make(WS_METHODS.terminalClose, {
  payload: TerminalCloseInput,
  error: Schema.Union([TerminalError, EnvironmentAuthorizationError]),
});

export const WsTerminalListRpc = Rpc.make(WS_METHODS.terminalList, {
  payload: TerminalThreadInput,
  success: TerminalListResult,
  error: EnvironmentAuthorizationError,
});

const WsPreviewOpenRpc = Rpc.make(WS_METHODS.previewOpen, {
  payload: PreviewOpenInput,
  success: PreviewSessionSnapshot,
  error: Schema.Union([PreviewError, EnvironmentAuthorizationError]),
});

const WsPreviewNavigateRpc = Rpc.make(WS_METHODS.previewNavigate, {
  payload: PreviewNavigateInput,
  success: PreviewSessionSnapshot,
  error: Schema.Union([PreviewError, EnvironmentAuthorizationError]),
});

const WsPreviewResizeRpc = Rpc.make(WS_METHODS.previewResize, {
  payload: PreviewResizeInput,
  success: PreviewSessionSnapshot,
  error: Schema.Union([PreviewError, EnvironmentAuthorizationError]),
});

const WsPreviewRefreshRpc = Rpc.make(WS_METHODS.previewRefresh, {
  payload: PreviewRefreshInput,
  error: Schema.Union([PreviewError, EnvironmentAuthorizationError]),
});

const WsPreviewCloseRpc = Rpc.make(WS_METHODS.previewClose, {
  payload: PreviewCloseInput,
  error: Schema.Union([PreviewError, EnvironmentAuthorizationError]),
});

const WsPreviewListRpc = Rpc.make(WS_METHODS.previewList, {
  payload: PreviewListInput,
  success: PreviewListResult,
  error: EnvironmentAuthorizationError,
});

const WsPreviewForwardRpc = Rpc.make(WS_METHODS.previewForward, {
  payload: PreviewForwardInput,
  success: PreviewForwardResult,
  error: Schema.Union([PreviewForwardError, EnvironmentAuthorizationError]),
});

const WsPreviewStopLocalServerRpc = Rpc.make(WS_METHODS.previewStopLocalServer, {
  payload: PreviewStopLocalServerInput,
  error: Schema.Union([PreviewStopLocalServerError, EnvironmentAuthorizationError]),
});

const WsPreviewReportStatusRpc = Rpc.make(WS_METHODS.previewReportStatus, {
  payload: PreviewReportStatusInput,
  error: Schema.Union([PreviewError, EnvironmentAuthorizationError]),
});

const WsPreviewAutomationConnectRpc = Rpc.make(WS_METHODS.previewAutomationConnect, {
  payload: PreviewAutomationHost,
  success: PreviewAutomationStreamEvent,
  error: Schema.Union([PreviewAutomationError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsPreviewAutomationRespondRpc = Rpc.make(WS_METHODS.previewAutomationRespond, {
  payload: PreviewAutomationResponse,
  error: Schema.Union([PreviewAutomationError, EnvironmentAuthorizationError]),
});

const WsPreviewAutomationFocusHostRpc = Rpc.make(WS_METHODS.previewAutomationFocusHost, {
  payload: PreviewAutomationHostFocus,
  error: EnvironmentAuthorizationError,
});

const WsSubscribePreviewEventsRpc = Rpc.make(WS_METHODS.subscribePreviewEvents, {
  payload: Schema.Struct({}),
  success: PreviewEvent,
  error: EnvironmentAuthorizationError,
  stream: true,
});

const WsSubscribeDiscoveredLocalServersRpc = Rpc.make(WS_METHODS.subscribeDiscoveredLocalServers, {
  payload: Schema.Struct({
    configuredUrls: Schema.optional(ConfiguredLocalServerUrls),
  }),
  success: DiscoveredLocalServerList,
  error: EnvironmentAuthorizationError,
  stream: true,
});

const WsDeviceTestHostRpc = Rpc.make(WS_METHODS.deviceTestHost, {
  payload: SshDeviceHostConfig,
  success: DeviceHostSummary,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceEasAccountRpc = Rpc.make(WS_METHODS.deviceEasAccount, {
  payload: DeviceEasAccountInput,
  success: DeviceEasAccount,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceSimlockIdentityRpc = Rpc.make(WS_METHODS.deviceSimlockIdentity, {
  payload: DeviceSimlockIdentityInput,
  success: DeviceSimlockIdentity,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceListRpc = Rpc.make(WS_METHODS.deviceList, {
  payload: DeviceListInput,
  success: DeviceServiceState,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceConfigureRpc = Rpc.make(WS_METHODS.deviceConfigure, {
  payload: DeviceConfigureInput,
  success: DeviceServiceState,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceOpenRpc = Rpc.make(WS_METHODS.deviceOpen, {
  payload: DeviceOpenInput,
  success: DeviceSession,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceCloseRpc = Rpc.make(WS_METHODS.deviceClose, {
  payload: DeviceCloseInput,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceShutdownRpc = Rpc.make(WS_METHODS.deviceShutdown, {
  payload: DeviceShutdownInput,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceDetailRpc = Rpc.make(WS_METHODS.deviceDetail, {
  payload: DeviceDetailInput,
  success: DeviceDetail,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsDeviceActionRpc = Rpc.make(WS_METHODS.deviceAction, {
  payload: DeviceActionInput,
  success: DeviceDetail,
  error: Schema.Union([DeviceError, EnvironmentAuthorizationError]),
});

const WsSubscribeDeviceStateRpc = Rpc.make(WS_METHODS.subscribeDeviceState, {
  payload: Schema.Struct({}),
  success: DeviceServiceState,
  error: EnvironmentAuthorizationError,
  stream: true,
});

const WsOrchestrationV2DispatchCommandRpc = Rpc.make(ORCHESTRATION_V2_WS_METHODS.dispatchCommand, {
  payload: OrchestrationV2RpcSchemas.dispatchCommand.input,
  success: OrchestrationV2RpcSchemas.dispatchCommand.output,
  error: Schema.Union([OrchestrationV2DispatchCommandError, EnvironmentAuthorizationError]),
});

const WsOrchestrationV2GetTurnDiffRpc = Rpc.make(ORCHESTRATION_V2_WS_METHODS.getTurnDiff, {
  payload: OrchestrationV2RpcSchemas.getTurnDiff.input,
  success: OrchestrationV2RpcSchemas.getTurnDiff.output,
  error: Schema.Union([OrchestrationGetTurnDiffError, EnvironmentAuthorizationError]),
});

const WsOrchestrationV2GetFullThreadDiffRpc = Rpc.make(
  ORCHESTRATION_V2_WS_METHODS.getFullThreadDiff,
  {
    payload: OrchestrationV2RpcSchemas.getFullThreadDiff.input,
    success: OrchestrationV2RpcSchemas.getFullThreadDiff.output,
    error: Schema.Union([OrchestrationGetFullThreadDiffError, EnvironmentAuthorizationError]),
  },
);

const WsOrchestrationV2GetCommandOutputRpc = Rpc.make(
  ORCHESTRATION_V2_WS_METHODS.getCommandOutput,
  {
    payload: OrchestrationV2RpcSchemas.getCommandOutput.input,
    success: OrchestrationV2RpcSchemas.getCommandOutput.output,
    error: Schema.Union([OrchestrationGetTurnDiffError, EnvironmentAuthorizationError]),
  },
);

const WsOrchestrationV2GetFileChangeDiffRpc = Rpc.make(
  ORCHESTRATION_V2_WS_METHODS.getFileChangeDiff,
  {
    payload: OrchestrationV2RpcSchemas.getFileChangeDiff.input,
    success: OrchestrationV2RpcSchemas.getFileChangeDiff.output,
    error: Schema.Union([OrchestrationGetTurnDiffError, EnvironmentAuthorizationError]),
  },
);

const WsOrchestrationV2SearchThreadRpc = Rpc.make(ORCHESTRATION_V2_WS_METHODS.searchThread, {
  payload: OrchestrationV2RpcSchemas.searchThread.input,
  success: OrchestrationV2RpcSchemas.searchThread.output,
  error: Schema.Union([OrchestrationV2SearchThreadError, EnvironmentAuthorizationError]),
});

const WsOrchestrationV2SearchThreadsRpc = Rpc.make(ORCHESTRATION_V2_WS_METHODS.searchThreads, {
  payload: OrchestrationSearchThreadsInput,
  success: OrchestrationSearchThreadsResult,
  error: Schema.Union([OrchestrationSearchThreadsError, EnvironmentAuthorizationError]),
});

const WsOrchestrationV2GetArchivedShellSnapshotRpc = Rpc.make(
  ORCHESTRATION_V2_WS_METHODS.getArchivedShellSnapshot,
  {
    payload: OrchestrationV2RpcSchemas.getArchivedShellSnapshot.input,
    success: OrchestrationV2RpcSchemas.getArchivedShellSnapshot.output,
    error: Schema.Union([OrchestrationV2GetShellSnapshotError, EnvironmentAuthorizationError]),
  },
);

const WsOrchestrationV2GetThreadProjectionRpc = Rpc.make(
  ORCHESTRATION_V2_WS_METHODS.getThreadProjection,
  {
    payload: OrchestrationV2RpcSchemas.getThreadProjection.input,
    success: OrchestrationV2RpcSchemas.getThreadProjection.output,
    error: Schema.Union([OrchestrationV2GetThreadProjectionError, EnvironmentAuthorizationError]),
  },
);

const WsOrchestrationV2GetWorkflowScriptRpc = Rpc.make(
  ORCHESTRATION_V2_WS_METHODS.getWorkflowScript,
  {
    payload: OrchestrationV2RpcSchemas.getWorkflowScript.input,
    success: OrchestrationV2RpcSchemas.getWorkflowScript.output,
    error: Schema.Union([OrchestrationGetWorkflowScriptError, EnvironmentAuthorizationError]),
  },
);

const WsOrchestrationV2LaunchThreadRpc = Rpc.make(ORCHESTRATION_V2_WS_METHODS.launchThread, {
  payload: OrchestrationV2RpcSchemas.launchThread.input,
  success: OrchestrationV2RpcSchemas.launchThread.output,
  error: Schema.Union([OrchestrationV2ThreadLaunchError, EnvironmentAuthorizationError]),
});

const WsOrchestrationV2SubscribeArchivedShellRpc = Rpc.make(
  ORCHESTRATION_V2_WS_METHODS.subscribeArchivedShell,
  {
    payload: OrchestrationV2RpcSchemas.subscribeArchivedShell.input,
    success: OrchestrationV2RpcSchemas.subscribeArchivedShell.output,
    error: Schema.Union([OrchestrationV2GetShellSnapshotError, EnvironmentAuthorizationError]),
    stream: true,
  },
);

const WsOrchestrationV2SubscribeShellRpc = Rpc.make(ORCHESTRATION_V2_WS_METHODS.subscribeShell, {
  payload: OrchestrationV2RpcSchemas.subscribeShell.input,
  success: OrchestrationV2RpcSchemas.subscribeShell.output,
  error: Schema.Union([OrchestrationV2GetShellSnapshotError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsOrchestrationV2SubscribeThreadRpc = Rpc.make(ORCHESTRATION_V2_WS_METHODS.subscribeThread, {
  payload: OrchestrationV2RpcSchemas.subscribeThread.input,
  success: OrchestrationV2RpcSchemas.subscribeThread.output,
  error: Schema.Union([OrchestrationV2GetThreadProjectionError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsSubscribeTerminalEventsRpc = Rpc.make(WS_METHODS.subscribeTerminalEvents, {
  payload: Schema.Struct({}),
  success: TerminalEvent,
  error: EnvironmentAuthorizationError,
  stream: true,
});

const WsSubscribeTerminalMetadataRpc = Rpc.make(WS_METHODS.subscribeTerminalMetadata, {
  payload: Schema.Struct({}),
  success: TerminalMetadataStreamEvent,
  error: EnvironmentAuthorizationError,
  stream: true,
});

export const WsSubscribeServerConfigRpc = Rpc.make(WS_METHODS.subscribeServerConfig, {
  payload: Schema.Struct({
    /**
     * Whether this client understands `environmentThemesUpdated` events.
     * Already-shipped clients decode the stream against the old event union
     * and would die on an unknown member, so the server emits the theme
     * stream only to subscribers that ask for it. Absent on old clients;
     * dropped by old servers.
     */
    environmentThemes: Schema.optional(Schema.Boolean),
    /** Whether this client understands `usageLimitSourcesUpdated` events. */
    usageLimitSources: Schema.optional(Schema.Boolean),
    /**
     * Whether this client answers `/usage-limits` itself. The server injects
     * that command into provider catalogs only for such clients; an older
     * client would send it to the provider as an ordinary prompt.
     */
    usageLimitsCommand: Schema.optional(Schema.Boolean),
  }),
  success: ServerConfigStreamEvent,
  error: Schema.Union([KeybindingsConfigError, ServerSettingsError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsSubscribeServerLifecycleRpc = Rpc.make(WS_METHODS.subscribeServerLifecycle, {
  payload: Schema.Struct({}),
  success: ServerLifecycleStreamEvent,
  error: EnvironmentAuthorizationError,
  stream: true,
});

const WsScheduledTasksListRpc = Rpc.make(WS_METHODS.scheduledTasksList, {
  payload: ScheduledTaskListInput,
  success: ScheduledTaskListResult,
  error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
});

/** Streams the full scheduled-task list: one snapshot on subscribe, then a fresh list after every change. */
const WsScheduledTasksSubscribeRpc = Rpc.make(WS_METHODS.scheduledTasksSubscribe, {
  payload: ScheduledTaskListInput,
  success: ScheduledTaskListResult,
  error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsScheduledTasksUpsertRpc = Rpc.make(WS_METHODS.scheduledTasksUpsert, {
  payload: ScheduledTaskUpsertInput,
  success: ScheduledTaskMutationResult,
  error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
});

const WsScheduledTasksSetEnabledRpc = Rpc.make(WS_METHODS.scheduledTasksSetEnabled, {
  payload: ScheduledTaskSetEnabledInput,
  success: ScheduledTaskMutationResult,
  error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
});

const WsScheduledTasksDeleteRpc = Rpc.make(WS_METHODS.scheduledTasksDelete, {
  payload: ScheduledTaskDeleteInput,
  success: ScheduledTaskDeleteResult,
  error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
});

const WsScheduledTasksRunNowRpc = Rpc.make(WS_METHODS.scheduledTasksRunNow, {
  payload: ScheduledTaskRunNowInput,
  success: ScheduledTaskRunNowResult,
  error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
});

const WsScheduledTasksListWebhookDeliveriesRpc = Rpc.make(
  WS_METHODS.scheduledTasksListWebhookDeliveries,
  {
    payload: ScheduledTaskWebhookInput,
    success: ScheduledTaskWebhookDeliveriesResult,
    error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
  },
);

const WsScheduledTasksWebhookUrlRpc = Rpc.make(WS_METHODS.scheduledTasksWebhookUrl, {
  payload: ScheduledTaskWebhookInput,
  success: ScheduledTaskWebhookUrlResult,
  error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
});

const WsScheduledTasksRotateWebhookTokenRpc = Rpc.make(
  WS_METHODS.scheduledTasksRotateWebhookToken,
  {
    payload: ScheduledTaskRotateWebhookTokenInput,
    success: ScheduledTaskWebhookUrlResult,
    error: Schema.Union([ScheduledTaskError, EnvironmentAuthorizationError]),
  },
);

const SpaceRpcError = Schema.Union([SpaceError, EnvironmentAuthorizationError]);

const WsSpaceListRpc = Rpc.make(WS_METHODS.spaceList, {
  payload: SpaceListInput,
  success: SpaceListResult,
  error: SpaceRpcError,
});

const WsSpaceCreateRpc = Rpc.make(WS_METHODS.spaceCreate, {
  payload: SpaceCreateInput,
  success: SpaceResult,
  error: SpaceRpcError,
});

const WsSpaceRenameRpc = Rpc.make(WS_METHODS.spaceRename, {
  payload: SpaceRenameInput,
  success: SpaceResult,
  error: SpaceRpcError,
});

const WsSpaceDeleteRpc = Rpc.make(WS_METHODS.spaceDelete, {
  payload: SpaceDeleteInput,
  success: SpaceDeleteResult,
  error: SpaceRpcError,
});

const WsSpacePageCreateRpc = Rpc.make(WS_METHODS.spacePageCreate, {
  payload: SpacePageCreateInput,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageRenameRpc = Rpc.make(WS_METHODS.spacePageRename, {
  payload: SpacePageRenameInput,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageMoveRpc = Rpc.make(WS_METHODS.spacePageMove, {
  payload: SpacePageMoveInput,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageTrashRpc = Rpc.make(WS_METHODS.spacePageTrash, {
  payload: SpacePageRef,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageRestoreRpc = Rpc.make(WS_METHODS.spacePageRestore, {
  payload: SpacePageRef,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageDeleteRpc = Rpc.make(WS_METHODS.spacePageDelete, {
  payload: SpacePageRef,
  success: SpacePageDeleteResult,
  error: SpaceRpcError,
});

const WsSpacePagePublishRpc = Rpc.make(WS_METHODS.spacePagePublish, {
  payload: SpacePagePublishInput,
  success: SpacePagePublishResult,
  error: SpaceError,
});

const WsSpacePageUnpublishRpc = Rpc.make(WS_METHODS.spacePageUnpublish, {
  payload: SpacePageRef,
  success: SpacePageUnpublishResult,
  error: SpaceError,
});

const WsSpacePageExportMarkdownRpc = Rpc.make(WS_METHODS.spacePageExportMarkdown, {
  payload: SpacePageRef,
  success: SpacePageExportMarkdownResult,
  error: SpaceRpcError,
});

const WsSpacePageImportMarkdownRpc = Rpc.make(WS_METHODS.spacePageImportMarkdown, {
  payload: SpacePageImportMarkdownInput,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageCopyRpc = Rpc.make(WS_METHODS.spacePageCopy, {
  payload: SpacePageCopyInput,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageOpenFileRpc = Rpc.make(WS_METHODS.spacePageOpenFile, {
  payload: SpacePageOpenFileInput,
  success: SpacePageOpenFileResult,
  error: SpaceRpcError,
});

/** Reads a file-backed page's file again, taking what changed. */
const WsSpacePageSyncFileRpc = Rpc.make(WS_METHODS.spacePageSyncFile, {
  payload: SpacePageRef,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpaceFilesListRpc = Rpc.make(WS_METHODS.spaceFilesList, {
  payload: SpaceFilesProjectInput,
  success: SpaceFilesListResult,
  error: SpaceRpcError,
});

const WsSpaceFilesOpenRpc = Rpc.make(WS_METHODS.spaceFilesOpen, {
  payload: SpaceFileOpenInput,
  success: SpaceFileOpenResult,
  error: SpaceRpcError,
});

const WsSpaceFilesScanRpc = Rpc.make(WS_METHODS.spaceFilesScan, {
  payload: SpaceFilesScanInput,
  success: SpaceFilesScanResult,
  error: SpaceRpcError,
});

const WsSpacePageCreateFromThreadRpc = Rpc.make(WS_METHODS.spacePageCreateFromThread, {
  payload: SpacePageCreateFromThreadInput,
  success: SpacePageResult,
  error: Schema.Union([SpaceError, SpaceTextGenerationError, EnvironmentAuthorizationError]),
});

const WsSpacePageHistoryRpc = Rpc.make(WS_METHODS.spacePageHistory, {
  payload: SpacePageHistoryInput,
  success: SpacePageHistoryResult,
  error: SpaceRpcError,
});

const WsSpacePageVersionRpc = Rpc.make(WS_METHODS.spacePageVersion, {
  payload: SpacePageVersionRef,
  success: SpacePageVersionContent,
  error: SpaceRpcError,
});

const WsSpacePageAskAgentRpc = Rpc.make(WS_METHODS.spacePageAskAgent, {
  payload: SpacePageAskAgentInput,
  success: SpacePageAgentResult,
  error: SpaceRpcError,
});

const WsSpacePageAgentTargetRpc = Rpc.make(WS_METHODS.spacePageAgentTarget, {
  payload: SpacePageAgentTargetInput,
  success: SpacePageAgentTarget,
  error: SpaceRpcError,
});

const WsSpacePageStopAgentRpc = Rpc.make(WS_METHODS.spacePageStopAgent, {
  payload: SpacePageAgentRef,
  success: SpacePageAgentResult,
  error: SpaceRpcError,
});

const WsSpacePageDismissAgentRpc = Rpc.make(WS_METHODS.spacePageDismissAgent, {
  payload: SpacePageAgentRef,
  success: SpacePageDismissAgentResult,
  error: SpaceRpcError,
});

const WsSpacePageRestoreVersionRpc = Rpc.make(WS_METHODS.spacePageRestoreVersion, {
  payload: SpacePageVersionRef,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpaceSearchRpc = Rpc.make(WS_METHODS.spaceSearch, {
  payload: SpaceSearchInput,
  success: SpaceSearchResult,
  error: SpaceRpcError,
});

const WsSpacePageLinksRpc = Rpc.make(WS_METHODS.spacePageLinks, {
  payload: SpacePageRef,
  success: SpacePageLinksResult,
  error: SpaceRpcError,
});

const WsSpaceLinksDeadRpc = Rpc.make(WS_METHODS.spaceLinksDead, {
  payload: SpaceDeadLinksInput,
  success: SpaceDeadLinksResult,
  error: SpaceRpcError,
});

const WsSpacePageScheduleSetRpc = Rpc.make(WS_METHODS.spacePageScheduleSet, {
  payload: SpacePageScheduleSetInput,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageScheduleSetEnabledRpc = Rpc.make(WS_METHODS.spacePageScheduleSetEnabled, {
  payload: SpacePageScheduleSetEnabledInput,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageScheduleRunNowRpc = Rpc.make(WS_METHODS.spacePageScheduleRunNow, {
  payload: SpacePageRef,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpacePageScheduleRemoveRpc = Rpc.make(WS_METHODS.spacePageScheduleRemove, {
  payload: SpacePageRef,
  success: SpacePageResult,
  error: SpaceRpcError,
});

const WsSpaceBlockVisualizeRpc = Rpc.make(WS_METHODS.spaceBlockVisualize, {
  payload: SpaceBlockVisualizeInput,
  success: SpaceBlockResult,
  error: Schema.Union([SpaceError, SpaceChartError, EnvironmentAuthorizationError]),
});

const WsSpaceBlockInsertRpc = Rpc.make(WS_METHODS.spaceBlockInsert, {
  payload: SpaceBlockInsertInput,
  success: SpaceBlockResult,
  error: SpaceRpcError,
});

const WsSpaceBlockUpdateRpc = Rpc.make(WS_METHODS.spaceBlockUpdate, {
  payload: SpaceBlockUpdateInput,
  success: SpaceBlockResult,
  error: SpaceRpcError,
});

const WsSpaceBlockResolveConflictRpc = Rpc.make(WS_METHODS.spaceBlockResolveConflict, {
  payload: SpaceBlockResolveConflictInput,
  success: SpaceBlockResult,
  error: SpaceRpcError,
});

const WsSpaceBlockSetCheckedRpc = Rpc.make(WS_METHODS.spaceBlockSetChecked, {
  payload: SpaceBlockSetCheckedInput,
  success: SpaceBlockResult,
  error: SpaceRpcError,
});

const WsSpaceBlockEditTableRpc = Rpc.make(WS_METHODS.spaceBlockEditTable, {
  payload: SpaceBlockEditTableInput,
  success: SpaceBlockResult,
  error: SpaceRpcError,
});

const WsSpaceBlockMoveRpc = Rpc.make(WS_METHODS.spaceBlockMove, {
  payload: SpaceBlockMoveInput,
  success: SpaceBlockResult,
  error: SpaceRpcError,
});

const WsSpaceBlockDeleteRpc = Rpc.make(WS_METHODS.spaceBlockDelete, {
  payload: SpaceBlockDeleteInput,
  success: SpaceBlockDeleteResult,
  error: SpaceRpcError,
});

const WsSpaceCommentAddRpc = Rpc.make(WS_METHODS.spaceCommentAdd, {
  payload: SpaceCommentAddInput,
  success: SpaceCommentResult,
  error: SpaceRpcError,
});

const WsSpaceCommentResolveRpc = Rpc.make(WS_METHODS.spaceCommentResolve, {
  payload: SpaceCommentRef,
  success: SpaceCommentResult,
  error: SpaceRpcError,
});

const WsSpaceCommentReopenRpc = Rpc.make(WS_METHODS.spaceCommentReopen, {
  payload: SpaceCommentRef,
  success: SpaceCommentResult,
  error: SpaceRpcError,
});

const WsSpaceDeckCreateRpc = Rpc.make(WS_METHODS.spaceDeckCreate, {
  payload: SpaceDeckCreateInput,
  success: SpaceDeckResult,
  error: SpaceRpcError,
});

const WsSpaceDeckCreateFromPageRpc = Rpc.make(WS_METHODS.spaceDeckCreateFromPage, {
  payload: SpaceDeckCreateFromPageInput,
  success: SpaceDeckResult,
  error: SpaceRpcError,
});

const WsSpaceDeckRenameRpc = Rpc.make(WS_METHODS.spaceDeckRename, {
  payload: SpaceDeckRenameInput,
  success: SpaceDeckResult,
  error: SpaceRpcError,
});

const WsSpaceDeckPublishRpc = Rpc.make(WS_METHODS.spaceDeckPublish, {
  payload: SpaceDeckPublishInput,
  success: SpaceDeckPublishResult,
  error: SpaceRpcError,
});

const WsSpaceDeckUnpublishRpc = Rpc.make(WS_METHODS.spaceDeckUnpublish, {
  payload: SpaceDeckRef,
  success: SpaceDeckUnpublishResult,
  error: SpaceRpcError,
});

const WsSpaceDeckTrashRpc = Rpc.make(WS_METHODS.spaceDeckTrash, {
  payload: SpaceDeckRef,
  success: SpaceDeckResult,
  error: SpaceRpcError,
});

const WsSpaceDeckRestoreRpc = Rpc.make(WS_METHODS.spaceDeckRestore, {
  payload: SpaceDeckRef,
  success: SpaceDeckResult,
  error: SpaceRpcError,
});

const WsSpaceDeckAskAgentRpc = Rpc.make(WS_METHODS.spaceDeckAskAgent, {
  payload: SpaceDeckAskAgentInput,
  success: SpaceDeckAgentResult,
  error: SpaceRpcError,
});

const WsSpaceDeckStopAgentRpc = Rpc.make(WS_METHODS.spaceDeckStopAgent, {
  payload: SpaceDeckAgentRef,
  success: SpaceDeckAgentResult,
  error: SpaceRpcError,
});

const WsSpaceDeckDismissAgentRpc = Rpc.make(WS_METHODS.spaceDeckDismissAgent, {
  payload: SpaceDeckAgentRef,
  success: SpaceDeckDeleteResult,
  error: SpaceRpcError,
});

const WsSpaceDeckDeleteRpc = Rpc.make(WS_METHODS.spaceDeckDelete, {
  payload: SpaceDeckRef,
  success: SpaceDeckDeleteResult,
  error: SpaceRpcError,
});

const WsSpaceSlideInsertRpc = Rpc.make(WS_METHODS.spaceSlideInsert, {
  payload: SpaceSlideInsertInput,
  success: SpaceSlideResult,
  error: SpaceRpcError,
});

const WsSpaceSlideUpdateRpc = Rpc.make(WS_METHODS.spaceSlideUpdate, {
  payload: SpaceSlideUpdateInput,
  success: SpaceSlideResult,
  error: SpaceRpcError,
});

const WsSpaceSlideMoveRpc = Rpc.make(WS_METHODS.spaceSlideMove, {
  payload: SpaceSlideMoveInput,
  success: SpaceSlideResult,
  error: SpaceRpcError,
});

const WsSpaceSlideDeleteRpc = Rpc.make(WS_METHODS.spaceSlideDelete, {
  payload: SpaceSlideDeleteInput,
  success: SpaceSlideDeleteResult,
  error: SpaceRpcError,
});

const WsSpaceImageAddRpc = Rpc.make(WS_METHODS.spaceImageAdd, {
  payload: SpaceImageAddInput,
  success: SpaceImageResult,
  error: SpaceRpcError,
});

const WsSpaceImageGenerateRpc = Rpc.make(WS_METHODS.spaceImageGenerate, {
  payload: SpaceImageGenerateInput,
  success: SpaceImageResult,
  error: Schema.Union([SpaceError, SpaceImageGenerationError, EnvironmentAuthorizationError]),
});

const WsSpaceImageTrashRpc = Rpc.make(WS_METHODS.spaceImageTrash, {
  payload: SpaceImageRef,
  success: SpaceImageResult,
  error: SpaceRpcError,
});

const WsSpaceImageRestoreRpc = Rpc.make(WS_METHODS.spaceImageRestore, {
  payload: SpaceImageRef,
  success: SpaceImageResult,
  error: SpaceRpcError,
});

const WsSpaceImageDeleteRpc = Rpc.make(WS_METHODS.spaceImageDelete, {
  payload: SpaceImageRef,
  success: SpaceImageDeleteResult,
  error: SpaceRpcError,
});

const WsSpaceImageProvidersRpc = Rpc.make(WS_METHODS.spaceImageProviders, {
  payload: Schema.Struct({}),
  success: SpaceImageProvidersResult,
  error: EnvironmentAuthorizationError,
});

const WsSpacePresenceUpdateRpc = Rpc.make(WS_METHODS.spacePresenceUpdate, {
  payload: SpacePresenceUpdateInput,
  success: SpacePresenceUpdateResult,
  error: SpaceRpcError,
});

const FlowRpcError = Schema.Union([
  FlowNotFound,
  FlowNodeTypeUnknown,
  FlowEdgeRefused,
  FlowHeld,
  EnvironmentAuthorizationError,
]);

const WsFlowNodeTypesRpc = Rpc.make(WS_METHODS.flowNodeTypes, {
  payload: FlowNodeTypesInput,
  success: FlowNodeTypesResult,
  error: FlowRpcError,
});

const WsFlowCreateRpc = Rpc.make(WS_METHODS.flowCreate, {
  payload: FlowCreateInput,
  success: FlowIdResult,
  error: FlowRpcError,
});

const WsFlowRenameRpc = Rpc.make(WS_METHODS.flowRename, {
  payload: FlowRenameInput,
  success: FlowIdResult,
  error: FlowRpcError,
});

const WsFlowDeleteRpc = Rpc.make(WS_METHODS.flowDelete, {
  payload: FlowDeleteInput,
  success: FlowIdResult,
  error: FlowRpcError,
});

const WsFlowSetEnabledRpc = Rpc.make(WS_METHODS.flowSetEnabled, {
  payload: FlowSetEnabledInput,
  success: FlowIdResult,
  error: FlowRpcError,
});

const WsFlowSetKeepTriggerValuesRpc = Rpc.make(WS_METHODS.flowSetKeepTriggerValues, {
  payload: FlowSetKeepTriggerValuesInput,
  success: FlowIdResult,
  error: FlowRpcError,
});

const WsFlowNodeAddRpc = Rpc.make(WS_METHODS.flowNodeAdd, {
  payload: FlowNodeAddInput,
  success: FlowNodeAddResult,
  error: FlowRpcError,
});

const WsFlowNodeUpdateRpc = Rpc.make(WS_METHODS.flowNodeUpdate, {
  payload: FlowNodeUpdateInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowNodeMoveRpc = Rpc.make(WS_METHODS.flowNodeMove, {
  payload: FlowNodeMoveInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowNodeRemoveRpc = Rpc.make(WS_METHODS.flowNodeRemove, {
  payload: FlowNodeRemoveInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowEdgeConnectRpc = Rpc.make(WS_METHODS.flowEdgeConnect, {
  payload: FlowEdgeConnectInput,
  success: FlowEdgeConnectResult,
  error: FlowRpcError,
});

const WsFlowEdgeDisconnectRpc = Rpc.make(WS_METHODS.flowEdgeDisconnect, {
  payload: FlowEdgeDisconnectInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowRunNowRpc = Rpc.make(WS_METHODS.flowRunNow, {
  payload: FlowRunNowInput,
  success: FlowRunNowResult,
  error: FlowRpcError,
});

const WsFlowRunCancelRpc = Rpc.make(WS_METHODS.flowRunCancel, {
  payload: FlowRunCancelInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowRunDecideRpc = Rpc.make(WS_METHODS.flowRunDecide, {
  payload: FlowRunDecideInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowRunValueRpc = Rpc.make(WS_METHODS.flowRunValue, {
  payload: FlowRunValueInput,
  success: FlowRunValueResult,
  error: FlowRpcError,
});

const WsFlowMermaidRpc = Rpc.make(WS_METHODS.flowMermaid, {
  payload: FlowMermaidInput,
  success: FlowMermaidResult,
  error: FlowRpcError,
});

const WsFlowNodeResetRpc = Rpc.make(WS_METHODS.flowNodeReset, {
  payload: FlowNodeResetInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowResetRpc = Rpc.make(WS_METHODS.flowReset, {
  payload: FlowResetInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowDuplicateRpc = Rpc.make(WS_METHODS.flowDuplicate, {
  payload: FlowDuplicateInput,
  success: FlowIdResult,
  error: FlowRpcError,
});

const WsFlowGrantRpc = Rpc.make(WS_METHODS.flowGrant, {
  payload: FlowGrantInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsFlowRevokeRpc = Rpc.make(WS_METHODS.flowRevoke, {
  payload: FlowRevokeInput,
  success: FlowAck,
  error: FlowRpcError,
});

const WsMermaidRenderRpc = Rpc.make(WS_METHODS.mermaidRender, {
  payload: MermaidRenderInput,
  success: MermaidRenderResult,
  error: EnvironmentAuthorizationError,
});

const WsSubscribeAuthAccessRpc = Rpc.make(WS_METHODS.subscribeAuthAccess, {
  payload: Schema.Struct({}),
  success: AuthAccessStreamEvent,
  error: Schema.Union([AuthAccessStreamError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsSubscribeBackgroundPolicyRpc = Rpc.make(WS_METHODS.subscribeBackgroundPolicy, {
  payload: Schema.Struct({}),
  success: BackgroundPolicySnapshot,
  error: EnvironmentAuthorizationError,
  stream: true,
});

// The MC's update control messages, for the desktop app that started it.
const WsSubscribeDesktopUpdateControlRpc = Rpc.make(WS_METHODS.subscribeDesktopUpdateControl, {
  payload: Schema.Struct({}),
  success: DesktopUpdateControlMessage,
  error: Schema.Union([ServerSelfUpdateError, EnvironmentAuthorizationError]),
  stream: true,
});

const WsSubscribeResourceTelemetryRpc = Rpc.make(WS_METHODS.subscribeResourceTelemetry, {
  payload: Schema.Struct({}),
  success: ResourceTelemetrySnapshot,
  error: EnvironmentAuthorizationError,
  stream: true,
});

export const WsRpcGroup = RpcGroup.make(
  WsServerProbeRpc,
  WsServerGetConfigRpc,
  WsServerRefreshProvidersRpc,
  WsServerCheckSecretSourceRpc,
  WsServerUpdateProviderRpc,
  WsProviderConsumeResetCreditRpc,
  WsProviderAuthStartRpc,
  WsProviderAuthCompleteRpc,
  WsProviderChatGptMoveRpc,
  WsProviderAuthRespondRpc,
  WsProviderAuthCancelRpc,
  WsProviderAuthLogoutRpc,
  WsProviderAuthSubscribeRpc,
  WsProviderInstallStartRpc,
  WsProviderInstallCancelRpc,
  WsProviderInstallSubscribeRpc,
  WsProviderInstallRemoveRpc,
  WsServerUpdateServerRpc,
  WsServerUpdateServerWithProgressRpc,
  WsServerCommitDesktopUpdateRpc,
  WsServerUpsertKeybindingRpc,
  WsServerRemoveKeybindingRpc,
  WsServerGetSettingsRpc,
  WsServerUpdateSettingsRpc,
  WsServerDiscoverSourceControlRpc,
  WsServerSearchAcpRegistryRpc,
  WsServerPrepareAcpRegistryAgentRpc,
  WsServerUninstallAcpRegistryManagedBinaryRpc,
  WsServerAcceptAcpRegistryUrlAuthRpc,
  WsServerPrepareTriageRpc,
  WsServerListAcpRegistrySessionsRpc,
  WsServerImportAcpRegistrySessionRpc,
  WsServerDeleteAcpRegistrySessionRpc,
  WsServerListAcpRegistryProvidersRpc,
  WsServerSetAcpRegistryProviderRpc,
  WsServerDisableAcpRegistryProviderRpc,
  WsServerLogoutAcpRegistryRpc,
  WsServerGetTraceDiagnosticsRpc,
  WsServerGetProcessDiagnosticsRpc,
  WsServerGetOpenShellStatusRpc,
  WsServerRunOpenShellOperationRpc,
  WsServerSubscribeOpenShellOperationRpc,
  WsServerGetHostResourcesRpc,
  WsServerGetProcessResourceHistoryRpc,
  WsServerGetResourceTelemetryHistoryRpc,
  WsServerRetryResourceTelemetryRpc,
  WsServerGetUsageSummaryRpc,
  WsServerRefreshUsageRatesRpc,
  WsServerSignalProcessRpc,
  WsScheduledTasksListRpc,
  WsScheduledTasksSubscribeRpc,
  WsScheduledTasksUpsertRpc,
  WsScheduledTasksSetEnabledRpc,
  WsScheduledTasksDeleteRpc,
  WsScheduledTasksRunNowRpc,
  WsScheduledTasksListWebhookDeliveriesRpc,
  WsScheduledTasksWebhookUrlRpc,
  WsScheduledTasksRotateWebhookTokenRpc,
  WsSpaceListRpc,
  WsSpaceCreateRpc,
  WsSpaceRenameRpc,
  WsSpaceDeleteRpc,
  WsSpacePageCreateRpc,
  WsSpacePageRenameRpc,
  WsSpacePageMoveRpc,
  WsSpacePageTrashRpc,
  WsSpacePageRestoreRpc,
  WsSpacePageDeleteRpc,
  WsSpacePagePublishRpc,
  WsSpacePageUnpublishRpc,
  WsSpacePageExportMarkdownRpc,
  WsSpacePageImportMarkdownRpc,
  WsSpacePageCopyRpc,
  WsSpacePageOpenFileRpc,
  WsSpacePageSyncFileRpc,
  WsSpaceFilesListRpc,
  WsSpaceFilesOpenRpc,
  WsSpaceFilesScanRpc,
  WsSpacePageCreateFromThreadRpc,
  WsSpacePageHistoryRpc,
  WsSpaceSearchRpc,
  WsSpacePageLinksRpc,
  WsSpaceLinksDeadRpc,
  WsSpacePageVersionRpc,
  WsSpacePageRestoreVersionRpc,
  WsSpacePageAskAgentRpc,
  WsSpacePageAgentTargetRpc,
  WsSpacePageStopAgentRpc,
  WsSpacePageDismissAgentRpc,
  WsSpacePageScheduleSetRpc,
  WsSpacePageScheduleSetEnabledRpc,
  WsSpacePageScheduleRunNowRpc,
  WsSpacePageScheduleRemoveRpc,
  WsSpaceBlockInsertRpc,
  WsSpaceBlockUpdateRpc,
  WsSpaceBlockResolveConflictRpc,
  WsSpaceBlockSetCheckedRpc,
  WsSpaceBlockEditTableRpc,
  WsSpaceBlockMoveRpc,
  WsSpaceBlockDeleteRpc,
  WsSpaceBlockVisualizeRpc,
  WsSpaceCommentAddRpc,
  WsSpaceCommentResolveRpc,
  WsSpaceCommentReopenRpc,
  WsSpaceDeckCreateRpc,
  WsSpaceDeckCreateFromPageRpc,
  WsSpaceDeckRenameRpc,
  WsSpaceDeckPublishRpc,
  WsSpaceDeckUnpublishRpc,
  WsSpaceDeckTrashRpc,
  WsSpaceDeckRestoreRpc,
  WsSpaceDeckDeleteRpc,
  WsSpaceDeckAskAgentRpc,
  WsSpaceDeckStopAgentRpc,
  WsSpaceDeckDismissAgentRpc,
  WsSpaceSlideInsertRpc,
  WsSpaceSlideUpdateRpc,
  WsSpaceSlideMoveRpc,
  WsSpaceSlideDeleteRpc,
  WsSpaceImageAddRpc,
  WsSpaceImageGenerateRpc,
  WsSpaceImageTrashRpc,
  WsSpaceImageRestoreRpc,
  WsSpaceImageDeleteRpc,
  WsSpaceImageProvidersRpc,
  WsSpacePresenceUpdateRpc,
  WsFlowNodeTypesRpc,
  WsFlowCreateRpc,
  WsFlowRenameRpc,
  WsFlowDeleteRpc,
  WsFlowSetEnabledRpc,
  WsFlowSetKeepTriggerValuesRpc,
  WsFlowNodeAddRpc,
  WsFlowNodeUpdateRpc,
  WsFlowNodeMoveRpc,
  WsFlowNodeRemoveRpc,
  WsFlowEdgeConnectRpc,
  WsFlowEdgeDisconnectRpc,
  WsFlowRunNowRpc,
  WsFlowRunCancelRpc,
  WsFlowRunDecideRpc,
  WsFlowRunValueRpc,
  WsFlowMermaidRpc,
  WsFlowNodeResetRpc,
  WsFlowResetRpc,
  WsFlowDuplicateRpc,
  WsFlowGrantRpc,
  WsFlowRevokeRpc,
  WsMermaidRenderRpc,
  WsServerReportClientActivityRpc,
  WsServerReportHostPowerStateRpc,
  WsServerReportDesktopUpdateStatusRpc,
  WsServerGetBackgroundPolicyRpc,
  WsServerReclaimStoreSpaceRpc,
  WsServerDismissStoreReclaimRpc,
  WsClusterStatusRpc,
  WsClusterInviteRpc,
  WsClusterJoinRpc,
  WsClusterRemoveRpc,
  WsClusterSwitchRpc,
  WsClusterReconnectRpc,
  WsClusterUpdateRpc,
  WsRegisterPushRpc,
  WsUnregisterPushRpc,
  WsPullRequestsListRpc,
  WsPullRequestsListStatsRpc,
  WsPullRequestsSummaryRpc,
  WsPullRequestsRoutingRpc,
  WsPullRequestsRoutingIdentityRpc,
  WsPullRequestsStackRpc,
  WsPullRequestsLinkedThreadsRpc,
  WsPullRequestsDetailRpc,
  WsPullRequestsPreviewRpc,
  WsPullRequestsChecksRpc,
  WsPullRequestsActivityRpc,
  WsPullRequestsThreadCommentsRpc,
  WsPullRequestsChangeBreakdownRpc,
  WsPullRequestsDiffFileContentsRpc,
  WsPullRequestsFilesViewedRpc,
  WsPullRequestsSetFilesViewedRpc,
  WsPullRequestsRunActionRpc,
  WsPullRequestsUpdateRpc,
  WsPullRequestsCommentRpc,
  WsPullRequestsUpdateCommentRpc,
  WsPullRequestsSubmitReviewRpc,
  WsPullRequestsReplyToThreadRpc,
  WsPullRequestsSetThreadResolutionRpc,
  WsPullRequestsSetReactionRpc,
  WsPullRequestsInvalidateRpc,
  WsPullRequestsReportStateRpc,
  WsPullRequestsSubscribeRefreshesRpc,
  WsPullRequestsReviewerCandidatesRpc,
  WsPullRequestsRequestReviewersRpc,
  WsPullRequestsLabelCandidatesRpc,
  WsPullRequestsReferenceCandidatesRpc,
  WsPullRequestsSetLabelsRpc,
  WsSourceControlLookupRepositoryRpc,
  WsSourceControlCloneRepositoryRpc,
  WsSourceControlPublishRepositoryRpc,
  WsProjectCloneStartRpc,
  WsProjectCloneCancelRpc,
  WsProjectCloneRetryRpc,
  WsSubscribeProjectClonesRpc,
  WsProjectsListEntriesRpc,
  WsProjectsListIgnoredFilesRpc,
  WsProjectsReadFileRpc,
  WsProjectsSearchContentsRpc,
  WsProjectsSearchEntriesRpc,
  WsProjectsWriteFileRpc,
  WsProjectsMutateRpc,
  WsProjectsCreateNewRpc,
  WsShellOpenInEditorRpc,
  WsFilesystemBrowseRpc,
  WsFilesLocalPathRpc,
  WsAgentSessionsScanRpc,
  WsAgentSessionsImportRpc,
  WsAssetsCreateUrlRpc,
  WsAssetsPersistChatAttachmentsRpc,
  WsAttachmentsCreateUploadUrlRpc,
  WsAttachmentsDeleteRpc,
  WsMcpAppsCallToolRpc,
  WsMcpAppsToolInfoRpc,
  WsMcpAppsReadResourceRpc,
  WsMcpAppsUpdateModelContextRpc,
  WsProviderUploadFeedbackRpc,
  WsSubscribeVcsStatusRpc,
  WsSubscribeWorktreeSetupRpc,
  WsSubscribeSpacePresenceRpc,
  WsWorktreeSetupCancelRpc,
  WsWorktreeSetupRetryRpc,
  WsVcsPullRpc,
  WsVcsRefreshStatusRpc,
  WsGitRunStackedActionRpc,
  WsGitResolvePullRequestRpc,
  WsGitPreparePullRequestThreadRpc,
  WsVcsListRefsRpc,
  WsVcsCreateWorktreeRpc,
  WsVcsRemoveWorktreeRpc,
  WsVcsCreateRefRpc,
  WsVcsSwitchRefRpc,
  WsVcsInitRpc,
  WsReviewGetDiffPreviewRpc,
  WsReviewGetDiffFileContentsRpc,
  WsReviewGetBranchCommitsRpc,
  WsReviewGetCommitDiffRpc,
  WsReviewGetCommitLinkRpc,
  WsTerminalOpenRpc,
  WsTerminalAttachRpc,
  WsTerminalWriteRpc,
  WsTerminalResizeRpc,
  WsTerminalClearRpc,
  WsTerminalRestartRpc,
  WsTerminalCloseRpc,
  WsTerminalListRpc,
  WsSubscribeTerminalEventsRpc,
  WsSubscribeTerminalMetadataRpc,
  WsPreviewOpenRpc,
  WsPreviewNavigateRpc,
  WsPreviewResizeRpc,
  WsPreviewRefreshRpc,
  WsPreviewCloseRpc,
  WsPreviewListRpc,
  WsPreviewForwardRpc,
  WsPreviewStopLocalServerRpc,
  WsPreviewReportStatusRpc,
  WsPreviewAutomationConnectRpc,
  WsPreviewAutomationRespondRpc,
  WsPreviewAutomationFocusHostRpc,
  WsSubscribePreviewEventsRpc,
  WsSubscribeDiscoveredLocalServersRpc,
  WsDeviceConfigureRpc,
  WsDeviceListRpc,
  WsDeviceTestHostRpc,
  WsDeviceEasAccountRpc,
  WsDeviceSimlockIdentityRpc,
  WsDeviceOpenRpc,
  WsDeviceCloseRpc,
  WsDeviceShutdownRpc,
  WsDeviceDetailRpc,
  WsDeviceActionRpc,
  WsSubscribeDeviceStateRpc,
  WsSubscribeServerConfigRpc,
  WsSubscribeServerLifecycleRpc,
  WsSubscribeAuthAccessRpc,
  WsSubscribeBackgroundPolicyRpc,
  WsSubscribeResourceTelemetryRpc,
  WsSubscribeDesktopUpdateControlRpc,
  WsOrchestrationV2DispatchCommandRpc,
  WsOrchestrationV2GetWorkflowScriptRpc,
  WsOrchestrationV2GetTurnDiffRpc,
  WsOrchestrationV2GetFullThreadDiffRpc,
  WsOrchestrationV2GetCommandOutputRpc,
  WsOrchestrationV2GetFileChangeDiffRpc,
  WsOrchestrationV2SearchThreadRpc,
  WsOrchestrationV2SearchThreadsRpc,
  WsOrchestrationV2GetArchivedShellSnapshotRpc,
  WsOrchestrationV2GetThreadProjectionRpc,
  WsOrchestrationV2LaunchThreadRpc,
  WsOrchestrationV2SubscribeArchivedShellRpc,
  WsOrchestrationV2SubscribeShellRpc,
  WsOrchestrationV2SubscribeThreadRpc,
);
