import { describe, expect, it } from "bun:test";

import { enteredCheckouts } from "./enteredCheckouts.ts";

const at = (minute: number) => `2026-09-23T10:${String(minute).padStart(2, "0")}:00.000Z`;
const ran = (minute: number, command: string) => ({
  createdAt: at(minute),
  payload: { itemType: "command_execution", data: { item: { command } } },
});

describe("enteredCheckouts", () => {
  it("lists the folders the agent entered, the last one first, each once", () => {
    const work = [
      ran(1, "cd /home/sam/other && git status"),
      ran(2, `/bin/bash -lc 'cd "/home/sam/my site" && ls'`),
      ran(3, "git fetch; cd /home/sam/other"),
    ];
    expect(enteredCheckouts(work, "/home/sam/shop")(at(5))).toEqual([
      "/home/sam/other",
      "/home/sam/my site",
    ]);
  });

  it("leaves out what the agent entered after it wrote the citation", () => {
    const work = [ran(1, "cd /srv/a && ls"), ran(9, "cd /srv/b && ls")];
    expect(enteredCheckouts(work, "/w")(at(5))).toEqual(["/srv/a"]);
  });

  it("reads a relative folder from the workspace, and skips the workspace itself", () => {
    const work = [ran(1, "cd ../sibling && ls"), ran(2, "cd /w && ls")];
    expect(enteredCheckouts(work, "/w")(at(5))).toEqual(["/sibling"]);
  });

  it("reads each folder of one command from the one before it", () => {
    const work = [ran(1, "cd /srv/other && cd nested && cat notes/plan.md"), ran(2, "cd docs")];
    expect(enteredCheckouts(work, "/w")(at(5))).toEqual([
      "/w/docs",
      "/srv/other/nested",
      "/srv/other",
    ]);
  });

  it("does not guess where a relative folder is after one only the shell can name", () => {
    const work = [ran(1, "cd $DIR && cd nested && cd /srv/a")];
    expect(enteredCheckouts(work, "/w")(at(5))).toEqual(["/srv/a"]);
  });

  it("skips folders only the agent's shell can name, and words that are not a cd", () => {
    const work = [ran(1, "cd ~/x && cd $DIR && cd - "), ran(2, "echo abcd /srv/a; ls cd /srv/b")];
    expect(enteredCheckouts(work, "/w")(at(5))).toEqual([]);
  });
});
