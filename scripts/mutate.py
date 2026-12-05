#!/usr/bin/env python3
"""Operator mutation runner for tachyon's src/*.zig files.

The runner copies the working tree once per job into a temporary directory,
applies a single operator mutation to one source line, and runs
``zig build test-debug``. The checkout itself is never modified.

Examples:

    python3 scripts/mutate.py --jobs 4
    python3 scripts/mutate.py --sample 20 --seed 7 --jobs 4
    python3 scripts/mutate.py --files handshake.zig,connection.zig --jobs 4
    python3 scripts/mutate.py --only mutation-results.jsonl --jobs 4

Status glossary:

    killed    the Debug suite failed, so the tests detected the mutation
    survived  the Debug suite passed, so the mutation is not observable
    timeout   the Debug suite exceeded ``--timeout`` seconds
    invalid   the mutant does not compile

Scores:

    score        (killed + timeout) / valid
    killed-only  killed / valid

``valid`` is killed + survived + timeout; invalid mutants are excluded. A
timeout counts as detected because a hang changes behavior, but it is weaker
evidence than a failed assertion, so both scores are reported.

Results are appended to ``--out`` with its extension replaced by ``.jsonl``
after every mutant, so a crash keeps everything that finished. The final
summary is written atomically to ``--out``. A temporary work root is removed
when the run ends; a ``--work-dir`` root is kept.
Python 3 standard library only.
"""

import argparse
import concurrent.futures
import fnmatch
import json
import os
import queue
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

OPERATORS = (
    ("ROR", re.compile(r"(?<![=!<>])==(?!=)"), "!="),
    ("ROR", re.compile(r"!="), "=="),
    ("ROR", re.compile(r"(?<![<=\-])<=(?!=)"), "<"),
    ("ROR", re.compile(r"(?<![<=\-])<(?![<=])"), "<="),
    ("ROR", re.compile(r"(?<![>=\-])>=(?!=)"), ">"),
    ("ROR", re.compile(r"(?<![>=\-])>(?![>=])"), ">="),
    ("LCR", re.compile(r" and "), " or "),
    ("LCR", re.compile(r" or "), " and "),
    ("AOR", re.compile(r"(?<=[\w)\]]) \+ (?=[\w(@])"), " - "),
    ("AOR", re.compile(r"(?<=[\w)\]]) - (?=[\w(@])"), " + "),
    ("AOR", re.compile(r" \+= "), " -= "),
    ("AOR", re.compile(r" -= "), " += "),
    ("CR", re.compile(r"\btrue\b"), "false"),
    ("CR", re.compile(r"\bfalse\b"), "true"),
    ("NEG", re.compile(r"\(!(?=[\w@(])"), "("),
)

COMPILE_ERROR = re.compile(r"(?m)^[^\n]*\.zig:\d+:\d+: error: ")
TEXT_RESULT = re.compile(r"^(?:\[w\d+\] )?(killed|survived|timeout|invalid)\s+(\S+):(\d+) (\w+) :: (.*)$")
IGNORED_NAMES = {
    ".git",
    ".zig-cache",
    "zig-cache",
    "zig-out",
    "zig-pkg",
    "graphify-out",
    ".direnv",
    "node_modules",
}
REQUIRED_STEP = 'b.step("test-debug"'


def mask_literals(line):
    """Replace string and character literal contents with NUL bytes.

    The mask keeps every line offset unchanged so an operator match made on
    the mask can be applied to the original line.
    """
    out = list(line)
    index = 0
    length = len(line)
    while index < length:
        ch = line[index]
        if ch not in ('"', "'"):
            index += 1
            continue
        quote = ch
        out[index] = "\0"
        index += 1
        while index < length:
            current = line[index]
            if current == "\\":
                out[index] = "\0"
                if index + 1 < length:
                    out[index + 1] = "\0"
                index += 2
                continue
            out[index] = "\0"
            index += 1
            if current == quote:
                break
    return "".join(out)


