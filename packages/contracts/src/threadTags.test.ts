import * as Schema from "effect/Schema";

import { expect, it } from "../../shared/src/testing/effect.ts";
import { MAX_THREAD_TAG_LENGTH, ThreadTag } from "./threadTags.ts";

const decode = Schema.decodeUnknownSync(ThreadTag);

it("takes a tag of one line, trimmed", () => {
  for (const tag of ["demo", "customer demo", "🔒", "s".repeat(MAX_THREAD_TAG_LENGTH)]) {
    expect(decode(` ${tag} `)).toBe(tag);
  }
});

it("refuses a tag that is empty, too long or more than one line", () => {
  const long = "s".repeat(MAX_THREAD_TAG_LENGTH + 1);
  for (const tag of ["", " ", long, "a\nb", "a\tb", "a\u2028b", "a\u2029b"]) {
    expect(() => decode(tag)).toThrow();
  }
});
