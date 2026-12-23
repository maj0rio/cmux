#!/usr/bin/env python3
"""Exercise Pi sidebar updates through the bundled CLI, without a running app."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from fake_socket_env import cli_environment, unwrap_capability
from test_codex_feed_hooks import FAKE_SURFACE_ID, FAKE_WORKSPACE_ID, FakeCmuxSocket

HELPER = "44444444-4444-4444-4444-444444444444"


class PiHookStatusTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="pi-status-", dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.surfaces = [{"id": FAKE_SURFACE_ID}, {"id": HELPER}]

    def record(self, session):
        state = json.loads((self.root / "pi-hook-sessions.json").read_text())
        return state["sessions"][session]

    def hook(self, session, panel, action, *, pid=None, suppress_nested=False, **extra):
        socket = self.root / "test.sock"
        env = cli_environment(
            socket, home=self.root, CMUX_AGENT_HOOK_STATE_DIR=str(self.root),
            CMUX_WORKSPACE_ID=FAKE_WORKSPACE_ID, CMUX_SURFACE_ID=panel,
            CMUX_PI_PID=str(pid or os.getpid()), CMUX_SUPPRESS_SUBAGENT_NOTIFICATIONS=str(int(suppress_nested)),
        )
        payload = {"session_id": session, "cwd": str(self.root), **extra}
        if action != "session-start":
            payload.setdefault("turn_id", session + "-turn")
        with FakeCmuxSocket(socket, None, self.surfaces, surface_delivery_target=(FAKE_WORKSPACE_ID, panel)) as server:
            result = subprocess.run(
                [os.environ["CMUX_CLI_BIN"], "--socket", str(socket), "hooks", "pi",
                 action, "--workspace", FAKE_WORKSPACE_ID, "--surface", panel],
                input=json.dumps(payload), env=env, text=True, capture_output=True, timeout=10,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        commands = [unwrap_capability(f["raw"]) for f in server.frames if "raw" in f]
        statuses = [c for c in commands if c.startswith("set_status pi ")]
        for command in statuses:
            self.assertIn(f"--panel={panel}", command)
        return [c.split()[2] for c in statuses]

    def prompt(self, session, panel):
        self.hook(session, panel, "session-start")
        self.assertIn("Running", self.hook(session, panel, "prompt-submit", prompt="test"))
        self.assertEqual(self.record(session)["runtimeStatus"], "running")

    def test_restoring_a_session_does_not_start_work(self):
        self.prompt("restored", FAKE_SURFACE_ID)
        self.hook("restored", HELPER, "session-start")
        restored = self.record("restored")
        self.assertEqual(restored["surfaceId"], HELPER)
        self.assertNotEqual(restored.get("runtimeStatus"), "running")

    def test_first_prompt_after_interrupted_pi_relaunch_is_not_nested(self):
        with subprocess.Popen(["/bin/cat"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL) as owner:
            self.hook("resume", FAKE_SURFACE_ID, "session-start", pid=owner.pid)
            self.hook("resume", FAKE_SURFACE_ID, "prompt-submit", pid=owner.pid, prompt="first")
            self.assertEqual(self.record("resume")["pid"], owner.pid)
            self.assertEqual(self.record("resume")["activePromptDepth"], 1)
        self.hook("resume", FAKE_SURFACE_ID, "session-start")
        statuses = self.hook("resume", FAKE_SURFACE_ID, "prompt-submit", prompt="next",
                             turn_id="second", suppress_nested=True)
        self.assertIn("Running", statuses)
        self.assertEqual(self.record("resume")["activePromptDepth"], 1)
        self.assertIn("Idle", self.hook("resume", FAKE_SURFACE_ID, "stop", turn_id="second",
                                      last_assistant_message="Done", suppress_nested=True))
        self.assertFalse(self.record("resume").get("activePromptDepth"))

    def test_repeat_session_start_does_not_forget_a_live_turn(self):
        self.prompt("active", FAKE_SURFACE_ID)
        self.hook("active", FAKE_SURFACE_ID, "session-start")
        self.assertEqual(self.record("active")["activePromptDepth"], 1)

    def test_finishing_while_helper_runs_settles_only_own_panel(self):
        self.prompt("main", FAKE_SURFACE_ID)
        self.prompt("helper", HELPER)
        statuses = self.hook("main", FAKE_SURFACE_ID, "stop", last_assistant_message="Done")
        self.assertEqual(self.record("main")["runtimeStatus"], "idle")
        self.assertEqual(self.record("helper")["runtimeStatus"], "running")
        self.assertIn("Idle", statuses)
        self.assertIn("Idle", self.hook("helper", HELPER, "stop", last_assistant_message="Done"))

    def test_completion_with_abandoned_helper_record(self):
        self.prompt("helper", HELPER)
        self.prompt("main", FAKE_SURFACE_ID)
        # The helper never sent Stop. Its PID is still live but the panel is gone.
        self.surfaces = [{"id": FAKE_SURFACE_ID}]
        self.assertEqual(self.record("helper")["pid"], os.getpid())
        notification = self.hook("main", FAKE_SURFACE_ID, "notification",
                                 message="Done", notification={"type": "completed"})
        stop = self.hook("main", FAKE_SURFACE_ID, "stop",
                         last_assistant_message="Done", cmux_notification_routed=True)
        self.assertIn("Idle", notification)
        self.assertIn("Idle", stop)

    def test_newer_turn_on_same_panel_keeps_running(self):
        self.prompt("old", FAKE_SURFACE_ID)
        self.prompt("new", FAKE_SURFACE_ID)
        self.assertNotIn("Idle", self.hook("old", FAKE_SURFACE_ID, "stop"))
        self.assertEqual(self.record("new")["runtimeStatus"], "running")


if __name__ == "__main__":
    unittest.main()