def candidate_mutants(repo):
    src = os.path.join(repo, "src")
    mutants = []
    for name in sorted(os.listdir(src)):
        if not name.endswith(".zig"):
            continue
        path = os.path.join(src, name)
        with open(path, encoding="utf-8") as source:
            lines = source.read().split("\n")
        for line_number, line in enumerate(lines, 1):
            stripped = line.strip()
            if not stripped or stripped.startswith(("//", "\\\\")):
                continue
            masked = mask_literals(line)
            comment = masked.find("//")
            if comment != -1:
                masked = masked[:comment]
            for op, pattern, replacement in OPERATORS:
                for match in pattern.finditer(masked):
                    new_line = line[: match.start()] + replacement + line[match.end() :]
                    mutants.append(
                        {
                            "file": name,
                            "line": line_number,
                            "op": op,
                            "col": match.start(),
                            "old": stripped,
                            "new": new_line.strip(),
                            "source_line": line,
                            "new_line": new_line,
                        }
                    )
    mutants.sort(key=lambda m: (m["file"], m["line"], m["col"], m["op"], m["new"]))
    unique = []
    seen = set()
    for mutant in mutants:
        key = (mutant["file"], mutant["line"], mutant["new"])
        if key in seen:
            continue
        seen.add(key)
        unique.append(mutant)
    return unique


def load_only(path):
    keys = set()
    with open(path, encoding="utf-8", errors="replace") as log:
        for raw in log:
            raw = raw.strip()
            if not raw:
                continue
            if raw.startswith("{"):
                try:
                    record = json.loads(raw)
                except json.JSONDecodeError:
                    continue
                if {"file", "line", "op", "new"} <= record.keys():
                    keys.add((record["file"], int(record["line"]), record["op"], record["new"]))
                continue
            match = TEXT_RESULT.match(raw)
            if match:
                keys.add((match.group(2), int(match.group(3)), match.group(4), match.group(5)))
    return keys


def apply_files_filter(mutants, patterns):
    if not patterns:
        return mutants
    selected = []
    for mutant in mutants:
        relative = "src/" + mutant["file"]
        if any(
            fnmatch.fnmatch(mutant["file"], pattern)
            or fnmatch.fnmatch(relative, pattern)
            or mutant["file"] == pattern
            for pattern in patterns
        ):
            selected.append(mutant)
    return selected


def copy_tree(repo, destination):
    if os.path.exists(destination):
        shutil.rmtree(destination)

    def ignore(_directory, names):
        return [name for name in names if name in IGNORED_NAMES]

    shutil.copytree(repo, destination, ignore=ignore, symlinks=True)


class BaselineError(RuntimeError):
    pass


