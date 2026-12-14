Tree-sitter grammars OpenTUI ships none of, loaded by `src/host/codeColours.ts`. Each
folder holds the compiled grammar (`.wasm`), its `highlights.scm` and its licence.

| Folder   | Source                                                                                                         | Licence    |
| -------- | -------------------------------------------------------------------------------------------------------------- | ---------- |
| `python` | npm `tree-sitter-python` 0.25.0 (prebuilt wasm)                                                                | MIT        |
| `elixir` | npm `tree-sitter-elixir` 0.3.5 (prebuilt wasm)                                                                 | Apache-2.0 |
| `qml`    | npm `tree-sitter-qmljs` 0.3.1, wasm built from its `src/` with `tree-sitter build --wasm` (tree-sitter 0.26.9) | MIT        |

Together about 3.5 MB. The build copies this folder to `dist/grammars`.
