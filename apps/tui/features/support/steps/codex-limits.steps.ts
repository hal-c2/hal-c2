// providers/codex.feature on the terminal client: a turn stopped by a ChatGPT plan's limit
// for other apps, a managed access policy's refusal, and a proxied limit's reset time.
// The MC's thread row says why the run failed; these steps hand the client that row.
import { expect } from "bun:test";
import {
  CHATGPT_USAGE_LIMIT_CODE,
  CHATGPT_WORKSPACE_ADMIN_REQUEST,
  CHATGPT_WORKSPACE_USAGE_LIMIT_CODE,
} from "@hal-c2/shared/usageLimits";

import { step } from "../../steps.ts";
import { PROVIDERS, project, shell } from "../fakeClient.ts";
import { clickText, threadRows } from "../threadUi.ts";
import { settle, updateThread, type ThreadWorld } from "../threadWorld.ts";
import { itemsOf, linesOf } from "../turnWorld.ts";
import { snapshot } from "../world.ts";

interface LimitWorld extends ThreadWorld {
  /** ChatGPT's code for the plan's limit the account runs into. */
  chatGptCode?: string;
  /** When Codex said the proxied limit resets. */
  proxiedResetAt?: string;
}

// The MC's own wording for each sharing limit (HalC2.Codex.SharingLimit), not Codex's.
const SHARING_MESSAGE: Record<string, string> = {
  [CHATGPT_USAGE_LIMIT_CODE]:
    "Your ChatGPT usage limit was reached. Check ChatGPT Usage settings for your available allowance.",
  [CHATGPT_WORKSPACE_USAGE_LIMIT_CODE]:
    "You reached your workspace's limit for using ChatGPT in other apps. Ask your workspace admin to increase it.",
};

const MANAGED_REFUSAL =
  "Codex's managed requirements do not allow `sandbox_mode` `DangerFullAccess`, which this thread's access mode uses. Switch the thread to an access mode the policy allows.";

/** The open thread's shell row once its latest run stopped with `error`. */
async function stopped(ctx: ThreadWorld, error: string, extra: Record<string, unknown> = {}) {
  if (!ctx.thread) await updateThread(ctx, () => ({}));
  ctx.fake!.emitShell(
    shell(
      [
        {
          id: "t1",
          projectId: "p1",
          title: "Thread one",
          updatedAt: "2026-07-13T00:00:00.000Z",
          session: { status: "error", lastError: error },
          latestTurn: null,
          ...extra,
        },
      ] as never,
      [{ ...project, title: ctx.projectTitle ?? project.title }] as never,
    ),
  );
  await settle();
  await snapshot(ctx);
}

/** A turn stopped at the ChatGPT limit `code` names; the MC gives no reset time for it. */
const stoppedAtChatGptLimit = (ctx: LimitWorld, code: string) =>
  stopped(ctx, SHARING_MESSAGE[code]!, {
    lastErrorClass: "usage_limit",
    lastErrorCode: code,
    usageLimitResetAt: null,
  });

const notice = (ctx: ThreadWorld) => {
  const notices = itemsOf(ctx, "notice");
  expect(notices).toHaveLength(1);
  return linesOf(notices[0]!).map((row) => row.trim());
};

step(
  /^Codex is signed in with (a personal ChatGPT plan|a ChatGPT Business workspace)$/,
  (ctx: LimitWorld, plan: string) => {
    ctx.chatGptCode = plan.includes("Business")
      ? CHATGPT_WORKSPACE_USAGE_LIMIT_CODE
      : CHATGPT_USAGE_LIMIT_CODE;
  },
);

step("a turn stops because the plan's limit for other apps is reached", (ctx: LimitWorld) =>
  stoppedAtChatGptLimit(ctx, ctx.chatGptCode!),
);

step(
  /^a turn stopped at a ChatGPT (sharing|Business workspace) limit$/,
  (ctx: LimitWorld, kind: string) =>
    stoppedAtChatGptLimit(
      ctx,
      kind === "sharing" ? CHATGPT_USAGE_LIMIT_CODE : CHATGPT_WORKSPACE_USAGE_LIMIT_CODE,
    ),
);

// Codex's raw disconnect; the MC classifies it as the sharing limit and rewrites the message.
step("a turn stops with {string}", async (ctx: LimitWorld, raw: string) => {
  expect(raw).toContain("Subscription Sharing usage limit");
  await stoppedAtChatGptLimit(ctx, ctx.chatGptCode ?? CHATGPT_USAGE_LIMIT_CODE);
});

step(
  "the thread shows the ChatGPT limit with {string}",
  async (ctx: LimitWorld, action: string) => {
    const rows = notice(ctx);
    expect(rows[0]).toMatch(/^⚠ ChatGPT usage limit reached/);
    expect(rows).toContain(`→ ${action}`);
    const screen = await snapshot(ctx);
    expect(screen).toContain("ChatGPT usage limit reached");
    expect(screen).toContain(`→ ${action}`);
    // Codex's raw text is not what the user reads.
    expect(screen).not.toContain("Subscription Sharing");
  },
);

step("the thread is marked limited, not failed", async (ctx: ThreadWorld) => {
  const [row] = threadRows(ctx);
  expect(row?.thread.status).toBe("limited");
  expect(row?.thread.statusLabel).toBe("Limited");
  expect(await snapshot(ctx)).toContain("Limited");
  expect(notice(ctx)[0]).toMatch(/^⚠ /);
});

