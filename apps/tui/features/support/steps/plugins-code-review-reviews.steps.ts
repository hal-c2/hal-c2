// source-control/agent-code-review.feature: the Reviews page the terminal draws for the
// code-review plugin (`sections/reviews.ts`), opened by "Reviews…" in the palette. The
// plugin's own proofs are the MC's; this plays its `reviews` topic and the calls the page makes.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  answer,
  closePluginPage,
  openPluginPage,
  plugin,
  words,
  type McPluginWorld,
} from "../mcPluginWorld.ts";
import { chooseRow, connected, fillField, mc, pageText, sectionState } from "../settingsWorld.ts";
import { pressKey, settle } from "../world.ts";
import { ownPages } from "./plugins-parts.steps.ts";
import { chooseCommand } from "../threadUi.ts";

interface Fake {
  [field: string]: any;
}

interface ReviewsWorld extends McPluginWorld {
  reviewsState?: {
    reviews: Fake[];
    /** What `review` answers beyond the list's own fields. */
    findings: Map<string, Fake>;
    pausedUntil: string | null;
    calls: Array<{ method: string; input: any }>;
    /** What `settings` answers: the agents, sandbox machines and trusted-login warnings. */
    facts: Fake;
    publish: () => void;
  };
}

const TITLES: Record<number, [string, string]> = {
  12: ["Add rate limits", "feature/12"],
  13: ["Cache session lookups", "feature/13"],
  14: ["Fix retries", "feature/14"],
};

function world(ctx: ReviewsWorld) {
  if (ctx.reviewsState) return ctx.reviewsState;
  (plugin(ctx, "code-review") as Fake).enabled = true;
  if (ctx.app) mc(ctx).emitPlugins("");
  const state: NonNullable<ReviewsWorld["reviewsState"]> = {
    reviews: [],
    findings: new Map(),
    pausedUntil: null,
    calls: [],
    facts: { providers: [], sandboxMachines: {}, trustedWarnings: [] },
    publish: () =>
      mc(ctx).emitPluginTopic("", "code-review", "reviews", {
        // The list leaves out the findings; opening a review reads them.
        reviews: state.reviews.map(
          ({ summary: _s, comments: _c, general: _g, validation: _v, ...listed }) =>
            structuredClone(listed),
        ),
        problem: null,
        pausedUntil: state.pausedUntil,
        unwatched: [],
        trustedWarnings: state.facts.trustedWarnings,
        watching: ["acme/api"],
        activation: "selective",
        activationByRepository: {},
        checkedAt: "2026-11-22T10:00:00Z",
      }),
  };
  ctx.reviewsState = state;
  state.publish();
  const find = (key: string) => {
    const found = state.reviews.find((each) => each.key === key);
    if (!found) throw new Error(`There is no review ${key}.`);
    return found;
  };
  mc(ctx).on("plugins.call", (payload: { id: string; method: string; input: any }) => {
    expect(payload.id).toBe("code-review");
    const { method, input } = payload;
    state.calls.push({ method, input });
    switch (method) {
      case "review":
        return structuredClone(find(input.key));
      case "settings":
        return structuredClone(state.facts);
      case "start":
        state.reviews.push(
          review(input.number, "running", {
            repository: input.repository,
            key: `r${input.number}`,
          }),
        );
        state.publish();
        return {};
      case "retry": {
        find(input.key).status = "running";
        state.publish();
        return {};
      }
      case "resume":
        state.pausedUntil = null;
        state.publish();
        return {};
      case "approve":
        Object.assign(find(input.key), {
          approved: { headSha: input.headSha },
          status: "waiting",
        });
        state.publish();
        return {};
      case "unapprove":
        find(input.key).approved = null;
        state.publish();
        return {};
      case "dismiss": {
        const comment = find(input.key).comments.find((each: Fake) => each.id === input.commentId);
        comment.dismissed = input.dismissed;
        find(input.key).version += 1;
        state.publish();
        return {};
      }
      case "preview": {
        const found = find(input.key);
        return {
          version: found.version,
          verdict: found.verdict,
          body: found.summary,
          comments: found.comments.filter((each: Fake) => !each.dismissed),
        };
      }
      case "publish":
        find(input.key).status = "published";
        state.publish();
        return {};
      case "discard": {
        // As the plugin does: a run other than the one the user was shown stays.
        const found = find(input.key);
        if (input.threadId !== found.threadId)
          throw new Error("The review was run again since you were asked.");
        state.reviews.splice(state.reviews.indexOf(found), 1);
        state.publish();
        return {};
      }
      default:
        return {};
    }
  });
  return state;
}

