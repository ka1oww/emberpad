"""Sets the six runs of scripts/device-save-lag.sh side by side, in <output-dir>/report.md and on the terminal.

    python3 -I scripts/save_lag_report.py <output-dir>

Exits 0 only when all six runs finished their writing, every check in them held, and the pen was no slower with the
save on: the middle run's pen to ink p95 is within one display frame of the middle run with it off. A run whose
writing never finished is a failure, whatever else its summary says.
"""
import json
import os
import statistics
import sys

RUNS = ("on", "off", "on", "off", "on", "off")
COLUMNS = (("penToInkP95Ms", "Pen to ink p95", "%.0f"), ("penToInkMaxMs", "max", "%.0f"),
           ("longestFrameGapMs", "Longest frame gap", "%.0f"), ("frameGapSaveP95Ms", "Frame gap in a save p95", "%.1f"),
           ("frameGapSaveMaxMs", "longest", "%.1f"), ("frameGapRestP95Ms", "Outside a save p95", "%.1f"),
           ("frameGapRestMaxMs", "longest", "%.1f"), ("slowStrokes", "Strokes over 50 ms", "%.0f"), ("saves", "Saves", "%.0f"), ("saveMaxMs", "Slowest save", "%.0f"),
           ("saveMaxMB", "Largest (MB)", "%.2f"), ("memoryStartMB", "Memory start (MB)", "%.0f"),
           ("memoryPeakMB", "peak", "%.0f"))


def read_run(folder, save):
    """(metrics, frames per second, notes, problems) of one run; metrics is None when its writing never finished."""
    try:
        with open(os.path.join(folder, "summary.json"), encoding="utf-8") as file:
            summary = json.load(file)
    except (OSError, ValueError):
        return None, None, [], ["did not finish: no summary (see its xcodebuild.log)"]
    tool = next((t for t in summary.get("tools", []) if t.get("tool") == "saveWhileWriting." + save), None)
    if tool is None:
        return None, None, [], ["did not finish: its summary holds no writing with the save " + save]
    metrics = tool.get("metrics", {})
    missing = [key for key, _, _ in COLUMNS if key not in metrics]
    if missing:
        return None, None, [], ["did not finish: no reading of " + ", ".join(missing)]
    wrong = ["%s: %s" % (check["name"], check["detail"]) for t in summary["tools"] for check in t["checks"]
             if not check["passed"] and not check.get("advisory")]
    if not summary.get("passed") and not wrong:
        wrong = ["the run is marked failed"]
    return metrics, summary["device"]["maximumFramesPerSecond"], tool.get("notes", []), wrong


def report(out):
    """(markdown, passed) for the six runs in `out`."""
    runs = [(n, save) + read_run(os.path.join(out, "run-%d-%s" % (n, save)), save) for n, save in enumerate(RUNS, 1)]
    lines = ["# Does saving during unbroken writing slow the pen?", "", "Times in milliseconds.", "",
             "| Run | Save | " + " | ".join(name for _, name, _ in COLUMNS) + " | Result |",
             "| --- " * (len(COLUMNS) + 3) + "|"]
    passed = True
    for n, save, metrics, _, _, wrong in runs:
        cells = [form % metrics[key] if metrics else "-" for key, _, form in COLUMNS]
        result = "DID NOT FINISH" if metrics is None else "FAIL" if wrong else "pass"
        passed = passed and not wrong
        lines.append("| %d | %s | %s | %s |" % (n, save, " | ".join(cells), result))
    lines.append("")
    middle = {}
    for save in ("on", "off"):
        found = [metrics["penToInkP95Ms"] for _, s, metrics, _, _, _ in runs if s == save and metrics]
        if len(found) == 3:
            middle[save] = statistics.median(found)
    if len(middle) == 2:
        frame = 1000 / max(rate for _, _, _, rate, _, _ in runs)
        slower = middle["on"] - middle["off"]
        held = slower <= frame
        passed = passed and held
        lines.append("Pen to ink p95, middle run: %.1f ms with the save on, %.1f ms off, %+.1f ms (at most one display frame, "
                     "%.1f ms, more): %s." % (middle["on"], middle["off"], slower, frame, "pass" if held else "FAIL"))
        for save in ("on", "off"):
            three = [metrics for _, s, metrics, _, _, _ in runs if s == save]
            lines.append("Save %s, all three runs: %d strokes with a point over 50 ms, slowest point %.0f ms, longest frame gap %.0f ms."
                         % (save, sum(m["slowStrokes"] for m in three), max(m["penToInkMaxMs"] for m in three),
                            max(m["longestFrameGapMs"] for m in three)))
        if any(wrong for _, save, _, _, _, wrong in runs if save == "off"):
            lines.append("A run with the save off failed as well: what failed there is not the save's doing.")
    else:
        lines.append("The save on and off cannot be compared: a run did not finish.")
    lines += ["", "**Result: %s**" % ("PASS" if passed else "FAIL"), ""]
    for n, save, _, _, _, wrong in runs:
        lines += ["- Run %d (save %s) failed: %s" % (n, save, problem) for problem in wrong]
    for n, save, _, _, notes, _ in runs:
        lines += ["- Run %d, %s" % (n, note) for note in notes if note.startswith(("save ", "slow ink"))]
    return "\n".join(lines).rstrip() + "\n", passed


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: save_lag_report.py <output-dir>")
    text, ok = report(sys.argv[1])
    with open(os.path.join(sys.argv[1], "report.md"), "w", encoding="utf-8") as file:
        file.write(text)
    print(text, end="")
    sys.exit(0 if ok else 1)
