#!/usr/bin/env python3
"""Reproducible RSI experiment: fixed tasks x baseline / RSI / ablations.

The default transport is the scripted mock (mock_llm.py): fully offline, so
the same numbers can be reproduced in CI. It measures whether the RSI pipeline
applies a judged winner (and withholds it when the judge rejects) - not real
model uplift. Pass --real with --provider/--model to run the same tasks
against a live provider instead.
"""
import argparse
import json
import os
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
DEFAULT_ZH = ROOT / "zig-out/bin/zh"

REAL = False
REAL_PROVIDER = "ollama"
REAL_MODEL = "mock"

MODES = {
    "baseline": {"rsi": False, "verdict": "a", "candidates": "both"},
    "rsi": {"rsi": True, "verdict": "a", "candidates": "both"},
    "rsi_instruction": {"rsi": True, "verdict": "a", "candidates": "instruction"},
    "rsi_no_judge": {"rsi": True, "verdict": "baseline", "candidates": "both"},
}


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def start_mock(port, verdict, candidates):
    proc = subprocess.Popen(
        [sys.executable, str(HERE / "mock_llm.py"), "--port", str(port),
         "--verdict", verdict, "--candidates", candidates],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    for _ in range(120):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                return proc
        except OSError:
            time.sleep(0.05)
    proc.terminate()
    raise SystemExit("mock failed to start on port %d" % port)


def run_task(zh, mode, task, workroot, port, timeout):
    workdir = workroot / mode / task["id"]
    if workdir.exists():
        shutil.rmtree(workdir)
    (workdir / "home").mkdir(parents=True)
    for name, content in task.get("fixture", {}).items():
        path = workdir / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    env = dict(os.environ)
    env["HOME"] = str(workdir / "home")
    if REAL:
        provider, model = REAL_PROVIDER, REAL_MODEL
    else:
        provider, model = "ollama", "mock"
        env["OLLAMA_HOST"] = "127.0.0.1:%d" % port
    cmd = [str(zh), "run", task["prompt"], "--provider", provider,
           "--model", model, "--no-stream", "--permission-preset", "danger-full-access"]
    if MODES[mode]["rsi"]:
        cmd.append("--rsi")

    started = time.time()
    exit_code = None
    tail = ""
    try:
        proc = subprocess.run(cmd, cwd=workdir, env=env, capture_output=True,
                              text=True, timeout=timeout)
        exit_code = proc.returncode
        tail = (proc.stdout or "")[-400:]
    except subprocess.TimeoutExpired:
        exit_code = -1
        tail = "timeout"
    seconds = round(time.time() - started, 2)

    ok = True
    details = []
    for check in task.get("checks", []):
        path = workdir / check["path"]
        if not path.exists():
            ok = False
            details.append("missing " + check["path"])
        elif check.get("contains") is not None and check["contains"] not in path.read_text(errors="replace"):
            ok = False
            details.append(check["path"] + " lacks " + check["contains"])
    return {
        "task": task["id"], "mode": mode, "ok": ok, "exit": exit_code,
        "seconds": seconds, "details": details,
        "tail": tail.strip().splitlines()[-3:],
    }


def write_report(results, modes, out_json, out_md, real=False):
    # Drop per-run timings: the committed snapshot should only change when
    # outcomes do.
    stable = [{k: v for k, v in r.items() if k != "seconds"} for r in results]
    out_json.write_text(json.dumps({"modes": modes, "results": stable}, indent=2) + "\n")
    by_mode = {}
    for mode in modes:
        rows = [r for r in results if r["mode"] == mode]
        passed = sum(1 for r in rows if r["ok"])
        by_mode[mode] = (passed, len(rows))
    lines = ["# RSI experiment report", ""]
    if real:
        lines += [
            "Live-provider transport (`--real`): the model itself proposes,",
            "probes and judges; the arms are baseline vs. RSI.", "",
        ]
    else:
        lines += [
            "Fixed task set, scripted transport. The mock applies the proposed",
            "patch only when the judge keeps it, so this measures the RSI",
            "pipeline (propose -> probe -> judge -> apply), not model uplift.", "",
        ]
    lines += [
             "| Mode | Passed | Total | Rate |", "|---|---:|---:|---:|"]
    for mode in modes:
        passed, total = by_mode[mode]
        rate = "%.0f%%" % (100.0 * passed / total) if total else "n/a"
        lines.append("| %s | %d | %d | %s |" % (mode, passed, total, rate))
    lines += ["", "| Task | " + " | ".join(modes) + " |",
              "|---|" + "---|" * len(modes)]
    tasks = sorted({r["task"] for r in results})
    for task in tasks:
        row = []
        for mode in modes:
            hit = next((r for r in results if r["task"] == task and r["mode"] == mode), None)
            row.append("pass" if hit and hit["ok"] else "fail")
        lines.append("| %s | %s |" % (task, " | ".join(row)))
    lines.append("")
    out_md.write_text("\n".join(lines))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--zh", default=str(DEFAULT_ZH))
    parser.add_argument("--tasks", default=str(HERE / "tasks.json"))
    parser.add_argument("--out", default=str(HERE / "report.json"))
    parser.add_argument("--md", default=str(HERE / "report.md"))
    parser.add_argument("--work", default=str(HERE / ".work"))
    parser.add_argument("--modes", default=",".join(MODES))
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--provider", default="ollama")
    parser.add_argument("--model", default="mock")
    parser.add_argument("--real", action="store_true",
                        help="run against a live provider instead of the mock")
    parser.add_argument("--expect", default="",
                        help="mode=passed[:total],...; exit 1 on mismatch")
    args = parser.parse_args()

    global REAL, REAL_PROVIDER, REAL_MODEL
    REAL = args.real
    REAL_PROVIDER = args.provider
    REAL_MODEL = args.model
    tasks = json.loads(Path(args.tasks).read_text())
    modes = args.modes.split(",")
    for mode in modes:
        if mode not in MODES:
            raise SystemExit("unknown mode: " + mode)
    workroot = Path(args.work)
    workroot.mkdir(parents=True, exist_ok=True)

    results = []
    for mode in modes:
        port = free_port()
        mock = start_mock(port, MODES[mode]["verdict"], MODES[mode]["candidates"]) if not args.real else None
        try:
            for task in tasks:
                result = run_task(Path(args.zh), mode, task, workroot, port, args.timeout)
                results.append(result)
                print("%-16s %-6s %s (%.2fs)" % (mode, task["id"], "pass" if result["ok"] else "fail", result["seconds"]))
        finally:
            if mock is not None:
                mock.terminate()
                try:
                    mock.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    mock.kill()

    write_report(results, modes, Path(args.out), Path(args.md), real=args.real)
    print()
    for mode in modes:
        rows = [r for r in results if r["mode"] == mode]
        print("%-16s %d/%d" % (mode, sum(1 for r in rows if r["ok"]), len(rows)))
    print("\nwrote", args.out, "and", args.md)

    if args.expect:
        bad = []
        for spec in args.expect.split(","):
            mode, _, want = spec.partition("=")
            if not want:
                raise SystemExit("bad --expect entry: " + spec)
            passed_want, _, total_want = want.partition(":")
            rows = [r for r in results if r["mode"] == mode]
            passed = sum(1 for r in rows if r["ok"])
            if str(passed) != passed_want or (total_want and str(len(rows)) != total_want):
                bad.append("%s: got %d/%d want %s" % (mode, passed, len(rows), want))
        if bad:
            print("RSI expectation failed: " + "; ".join(bad))
            raise SystemExit(1)
        print("RSI expectation held.")


if __name__ == "__main__":
    main()
