#!/bin/bash
# LoRA fine-tune of the student model on the generated dataset.
#
# Usage: Scripts/finetune/train.sh [dataset-dir] [base-model]
#   dataset-dir  default ~/.arbiter/dataset   (needs train.jsonl + valid.jsonl)
#   base-model   default mlx-community/Qwen3.5-4B-MLX-4bit (QLoRA on 4-bit)
#
# Output: adapters in Scripts/finetune/adapters/
set -euo pipefail
cd "$(dirname "$0")"

DATA="${1:-$HOME/.arbiter/dataset-compact}"
MODEL="${2:-mlx-community/Qwen3.5-4B-MLX-4bit}"
[ -f "$DATA/train.jsonl" ] || { echo "No train.jsonl in $DATA — run 'arbiter dataset-build' first."; exit 1; }
[ -x .venv/bin/python ] || { echo "Run Scripts/finetune/setup.sh first."; exit 1; }

ROWS=$(wc -l < "$DATA/train.jsonl" | tr -d ' ')
# ~3 epochs over the dataset with batch 1 (teaching rows are long).
ITERS=$(( ROWS * 3 / 4 ))
[ "$ITERS" -lt 200 ] && ITERS=200

echo "Training on $ROWS rows for $ITERS iterations (base: $MODEL)"
# --mask-prompt: learn only the assistant's answer, not the rulebook excerpts.
# --max-seq-length 20480: teaching rows carry whole rulebooks; 8k would
#   silently drop them and train a rulings-only model.
caffeinate -is .venv/bin/python train_driver.py \
  --model "$MODEL" \
  --train \
  --data "$DATA" \
  --adapter-path adapters \
  --batch-size 4 \
  --num-layers 8 \
  --iters "$ITERS" \
  --steps-per-eval 200 \
  --save-every 200 \
  --max-seq-length 2048 \
  --val-batches 10 \
  --mask-prompt \
  --grad-checkpoint

echo "Done. Adapters in Scripts/finetune/adapters/"
echo "Next: Scripts/finetune/fuse.sh to produce a loadable model."
