"""Summarize one paired evaluation log using only the standard library."""

import argparse
import json
import re
from pathlib import Path

SIDES = ("llm_os", "linux_app")
KINDS = ("install", "recovery", "voice")
TIMES = ("user_end_ms", "audio_ms", "answer_ms", "done_ms")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def label(obj, key):
    value = obj.get(key)
    require(isinstance(value, str) and value.strip(), f"expected nonempty {key}")
    return value


def validate(result, kind, where):
    if result is None:
        return
    require(isinstance(result, dict), where)
    allowed = {"status", "reason"}
    if kind == "voice":
        allowed.update(TIMES)
    require(not result.keys() - allowed, f"{where}: unknown field")
    require(result.get("status") in ("ok", "failed"), f"{where}: invalid status")
    if result["status"] == "failed":
        label(result, "reason")
    previous = 0
    for key in TIMES:
        value = result.get(key)
        if value is not None:
            require(type(value) is int and value >= previous, f"{where}: invalid {key}")
            previous = value


def stats(values):
    if not values:
        return {"n": 0, "p50": None, "p95": None}
    values.sort()
    n = len(values)
    return {"n": n, "p50": values[(50*n - 1)//100], "p95": values[(95*n - 1)//100]}


def aggregate(rows, kind):
    completed = [r for r in rows if r and r["status"] == "ok"]
    missing = rows.count(None)
    total = len(rows)
    summary = dict(planned=total, ok=len(completed), missing=missing,
                   failed=total - missing - len(completed))
    if kind != "voice":
        summary["success_pct"] = round(100 * len(completed) / total, 2) if total else None
        return summary
    for key in TIMES[1:]:
        values = [r[key] - r["user_end_ms"] for r in completed
                  if r.get(key) is not None and r.get("user_end_ms") is not None]
        summary[key] = dict(stats(values), missing_in_ok=len(completed) - len(values))
    return summary


def summarize(log):
    require(isinstance(log, dict), "expected object")
    fields = ("source", "device", "model_sha256", "setup", "llm_os_build", "linux_app_build")
    metadata = {key: label(log, key) for key in fields}
    require(log["source"] in ("synthetic", "physical"), "invalid source")
    require(re.fullmatch("[0-9a-f]{64}", log["model_sha256"]), "invalid model_sha256")
    require(isinstance(log.get("trials"), list), "expected trials array")
    groups = {kind: [] for kind in KINDS}
    seen = set()
    for trial in log["trials"]:
        require(isinstance(trial, dict) and set(trial) == {"id", "kind", *SIDES},
                "expected id, kind and both sides (use null for missing)")
        name = label(trial, "id")
        require(name not in seen, f"duplicate id: {name}")
        seen.add(name)
        kind = label(trial, "kind")
        require(kind in KINDS, f"{name}: invalid kind")
        for side in SIDES:
            validate(trial[side], kind, f"{name}/{side}")
        groups[kind].append(trial)
    return dict(metadata, results={
        side: {kind: aggregate([trial[side] for trial in trials], kind)
               for kind, trials in groups.items()}
        for side in SIDES
    })


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    args = parser.parse_args()
    try:
        report = summarize(json.loads(args.log.read_text(encoding="utf-8")))
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(json.dumps(report, indent=2, ensure_ascii=False))
