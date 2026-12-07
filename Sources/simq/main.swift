import Darwin
import Foundation
import SimqCore

let usage = """
simq — a queue for iOS simulator tests

Client:
  simq submit [DIR] [--scheme S] [--only T]… [--skip T]… [--kind all|unit|ui] [--wait] [--max-wait SEC] [--json]
              [--priority N] [--timeout SEC] [--build-timeout SEC] [--test-timeout SEC] [--idle-timeout SEC]
              [--device MODEL] [--runtime VER] [--platform iOS|watchOS] [--label TEXT]
      Queue the tests of the Xcode project in DIR (default: current directory; settings from .simq.toml).
      --only/--skip take xcodebuild test identifiers (Target, Target/Class, Target/Class/test).
      With --wait: block, print the result; exit 0 passed, 1 tests failed, 2 build failed, 3 timeout,
      4 infrastructure error, 5 cancelled, 6 still running after --max-wait (default 540s; 0 = no limit;
      the job keeps going: simq wait ID again).
      --idle-timeout: kill xcodebuild after this long without output (default max(900, test-timeout+300); 0 = off).
  simq wait ID [--json] [--max-wait SEC]   wait for a job and print its result (same exit codes)
  simq status [ID] [--json]      workers and queue, or one job
  simq log ID [--build|--test] [--follow [--max-wait SEC]]
  simq cancel ID
  simq prune [--days N]          remove results older than N days (default 7) and unused DerivedData
  simq doctor [--fix]            check Xcode, runtimes, simulators, daemons

Setup:
  simq install [--workers N] [--model M] [--runtime V] [--pool NAME:MODEL[:N]]… [--link DIR]
                                 install binary + launchd agents; --pool adds a pool, e.g.
                                 --pool "watch:Apple Watch Series 11 (46mm):1" (--pool NAME:0 removes it)
  simq uninstall [--delete-simulators] [--purge]
  simq config                    print the pool config

Daemons (run by launchd):
  simq broker
  simq worker N

Environment: SIMQ_HOME (default ~/Library/Application Support/simq), SIMQ_SOCKET, SIMQ_MAX_WAIT.
"""

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

let argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first, !["-h", "--help", "help"].contains(command) else {
    print(usage)
    exit(argv.isEmpty ? 64 : 0)
}
let rest = Array(argv.dropFirst())
let paths = SimqPaths.fromEnvironment()

do {
    let code: Int32
    switch command {
    case "submit": code = try Client(paths: paths).submit(rest)
    case "wait": code = try Client(paths: paths).waitCommand(rest)
    case "status": code = try Client(paths: paths).status(rest)
    case "log", "logs": code = try Client(paths: paths).log(rest)
    case "cancel": code = try Client(paths: paths).cancel(rest)
    case "prune": code = try Client(paths: paths).prune(rest)
    case "doctor": code = try Doctor(paths: paths).run(rest)
    case "install": code = try Installer(paths: paths).install(rest)
    case "uninstall": code = try Installer(paths: paths).uninstall(rest)
    case "config": code = try Installer(paths: paths).showConfig(rest)
    case "broker": code = try Daemons.broker(paths: paths)
    case "worker": code = try Daemons.worker(paths: paths, rest)
    case "version", "--version": print("simq \(simqVersion) (schema \(simqSchemaVersion))"); code = 0
    default:
        FileHandle.standardError.write("simq: unknown command \(command)\n\n\(usage)\n".data(using: .utf8)!)
        code = 64
    }
    exit(code)
} catch let e as UsageError {
    FileHandle.standardError.write("simq: \(e.description)\n".data(using: .utf8)!)
    exit(64)
} catch {
    FileHandle.standardError.write("simq: \(error)\n".data(using: .utf8)!)
    exit(4)
}
