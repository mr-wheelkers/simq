# simq plugin for Claude Code

simq is a queue for iPhone, iPad and Apple Watch simulator tests on a Mac: any session submits a test run, an
always-on harness with warm DerivedData and a pool of simulators runs it and hands back the result.

Install it in Claude Code, then run `/simq-setup`:

```
/plugin install simq --marketplace mr-wheelkers/simq
```

This folder is the Claude Code plugin:

- the `simq` skill, which tells Claude to submit iOS and watchOS tests to simq instead of running `xcodebuild test`
  itself, and how to read the result;
- `/simq-setup`, which installs simq from the release matching this plugin's version (after asking), updates it,
  checks it (`doctor`) or uninstalls it;
- `/simq-status`, which shows the queue, the workers and recent results.

simq itself (the Swift source, the install script and the tests) is in the rest of
[the repository](https://github.com/mr-wheelkers/simq). Documentation:
[mr-wheelkers.github.io/simq](https://mr-wheelkers.github.io/simq/docs/).

## License

simq was created by Sviatoslav Kolesnyk and is licensed under the Apache License 2.0 ([LICENSE](LICENSE)). Copies
and derived works must keep the notice in [NOTICE.md](NOTICE.md) and mark what they changed.
