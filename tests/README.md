# tachyon - Test Suite

The Zig test suite lives under `tests/` and is aggregated by `tests/main.zig`.
Library sources contain no test blocks; new coverage belongs in the category
folders described here.

The published Zig package is runtime-only and does not include `tests/`. Run the
suite from a full repository checkout; a fetched package ships the build files,
the generated zon2nix views, `flake.nix`, `flake.lock`, `src/`, `LICENSE`, and
`README.md` only.

## Test Tree

| Path | Files | Coverage |
| --- | --- | --- |
| `tests/main.zig` | `main.zig` | Aggregates every category test file for the Debug and ReleaseSafe steps. |
| `tests/support.zig` | `support.zig` | Shared fixtures and test-only readers and writers. |
| `tests/module-test/` | `*_test.zig` | Dependency boundary and public re-exports. |
| `tests/error-test/` | `*_test.zig` | Error taxonomy, mappings, close-code policy, and classification helpers. |
| `tests/backpressure-test/` | `*_test.zig` | Watermarks, admission, producer pause and resume, close, overflow, and reset. |
| `tests/frame-test/` | `*_test.zig` | Frame facade, close codes, masking, write paths, and strict or negotiated RSV1. |
| `tests/utf8-test/` | `*_test.zig` | Incremental UTF-8 validation, reader adaptation, and a differential fuzz target. |
| `tests/fuzz-test/` | `*_test.zig` | Handshake and upgrade parsing, deflate bounds and round trips, raw connection reads, message layers, and fragment-ordering state machines. |
| `tests/concurrency-test/` | `*_test.zig` | Two-task split reads and writes over loopback, a native echo pair, and an asynchronous upgrade beside the client handshake. |
| `tests/fragment-test/` | `*_test.zig` | Fragment accumulator, collector reads and policy, and compressed UTF-8 deferral. |
| `tests/connection-test/` | `*_test.zig` | Connection core, control replies, close handling, limits, reads, writes, backpressure, and RSV1. |
| `tests/stream-test/` | `*_test.zig` | Chunked reads, control interleaving, incremental UTF-8, close and error latches, writer ordering, masking, limits, watermark retries, and RSV1 state. |
| `tests/pubsub-test/` | `*_test.zig` | Hub capacity, duplicate and unknown topics, unsubscribe and id reuse, index churn, fanout, sender exclusion, payload borrowing, backpressure skips, reentrancy, and name lifetime. |
| `tests/split-test/` | `*_test.zig` | Split core, reads, outbound-pressure independence, and `FragmentCollectorRead`. |
| `tests/native-stream-test/` | `*_test.zig` | `std.Io.net.Stream` transport binding, native `WebSocket`, native `Split`, watermark delegation, and buffer-alias rejection. |
| `tests/c-api-test/` | `*_test.zig`, `smoke.c` | C ABI revision, handle and node sizes, invalid init, UTF-8, handshake vectors, server reads with automatic pong, client masked writes, close handling, reentrancy, setters, deinit invalidation, and a C11 compile-and-run smoke built by `zig build c-api-smoke`. |
| `tests/deflate-test/` | `*_test.zig` | Codec roundtrips, context takeover, sender windows 8 through 15 with stored fallback, output bounds, malformed input, aliasing, adapter boundaries, and RFC 7692 vectors. |
| `tests/handshake-test/` | `*_test.zig` | Request, head, response, client handshake, and permessage-deflate offer, selection, and response subsets. |
| `tests/upgrade-test/` | `*_test.zig` | Server upgrade call order, validation, split construction, and async borrowing. |
| `tests/autobahn-test/server.zig` | `server.zig` | Repository-only Autobahn echo fixture; not aggregated by `tests/main.zig`. |

The deflate category covers the RFC 7692 message payload codec, including sender
windows 8 through 15 with the stored-block fallback. Negotiated RSV1 and
handshake negotiation are implemented in the library, but compression remains
edge-composed. DEFLATE has no integrity or checksum, so some truncated or
corrupted streams can still decode to a shorter or wrong message. Decompressed
output is untrusted.

