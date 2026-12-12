"""Make the standalone tools importable by module name in tests.

The tools live outside the swpngx package: scripts/*.py, .ci/*.py and the
repository's bump.py. None of them may touch the network, GitHub, App Store
Connect, Xcode or the simulator from a test; stub those boundaries instead.
"""

from pathlib import Path
import sys

SCRIPTS = Path(__file__).resolve().parents[1]
REPO = SCRIPTS.parent

for path in (SCRIPTS, REPO / ".ci", REPO):
    if str(path) not in sys.path:
        sys.path.insert(0, str(path))
