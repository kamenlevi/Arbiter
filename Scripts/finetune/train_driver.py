"""Wrapper around `mlx_lm lora` that keeps MLX's memory honest and visible.

Apple Silicon has unified memory: every GPU allocation is RAM, and it shows up
as "Wired Memory" — process RSS does NOT reflect it, so measure with MLX's own
counter (printed at exit) rather than ps/top.

No hard memory limit is set on purpose: MLX's limit makes allocations block and
wait, which looks like a hang. Memory is bounded by keeping sequences short.
"""
import atexit
import runpy
import sys

import mlx.core as mx

mx.set_cache_limit(1 * 1024**3)


@atexit.register
def _report_peak() -> None:
    try:
        print(f"\n[peak unified memory: {mx.get_peak_memory() / 1024**3:.1f} GB]", flush=True)
    except AttributeError:
        pass


sys.argv = ["mlx_lm.lora"] + sys.argv[1:]
runpy.run_module("mlx_lm.lora", run_name="__main__")
