import "./compactInspect.ts";

import { expect, test } from "bun:test";
import { testQml } from "opentui-qml/testing";

const SHELL = `
import QtQuick 2.15
Item {
  objectName: "shell"
  Text { objectName: "title"; text: "hello" }
}
`;

/** The message an expectation fails with, without its colours. */
function failure(run: () => void): string {
  try {
    run();
  } catch (error) {
    return Bun.stripANSI((error as Error).message);
  }
  throw new Error("the expectation passed");
}

test("a failing expectation over a QML object or a renderable names it", async () => {
  const app = await testQml(SHELL, { width: 20, height: 5 });
  try {
    const item = app.root;
    const text = item.children[0]!;
    const { renderable } = text as unknown as { renderable: { id: string } };
    const shared = [app.renderer, app.engine];

    // Checked first: formatting an unmarked object takes minutes and gigabytes.
    for (const object of [item, text, renderable, ...shared]) {
      expect(Object.hasOwn(object, "$$typeof")).toBe(true);
    }

    const named = `[Text title]`;
    expect(failure(() => expect(() => text).toThrow())).toContain(`Received value: ${named}`);
    expect(failure(() => expect(text).toBeUndefined())).toContain(`Received: ${named}`);
    expect(failure(() => expect(text).not.toBe(text))).toContain(`Expected: not ${named}`);
    expect(failure(() => expect([item, text] as unknown[]).toContain(null))).toContain(named);
    expect(failure(() => expect<unknown>(text).toEqual({}))).toContain(`<Text key="title" />`);
    const list = failure(() => expect([item, text]).toEqual([]));
    expect(list).toContain(`<Item key="shell" />`);
    expect(list).toContain(`<Text key="title" />`);

    const type = renderable.constructor.name;
    expect(failure(() => expect(renderable).toBeNull())).toContain(`[${type} ${renderable.id}]`);
    const rendered = failure(() => expect([renderable, ...shared]).toStrictEqual([]));
    expect(rendered).toContain(`<${type} key="${renderable.id}" />`);
    expect(rendered).toContain("<QmlEngine />");
    expect(rendered.split("\n").length).toBeLessThan(15);
  } finally {
    app.destroy();
  }
});

test("a failing expectation over plain data still prints its diff", () => {
  const message = failure(() => expect({ rows: [1, 2] }).toEqual({ rows: [1, 3] }));
  expect(message).toContain("-     3,");
  expect(message).toContain("+     2,");
});
