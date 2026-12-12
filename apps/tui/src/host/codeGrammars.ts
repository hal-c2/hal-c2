import type { FiletypeParserOptions } from "@opentui/core";

import elixirHighlights from "tree-sitter-elixir/queries/highlights.scm" with { type: "file" };
import elixirWasm from "tree-sitter-elixir/tree-sitter-elixir.wasm" with { type: "file" };
import pythonHighlights from "tree-sitter-python/queries/highlights.scm" with { type: "file" };
import pythonWasm from "tree-sitter-python/tree-sitter-python.wasm" with { type: "file" };

// The grammars OpenTUI's tree-sitter does not ship, each the wasm and highlights query its
// own package publishes, so they load from the install with no download. `codeColours`
// registers them with the tree-sitter worker before it first reads code. QML has no
// published wasm; `codeTokens` scans it.
export const EXTRA_GRAMMARS: ReadonlyArray<FiletypeParserOptions> = [
  { filetype: "python", wasm: pythonWasm, queries: { highlights: [pythonHighlights] } },
  { filetype: "elixir", wasm: elixirWasm, queries: { highlights: [elixirHighlights] } },
];
