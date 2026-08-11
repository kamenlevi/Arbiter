#!/bin/bash
# One-time setup for fine-tuning: Python venv + mlx-lm.
set -euo pipefail
cd "$(dirname "$0")"

PY=/opt/homebrew/bin/python3.12
[ -x "$PY" ] || { echo "Needs Homebrew python3.12 (brew install python@3.12)"; exit 1; }

$PY -m venv .venv
.venv/bin/pip install --quiet --upgrade pip
.venv/bin/pip install --quiet mlx-lm
.venv/bin/python -c "import mlx_lm; print('mlx-lm', mlx_lm.__version__ if hasattr(mlx_lm, '__version__') else 'installed')"
echo "Setup done."