function review(number: number, status: string, extra: Fake = {}): Fake {
  const [title, headBranch] = TITLES[number] ?? [`Pull request ${number}`, `feature/${number}`];
  return {
    key: `r${number}`,
    number,
    title,
    repository: "acme/api",
    author: "octocat",
    headBranch,
    baseBranch: "main",
    headSha: `head${number}aaaa`,
    status,
    verdict: null,
    version: 1,
    untrusted: null,
    approved: null,
    elsewhere: null,
    comments: [],
    ...extra,
  };
}

const reviewOf = (ctx: ReviewsWorld, number: number) => {
  const found = world(ctx).reviews.find((each) => each.number === number);
  expect(found, `no review of #${number}`).toBeDefined();
  return found!;
};

const put = (ctx: ReviewsWorld, number: number, status: string, extra: Fake = {}) => {
  const state = world(ctx);
  const known = state.reviews.find((each) => each.number === number);
  if (known) Object.assign(known, { status, ...extra });
  else state.reviews.push(review(number, status, extra));
  state.publish();
};

const callsTo = (ctx: ReviewsWorld, method: string) =>
  world(ctx).calls.filter((call) => call.method === method);

/** The palette's "Reviews…" opens this machine's page. */
async function openPage(ctx: ReviewsWorld) {
  world(ctx);
  await connected(ctx);
  if (!ctx.host || sectionState(ctx)?.id !== "reviews") {
    await chooseCommand(ctx, "Reviews…");
    await settle(ctx);
  }
  expect(sectionState(ctx).id).toBe("reviews");
  await settle(ctx);
}

