"""Runs the engine tests: python tests/engine/run.py [part of a test's name …]"""

import importlib
import sys
import time
import traceback
from pathlib import Path

HERE = Path(__file__).parent
sys.path.insert(0, str(HERE))


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    wanted = sys.argv[1:]
    failed = 0
    for file in sorted(HERE.glob("test_*.py")):
        module = importlib.import_module(file.stem)
        for name, test in list(vars(module).items()):
            full = f"{file.stem}.{name}"
            if not name.startswith("test_") or wanted and not any(w in full for w in wanted):
                continue
            start = time.monotonic()
            try:
                skipped = test()
                print(f"{'SKIP' if skipped else 'ok  '} {full} ({time.monotonic() - start:.1f}s) {skipped or ''}")
            except Exception:
                failed += 1
                print(f"FAIL {full}\n{traceback.format_exc()}")
            sys.stdout.flush()
    print(f"{failed} FAILED" if failed else "ALL PASSED")
    sys.exit(bool(failed))


main()
