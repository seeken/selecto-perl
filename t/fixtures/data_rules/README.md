# Synthetic Data Rules fixtures

The JSON files are byte-identical copies of `spec/fixtures/rules/*.json` and
`spec/fixtures/data-rules/authoring-guide.cases.json` at protocol commit
`522007b7582dc34c6e6dced0d328ecf641050e31`.

The protocol owns these inputs and expected outcomes. Keep every copy in sync.
`t/data_rules_fixture_sync.t` checks bytes when `SELECTO_PROTOCOL_PATH` or the
sibling protocol checkout exists; otherwise it skips with an explicit reason.
`SELECTO_DATA_RULE_FIXTURES` selects another rules directory for compatibility
checks. All data is independently authored and synthetic.
