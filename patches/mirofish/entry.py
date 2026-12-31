"""Dispatch MiroFish's sys.executable child to a bundled simulation worker."""

import multiprocessing
import os
import runpy
import sys
from pathlib import Path

import tiktoken


def dispatch():
    multiprocessing.freeze_support()
    os.environ["TIKTOKEN_CACHE_DIR"] = str(Path(sys._MEIPASS) / "encodings-cache")
    if len(sys.argv) < 2:
        return
    root = Path(sys._MEIPASS) / "scripts"
    if sys.argv[1:] == ["--check-workers"]:
        for name in ("o200k_base", "cl100k_base"):
            tiktoken.get_encoding(name).encode("simulation")
        for platform in ("twitter", "reddit", "parallel"):
            script = root / f"run_{platform}_simulation.py"
            runpy.run_path(str(script))
        raise SystemExit(0)
    for platform in ("twitter", "reddit", "parallel"):
        script = root / f"run_{platform}_simulation.py"
        if os.path.normpath(sys.argv[1]) != str(script):
            continue
        # Only the parallel runner emits actions.jsonl and simulation_end,
        # which the backend monitors even for single-platform simulations.
        if platform != "parallel":
            script = root / "run_parallel_simulation.py"
            sys.argv.append(f"--{platform}-only")
        sys.argv[:2] = [str(script)]
        runpy.run_path(str(script), run_name="__main__")
        raise SystemExit(0)


if __name__ == "__main__":
    dispatch()
    from run import main

    main()