async function openReview(ctx: ReviewsWorld, number: number) {
  await openPage(ctx);
  if (sectionState(ctx).title !== `#${number}`) {
    if (/^#\d+$/.test(sectionState(ctx).title)) await pressKey(ctx, "Esc");
    await chooseRow(ctx, `#${number} `);
  }
  expect(sectionState(ctx).title).toBe(`#${number}`);
}

const STRANGER = '"stranger" is not a member or collaborator.';

step(
  "reviews of #{int} running, #{int} waiting to be published and #{int} failed",
  (ctx: ReviewsWorld, running: number, waiting: number, failed: number) => {
    world(ctx);
    put(ctx, running, "running");
    put(ctx, waiting, "waiting", { verdict: "approve" });
    put(ctx, failed, "failed", { error: "The agent stopped." });
  },
);

// The terminal opens the page from the palette, not as a tab beside the threads.
ownPages.set("Reviews", async (ctx) => {
  if (!(ctx as ReviewsWorld).reviewsState) return false;
  await openPage(ctx as ReviewsWorld);
  return true;
});

step("#{int}, #{int} and #{int} are listed with their states", (ctx: ReviewsWorld) => {
  const text = words(ctx);
  expect(text).toMatch(/Running\s+#12 Add rate limits\s+running/);
  expect(text).toMatch(/Waiting\s+#13 Cache session lookups\s+waiting/);
  expect(text).toMatch(/Failed\s+#14 Fix retries\s+failed/);
});

step("the user searches the reviews for {string}", async (ctx: ReviewsWorld, text: string) => {
  await chooseRow(ctx, "Search");
  await fillField(ctx, text);
});

step("only #{int} is listed", (ctx: ReviewsWorld, number: number) => {
  const rows = sectionState(ctx).lines.filter((line) => /^\s*#\d+ /.test(line));
  expect(rows).toHaveLength(1);
  expect(rows[0]).toContain(`#${number} `);
});

step(
  "#{int} by {string}, who is not a member or collaborator, is listed",
  (ctx: ReviewsWorld, number: number, login: string) => {
    put(ctx, number, "failed", {
      author: login,
      untrusted: `"${login}" is not a member or collaborator.`,
    });
  },
);

step(
  "#{int} by {string}, who is not a member or collaborator, is listed with an approval of an earlier commit",
  (ctx: ReviewsWorld, number: number, login: string) => {
    put(ctx, number, "failed", {
      author: login,
      untrusted: `"${login}" is not a member or collaborator.`,
      approved: { headSha: "earlier000" },
    });
  },
);

step(
  'the user opens the review of #{int} on the "Reviews" page',
  async (ctx: ReviewsWorld, n: number) => {
    await openReview(ctx, n);
  },
);

step("it says {string} is not a member or collaborator", (ctx: ReviewsWorld, login: string) => {
  expect(words(ctx)).toContain(`"${login}" is not a member or collaborator.`);
});

step(
  "the user can approve #{int} at the commit shown, and withdraw the approval",
  async (ctx: ReviewsWorld, number: number) => {
    // The commit the approval vouches for is named before it is given.
    const { headSha } = reviewOf(ctx, number);
    expect(words(ctx)).toContain(`At commit ${headSha.slice(0, 7)} into main`);
    await chooseRow(ctx, "Approve and review");
    expect(callsTo(ctx, "approve")).toEqual([
      {
        method: "approve",
        input: { key: `r${number}`, headSha: reviewOf(ctx, number).headSha, baseBranch: "main" },
      },
    ]);
    await chooseRow(ctx, "Withdraw approval");
    expect(callsTo(ctx, "unapprove")).toHaveLength(1);
    expect(reviewOf(ctx, number).approved).toBeNull();
  },
);

step("the user can withdraw the approval of #{int}", async (ctx: ReviewsWorld, number: number) => {
  await chooseRow(ctx, "Withdraw approval");
  expect(callsTo(ctx, "unapprove")).toEqual([
    { method: "unapprove", input: { key: `r${number}` } },
  ]);
});

step("#{int} is pushed to while the page is open", async (ctx: ReviewsWorld, number: number) => {
  reviewOf(ctx, number).headSha = "pushed9999";
  world(ctx).publish();
  await settle(ctx);
});

step("the page says #{int} was pushed since the user opened it", (ctx: ReviewsWorld) => {
  expect(words(ctx)).toContain("Pushed since you opened it: now at pushed9");
});

step(
  "the user approves #{int} only at the new commit, once they have taken it in",
  async (ctx: ReviewsWorld, number: number) => {
    // Until the user has taken the new commit in, the button only shows it.
    expect(pageText(ctx)).not.toContain("Approve and review");
    await chooseRow(ctx, "Show the new commit");
    expect(callsTo(ctx, "approve")).toHaveLength(0);
    await chooseRow(ctx, "Approve and review");
    expect(callsTo(ctx, "approve")).toEqual([
      {
        method: "approve",
        input: { key: `r${number}`, headSha: "pushed9999", baseBranch: "main" },
      },
    ]);
  },
);

step(
  "#{int} is retargeted to {string} while the page is open",
  async (ctx: ReviewsWorld, number: number, base: string) => {
    reviewOf(ctx, number).baseBranch = base;
    world(ctx).publish();
    await settle(ctx);
  },
);

step(
  "the page says #{int} goes into {string} now, not {string}",
  (ctx: ReviewsWorld, _number: number, now: string, before: string) => {
    expect(words(ctx)).toContain(`Retargeted since you opened it: now into ${now}, not ${before}.`);
  },
);

step(
  "the user approves #{int} only into {string}, once they have taken it in",
  async (ctx: ReviewsWorld, number: number, base: string) => {
    expect(pageText(ctx)).not.toContain("Approve and review");
    await chooseRow(ctx, "Show the new base");
    expect(callsTo(ctx, "approve")).toHaveLength(0);
    await chooseRow(ctx, "Approve and review");
    expect(callsTo(ctx, "approve")).toEqual([
      {
        method: "approve",
        input: { key: `r${number}`, headSha: reviewOf(ctx, number).headSha, baseBranch: base },
      },
    ]);
  },
);

step("the review of #{int} is waiting with two comments", (ctx: ReviewsWorld, number: number) => {
  put(ctx, number, "waiting", {
    verdict: "request-changes",
    summary: "The cache is never emptied.",
    comments: [
      { id: "c1", path: "src/cache.ts", line: 4, severity: "high", body: "Entries live forever." },
      { id: "c2", path: "src/cache.ts", line: 9, severity: "nit", body: "Name this better." },
    ],
  });
});

step(
  "the review of #{int} is waiting with two comments from its run",
  (ctx: ReviewsWorld, number: number) => {
    put(ctx, number, "waiting", {
      verdict: "request-changes",
      threadId: `t-review-${number}`,
      comments: [
        {
          id: "c1",
          path: "src/cache.ts",
          line: 4,
          severity: "high",
          body: "Entries live forever.",
        },
        { id: "c2", path: "src/cache.ts", line: 9, severity: "nit", body: "Name this better." },
      ],
    });
  },
);

step(
  "the review of #{int} is waiting with a medium finding on line {int} of {string} kept for the summary",
  (ctx: ReviewsWorld, number: number, line: number, path: string) => {
    put(ctx, number, "waiting", {
      verdict: "comment",
      general: [{ path, line, severity: "medium" }],
    });
  },
);

step("the finding is shown as {string} with its severity", (ctx: ReviewsWorld, place: string) => {
  expect(words(ctx)).toContain(`${place} · Medium`);
});

step("the user discards the review from the page", async (ctx: ReviewsWorld) => {
  await chooseRow(ctx, "Discard");
  await answer(ctx, true);
});

step(
  "the MC is asked to discard the run of #{int} the page showed, and #{int} is no longer listed",
  (ctx: ReviewsWorld, number: number) => {
    expect(callsTo(ctx, "discard")).toEqual([
      { method: "discard", input: { key: `r${number}`, threadId: `t-review-${number}` } },
    ]);
    expect(world(ctx).reviews.some((each) => each.number === number)).toBe(false);
    expect(words(ctx)).not.toContain(`#${number} `);
  },
);

step("its verdict, summary and comments are shown", (ctx: ReviewsWorld) => {
  const text = words(ctx);
  expect(text).toContain("request-changes");
  expect(text).toContain("The cache is never emptied.");
  expect(text).toContain("src/cache.ts:4 · High");
  expect(text).toContain("Entries live forever.");
  expect(text).toContain("src/cache.ts:9 · Low");
});

step(
  "the user can dismiss comments, and publish it once shown how it is posted",
  async (ctx: ReviewsWorld) => {
    await chooseRow(ctx, "src/cache.ts:9");
    expect(callsTo(ctx, "dismiss")).toEqual([
      { method: "dismiss", input: { key: "r13", commentId: "c2", dismissed: true } },
    ]);
    expect(words(ctx)).toContain("src/cache.ts:9 · Low · dismissed Keep");
    await chooseRow(ctx, "Preview and publish");
    // Nothing is posted until the user confirms what was read.
    expect(words(ctx)).toContain("Posted as: request-changes");
    expect(words(ctx)).toContain("Entries live forever.");
    expect(words(ctx)).not.toContain("Name this better.");
    expect(callsTo(ctx, "publish")).toHaveLength(0);
    await chooseRow(ctx, "Publish");
    expect(callsTo(ctx, "publish")).toEqual([
      { method: "publish", input: { key: "r13", version: 2, verdict: "request-changes" } },
    ]);
  },
);

step(
  "the review of #{int} is waiting with a check its machine blocked",
  (ctx: ReviewsWorld, number: number) => {
    put(ctx, number, "waiting", {
      verdict: "approve",
      summary: "Looks right.",
      validation: {
        blocked: [{ check: "mix test", error: "mix is not installed" }],
        notRun: [],
        ran: [],
      },
    });
  },
);

step(
  "the blocked check is shown as something to fix on the MC's machine, apart from the verdict",
  (ctx: ReviewsWorld) => {
    const text = words(ctx);
    expect(text).toContain(
      "The agent could not run these on the MC's machine. Fix them there and review again: • mix test: mix is not installed",
    );
    expect(text.indexOf("• mix test")).toBeLessThan(text.indexOf("Summary"));
  },
);

step('"code-review" watches {string} selectively', (ctx: ReviewsWorld) => {
  world(ctx);
});

step(
  'the user starts a review of #{int} from the "Reviews" tab',
  async (ctx: ReviewsWorld, number: number) => {
    await openPage(ctx);
    await chooseRow(ctx, "Start a review");
    await fillField(ctx, `#${number}`);
  },
);

step("the review of #{int} is listed as running", (ctx: ReviewsWorld, number: number) => {
  expect(callsTo(ctx, "start")).toEqual([
    { method: "start", input: { repository: "acme/api", number } },
  ]);
  expect(words(ctx)).toMatch(new RegExp(`Running #${number} .* running`));
});

step(
  "reviews are paused until the usage limit resets at {string}, with #{int} queued",
  (ctx: ReviewsWorld, until: string, number: number) => {
    world(ctx).pausedUntil = until;
    put(ctx, number, "queued");
  },
);

step("the page says when reviews start again, in the user's own time", (ctx: ReviewsWorld) => {
  expect(words(ctx)).toContain(
    `they start again at ${new Date("2026-11-22T19:00:00Z").toLocaleString()}`,
  );
});

step("the user resumes the reviews from the page", async (ctx: ReviewsWorld) => {
  await chooseRow(ctx, "Resume now");
});

step(
  "the MC is asked to resume them, and the page no longer says they are paused",
  (ctx: ReviewsWorld) => {
    expect(callsTo(ctx, "resume")).toHaveLength(1);
    expect(words(ctx)).not.toContain("paused");
  },
);

step("the review of #{int} is queued", (ctx: ReviewsWorld, number: number) => {
  put(ctx, number, "queued");
});

step("the user asks to review it now", async (ctx: ReviewsWorld) => {
  await chooseRow(ctx, "Review now");
});

step(
  "the MC is asked to review #{int} now, and it is listed as running",
  async (ctx: ReviewsWorld, number: number) => {
    expect(callsTo(ctx, "retry")).toEqual([{ method: "retry", input: { key: `r${number}` } }]);
    expect(words(ctx)).toContain("Running");
  },
);

step(
  "the review of #{int} is running on the user's machine {string}",
  (ctx: ReviewsWorld, number: number, machine: string) => {
    put(ctx, number, "running", { elsewhere: { status: "running", machine, away: false } });
  },
);

step(
  "the review of #{int} is running on the user's machine {string}, which is out of reach",
  (ctx: ReviewsWorld, number: number, machine: string) => {
    put(ctx, number, "running", { elsewhere: { status: "running", machine, away: true } });
  },
);

step("the review says {string}", (ctx: ReviewsWorld, text: string) => {
  expect(words(ctx)).toContain(text);
});

step("it cannot be reviewed again on this machine", (ctx: ReviewsWorld) => {
  expect(pageText(ctx)).not.toMatch(/Review again|Try again|Review now|^\s*Review\b/m);
});

step("it can be reviewed on this machine", (ctx: ReviewsWorld) => {
  expect(pageText(ctx)).toContain("Review again");
});

// --- The code-review plugin's settings, on the generic plugin page ----------------------------

const SCHEMA = [
  { key: "provider", label: "Agent", type: "text" },
  { key: "sandbox", label: "Review sandbox", type: "text" },
  {
    key: "reviewTrustedOnThisMachine",
    label: "Review trusted pull requests here",
    type: "boolean",
  },
  { key: "readReviewMd", label: "Follow REVIEW.md", type: "boolean" },
  { key: "prompt", label: "Review prompt", type: "longText" },
];

/** The plugin declares its settings, saved as given, and the page is opened on them. */
async function settingsOf(ctx: ReviewsWorld, saved: Fake, facts: Fake = {}) {
  const state = world(ctx);
  Object.assign(state.facts, facts);
  Object.assign(plugin(ctx, "code-review") as Fake, {
    settingsSchema: SCHEMA,
    settings: { readReviewMd: true, prompt: "Be thorough.", ...saved },
  });
  state.publish();
  if (ctx.app) mc(ctx).emitPlugins("");
}

const agent = (instanceId: string, name: string, extra: Fake = {}) => ({
  instanceId,
  name,
  sandboxable: true,
  agentSandboxable: true,
  ...extra,
});

step("the user changed the review prompt and turned off REVIEW.md", async (ctx: ReviewsWorld) => {
  await closePluginPage(ctx);
  await settingsOf(ctx, {});
  await openPluginPage(ctx, "code-review");
  await chooseRow(ctx, "Review prompt");
  await fillField(ctx, "Be strict.");
  await chooseRow(ctx, "Follow REVIEW.md");
});

step("the user resets the review prompt", async (ctx: ReviewsWorld) => {
  await chooseRow(ctx, "Reset the review prompt");
});

step("only the prompt is saved", (ctx: ReviewsWorld) => {
  const saves = mc(ctx).callsTo("plugins.saveSettings");
  expect(saves).toHaveLength(1);
  // The prompt alone: the MC keeps every other setting as it is now.
  expect(saves[0]!.payload).toEqual({ id: "code-review", settings: { prompt: null } });
});

step("REVIEW.md is still turned off, waiting to be saved", (ctx: ReviewsWorld) => {
  expect(words(ctx)).toContain("Follow REVIEW.md off");
  expect(words(ctx)).toContain("Save settings");
});

step(
  "the user opens the settings of {string}, which trust {string}",
  async (ctx: ReviewsWorld, id: string, login: string) => {
    await settingsOf(ctx, { trustedAccounts: [login] });
    await openPluginPage(ctx, id);
    await chooseRow(ctx, "Follow REVIEW.md");
  },
);

step(
  "a look finds the login {string} held by another account than the one it is bound to",
  async (ctx: ReviewsWorld, login: string) => {
    world(ctx).facts.trustedWarnings = [
      { message: `"${login}" is held by another account than the one it is bound to.` },
    ];
    world(ctx).publish();
    await settle(ctx);
  },
);

step(
  "the settings warn that {string} is held by another account, without losing unsaved changes",
  (ctx: ReviewsWorld, login: string) => {
    expect(words(ctx)).toContain(`"${login}" is held by another account`);
    expect(words(ctx)).toContain("Follow REVIEW.md off");
    expect(words(ctx)).toContain("Save settings");
  },
);

step("{string} reviews with an agent that cannot run in a sandbox", async (ctx: ReviewsWorld) => {
  await settingsOf(
    ctx,
    { provider: "grok", sandbox: "openshell" },
    { providers: [agent("grok", "Grok", { sandboxable: false })] },
  );
});

step(
  "{string} reviews with Claude signed in on this machine, with no API key",
  async (ctx: ReviewsWorld) => {
    await settingsOf(
      ctx,
      { provider: "claude", sandbox: "openshell" },
      {
        providers: [
          agent("claude", "Claude", {
            sandboxRefusal:
              'it is signed in here with no API key; pick "Claude via CLIProxyAPI" or set ANTHROPIC_API_KEY',
          }),
        ],
      },
    );
  },
);

step("the CLIProxyAPI plugin has added {string}", (ctx: ReviewsWorld, name: string) => {
  world(ctx).facts.providers.push(agent("cliproxy", name));
});

step("they read that its reviews fail, and to pick Claude or Codex", (ctx: ReviewsWorld) => {
  expect(words(ctx)).toContain("its reviews fail. Pick Claude or Codex");
});

step(
  "they read that its reviews fail, and to pick {string} or set ANTHROPIC_API_KEY",
  (ctx: ReviewsWorld, name: string) => {
    expect(words(ctx)).toContain("fails:");
    expect(words(ctx)).toContain(`pick "${name}" or set ANTHROPIC_API_KEY`);
  },
);

// The outline's causes and reasons, each as the MC words the review's error.
const STOPS: Record<string, string> = {
  "it used up its token budget": "it used up its token budget",
  "the MC lost track of its lease": "its sandbox closed when its lease was lost",
};

for (const [cause, reason] of Object.entries(STOPS)) {
  step(
    `the review of #{int} in the built-in sandbox was stopped because ${cause}`,
    (ctx: ReviewsWorld, number: number) =>
      put(ctx, number, "failed", { sandbox: "builtin", error: reason }),
  );
  step(`it is failed saying ${reason}`, (ctx: ReviewsWorld) => {
    expect(words(ctx)).toMatch(/failed/i);
    expect(words(ctx)).toContain(reason);
  });
}
