import { setDefaultTimeout } from "bun:test";

// Match the former Vitest suite timeout (60s) for tests that spawn child
// processes such as Knip or oxlint under CI load.
setDefaultTimeout(60_000);
