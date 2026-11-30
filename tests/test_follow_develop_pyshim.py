"""Pytest shim for tests/test_follow_develop.sh.

The develop follower is a bash script whose decisions are tested end to end
in bash, against stand-ins, in throwaway repositories. This shim runs that
test so the pytest sweep in CI picks it up.
"""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

BASH_TEST = Path(__file__).resolve().parent / "test_follow_develop.sh"


@pytest.mark.skipif(shutil.which("git") is None or shutil.which("flock") is None, reason="needs git and flock")
def test_follow_develop_scenarios_pass():
    assert BASH_TEST.is_file(), f"missing bash test: {BASH_TEST}"
    result = subprocess.run(["bash", str(BASH_TEST)], capture_output=True, text=True, check=False, timeout=600)
    if result.returncode != 0:
        raise AssertionError(
            f"bash test failed (rc={result.returncode}):\n--- stdout ---\n{result.stdout}\n--- stderr ---\n{result.stderr}"
        )
