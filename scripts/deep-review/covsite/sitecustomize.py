"""Starts coverage in every Python process of a coverage-map run.

coverage-map.sh puts this folder on PYTHONPATH and sets
COVERAGE_PROCESS_START; without that setting, or without the coverage
package, this file does nothing.
"""
import os

if os.environ.get("COVERAGE_PROCESS_START"):
    try:
        import coverage

        coverage.process_startup()
    except Exception:  # noqa: BLE001  a test must never fail because of the map
        pass
