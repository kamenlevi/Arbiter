"""Runs a few LoRA iterations under a hard memory watchdog.

The whole point is the ceiling. MLX unified-memory growth does not show in
`ps` RSS, so an eyeballed "looks fine" is worthless — earlier runs read 8 GB
in ps while actually holding 55 GB and swapping the machine to a halt. Here
MLX's own counter is polled every second and the process is killed the moment
it crosses the ceiling, so a bad run costs seconds instead of an evening.
"""
import atexit
import os
import runpy
import sys
import threading
import time

import mlx.core as mx

CEILING = float(os.environ.get("ARBITER_MEM_CEILING_GB", "6"))
mx.set_cache_limit(512 * 1024**2)


def _watch() -> None:
    while True:
        peak = mx.get_peak_memory() / 1024**3
        active = mx.get_active_memory() / 1024**3
        print(f"[mem] active {active:4.1f} GB | peak {peak:4.1f} GB", flush=True)
        if peak > CEILING:
            print(f"\n[FAIL] peak {peak:.1f} GB crossed the {CEILING:.1f} GB ceiling — "
                  f"killed before it could touch swap.", flush=True)
            os._exit(2)
        time.sleep(1)


@atexit.register
def _report() -> None:
    print(f"\n[peak unified memory: {mx.get_peak_memory() / 1024**3:.1f} GB]", flush=True)


threading.Thread(target=_watch, daemon=True).start()
sys.argv = ["mlx_lm.lora"] + sys.argv[1:]
runpy.run_module("mlx_lm.lora", run_name="__main__")
