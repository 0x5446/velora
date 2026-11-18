#!/usr/bin/env python3
"""X-ASR streaming (in-process, via VeloraDiagnostics asr-stream) vs the
current SenseVoice sidecar path, on the same audio and the same metric.

Manifest: JSONL with {"id", "set", "audio": <wav path>, "ref": <verbatim text>}.

- X-ASR: `VeloraDiagnostics asr-stream <wav> --speed S --quiet`, one process
  per clip (model load is not timed). Records the final transcript and
  release→final ms (finish() wall time incl. 1.5 s padding decode).
- SenseVoice: scripts/sensevoice_sidecar.py with the same arguments the app
  uses (language auto, ITN on, no HR unless present), one resident process.
- Metric: the speculative-dictation paper's mixed tokenization
  (experiments/streaming_asr/bench_stream.py `toks`): one unit per Han
  character, one per ASCII alnum run; lower-cased, punctuation and
  apostrophes dropped, fillers (um/uh/ah/er/嗯/呃) removed on both sides.
  Error rate = total edits / total reference units per set (so zh ≈ CER,
  en ≈ WER, mixed = both).

Usage:
  python3 pocs/tuning/xasr_eval.py --manifest M.jsonl --out results.json \
      [--diag Velora/.build/release/VeloraDiagnostics] [--speed 4] [--skip-sensevoice]
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
FILLERS = {"um", "uh", "ah", "er", "嗯", "呃"}


def toks(s):
    s = s.lower().replace("'", "").replace("’", "")
    return [t for t in re.findall(r"[一-鿿]|[a-z0-9]+", s) if t not in FILLERS]


def edit(a, b):
    d = list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        prev, d[0] = d[0], i
        for j in range(1, len(b) + 1):
            prev, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, prev + (a[i - 1] != b[j - 1]))
    return d[len(b)]


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(p / 100 * len(xs)))] if xs else None


def run_xasr(diag, wav, speed):
    out = subprocess.run([str(diag), "asr-stream", wav, "--speed", str(speed), "--quiet"],
                         capture_output=True, text=True, timeout=900)
    report = json.loads(out.stdout)
    if not report.get("ok"):
        raise RuntimeError(f"asr-stream failed on {wav}: {report.get('summary')}")
    return report.get("output") or "", report["metrics"]["release_to_final_ms"]


class SenseVoice:
    """Drives the app's sidecar over its line protocol, like SenseVoiceASREngine."""

    def __init__(self):
        root = REPO if (REPO / "Models/sensevoice/model.int8.onnx").exists() else Path.home() / "workspace/velora"
        sv = root / "Models/sensevoice"
        args = [str(sv / ".venv/bin/python3"), str(REPO / "scripts/sensevoice_sidecar.py"),
                "--model", str(sv / "model.int8.onnx"), "--tokens", str(sv / "tokens.txt"), "--threads", "4"]
        hr = Path.home() / "Library/Application Support/Velora/hr"
        if (hr / "dict").is_dir() and (hr / "lexicon.txt").exists() and (hr / "replace.fst").exists():
            args += ["--hr-dict-dir", str(hr / "dict"), "--hr-lexicon", str(hr / "lexicon.txt"),
                     "--hr-rule-fsts", str(hr / "replace.fst")]
        self.p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        banner = json.loads(self.p.stdout.readline())
        if not banner.get("ready"):
            raise RuntimeError(f"sidecar not ready: {banner}")
        self.n = 0

    def transcribe(self, wav):
        self.n += 1
        self.p.stdin.write(json.dumps({"id": f"r{self.n}", "audio": wav, "language": "auto"}) + "\n")
        self.p.stdin.flush()
        while True:
            r = json.loads(self.p.stdout.readline())
            if r.get("id") == f"r{self.n}":
                if not r.get("ok"):
                    raise RuntimeError(f"sensevoice failed on {wav}: {r.get('error')}")
                return r["text"].strip(), r.get("ms")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--diag", default=str(REPO / "Velora/.build/release/VeloraDiagnostics"))
    ap.add_argument("--speed", type=float, default=4)
    ap.add_argument("--skip-sensevoice", action="store_true")
    args = ap.parse_args()

    items = [json.loads(l) for l in open(args.manifest) if l.strip()]
    sv = None if args.skip_sensevoice else SenseVoice()
    rows = []
    for it in items:
        ref = toks(it["ref"])
        x_text, x_ms = run_xasr(args.diag, it["audio"], args.speed)
        row = {"id": it["id"], "set": it["set"], "ref_units": len(ref),
               "xasr": x_text, "xasr_edits": edit(ref, toks(x_text)), "release_to_final_ms": x_ms}
        if sv:
            s_text, s_ms = sv.transcribe(it["audio"])
            row.update(sensevoice=s_text, sensevoice_edits=edit(ref, toks(s_text)), sensevoice_ms=s_ms)
        rows.append(row)
        sv_part = f"  sv {row['sensevoice_edits'] / max(1, len(ref)):.3f}" if sv else ""
        print(f"{it['id']:32s} xasr {row['xasr_edits'] / max(1, len(ref)):.3f}{sv_part}  release→final {x_ms}ms",
              flush=True)

    summary = {}
    for s in sorted({r["set"] for r in rows}):
        rs = [r for r in rows if r["set"] == s]
        units = sum(r["ref_units"] for r in rs)
        lat = [r["release_to_final_ms"] for r in rs]
        summary[s] = {"n": len(rs), "ref_units": units,
                      "xasr_err": round(sum(r["xasr_edits"] for r in rs) / units, 4),
                      "release_to_final_p50": pct(lat, 50), "release_to_final_p90": pct(lat, 90),
                      "release_to_final_max": max(lat)}
        if sv:
            summary[s]["sensevoice_err"] = round(sum(r["sensevoice_edits"] for r in rs) / units, 4)
    lat = [r["release_to_final_ms"] for r in rows]
    summary["all"] = {"n": len(rows), "release_to_final_p50": pct(lat, 50), "release_to_final_p90": pct(lat, 90)}
    Path(args.out).write_text(json.dumps({"speed": args.speed, "summary": summary, "rows": rows},
                                         ensure_ascii=False, indent=1))
    print(json.dumps(summary, ensure_ascii=False, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
