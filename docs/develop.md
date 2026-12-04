# Develop

```bash
swift build
swift test          # queue logic, parsing, worker pipeline and real daemons against a fake xcodebuild
scripts/e2e.sh      # end to end with real simulators: FaultApp (pass/fail/hang) and an optional real project
```

`Tests/SimqCoreTests/Shims/xcodebuild` is the fake: it records builds and test runs, can fail, hang, or produce no
result bundle, and detects two runs on one simulator. `Fixtures/FaultApp` is a tiny XcodeGen app whose tests pass,
fail, run slowly and hang on purpose.

The repository is also a one-plugin marketplace (`.claude-plugin/marketplace.json`). The plugin itself is in
`plugin/`: its manifest and icon, the `simq` skill and the two commands, Markdown and JSON only, so that the plugin
directory can list it. `/simq-setup` builds simq from the release whose tag matches the plugin's version. Check the
plugin with `claude plugin validate plugin --profile directory --strict`, and the marketplace with
`claude plugin validate .`.

## Releasing

1. Set the version in `plugin/.claude-plugin/plugin.json` and `simqVersion` (`Sources/SimqCore/Protocol.swift`).
2. Tag it on `main` and push the tag: `git tag v0.2.0 && git push origin v0.2.0`.

`.github/workflows/release.yml` checks that the tag matches `plugin/.claude-plugin/plugin.json`, builds and tests on macOS, publishes
the GitHub release, and asks [mr-wheelkers.github.io](https://mr-wheelkers.github.io/simq/docs/) to rebuild, which
renders these docs from the latest release. The rebuild needs the repository secret `DOCS_SITE_DISPATCH_TOKEN`: a
fine-grained token with Contents: read and write on `mr-wheelkers/mr-wheelkers.github.io` only. Without it the site
picks up the release on its next daily build.
