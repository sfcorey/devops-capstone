"""Initialize multiprocess metrics before replacing PID 1 with Gunicorn."""

import os
import sys
import tempfile


def main():
    os.environ["PROMETHEUS_MULTIPROC_DIR"] = tempfile.mkdtemp(prefix="prometheus-")
    os.execv(sys.executable, [sys.executable, "-m", "gunicorn", *sys.argv[1:]])


if __name__ == "__main__":
    main()
