#!/usr/bin/env python3
"""Regression: `agent-detection scaffold --force` preserves screen_patterns and ambiguous_process_names."""

from __future__ import annotations

import json
import os
import tempfile
import unittest
from typing import Any

from test_cli_registry_behavior import CLI_PATH, SURFACE_ID, SocketRecorder, merged_output, run_cli


class DetectionSocketRecorder(SocketRecorder):
    """SocketRecorder that serves agent.detection.list and surface.read_text."""

    def _result_for(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        if method == "agent.detection.list":
            return {
                "manifests": [
                    {
                        "agent": "copilot-cli",
                        "display_name": "GitHub Copilot CLI",
                        "source": "bundled",
                        "process_names": [],
                        "ambiguous_process_names": ["copilot"],
                        "screen_patterns": ["GitHub Copilot"],
                        "shadows_bundled": False,
                        "states": [{"bucket": "idle", "priority": 0, "anchor_last_n_lines": 4, "patterns": ["^>"], "confidence": "low"}],
                    },
                    {
                        "agent": "codex",
                        "display_name": "Codex CLI",
                        "source": "bundled",
                        "process_names": ["codex"],
                        "ambiguous_process_names": [],
                        "screen_patterns": ["OpenAI Codex"],
                        "shadows_bundled": False,
                        "states": [{"bucket": "idle", "priority": 0, "anchor_last_n_lines": 4, "patterns": ["^>"], "confidence": "low"}],
                    },
                ],
                "rejected": [],
            }
        if method == "surface.read_text":
            return {"text": "GitHub Copilot\n> "}
        return super()._result_for(method, params)


def cli(rec: SocketRecorder, home: str, args: list[str]):
    sock = rec.path
    return run_cli(sock, args, env_overrides={
        "HOME": home, "CFFIXED_USER_HOME": home, "PROGRAMA_SOCKET": sock, "PROGRAMA_SOCKET_PATH": sock,
    })


class AgentDetectionScaffoldTests(unittest.TestCase):
    def setUp(self) -> None:
        self.assertTrue(CLI_PATH and os.access(CLI_PATH, os.X_OK), "PROGRAMA_CLI_BIN must point to the built CLI")

    def test_force_scaffold_copilot_cli_preserves_patterns(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pcli-scaffold-", dir="/tmp") as directory:
            home = os.path.join(directory, "home")
            os.makedirs(home)
            with DetectionSocketRecorder(directory) as rec:
                manifest_dir = os.path.join(home, ".config", "programa", "agent-detection")
                os.makedirs(manifest_dir, exist_ok=True)
                manifest_path = os.path.join(manifest_dir, "copilot-cli.json")
                existing = {"recognize": {"process_names": ["old-process"], "screen_patterns": ["Old Pattern"]}}
                with open(manifest_path, "w") as f:
                    json.dump(existing, f)

                result = cli(rec, home, ["agent-detection", "scaffold", "copilot-cli", "--force", "--surface", SURFACE_ID])
                self.assertEqual(result.returncode, 0, merged_output(result))

                with open(manifest_path) as f:
                    data = json.load(f)
                recognize = data["recognize"]
                self.assertEqual(recognize["process_names"], [])
                self.assertEqual(recognize["ambiguous_process_names"], ["copilot"])
                self.assertEqual(recognize["screen_patterns"], ["GitHub Copilot"])

    def test_force_scaffold_codex_and_non_bundled(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pcli-scaffold-", dir="/tmp") as directory:
            home = os.path.join(directory, "home")
            os.makedirs(home)
            with DetectionSocketRecorder(directory) as rec:
                manifest_dir = os.path.join(home, ".config", "programa", "agent-detection")
                os.makedirs(manifest_dir, exist_ok=True)
                codex_path = os.path.join(manifest_dir, "codex.json")
                existing = {"recognize": {"process_names": ["old"], "screen_patterns": ["Old"]}}
                with open(codex_path, "w") as f:
                    json.dump(existing, f)

                result = cli(rec, home, ["agent-detection", "scaffold", "codex", "--force", "--surface", SURFACE_ID])
                self.assertEqual(result.returncode, 0, merged_output(result))

                with open(codex_path) as f:
                    data = json.load(f)
                recognize = data["recognize"]
                self.assertEqual(recognize["screen_patterns"], ["OpenAI Codex"])
                self.assertNotIn("ambiguous_process_names", recognize)

                result2 = cli(rec, home, ["agent-detection", "scaffold", "my-agent", "--force", "--surface", SURFACE_ID])
                self.assertEqual(result2.returncode, 0, merged_output(result2))

                my_agent_path = os.path.join(manifest_dir, "my-agent.json")
                with open(my_agent_path) as f:
                    data2 = json.load(f)
                recognize2 = data2["recognize"]
                self.assertEqual(recognize2["screen_patterns"], [])
                self.assertNotIn("ambiguous_process_names", recognize2)


if __name__ == "__main__":
    unittest.main()
