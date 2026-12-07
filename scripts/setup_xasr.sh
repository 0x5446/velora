#!/usr/bin/env bash
# Sets up in-process streaming ASR (X-ASR via sherpa-onnx); no Python needed.
#
# 1. sherpa-onnx runtime: Velora/Package.swift depends on the official
#    sherpa-onnx SwiftPM package at exactly 2.0.1. SwiftPM downloads its
#    prebuilt static xcframeworks (sherpa-onnx + onnxruntime 1.28.2) and checks
#    them against the SHA-256 pinned in upstream's manifest; Velora/Package.resolved
#    pins the git revisions. This step just resolves them up front.
# 2. Model: the X-ASR zh-en 480 ms streaming zipformer transducer (int8) from
#    sherpa-onnx's asr-models release, verified by SHA-256 and unpacked to
#    Models/<name>/ — where XASRRecognizer.Configuration.resolvedDefault()
#    looks (also VELORA_XASR_DIR / VELORA_SENSEVOICE_ROOT, see XASRRecognizer.swift).
#
# Usage: scripts/setup_xasr.sh [ROOT]     (ROOT defaults to the repo root)
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="${1:-$REPO}"

MODEL=sherpa-onnx-x-asr-480ms-streaming-zipformer-transducer-zh-en-punct-int8-2026-06-05
MODEL_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/$MODEL.tar.bz2"
MODEL_SHA256=fa5f63d618e5a01526e275a358bb7772e403f84808a4769fba52cffd8160bf74

echo "==> Resolving Swift packages (sherpa-onnx 2.0.1, checksum-pinned binaries)"
swift package --package-path "$REPO/Velora" resolve

ensure_bpe_vocab() {
  local dest="$1"
  if [[ -f "$dest/xasr_bpe.vocab" ]]; then
    return 0
  fi
  if [[ -f "$dest/bpe.model" && -f "$dest/tokens.txt" ]]; then
    echo "==> Generating xasr_bpe.vocab for BPE hotword biasing"
    python3 - "$dest/bpe.model" "$dest/tokens.txt" "$dest/xasr_bpe.vocab" <<'PY'
import sys
bpe_model, tokens_txt, out_path = sys.argv[1:4]
scores = {}
try:
    import sentencepiece as spm
    sp = spm.SentencePieceProcessor(model_file=bpe_model)
    for i in range(sp.get_piece_size()):
        scores[sp.id_to_piece(i)] = sp.get_score(i)
except Exception:
    pass
lines = []
with open(tokens_txt, "r", encoding="utf-8") as f:
    for raw in f:
        parts = raw.rstrip("\r\n").split(" ")
        if not parts or not parts[0]:
            continue
        tok = parts[0]
        score = scores.get(tok, 0.0)
        lines.append(f"{tok}\t{score}\n")
with open(out_path, "w", encoding="utf-8") as f:
    f.writelines(lines)
print(f"wrote {len(lines)} entries to {out_path}")
PY
  fi
}

DEST="$ROOT/Models/$MODEL"
if [[ -f "$DEST/tokens.txt" && -f "$DEST/encoder.int8.onnx" && -f "$DEST/decoder.onnx" && -f "$DEST/joiner.int8.onnx" ]]; then
  ensure_bpe_vocab "$DEST"
  echo "==> Model already present: $DEST"
  exit 0
fi

mkdir -p "$ROOT/Models"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "==> Downloading $MODEL (~134 MB)"
curl -fL --retry 3 --progress-bar -o "$TMP/model.tar.bz2" "$MODEL_URL"
echo "$MODEL_SHA256  $TMP/model.tar.bz2" | shasum -a 256 -c -

mkdir "$TMP/x"
tar -xjf "$TMP/model.tar.bz2" -C "$TMP/x"
[[ -f "$TMP/x/$MODEL/tokens.txt" ]] || { echo "unexpected archive layout" >&2; exit 1; }
rm -rf "$DEST"
mv "$TMP/x/$MODEL" "$DEST"
ensure_bpe_vocab "$DEST"
echo "==> Model installed: $DEST"
