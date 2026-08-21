#!/bin/bash
# Fastest honest answer to "does training blow up the memory again?"
#
#   Scripts/finetune/memcheck.sh            # 2B, 20 iterations, 6 GB ceiling
#   ARBITER_MEM_CEILING_GB=5 Scripts/finetune/memcheck.sh
#   Scripts/finetune/memcheck.sh mlx-community/Qwen3.5-4B-MLX-4bit
#
# Prints active/peak unified memory every second and kills itself the instant
# peak crosses the ceiling, so a repeat of the 55 GB runaway costs ~20 seconds.
set -euo pipefail
cd "$(dirname "$0")"

MODEL="${1:-mlx-community/Qwen3.5-2B-MLX-4bit}"
DATA="${2:-$HOME/.arbiter/dataset-compact}"
CEILING="${ARBITER_MEM_CEILING_GB:-6}"
export ARBITER_MEM_CEILING_GB="$CEILING"

[ -x .venv/bin/python ] || { echo "Run Scripts/finetune/setup.sh first."; exit 1; }
[ -f "$DATA/train.jsonl" ] || { echo "No train.jsonl in $DATA"; exit 1; }

# A 30 GB model still loaded in LM Studio or Ollama is what turned an earlier
# run into a swap storm; the trainer is not the only tenant of this RAM.
HOGS=$(ps -Ao rss=,comm= | awk '$1 > 8000000 {printf "  %.0f GB  %s\n", $1/1048576, $2}')
if [ -n "$HOGS" ]; then
  echo "⚠︎  Processes already holding over 8 GB — unload these first:"
  echo "$HOGS"
  echo
fi

echo "Model:    $MODEL"
echo "Ceiling:  ${CEILING} GB (process is killed above this)"
echo "Settings: batch 1, 4 LoRA layers, 512-token sequences, 20 iterations"
echo

.venv/bin/python memcheck.py \
  --model "$MODEL" \
  --train \
  --data "$DATA" \
  --adapter-path /tmp/arbiter-memcheck-adapters \
  --batch-size 1 \
  --num-layers 4 \
  --iters 20 \
  --max-seq-length 512 \
  --steps-per-eval 1000 \
  --save-every 1000 \
  --val-batches 1 \
  --mask-prompt \
  --grad-checkpoint

echo
echo "If the peak above stayed near 3 GB, training is viable — scale up one knob"
echo "at a time (seq length first, then batch) and rerun this before a long run."
