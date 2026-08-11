#!/bin/bash
# Fuse the trained LoRA adapters into a standalone model LM Studio can load.
#
# Usage: Scripts/finetune/fuse.sh [base-model]
# Output: ~/.lmstudio/models/arbiter/arbiter-4b  (usable as lmstudio.model
#         or picked automatically when loaded)
set -euo pipefail
cd "$(dirname "$0")"

MODEL="${1:-mlx-community/Qwen3.5-4B-MLX-4bit}"
[ -d adapters ] || { echo "No adapters/ — run train.sh first."; exit 1; }

OUT="$HOME/.lmstudio/models/arbiter/arbiter-4b"
rm -rf "$OUT"
mkdir -p "$(dirname "$OUT")"

.venv/bin/python -m mlx_lm fuse \
  --model "$MODEL" \
  --adapter-path adapters \
  --save-path "$OUT"

echo "Fused model at $OUT"
echo "Load it:   lms load arbiter/arbiter-4b"
echo "Pin it:    set \"model\": \"arbiter/arbiter-4b\" under lmstudio in ~/.arbiter/config.json"