class Worker:
    def __init__(self, work_dir, zig, timeout, processes, process_lock):
        self.work_dir = work_dir
        self.zig = zig
        self.timeout = timeout
        self.processes = processes
        self.process_lock = process_lock
        self.files = {}

    def warm_up(self):
        """Build and run the unmutated suite once, without the mutant timeout.

        A fresh copy has an empty local cache, so its first build can take far
        longer than a mutant rebuild. Timing that build would report a false
        timeout, which the score counts as detected.
        """
        proc = subprocess.Popen(
            [self.zig, "build", "test-debug", "--color", "off"],
            cwd=self.work_dir,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        with self.process_lock:
            self.processes.add(proc.pid)
        output, _ = proc.communicate()
        with self.process_lock:
            self.processes.discard(proc.pid)
        if proc.returncode != 0:
            text = (output or b"").decode("utf-8", errors="replace")
            tail = "\n".join(text.splitlines()[-20:])
            raise BaselineError("unmutated test-debug failed in {}:\n{}".format(self.work_dir, tail))

    def run(self, mutant):
        path = os.path.join(self.work_dir, "src", mutant["file"])
        if mutant["file"] not in self.files:
            with open(path, encoding="utf-8") as source:
                self.files[mutant["file"]] = source.read()
        original = self.files[mutant["file"]]
        lines = original.split("\n")
        if lines[mutant["line"] - 1] != mutant["source_line"]:
            return "invalid", 0.0, "source line changed while mutating"
        lines[mutant["line"] - 1] = mutant["new_line"]
        start = time.monotonic()
        proc = None
        try:
            with open(path, "w", encoding="utf-8") as target:
                target.write("\n".join(lines))
            proc = subprocess.Popen(
                [self.zig, "build", "test-debug", "--color", "off"],
                cwd=self.work_dir,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            with self.process_lock:
                self.processes.add(proc.pid)
            try:
                output, _ = proc.communicate(timeout=self.timeout)
                timed_out = False
            except subprocess.TimeoutExpired:
                timed_out = True
                try:
                    os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
                except ProcessLookupError:
                    pass
                output, _ = proc.communicate()
            with self.process_lock:
                self.processes.discard(proc.pid)
        finally:
            with open(path, "w", encoding="utf-8") as target:
                target.write(original)
        text = (output or b"").decode("utf-8", errors="replace")
        seconds = round(time.monotonic() - start, 2)
        if timed_out:
            return "timeout", seconds, text
        if proc.returncode == 0:
            return "survived", seconds, text
        if COMPILE_ERROR.search(text):
            return "invalid", seconds, text
        return "killed", seconds, text


def summarize(results, candidates, selected, elapsed):
    counts = {"killed": 0, "survived": 0, "timeout": 0, "invalid": 0}
    per_file = {}
    per_operator = {}
    survivors = []
    timeouts = []
    invalid = []
    for result in results:
        status = result["status"]
        counts[status] = counts.get(status, 0) + 1
        file_stats = per_file.setdefault(
            result["file"],
            {"killed": 0, "survived": 0, "timeout": 0, "invalid": 0},
        )
        file_stats[status] += 1
        per_operator.setdefault(result["op"], {"killed": 0, "survived": 0, "timeout": 0, "invalid": 0})
        per_operator[result["op"]][status] += 1
        entry = {
            "file": result["file"],
            "line": result["line"],
            "op": result["op"],
            "new": result["new"],
        }
        if status == "survived":
            survivors.append(entry)
        elif status == "timeout":
            timeouts.append(entry)
        elif status == "invalid":
            invalid.append(entry)
    valid = counts["killed"] + counts["survived"] + counts["timeout"]
    score = (counts["killed"] + counts["timeout"]) / valid if valid else 0.0
    killed_only = counts["killed"] / valid if valid else 0.0
    for stats in per_file.values():
        stats["valid"] = stats["killed"] + stats["survived"] + stats["timeout"]
        stats["score"] = (stats["killed"] + stats["timeout"]) / stats["valid"] if stats["valid"] else 0.0
        stats["killed_only"] = stats["killed"] / stats["valid"] if stats["valid"] else 0.0
    for stats in per_operator.values():
        stats["valid"] = stats["killed"] + stats["survived"] + stats["timeout"]
        stats["score"] = (stats["killed"] + stats["timeout"]) / stats["valid"] if stats["valid"] else 0.0
        stats["killed_only"] = stats["killed"] / stats["valid"] if stats["valid"] else 0.0
    return {
        "candidates": candidates,
        "selected": selected,
        "counts": counts,
        "valid": valid,
        "score": score,
        "killed_only": killed_only,
        "per_file": dict(sorted(per_file.items())),
        "per_operator": dict(sorted(per_operator.items())),
        "survivors": survivors,
        "timeouts": timeouts,
        "invalid": invalid,
        "elapsed_seconds": elapsed,
    }


def print_summary(summary):
    counts = summary["counts"]
    print()
    print(
        "Mutants: {candidates} candidates, {selected} selected, {valid} valid".format(**summary)
    )
    print(
        "Status: killed={killed} survived={survived} timeout={timeout} invalid={invalid}".format(**counts)
    )
    print(
        "Score: {:.1f}% (killed+timeout / valid), killed-only {:.1f}% (killed / valid)".format(
            summary["score"] * 100.0, summary["killed_only"] * 100.0
        )
    )
    print()
    print("Per file:")
    print("  {:<22} {:>6} {:>6} {:>8} {:>7} {:>7} {:>7} {:>11}".format(
        "file", "valid", "killed", "survived", "timeout", "invalid", "score", "killed-only"
    ))
    for name, stats in summary["per_file"].items():
        print("  {:<22} {:>6} {:>6} {:>8} {:>7} {:>7} {:>6.1f}% {:>10.1f}%".format(
            name,
            stats["valid"],
            stats["killed"],
            stats["survived"],
            stats["timeout"],
            stats["invalid"],
            stats["score"] * 100.0,
            stats["killed_only"] * 100.0,
        ))
    print()
    print("Per operator:")
    print("  {:<4} {:>6} {:>6} {:>8} {:>7} {:>7} {:>7} {:>11}".format(
        "op", "valid", "killed", "survived", "timeout", "invalid", "score", "killed-only"
    ))
    for name, stats in summary["per_operator"].items():
        print("  {:<4} {:>6} {:>6} {:>8} {:>7} {:>7} {:>6.1f}% {:>10.1f}%".format(
            name,
            stats["valid"],
            stats["killed"],
            stats["survived"],
            stats["timeout"],
            stats["invalid"],
            stats["score"] * 100.0,
            stats["killed_only"] * 100.0,
        ))
    print()
    print("Survivors: {}".format(len(summary["survivors"])))
    for entry in summary["survivors"]:
        print("  {}:{} {} :: {}".format(entry["file"], entry["line"], entry["op"], entry["new"]))
    if summary["invalid"]:
        print()
        print("Invalid mutants: {}".format(len(summary["invalid"])))
        for entry in summary["invalid"]:
            print("  {}:{} {} :: {}".format(entry["file"], entry["line"], entry["op"], entry["new"]))
    if summary["timeouts"]:
        print()
        print("Timeouts: {}".format(len(summary["timeouts"])))
        for entry in summary["timeouts"]:
            print("  {}:{} {} :: {}".format(entry["file"], entry["line"], entry["op"], entry["new"]))


def write_summary(path, summary):
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as target:
        json.dump(summary, target, indent=1)
        target.write("\n")
    os.replace(temporary, path)


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Run operator mutation testing over tachyon src/*.zig using zig build test-debug.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--repo", default=".", help="working tree to copy (default: current directory)")
    parser.add_argument("--work-dir", help="temporary work root (default: a fresh directory in the system temp dir)")
    parser.add_argument("--out", default="mutation-results.json", help="final summary JSON path")
    parser.add_argument("--jobs", type=int, default=4, help="parallel workers (default: 4)")
    parser.add_argument("--timeout", type=float, default=60.0, help="per-mutant timeout in seconds (default: 60)")
    parser.add_argument("--files", help="comma-separated file names or glob patterns, for example handshake.zig")
    parser.add_argument("--sample", type=int, help="run a deterministic random sample of the candidates")
    parser.add_argument("--seed", type=int, default=1, help="sample seed (default: 1)")
    parser.add_argument("--only", help="run only mutants recorded in a previous .jsonl or text log")
    parser.add_argument("--zig", help="zig executable (default: zig from PATH)")
    args = parser.parse_args(argv)
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    if args.sample is not None and args.sample < 1:
        parser.error("--sample must be at least 1")
    return args


def main(argv):
    args = parse_args(argv)
    repo = os.path.abspath(args.repo)
    build_file = os.path.join(repo, "build.zig")
    if not os.path.isfile(build_file):
        print("error: {} has no build.zig".format(repo), file=sys.stderr)
        return 1
    with open(build_file, encoding="utf-8") as source:
        if REQUIRED_STEP not in source.read():
            print("error: build.zig has no test-debug step", file=sys.stderr)
            return 1
    zig = os.path.abspath(args.zig) if args.zig else shutil.which("zig")
    if not zig or not os.path.isfile(zig):
        print("error: zig executable not found; put zig 0.17.1 on PATH or pass --zig", file=sys.stderr)
        return 1
    out = os.path.abspath(args.out)
    log_path = os.path.splitext(out)[0] + ".jsonl"
    if args.only and os.path.abspath(args.only) == log_path:
        print("error: --only log and --out log are the same file; use a different --out", file=sys.stderr)
        return 1

    mutants = candidate_mutants(repo)
    candidates_total = len(mutants)
    if args.files:
        patterns = [part.strip() for part in args.files.split(",") if part.strip()]
        mutants = apply_files_filter(mutants, patterns)
    if args.only:
        keys = load_only(args.only)
        mutants = [mutant for mutant in mutants if (mutant["file"], mutant["line"], mutant["op"], mutant["new"]) in keys]
    if args.sample is not None and args.sample < len(mutants):
        mutants = random.Random(args.seed).sample(mutants, args.sample)
        mutants.sort(key=lambda m: (m["file"], m["line"], m["col"], m["op"], m["new"]))
    if not mutants:
        print("error: no mutants selected", file=sys.stderr)
        return 1

    work_root = os.path.abspath(args.work_dir) if args.work_dir else tempfile.mkdtemp(prefix="tachyon-mutate-")
    os.makedirs(work_root, exist_ok=True)
    available = queue.SimpleQueue()
    for index in range(args.jobs):
        available.put((index, os.path.join(work_root, "w{}".format(index))))
    locals_ = threading.local()
    processes = set()
    process_lock = threading.Lock()
    write_lock = threading.Lock()
    abort = threading.Event()
    started = time.monotonic()
    results = []

    def worker_task(mutant):
        if abort.is_set():
            return None
        worker = getattr(locals_, "worker", None)
        if worker is None:
            index, work_dir = available.get()
            try:
                copy_tree(repo, work_dir)
                worker = Worker(work_dir, zig, args.timeout, processes, process_lock)
                worker.index = index
                print("[w{}] warming up the unmutated suite".format(index), flush=True)
                worker.warm_up()
            except BaseException:
                abort.set()
                available.put((index, work_dir))
                raise
            locals_.worker = worker
        try:
            status, seconds, output = worker.run(mutant)
        except OSError as error:
            status, seconds, output = "invalid", 0.0, str(error)
        return worker.index, status, seconds, output, mutant

    print(
        "candidates={} selected={} jobs={} timeout={}s".format(candidates_total, len(mutants), args.jobs, args.timeout),
        flush=True,
    )
    print("work tree copies: {}".format(work_root), flush=True)
    executor = concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs)
    log = open(log_path, "w", encoding="utf-8")
    summary = None
    baseline_failed = False
    try:
        futures = [executor.submit(worker_task, mutant) for mutant in mutants]
        for future in concurrent.futures.as_completed(futures):
            outcome = future.result()
            if outcome is None:
                continue
            index, status, seconds, output, mutant = outcome
            result = {
                "worker": index,
                "status": status,
                "file": mutant["file"],
                "line": mutant["line"],
                "op": mutant["op"],
                "col": mutant["col"],
                "old": mutant["old"],
                "new": mutant["new"],
                "seconds": seconds,
            }
            results.append(result)
            line = "[w{}] {:<8} {}:{} {} :: {}".format(
                index, status, mutant["file"], mutant["line"], mutant["op"], mutant["new"]
            )
            print(line, flush=True)
            with write_lock:
                log.write(json.dumps(result) + "\n")
                log.flush()
    except BaselineError as error:
        baseline_failed = True
        print("error: {}".format(error), file=sys.stderr)
    except KeyboardInterrupt:
        process_lock.acquire()
        for pid in processes:
            try:
                os.killpg(os.getpgid(pid), signal.SIGKILL)
            except ProcessLookupError:
                pass
        process_lock.release()
        print("\ninterrupted after {} mutants".format(len(results)), file=sys.stderr)
    finally:
        log.close()
        executor.shutdown(wait=True, cancel_futures=True)
        if not args.work_dir:
            shutil.rmtree(work_root, ignore_errors=True)
        elapsed = round(time.monotonic() - started, 1)
        summary = summarize(results, candidates_total, len(mutants), elapsed)
        write_summary(out, summary)
        print_summary(summary)
        print()
        print("Summary: {}".format(out))
        print("Incremental log: {}".format(log_path))
    return 1 if baseline_failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
