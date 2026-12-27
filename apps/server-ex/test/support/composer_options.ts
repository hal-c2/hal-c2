// The model options the composer shows, as the client code the TUI shares reads them.
// Usage: bun composer_options.ts <file>, whose JSON holds a model's `capabilities` and
// a thread's `options` as the MC serves them. Prints {"<label>": "<shown>"} as JSON.
import {
  getProviderOptionCurrentLabel,
  getProviderOptionDescriptors,
} from "../../../../packages/shared/src/model.ts";

const { capabilities, options } = await Bun.file(process.argv[2]!).json();
const shown = getProviderOptionDescriptors({ caps: capabilities, selections: options });
console.log(
  JSON.stringify(Object.fromEntries(shown.map((d) => [d.label, getProviderOptionCurrentLabel(d)]))),
);
