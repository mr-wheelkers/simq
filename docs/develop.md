# Develop

```bash
swift build
swift test          # queue logic, parsing, worker pipeline and real daemons against a fake xcodebuild
scripts/e2e.sh      # end to end with real simulators: FaultApp (pass/fail/hang) and an optional real project
```

`Tests/SimqCoreTests/Shims/xcodebuild` is the fake: it records builds and test runs, can fail, hang, or produce no
result bundle, and detects two runs on one simulator. `Fixtures/FaultApp` is a tiny XcodeGen app whose tests pass,
fail, run slowly and hang on purpose.

The repository is also a Claude Code plugin and a one-plugin marketplace (`.claude-plugin/`); check it with
`claude plugin validate .`.
