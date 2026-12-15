# Vendored cucumber 1.0.0

Hex `cucumber` 1.0.0 (huddlz-hq/cucumber, MIT, see LICENSE) with one change, for hal-c2#2638:
`Gherkin.Parser.filter_table_cells/1` dropped every empty table cell, so a blank cell in the
middle of a row shifted the later columns left. It now drops only the empty cell the row's
closing `|` makes, so a blank cell reads as `""`.

Drop this copy and go back to the Hex package once upstream fixes it (not reported yet).