## Naming

Name test blocks `<Area>: <behavior>`, for example
`Frame: encodes a masked extended-length header`. Keep one behavior per block,
assert typed errors for failure paths, and follow the boundary and malformed
input coverage in [AGENTS.md](../AGENTS.md#testing-guidelines).

## Running

```sh
zig build test              # Debug and ReleaseSafe suites over tests/main.zig
zig build test --summary all
zig build check             # Type-check the library and tests
zig build c-api-smoke       # Build and run the C11 C API smoke on native targets
zig build autobahn-server -Doptimize=ReleaseSafe  # Repository-only Autobahn echo fixture
zig fmt --check .           # Formatting gate
```

`zig build test` runs the aggregate twice, once with Debug safety and once with
ReleaseSafe, so overflow and bounds behavior is exercised in both modes.
`.github/workflows/test.yml` runs the same test step plus `zig build check` for
pull requests into `main` and pushes to `main` whenever a Zig or Zon file,
`build.zig`, or a workflow file changes. Each run records a deployment in the
`Testing` environment.

The native-stream tests open a loopback TCP pair through the caller's
`std.Io.Threaded` instance. They exercise the real `std.Io.net.Stream.reader`
and `std.Io.net.Stream.writer` paths without spawning a test task: the listening
backlog lets `connect` complete before `accept`, and the frames fit in the
kernel socket buffers.

`zig build autobahn-server -Doptimize=ReleaseSafe` builds and installs
`zig-out/bin/tachyon-autobahn` without changing the default library-only
`zig build`. The published package excludes `tests/`, so this step requires a
full repository checkout.

## Deep Checks

Run these opt-in steps from a full checkout on x86_64 Linux:

```sh
zig build test-debug       # Debug suite only; the mutation runner uses this step
zig build coverage         # Debug suite under kcov; requires kcov on PATH
zig build fuzz             # replay the bundled corpus only
zig build fuzz --fuzz=1M    # active fuzzing; omit =1M for interactive runs
nix develop .#deep-check -c zig build valgrind -Dcpu=baseline --summary all
zig build sanitize --summary all
```

`zig build coverage` builds a Debug test binary with the LLVM backend and runs
it under kcov with `--include-path` set to the repository `src/`, writing
`zig-out/coverage` by default or the directory passed with `-Dcoverage-dir`.
kcov needs DWARF line tables, which is why the coverage build uses the LLVM
backend. The report only lists functions Zig compiled: unreferenced functions
are not code-generated and are absent from the denominator rather than counted
as uncovered, so the percentage covers reachable code, not every source line.
The `deep-check.yml` coverage job runs the same step with the pinned
`kcov/kcov` image because Ubuntu 24.04 does not package kcov.

`scripts/mutate.py` is the operator mutation runner. It copies the working tree
into one temporary directory per job, applies a single `ROR`, `LCR`, `AOR`,
`CR`, or `NEG` change to one line of `src/*.zig`, and runs
`zig build test-debug`; the checkout itself is never modified, and the temporary
copies are removed when the run ends unless `--work-dir` names them. Every
result is appended to the `--out` path with its extension replaced by `.jsonl`
(`mutation-results.jsonl` by default) as it finishes, so an interrupted run
keeps the work it completed. The final JSON at `--out` holds the status counts, the
`(killed + timeout) / valid` score, the killed-only `killed / valid` score, the
per-file and per-operator tables, and the survivor and timeout lists. Invalid
mutants do not compile and are excluded from both scores; timeouts count as
detected but are reported separately because a hang is weaker evidence than a
failed assertion.

```sh
python3 scripts/mutate.py --sample 20 --jobs 4 --seed 7
python3 scripts/mutate.py --files handshake.zig,connection.zig --jobs 4
python3 scripts/mutate.py --jobs 4
python3 scripts/mutate.py --only mutation-results.jsonl --jobs 4
```

The runner uses only the Python 3 standard library and needs Zig 0.17.1 on
`PATH`; pass `--timeout` to bound a mutant and `--repo` to select another
working tree. Each job first builds and runs the unmutated suite without a
timeout, so a cold cache cannot turn its first mutant into a false timeout, and
a failing baseline stops the run with exit status 1.

Ordinary Debug and ReleaseSafe tests replay every bundled fuzz corpus as well.
`tests/fuzz-test/` has five active targets: handshake and upgrade parsing, the
permessage-deflate inflate bound and sender round trip, raw connection reads in
both roles, fragment and chunked message layers through the split read half, and
Smith-driven fragment ordering against an in-test reference model. The UTF-8
target stays in `tests/utf8-test/`.

`std.testing.fuzz` applies the `--fuzz` budget to each fuzz run step, not to the
report as a whole. Zig 0.17.1 prints one report block per run step and names
only that step's first fuzz test, so `build.zig` builds one run per target:
`zig build fuzz --fuzz=1M` gives each of the six targets its own one-million-run
budget and its own report block. The workflow reads the report for one block per
`tachyon-fuzz-*` step and requires every block to show a nonzero run count, so a
target that fails before its first run also fails the job. A worker crash still
fails through the crash file or an `error` line.

Valgrind runs the Debug suite. ThreadSanitizer runs the ReleaseSafe suite,
which includes `tests/concurrency-test/`: a split pair with its read and write
halves on separate tasks, a native echo server and client exchanging fragmented
messages, and `upgrade.upgrade_async` running beside the client handshake.
Pub/sub is not exercised concurrently because no concurrent use is documented
and the hub borrows one connection sink without synchronization. The weekly and
manual `deep-check.yml` workflow runs all three separately from the PR gate. On
Zig 0.17.1 a fuzz worker can fail without a nonzero build exit code; the
workflow checks the run report and uploads the log and crash input on failure.

## Autobahn Integration

`tests/autobahn-test/server.zig` is a repository-only executable echo fixture.
It is not part of `zig build test` and is not imported by `tests/main.zig`; the
Autobahn suite is the integration test.

The fixture binds `127.0.0.1:9001` and accepts one connection at a time. Each
connection passes through strict `upgrade.incoming` validation, a shared
`handshake.write_response` or `handshake.write_response_with_extensions` 101
response, the native `std.Io.net.Stream` transport, and an assembled message
echo that returns text and binary messages as one FIN frame. Automatic pong and
close handling stay in the connection layer; peer failures map to close codes
1002 and 1007, and oversized messages map to 1009. Negotiated permessage-deflate
messages are inflated before text validation and echoed with RSV1; uncompressed
clients keep the strict path. The fixture encodes or parses no frame header and
applies no mask.

`.github/workflows/autobahn.yml` builds the fixture and runs
`farbenbuilds/autobahn-action`, pinned to commit
`1c4d57b3ca48e1ddf742e5ae1ab4ce5b51625b36` (`v1`), over the configured case set
`1.* 2.* 3.* 4.* 5.* 6.* 7.* 9.* 10.* 12.* 13.*`. Groups 8 and 11 have no
cases in the pinned testsuite, and the action's default list omits them; the gate
covers every case the suite ships (1-7, 9-10, 12-13). Compression groups 12-13
are enabled through the fixture's negotiated permessage-deflate composition. A
green run is evidence only for the configured case set, not a full Autobahn or
compression compliance claim.

## Adding Coverage

1. Choose the matching `tests/<area>-test/` folder, or add a new category folder
   when the protocol area does not have one.
2. Add focused tests to an existing `<concern>_test.zig` file or create a new
   file for a distinct concern.
3. Import a new file from `tests/main.zig`.
4. Reuse `tests/support.zig` for fixtures shared by more than one category;
   import it as `@import("support")`, which `build.zig` provides as a module to
   the aggregate and to each fuzz target.
5. Add the new file to the table above and add a category row when it
   introduces a folder.
6. Run `zig build test` and `zig fmt --check .` before review.

The concurrency tests cover small two-task loopback exchanges; a full loopback
echo suite remains future integration work.