step(
  "without a reset time from the sharing limit, the user is offered a manual retry",
  async (ctx: ThreadWorld) => {
    expect(notice(ctx)).toContain("Reset time unavailable; retry manually");
    expect(await snapshot(ctx)).toContain("Reset time unavailable; retry manually");
  },
);

// Codex's own 5-hour window resets in two hours; the sharing limit still has no reset time.
step(
  "an ordinary Codex usage reset is not taken as the sharing limit's reset",
  async (ctx: ThreadWorld) => {
    const now = Date.now();
    ctx.fake!.settings.usageLimits = {
      providers: [
        {
          ...PROVIDERS[0]!,
          installed: true,
          status: "ready",
          auth: { status: "authenticated", email: "sam@example.com" },
          slashCommands: [],
          usageLimits: {
            checkedAt: new Date(now).toISOString(),
            windows: [
              {
                id: "primary",
                kind: "session",
                label: "5-hour",
                usedPercent: 100,
                resetsAt: new Date(now + 2 * 3_600_000).toISOString(),
                windowDurationMins: 300,
              },
            ],
          },
        },
      ],
      sources: [],
    } as never;
    ctx.fake!.settings.emitUsageLimits();
    await settle();
    const rows = notice(ctx);
    expect(rows).toContain("Reset time unavailable; retry manually");
    expect(rows.join("\n")).not.toContain("retry at");
  },
);

step("one usage-limit notice shows above the composer", async (ctx: ThreadWorld) => {
  // One notice, not the limit plus the thread's error.
  const rows = notice(ctx);
  expect(rows[0]).toMatch(/^⚠ ChatGPT usage limit reached/);
  const screen = (await snapshot(ctx)).split("\n");
  const title = screen.findIndex((row) => row.includes("ChatGPT usage limit reached"));
  expect(title).toBeGreaterThanOrEqual(0);
  expect(screen.filter((row) => row.includes("usage limit")).length).toBe(1);
  // The timeline's last item, so it sits right above the prompt.
  expect(itemsOf(ctx, "notice")[0]).toBe(
    (ctx.host!.state.get("timeline") as { items: unknown[] }).items.at(-1) as never,
  );
});

step(
  'its "Manage usage" or "Copy request for admin" action sits inside that notice',
  (ctx: ThreadWorld) => {
    const rows = notice(ctx);
    expect(rows.some((row) => row === "→ Manage usage" || row === "→ Copy request for admin")).toBe(
      true,
    );
  },
);

step(
  /^the user chooses "(Copy request for admin|Manage usage)"$/,
  (ctx: ThreadWorld, label: string) => clickText(ctx, `→ ${label}`),
);

step("the request for the admin is copied", (ctx: ThreadWorld) => {
  expect(ctx.clipboard?.at(-1)).toBe(CHATGPT_WORKSPACE_ADMIN_REQUEST);
});

// --- A managed access policy ------------------------------------------------------------

step("a managed Codex policy forbids the thread's approval policy or sandbox mode", () => {});

// The MC turns Codex's constraint error into this plain failure (no usage-limit class).
step("Codex refuses to start a turn with a constraint error for that setting", (ctx: ThreadWorld) =>
  stopped(ctx, MANAGED_REFUSAL),
);

step(
  "the turn fails naming the managed policy, the rejected setting and value, and advising another access mode",
  async (ctx: ThreadWorld) => {
    const text = notice(ctx).join(" ");
    expect(text).toContain("✖ Codex's managed requirements");
    expect(text).toContain("`sandbox_mode` `DangerFullAccess`");
    expect(text).toContain("Switch the thread to an access mode the policy allows.");
    expect(text.toLowerCase()).not.toContain("retry");
    expect(threadRows(ctx)[0]?.thread.status).toBe("failed");
    expect(await snapshot(ctx)).toContain("managed requirements");
  },
);

step(
  "the error hides the requirement file path and the allowed-values list",
  (ctx: ThreadWorld) => {
    const text = notice(ctx).join(" ");
    expect(text).not.toContain("requirements.toml");
    expect(text).not.toContain("ReadOnly");
    expect(text).not.toContain("allowed set");
  },
);

// --- A proxied limit --------------------------------------------------------------------

// The MC reads Codex's local retry time in Codex's time zone into the row's reset.
step(
  "the proxy omits the reset from its limits but Codex reports a local retry time",
  (ctx: LimitWorld) => {
    const reset = new Date(Date.now() + 3 * 3_600_000);
    reset.setMinutes(37, 0, 0);
    ctx.proxiedResetAt = reset.toISOString();
  },
);

step("the thread reaches that limit", (ctx: LimitWorld) =>
  stopped(ctx, "You've hit your usage limit.", {
    lastErrorClass: "usage_limit",
    usageLimitResetAt: ctx.proxiedResetAt,
  }),
);

step(
  "the user can resume at the reported time interpreted in Codex's time zone",
  async (ctx: LimitWorld) => {
    const [title] = notice(ctx);
    expect(title).toMatch(/^⚠ Usage limit reached · retry at .*:37/);
    expect(await snapshot(ctx)).toContain("Usage limit reached · retry at");
    expect(threadRows(ctx)[0]?.thread.status).toBe("limited");
  },
);
