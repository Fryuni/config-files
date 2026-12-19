#!/usr/bin/env python3
"""Isolated runtime tests for common/nix-auto-update/runner.py."""

from __future__ import annotations

import fcntl
import http.server
import importlib.util
import json
import os
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Any

RUNNER_PATH = Path(sys.argv[1]).resolve()
spec = importlib.util.spec_from_file_location("nix_auto_update_runner", RUNNER_PATH)
assert spec and spec.loader
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


def write_executable(path: Path, body: str) -> Path:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return path


class MockCIServer:
    def __init__(self) -> None:
        self.responses: dict[str, tuple[int, Any]] = {}
        self.requests: list[str] = []
        self.notifications: list[dict[str, Any]] = []
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self) -> None:  # noqa: N802
                if self.path != "/message" or self.headers.get("X-Gotify-Key") != "test-token":
                    self.send_error(403)
                    return
                parent.notifications.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
                self.send_response(200)
                self.end_headers()

            def do_GET(self) -> None:  # noqa: N802
                parent.requests.append(self.path)
                status_code, payload = parent.responses.get(
                    self.path, (200, {"state": "success", "total_count": 5, "statuses": []})
                )
                body = json.dumps(payload).encode("utf-8")
                self.send_response(status_code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

        self._httpd = socketserver.TCPServer(("127.0.0.1", 0), Handler)
        self.port = self._httpd.server_address[1]
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()

    def set_status(self, rev: str, payload: Any, status_code: int = 200) -> None:
        self.responses[f"/api/v1/repos/test/nix-files/commits/{rev}/status"] = (
            status_code,
            payload,
        )

    @property
    def url_template(self) -> str:
        return f"http://127.0.0.1:{self.port}/api/v1/repos/test/nix-files/commits/{{rev}}/status"

    def close(self) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()


class NixAutoUpdateRuntimeTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="nix-auto-update-test-"))
        self.origin = self.tmp / "origin.git"
        self.work = self.tmp / "work"
        self.state_dir = self.tmp / "state"
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        self.log_file = self.tmp / "commands.jsonl"
        self.fail_hm_flag = self.tmp / "fail-hm-build"
        self.fail_switch_flag = self.tmp / "fail-switch"
        self.fail_switch_after_current_flag = self.tmp / "fail-switch-after-current"
        self.mutate_during_build_file = self.tmp / "mutate-during-build.json"
        self.mutate_during_switch_file = self.tmp / "mutate-during-switch.json"
        self.fake_sys_out = self.tmp / "fake-system-out"
        self.fake_hm_out = self.tmp / "fake-hm-out"

        self.current_rev_file = self.tmp / "current-system-revision.json"
        self.profile_rev_file = self.tmp / "profile-system-revision.json"
        self.hm_rev_file = self.tmp / "hm-revision.json"
        self.target_rev_file = self.tmp / "target-rev.txt"

        self._setup_fake_outputs()
        self._setup_fake_bins()
        self._setup_git_repo()

        self.ci_server = MockCIServer()
        self.token_file = self.tmp / "gotify-token"
        self.token_file.write_text("test-token\n")

    def tearDown(self) -> None:
        self.ci_server.close()

    def _setup_fake_outputs(self) -> None:
        (self.fake_sys_out / "bin").mkdir(parents=True)
        (self.fake_sys_out / "nixos-version").write_text("27.05.fixture\n", encoding="utf-8")
        write_executable(
            self.fake_sys_out / "bin" / "switch-to-configuration",
            f"""#!{sys.executable}
import json, os, sys
from pathlib import Path
with open({str(self.log_file)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps({{"cmd": "switch-to-configuration", "args": sys.argv[1:], "bootloader": os.environ.get("NIXOS_INSTALL_BOOTLOADER")}}) + "\\n")
mutate_file = Path({str(self.mutate_during_switch_file)!r})
if mutate_file.exists():
    spec = json.loads(mutate_file.read_text(encoding="utf-8"))
    Path(spec["path"]).write_text(json.dumps(spec["content"]), encoding="utf-8")
if Path({str(self.fail_switch_flag)!r}).exists():
    sys.exit(3)
target_file = Path({str(self.target_rev_file)!r})
if target_file.exists():
    rev = target_file.read_text(encoding="utf-8").strip()
    Path({str(self.current_rev_file)!r}).write_text(json.dumps({{"rev": rev, "dirty": False}}), encoding="utf-8")
if Path({str(self.fail_switch_after_current_flag)!r}).exists():
    sys.exit(4)
""",
        )
        self.fake_hm_out.mkdir(parents=True)
        write_executable(
            self.fake_hm_out / "activate",
            f"""#!{sys.executable}
import json, os, sys
current_umask = os.umask(0)
os.umask(current_umask)
with open({str(self.log_file)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps({{
        "cmd": "hm-activate",
        "script": os.path.realpath(__file__),
        "args": sys.argv[1:],
        "home": os.environ.get("HOME"),
        "user": os.environ.get("USER"),
        "backup_ext": os.environ.get("HOME_MANAGER_BACKUP_EXT"),
        "umask": current_umask,
    }}) + "\\n")
""",
        )

    def _setup_fake_bins(self) -> None:
        self.fake_nix = write_executable(
            self.bin_dir / "nix",
            f"""#!{sys.executable}
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
with open({str(self.log_file)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps({{"cmd": "nix", "args": args}}) + "\\n")

mutate_file = Path({str(self.mutate_during_build_file)!r})
if mutate_file.exists():
    spec = json.loads(mutate_file.read_text(encoding="utf-8"))
    Path(spec["path"]).write_text(json.dumps(spec["content"]), encoding="utf-8")
    mutate_file.unlink()

if args[0] == "build":
    out_link = args[args.index("--out-link") + 1]
    installable = args[-1]
    if "homeConfigurations" in installable:
        if Path({str(self.fail_hm_flag)!r}).exists():
            sys.exit(2)
        os.symlink({str(self.fake_hm_out)!r}, out_link)
    else:
        os.symlink({str(self.fake_sys_out)!r}, out_link)
""",
        )
        self.fake_nix_env = write_executable(
            self.bin_dir / "nix-env",
            f"""#!{sys.executable}
import json, sys
from pathlib import Path
with open({str(self.log_file)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps({{"cmd": "nix-env", "args": sys.argv[1:]}}) + "\\n")
target_file = Path({str(self.target_rev_file)!r})
if target_file.exists():
    rev = target_file.read_text(encoding="utf-8").strip()
    Path({str(self.profile_rev_file)!r}).write_text(json.dumps({{"rev": rev, "dirty": False}}), encoding="utf-8")
""",
        )
        # Mock runuser executes the target command directly in the sandbox while preserving env args.
        self.fake_runuser = write_executable(
            self.bin_dir / "runuser",
            f"""#!{sys.executable}
import os, sys
idx = sys.argv.index("--")
cmd = sys.argv[idx + 1:]
os.execvp(cmd[0], cmd)
""",
        )

    def _git(self, cwd: Path, *args: str) -> str:
        res = subprocess.run(
            ["git", "-C", str(cwd), *args],
            check=True,
            text=True,
            capture_output=True,
        )
        return res.stdout.strip()

    def _commit(self, filename: str, content: str, message: str) -> str:
        (self.work / filename).write_text(content, encoding="utf-8")
        self._git(self.work, "add", filename)
        self._git(self.work, "commit", "-m", message)
        return self._git(self.work, "rev-parse", "HEAD")

    def _setup_git_repo(self) -> None:
        subprocess.run(["git", "init", "--bare", str(self.origin)], check=True, capture_output=True)
        # Enable partial clone filter support on the test bare origin to exercise --filter=tree:0.
        self._git(self.origin, "config", "uploadpack.allowFilter", "true")
        subprocess.run(["git", "init", "-b", "main", str(self.work)], check=True, capture_output=True)
        self._git(self.work, "config", "user.email", "test@example.com")
        self._git(self.work, "config", "user.name", "Test User")
        self._git(self.work, "remote", "add", "origin", str(self.origin))

        self.c1 = self._commit("a.txt", "1\n", "commit 1")
        self.c2 = self._commit("a.txt", "2\n", "commit 2")
        self.c3 = self._commit("a.txt", "3\n", "commit 3")
        self._git(self.work, "push", "origin", "main")
        self.target_rev_file.write_text(self.c3, encoding="utf-8")

        # Create a local feature branch off c1 that is not merged into main.
        self._git(self.work, "checkout", "-b", "feat/local", self.c1)
        self.feat_rev = self._commit("feat.txt", "local\n", "local experiment")
        self._git(self.work, "checkout", "main")

    def _write_rev(self, path: Path, rev: str | None, dirty: bool = False) -> None:
        path.write_text(json.dumps({"rev": rev, "dirty": dirty}), encoding="utf-8")

    def _config(
        self,
        *,
        with_hm: bool = False,
        ci_enable: bool = True,
        required_contexts: list[str] | None = None,
    ) -> dict[str, Any]:
        git_path = subprocess.run(["which", "git"], check=True, text=True, capture_output=True).stdout.strip()
        env_path = subprocess.run(["which", "env"], check=True, text=True, capture_output=True).stdout.strip()
        return {
            "repoUrl": f"file://{self.origin}",
            "branch": "main",
            "gotifyUrl": f"http://127.0.0.1:{self.ci_server.port}",
            "gotifyTokenFile": str(self.token_file),
            "flakeAttr": "note" if with_hm else "loem",
            "stateDir": str(self.state_dir),
            "systemCurrentRevisionFile": str(self.current_rev_file),
            "systemProfileRevisionFile": str(self.profile_rev_file),
            "systemProfilePath": str(self.tmp / "system-profile"),
            "ci": {
                "enable": ci_enable,
                "statusApiUrlTemplate": self.ci_server.url_template,
                "requiredContexts": required_contexts or [],
                "timeoutSeconds": 10,
            },
            "homeManager": (
                {
                    "user": "lotus",
                    "uid": 1000,
                    "homeDir": str(self.tmp / "home-lotus"),
                    "flakeAttr": "lotus@note",
                    "revisionFile": str(self.hm_rev_file),
                }
                if with_hm
                else None
            ),
            "commands": {
                "git": git_path,
                "nix": str(self.fake_nix),
                "nixEnv": str(self.fake_nix_env),
                "runuser": str(self.fake_runuser),
                "env": env_path,
                "systemdRun": None,
                "runtimePath": os.environ["PATH"],
            },
        }

    def _commands(self) -> list[dict[str, Any]]:
        if not self.log_file.exists():
            return []
        return [json.loads(line) for line in self.log_file.read_text(encoding="utf-8").splitlines() if line]

    def test_updates_system_from_previous_main_commit(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self.ci_server.notifications, [{
            "title": "loem updated",
            "message": f"NixOS applied main @ {self.c3[:10]}",
            "priority": 5,
        }])

        cmds = self._commands()
        self.assertEqual([c["cmd"] for c in cmds], ["nix", "nix-env", "switch-to-configuration"])
        self.assertIn(
            f'git+file://{self.origin}?rev={self.c3}&shallow=1#nixosConfigurations."loem".config.system.build.toplevel',
            cmds[0]["args"],
        )
        self.assertEqual(cmds[2]["args"], ["switch"])
        self.assertEqual(cmds[2]["bootloader"], "0")
        self.assertFalse((self.state_dir / runner.PENDING_SWITCH_FILENAME).exists())

    def test_updates_across_multiple_main_commits(self) -> None:
        self._write_rev(self.current_rev_file, self.c1)
        self._write_rev(self.profile_rev_file, self.c1)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual([c["cmd"] for c in self._commands()], ["nix", "nix-env", "switch-to-configuration"])

    def test_gotify_rejection_does_not_fail_update(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self.token_file.write_text("rejected")
        self.assertEqual(runner.run_auto_update(self._config()), 0)
        self.assertEqual(self._commands()[-1]["cmd"], "switch-to-configuration")
        self.assertEqual(self.ci_server.notifications, [])

    def test_noop_when_already_at_tip(self) -> None:
        self._write_rev(self.current_rev_file, self.c3)
        self._write_rev(self.profile_rev_file, self.c3)

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self.ci_server.notifications, [])
        self.assertEqual(self._commands(), [])
        self.assertEqual(self.ci_server.requests, [])

    def test_skips_dirty_system(self) -> None:
        self._write_rev(self.current_rev_file, None, dirty=True)
        self._write_rev(self.profile_rev_file, self.c2)

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])
        self.assertEqual(self.ci_server.requests, [])

    def test_skips_missing_revision_metadata(self) -> None:
        self._write_rev(self.profile_rev_file, self.c2)

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])

    def test_skips_unmerged_local_branch_on_current_system(self) -> None:
        self._write_rev(self.current_rev_file, self.feat_rev)
        self._write_rev(self.profile_rev_file, self.c2)

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])
        self.assertEqual(self.ci_server.requests, [])

    def test_skips_unmerged_local_branch_in_boot_profile(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.feat_rev)

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])

    def test_respects_manual_boot_profile_at_target_rev(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c3)

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])

    def test_retries_failed_system_switch_on_next_tick(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})

        # Run 1: nix-env updates profile to c3, then switch-to-configuration fails.
        self.fail_switch_flag.write_text("fail", encoding="utf-8")
        with self.assertRaises(subprocess.CalledProcessError):
            runner.run_auto_update(self._config(with_hm=True))

        self.assertEqual(self.ci_server.notifications, [])

        # Profile was updated to c3, current stayed at c2, HM did not activate, and pending marker remains.
        self.assertEqual(json.loads(self.profile_rev_file.read_text())["rev"], self.c3)
        self.assertEqual(json.loads(self.current_rev_file.read_text())["rev"], self.c2)
        self.assertTrue((self.state_dir / runner.PENDING_SWITCH_FILENAME).exists())
        self.assertEqual(
            [c["cmd"] for c in self._commands()],
            ["nix", "nix", "nix-env", "switch-to-configuration"],
        )

        # Run 2: switch succeeds, retrying system switch and then activating Home Manager.
        self.fail_switch_flag.unlink()
        self.log_file.unlink()
        rc = runner.run_auto_update(self._config(with_hm=True))
        self.assertEqual(rc, 0)
        self.assertEqual(
            [c["cmd"] for c in self._commands()],
            ["nix", "nix", "nix-env", "switch-to-configuration", "hm-activate"],
        )
        self.assertEqual(json.loads(self.current_rev_file.read_text())["rev"], self.c3)
        self.assertFalse((self.state_dir / runner.PENDING_SWITCH_FILENAME).exists())

    def test_retries_failed_system_switch_after_current_rev_updated(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})

        # Run 1: switch-to-configuration updates /run/current-system to c3, then fails
        # (e.g., a systemd unit failed to restart).
        self.fail_switch_after_current_flag.write_text("fail", encoding="utf-8")
        with self.assertRaises(subprocess.CalledProcessError):
            runner.run_auto_update(self._config(with_hm=True))

        self.assertEqual(json.loads(self.profile_rev_file.read_text())["rev"], self.c3)
        self.assertEqual(json.loads(self.current_rev_file.read_text())["rev"], self.c3)
        self.assertTrue((self.state_dir / runner.PENDING_SWITCH_FILENAME).exists())
        self.assertEqual(
            [c["cmd"] for c in self._commands()],
            ["nix", "nix", "nix-env", "switch-to-configuration"],
        )

        # Run 2: marker is kept while boot profile matches, so the system switch is
        # retried before Home Manager activates, then cleared on success.
        self.fail_switch_after_current_flag.unlink()
        self.log_file.unlink()
        rc = runner.run_auto_update(self._config(with_hm=True))
        self.assertEqual(rc, 0)
        self.assertEqual(
            [c["cmd"] for c in self._commands()],
            ["nix", "nix", "nix-env", "switch-to-configuration", "hm-activate"],
        )
        self.assertFalse((self.state_dir / runner.PENDING_SWITCH_FILENAME).exists())

    def test_clears_stale_pending_marker_when_profile_differs(self) -> None:
        # Simulate a stale pending marker left when nix-env never reached c3 (or a
        # manual switch moved the profile away): the marker must be cleared so a later
        # manual `nixos-rebuild boot` to c3 is never misclassified as a failed switch.
        self._write_rev(self.current_rev_file, self.c1)
        self._write_rev(self.profile_rev_file, self.c2)
        self.state_dir.mkdir(parents=True, exist_ok=True)
        runner.write_pending_system_switch(self.state_dir, self.c3)

        rc = runner.run_auto_update(self._config(), dry_run=True)
        self.assertEqual(rc, 0)
        self.assertFalse((self.state_dir / runner.PENDING_SWITCH_FILENAME).exists())

    def test_coupled_notebook_activates_prebuilt_hm_package_directly(self) -> None:
        self._write_rev(self.current_rev_file, self.c1)
        self._write_rev(self.profile_rev_file, self.c1)
        self._write_rev(self.hm_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})

        # Ensure a restrictive root-service UMask (0077) does not leak into HM activation.
        prev_umask = os.umask(0o077)
        try:
            rc = runner.run_auto_update(self._config(with_hm=True))
        finally:
            os.umask(prev_umask)
        self.assertEqual(rc, 0)
        self.assertEqual(len(self.ci_server.notifications), 1)
        self.assertIn("NixOS and Home Manager", self.ci_server.notifications[0]["message"])

        cmds = self._commands()
        self.assertEqual(
            [c["cmd"] for c in cmds],
            ["nix", "nix", "nix-env", "switch-to-configuration", "hm-activate"],
        )
        hm_cmd = cmds[-1]
        self.assertEqual(hm_cmd["user"], "lotus")
        self.assertEqual(hm_cmd["script"], os.path.realpath(self.fake_hm_out / "activate"))
        self.assertEqual(hm_cmd["args"], [])
        self.assertRegex(hm_cmd["backup_ext"], r"^bck-\d{14}$")
        self.assertEqual(hm_cmd["umask"], 0o022)

    def test_coupled_notebook_skips_both_when_hm_is_dirty(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, None, dirty=True)

        rc = runner.run_auto_update(self._config(with_hm=True))
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])

    def test_coupled_notebook_skips_both_when_system_is_on_feature_branch(self) -> None:
        self._write_rev(self.current_rev_file, self.feat_rev)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, self.c2)

        rc = runner.run_auto_update(self._config(with_hm=True))
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])

    def test_coupled_notebook_updates_only_hm_when_system_already_at_tip(self) -> None:
        self._write_rev(self.current_rev_file, self.c3)
        self._write_rev(self.profile_rev_file, self.c3)
        self._write_rev(self.hm_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})

        rc = runner.run_auto_update(self._config(with_hm=True))
        self.assertEqual(rc, 0)
        self.assertEqual(self.ci_server.notifications[0]["message"], f"Home Manager applied main @ {self.c3[:10]}")
        self.assertEqual([c["cmd"] for c in self._commands()], ["nix", "hm-activate"])

    def test_aborts_activation_if_system_becomes_dirty_during_build(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})
        # Simulate a manual `nixos-rebuild test` occurring while prebuilds run.
        self.mutate_during_build_file.write_text(
            json.dumps({"path": str(self.current_rev_file), "content": {"rev": None, "dirty": True}}),
            encoding="utf-8",
        )

        rc = runner.run_auto_update(self._config(with_hm=True))
        self.assertEqual(rc, 0)
        # Builds ran, but NEITHER system nor HM activation executed.
        self.assertEqual([c["cmd"] for c in self._commands()], ["nix", "nix"])

    def test_notifies_only_nixos_when_home_activation_fails(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, self.c2)
        with (self.fake_hm_out / "activate").open("a") as script:
            script.write("sys.exit(42)\n")

        with self.assertRaises(subprocess.CalledProcessError) as failure:
            runner.run_auto_update(self._config(with_hm=True))

        self.assertEqual(failure.exception.returncode, 42)
        self.assertEqual(len(self.ci_server.notifications), 1)
        self.assertEqual(self.ci_server.notifications[0]["message"], f"NixOS applied main @ {self.c3[:10]}")

    def test_aborts_hm_activation_if_hm_changes_during_system_switch(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})
        # Simulate a manual dirty `home-manager switch` landing while NixOS activates.
        self.mutate_during_switch_file.write_text(
            json.dumps({"path": str(self.hm_rev_file), "content": {"rev": None, "dirty": True}}),
            encoding="utf-8",
        )

        rc = runner.run_auto_update(self._config(with_hm=True))
        self.assertEqual(rc, 0)
        self.assertEqual(self.ci_server.notifications[0]["message"], f"NixOS applied main @ {self.c3[:10]}")
        self.assertEqual(
            [c["cmd"] for c in self._commands()],
            ["nix", "nix", "nix-env", "switch-to-configuration"],
        )

    def test_aborts_hm_activation_if_boot_profile_becomes_dirty_during_system_switch(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})
        self.mutate_during_switch_file.write_text(
            json.dumps({"path": str(self.profile_rev_file), "content": {"rev": None, "dirty": True}}),
            encoding="utf-8",
        )

        rc = runner.run_auto_update(self._config(with_hm=True))
        self.assertEqual(rc, 0)
        self.assertEqual(
            [c["cmd"] for c in self._commands()],
            ["nix", "nix", "nix-env", "switch-to-configuration"],
        )

    def test_defers_when_ci_pending_empty_or_failed(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)

        for payload in (
            {"state": "", "total_count": 0, "statuses": None},
            {"state": "pending", "total_count": 5, "statuses": []},
            {"state": "failure", "total_count": 5, "statuses": []},
        ):
            self.ci_server.set_status(self.c3, payload)
            rc = runner.run_auto_update(self._config())
            self.assertEqual(rc, 0)
            self.assertEqual(self._commands(), [])

    def test_required_ci_contexts_enforced(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)

        self.ci_server.set_status(
            self.c3,
            {
                "state": "success",
                "total_count": 1,
                "statuses": [{"context": "Validate / NixOS loem toplevel (push)", "status": "success"}],
            },
        )
        rc = runner.run_auto_update(
            self._config(required_contexts=["Validate / rpi3 toplevel (push)"])
        )
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])

        rc = runner.run_auto_update(
            self._config(required_contexts=["Validate / NixOS loem toplevel (push)"])
        )
        self.assertEqual(rc, 0)
        self.assertEqual([c["cmd"] for c in self._commands()], ["nix", "nix-env", "switch-to-configuration"])

    def test_prebuild_failure_prevents_partial_activation(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self._write_rev(self.hm_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})
        self.fail_hm_flag.write_text("fail", encoding="utf-8")

        with self.assertRaises(subprocess.CalledProcessError):
            runner.run_auto_update(self._config(with_hm=True))

        # System build ran, HM build failed, and NEITHER nix-env nor switch-to-configuration nor hm-activate ran.
        self.assertEqual([c["cmd"] for c in self._commands()], ["nix", "nix"])

    def test_dry_run_checks_without_building(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self.ci_server.set_status(self.c3, {"state": "success", "total_count": 5, "statuses": []})

        rc = runner.run_auto_update(self._config(), dry_run=True)
        self.assertEqual(rc, 0)
        self.assertEqual(self.ci_server.notifications, [])
        self.assertEqual(self._commands(), [])
        self.assertEqual(len(self.ci_server.requests), 1)

    def test_skips_when_main_was_force_pushed(self) -> None:
        self._write_rev(self.current_rev_file, self.c3)
        self._write_rev(self.profile_rev_file, self.c3)

        # Rewrite main so c3 is no longer an ancestor of main.
        self._git(self.work, "checkout", "-B", "main", self.c1)
        new_main = self._commit("rewritten.txt", "rewritten\n", "rewritten history")
        self._git(self.work, "push", "--force", "origin", "main")
        self.ci_server.set_status(new_main, {"state": "success", "total_count": 5, "statuses": []})

        rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])

    def test_skips_when_lock_is_held(self) -> None:
        self._write_rev(self.current_rev_file, self.c2)
        self._write_rev(self.profile_rev_file, self.c2)
        self.state_dir.mkdir(parents=True, exist_ok=True)
        with (self.state_dir / "lock").open("w", encoding="utf-8") as lock_file:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            rc = runner.run_auto_update(self._config())
        self.assertEqual(rc, 0)
        self.assertEqual(self._commands(), [])


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(NixAutoUpdateRuntimeTest)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    raise SystemExit(0 if result.wasSuccessful() else 1)
