# Vendored cucumber 1.0.0

Hex `cucumber` 1.0.0 (huddlz-hq/cucumber, MIT, see LICENSE) with one change, for hal-c2#2638:
`Gherkin.Parser.filter_table_cells/1` dropped every empty table cell, so a blank cell in the
middle of a row shifted the later columns left. It now drops only the empty cell the row's
closing `|` makes, so a blank cell reads as `""`.

Drop this copy and go back to the Hex package once upstream fixes it (not reported yet).

A second change, for hal-c2#2997: `Discovery.discover/1` compiles the support and step files in one
`Kernel.ParallelCompiler.require/2` batch instead of `Code.require_file/1` one by one, so a file
calling a helper module defined in a file that sorts later is no longer warned about as undefined.
A file that does not compile still raises a `CompileError` naming its file and line (the first
error's, as `Code.require_file/1` did), not a generic "compile errors" message.
