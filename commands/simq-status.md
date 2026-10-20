---
description: Show the simq test queue, its workers and recent results
allowed-tools: Bash(simq status:*), Bash(simq doctor:*)
argument-hint: "[job id]"
---

Run `simq status $ARGUMENTS` and show the user its output: the workers (which simulator, what each is doing), the
queue (running and waiting jobs) and the recent results. With a job id, it is that job's history and result.

If the `simq` command is not found or the broker does not answer, run `simq doctor` (if `simq` exists) and say
what is wrong; installation is `/simq-setup`.

Keep the reply short: the table as printed, plus one line on anything that looks wrong (a worker not seen for
over a minute, a job running far longer than its neighbours, repeated `error` results).
