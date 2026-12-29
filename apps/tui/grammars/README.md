Tree-sitter grammars OpenTUI ships none of, loaded by `src/host/codeColours.ts`. Each
folder holds the compiled grammar (`.wasm`), its `highlights.scm` and its licence.

| Folder   | Source                                                                                                                                                      | Licence    |
| -------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------- |
| `python` | npm `tree-sitter-python` 0.25.0 (prebuilt wasm)                                                                                                             | MIT        |
| `elixir` | npm `tree-sitter-elixir` 0.3.5 (prebuilt wasm)                                                                                                              | Apache-2.0 |
| `qml`    | npm `tree-sitter-qmljs` 0.3.1, wasm built from its `src/` with `tree-sitter build --wasm` (tree-sitter 0.26.9)                                              | MIT        |
| `lua`    | npm `@tree-sitter-grammars/tree-sitter-lua` 0.4.1 (prebuilt wasm); reads Luau too                                                                           | MIT        |
| `xml`    | GitHub `tree-sitter-grammars/tree-sitter-xml` v0.7.0 (its release's wasm); reads XSL and SVG too                                                            | MIT        |
| `asm`    | GitHub `RubixDev/tree-sitter-asm` 839741fef4dab5128952334624905c82b40c7133, wasm built from its `src/` with `tree-sitter build --wasm` (tree-sitter 0.26.9) | MIT        |

The queries of `lua`, `xml` and `asm` name the scopes both the replies' style and the diff's
colour (a tag is a `keyword`, an attribute or a label a `type.builtin`), not their sources' own.

Together about 3.6 MB. The build copies this folder to `dist/grammars`.
