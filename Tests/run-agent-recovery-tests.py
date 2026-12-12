#!/usr/bin/env python3
"""Run the production Agent recovery service across real process restarts."""

from pathlib import Path
import subprocess
import tempfile


root = Path(__file__).resolve().parents[1]
scenarios = ("done", "storedResult", "savedReference", "concurrentFill", "concurrentSettlement")

with tempfile.TemporaryDirectory(prefix="synomancer-agent-recovery-") as temporary:
    scratch = Path(temporary)
    executable = scratch / "agent-recovery-tests"
    subprocess.run(
        [
            "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
            "-module-cache-path", str(scratch / "ModuleCache"),
            "Applications/Synomancer/Services/AgentReceiptRecovery.swift",
            "Tests/AgentReceiptRecoveryTests.swift", "-o", str(executable),
        ],
        cwd=root,
        check=True,
        timeout=120,
    )
    for scenario in scenarios:
        directory = scratch / scenario
        directory.mkdir()
        prepared = subprocess.run(
            [str(executable), "prepare", scenario, str(directory)], timeout=15
        )
        if prepared.returncode != 91:
            raise RuntimeError(f"{scenario}: expected checkpoint exit 91, got {prepared.returncode}")
        subprocess.run(
            [str(executable), "recover", scenario, str(directory)], check=True, timeout=15
        )
