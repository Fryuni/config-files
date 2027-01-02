#!/usr/bin/env python3
"""Unattended machine backup operations; secrets remain in runtime files."""

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import selectors
import signal
import shlex
import shutil
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request


class Failure(Exception):
    def __init__(self, message, transient=False):
        super().__init__(message)
        self.transient = transient


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, file, code, message, headers, url):
        # Do not forward the application token to a redirect destination.
        return None


def utcnow():
    return datetime.now(timezone.utc)


def parsed_time(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def timestamp_ns(value):
    # Restic records nanosecond file times; datetime keeps only microseconds.
    match = re.fullmatch(r"(.+T\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?(Z|[+-]\d\d:\d\d)", value)
    if not match:
        raise ValueError("Unrecognized restic timestamp")
    offset = "+00:00" if match[3] == "Z" else match[3]
    seconds = int(datetime.fromisoformat(match[1] + offset).timestamp())
    return seconds * 10**9 + int((match[2] or "").ljust(9, "0"))


# Archive restore points never carry the machine-backup tag that retention
# selects, so maintenance cannot forget or prune them.
ARCHIVE_TAG = "permanent-archive"


class Runner:
    def __init__(self, config):
        self.config = config
        self.state = Path(config["stateDirectory"])
        self.state.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.state.chmod(0o700)
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith("RESTIC_") and key != "SSH_AUTH_SOCK"}
        self.env["TZ"] = "UTC"
        self.base = ["restic", "--repo", config["repository"], "--password-file",
                     config["passwordFile"], "--retry-lock", "15m"]
        self.ssh = None
        if config.get("ssh"):
            ssh = config["ssh"]
            command = [
                "ssh", "-F", "/dev/null", "-i", ssh["identityFile"],
                "-o", "IdentitiesOnly=yes",
                "-o", "IdentityAgent=none", "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=yes",
                "-o", "UserKnownHostsFile=" + ssh["knownHostsFile"],
                "-o", "GlobalKnownHostsFile=/dev/null",
                "-o", "ControlMaster=no", "-o", "ControlPath=none",
                "-o", "ControlPersist=no", "-o", "PasswordAuthentication=no",
                "-o", "KbdInteractiveAuthentication=no", "-o", "ConnectTimeout=20",
                "-o", "ConnectionAttempts=1",
            ]
            target = ssh["user"] + "@" + ssh["host"]
            # Hetzner's SFTP service and remote command service use separate ports.
            self.ssh = command + ["-p", str(ssh.get("commandPort", ssh["port"])), target]
            if config["repository"].startswith("sftp:"):
                sftp = command + ["-p", str(ssh["port"]), target, "-s", "sftp"]
                self.base.extend(["-o", "sftp.command=" + shlex.join(sftp)])
        elif config["repository"].startswith("sftp:"):
            raise Failure("SFTP requires an explicit backup SSH identity and pinned host trust")

    def progress(self, message):
        self.current_phase = message
        self.log_progress(message)

    def log_progress(self, message):
        print("[%s] machine-backup: %s" % (utcnow().strftime("%Y-%m-%d %H:%M:%S UTC"), message),
              file=sys.stderr, flush=True)

    @contextmanager
    def phase(self, message):
        self.progress(message)
        started = time.monotonic()
        stopped = threading.Event()
        def heartbeat():
            while not stopped.wait(15):
                self.log_progress("%s (still running, %.0fs elapsed)" %
                                  (self.current_phase, time.monotonic() - started))
        # Keep heartbeats separate from work, including blocking capture commands.
        thread = threading.Thread(target=heartbeat, daemon=True)
        thread.start()
        try:
            yield stopped.set
        finally:
            stopped.set()
            thread.join()

    def stream_backup(self, arguments):
        environment = dict(self.env, RESTIC_PROGRESS_FPS="0.2")
        summary, errors = "", ""
        # Nothing is paused during upload, so its length is unbounded; only a
        # restic that stops advancing is killed, before it holds the local
        # operation lock against every later backup, archive and maintenance run.
        stall_limit = self.config.get("uploadStallSeconds", 900)
        counters, advanced = None, time.monotonic()
        with subprocess.Popen(self.base + list(arguments), env=environment,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              start_new_session=True) as process:
            with selectors.DefaultSelector() as selector:
                buffers = {process.stdout: b"", process.stderr: b""}
                for pipe in buffers:
                    selector.register(pipe, selectors.EVENT_READ)
                def consume(pipe, line):
                    nonlocal summary, errors, counters, advanced
                    text = line.decode(errors="replace")
                    if pipe is process.stderr:
                        errors = (errors + text + "\n")[-16384:]
                        if text.strip():
                            self.progress("restic: " + text)
                        return
                    if not text.strip():
                        return
                    event = json.loads(text)
                    if event.get("message_type") == "summary":
                        summary = text + "\n"
                    elif event.get("message_type") == "status":
                        # Restic repeats its status on a timer even while stalled.
                        current = [event.get(key) for key in ("files_done", "bytes_done", "total_files", "total_bytes")]
                        if current != counters:
                            counters, advanced = current, time.monotonic()
                        self.progress(
                            "Uploading: %.1f%%; %d/%d files; %.1f/%.1f MiB; %d errors" % (
                                event.get("percent_done", 0) * 100,
                                event.get("files_done", 0), event.get("total_files", 0),
                                event.get("bytes_done", 0) / 1048576,
                                event.get("total_bytes", 0) / 1048576,
                                event.get("error_count", 0),
                            ))
                try:
                    while selector.get_map():
                        wait = advanced + stall_limit - time.monotonic()
                        if wait <= 0:
                            # Retried like lock contention, which is equally silent while restic waits.
                            raise Failure("Upload made no progress for %d seconds" % stall_limit, transient=True)
                        for key, _ in selector.select(timeout=wait):
                            pipe = key.fileobj
                            chunk = os.read(pipe.fileno(), 65536)
                            if not chunk:
                                selector.unregister(pipe)
                                if buffers[pipe]:
                                    consume(pipe, buffers[pipe])
                                continue
                            buffers[pipe] += chunk
                            while b"\n" in buffers[pipe]:
                                line, buffers[pipe] = buffers[pipe].split(b"\n", 1)
                                consume(pipe, line)
                    process.wait()
                except BaseException:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait()
                    raise
        # Retain only the summary and bounded diagnostics, not hours of progress.
        return subprocess.CompletedProcess(process.args, process.returncode, summary, errors)

    def update(self, change):
        with (self.state / "state.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            path = self.state / "state.json"
            data = json.loads(path.read_text()) if path.exists() else {}
            result = change(data)
            temporary = self.state / "state.json.tmp"
            temporary.write_text(json.dumps(data, indent=2) + "\n")
            temporary.chmod(0o600)
            temporary.replace(path)
            return result

    def transition(self, key, level, message):
        def change(data):
            components = data.setdefault("health", {})
            previous = components.get(key, {}).get("level")
            if previous == level:
                return
            components[key] = {"level": level, "message": message,
                               "changedAt": utcnow().isoformat()}
            if previous is None and level == "ok":
                return
            data.setdefault("notifications", []).append({
                "title": "Backups: " + self.config["host"],
                "message": ("Recovered: " if level == "ok" else "") + message,
                "priority": 8 if level == "critical" else 5 if level != "ok" else 2,
            })
        self.update(change)

    def record_run(self, key, started, success):
        def change(data):
            data.setdefault("lastRun", {})[key] = {
                "finishedAt": utcnow().isoformat(), "seconds": round(time.monotonic() - started, 3),
                "success": success,
            }
            counts = data.setdefault("runs", {}).setdefault(key, {"success": 0, "failure": 0})
            counts["success" if success else "failure"] += 1
        self.update(change)

    def push_metrics(self):
        metrics = self.config.get("metrics", {})
        if not metrics.get("url"):
            return True
        try:
            # Long captures must not block heartbeats. Serialize sends so an
            # older state cannot arrive after a newer push from this machine.
            with (self.state / "metrics.lock").open("a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return False
                from metrics import render
                attempted_at = utcnow()
                try:
                    state = self.update(lambda data: dict(data))
                    request = urllib.request.Request(
                        metrics["url"], data=render(self.config, state, attempted_at.timestamp()).encode(),
                        headers={"Content-Type": "text/plain; version=0.0.4; charset=utf-8"},
                    )
                    with urllib.request.build_opener(NoRedirect()).open(
                        request, timeout=metrics.get("timeoutSeconds", 10),
                    ) as response:
                        if not 200 <= response.status < 300:
                            raise OSError("Metrics endpoint rejected the push")
                    def delivered(data):
                        delivery = data.setdefault("metricsDelivery", {})
                        delivery.update(lastAttemptAt=attempted_at.isoformat(),
                                        lastSuccessAt=utcnow().isoformat(), success=True)
                    self.update(delivered)
                    return True
                except (OSError, ValueError, KeyError, TypeError):
                    def failed(data):
                        delivery = data.setdefault("metricsDelivery", {})
                        delivery.update(lastAttemptAt=attempted_at.isoformat(), success=False,
                                        failures=delivery.get("failures", 0) + 1)
                    self.update(failed)
        except (OSError, ValueError, KeyError, TypeError):
            pass
        print("Backup metrics push unavailable; persisted state will be retried", file=sys.stderr)
        return False

    def notify(self):
        gotify = self.config.get("gotify")
        if not gotify or not gotify.get("tokenFile"):
            return
        def deliver(data):
            pending = data.setdefault("notifications", [])
            try:
                token = Path(gotify["tokenFile"]).read_text().strip()
                if not token:
                    raise OSError("Empty Gotify token")
                data["notificationDelivery"] = {"level": "ok"}
                for _ in range(min(len(pending), 3)):
                    request = urllib.request.Request(
                        gotify["url"].rstrip("/") + "/message",
                        data=json.dumps(pending[0]).encode(),
                        headers={"X-Gotify-Key": token, "Content-Type": "application/json"},
                    )
                    with urllib.request.build_opener(NoRedirect()).open(request, timeout=15) as response:
                        response.read()
                    pending.pop(0)
            except (OSError, urllib.error.URLError) as error:
                # Keep every undelivered transition, including recovery, for retry.
                data["notificationDelivery"] = {
                    "level": "unavailable", "checkedAt": utcnow().isoformat(),
                    "pending": len(pending), "reason": "missing-credentials" if isinstance(error, OSError)
                    and not isinstance(error, urllib.error.URLError) else "delivery-failed",
                }
                print("Gotify unavailable; notification queued", file=sys.stderr)
        self.update(deliver)

    def restic(self, *arguments, check=True, stream=False):
        self.credentials()
        result = (self.stream_backup(arguments) if stream else
                  subprocess.run(self.base + list(arguments), env=self.env,
                                 capture_output=True, text=True))
        if check:
            self.check_restic_result(result)
        return result

    def check_restic_result(self, result):
        if result.returncode:
            text = result.stderr.lower()
            if result.returncode == 12 or any(marker in text for marker in [
                "permission denied", "authentication failed", "unable to authenticate",
                "no supported methods remain", "unable to read password file",
                "host key verification failed", "remote host identification has changed",
            ]):
                raise Failure("Repository credentials were rejected")
            if "no space left" in text or "quota exceeded" in text:
                raise Failure("Backup target is full")
            if result.returncode == 3:
                raise Failure("Incomplete backup: some source data was unreadable")
            if any(marker in text for marker in ["repository contains errors", "repository is damaged",
                                                 "does not match hash", "does not match id"]):
                raise Failure("Repository integrity verification failed")
            if result.returncode == 11:
                raise Failure("Repository lock contention: another restic operation holds the lock",
                              transient=True)
            raise Failure("Repository operation failed (exit %d)" % result.returncode,
                          transient=True)

    def unlock_stale(self, allow_missing=False):
        # Restic retries lock contention without removing abandoned locks. Its
        # normal unlock checks staleness; never use --remove-all on this shared repo.
        with self.phase("Removing stale repository locks"):
            result = self.restic("unlock", check=False)
            if allow_missing and result.returncode == 10:
                return
            self.check_restic_result(result)

    def credentials(self):
        password = self.config["passwordFile"]
        if not Path(password).is_file() or not os.access(password, os.R_OK):
            raise Failure("Repository password file is missing or unreadable")
        if self.config["repository"].startswith("sftp:"):
            ssh = self.config["ssh"]
            if not Path(ssh["identityFile"]).is_file() or not os.access(ssh["identityFile"], os.R_OK):
                raise Failure("Dedicated backup SSH private key is missing or unreadable")
            if not Path(ssh["knownHostsFile"]).is_file():
                raise Failure("Pinned Storage Box host trust is missing")

    def initialize(self):
        result = self.restic("cat", "config", check=False)
        if result.returncode == 10:
            self.progress("Initializing backup repository")
            # A concurrent host can win initialization. Verify the final result.
            self.restic("init", "--repository-version", "2", check=False)
            self.restic("cat", "config")
        elif result.returncode:
            # Preserve the first failure instead of waiting another lock interval.
            self.check_restic_result(result)

    def backup(self, scope):
        specification = self.config["scopes"][scope]
        self.unlock_stale(allow_missing=True)
        with self.phase("%s: checking backup repository" % scope):
            self.initialize()
        captured_at = utcnow()
        end_preparation = None
        def consume(selection):
            if end_preparation:
                end_preparation()
            return self.upload(scope, specification, captured_at, selection)
        if specification.get("captures"):
            from capture import CaptureError, ServiceTransition, prepare
            try:
                with self.phase("%s: preparing local captures" % scope) as end_preparation:
                    selection = prepare(
                        specification, self.state / "staging" / scope,
                        timeout_seconds=self.config.get("timeoutSeconds", 3600),
                        progress=self.progress,
                        consume=consume,
                    )
                    result = selection.result
            except CaptureError as error:
                raise Failure("Service capture failed: " + str(error), transient=isinstance(error, ServiceTransition)) from error
        else:
            result = consume(None)
        summaries = [json.loads(line) for line in result.stdout.splitlines()
                     if line.strip()]
        snapshot = next((item.get("snapshot_id") for item in summaries
                         if item.get("message_type") == "summary"), None)
        if not snapshot:
            raise Failure("Successful upload did not return a restore point")
        with self.phase("%s: marking snapshot complete" % scope):
            self.restic("tag", "--keep-original", "--add", "complete", snapshot)
        def completed(data):
            data.setdefault("firstCompleteAt", utcnow().isoformat())
            data.setdefault("lastComplete", {})[scope] = {
                "capturedAt": captured_at.isoformat(), "uploadedAt": utcnow().isoformat(),
                "summary": {key: value for item in summaries if item.get("message_type") == "summary"
                            for key, value in item.items() if key in [
                                "total_bytes_processed", "data_added_packed", "total_files_processed",
                            ]},
            }
            data.setdefault("lastFailure", {}).pop("backup:" + scope, None)
        with self.phase("%s: recording backup status" % scope):
            self.update(completed)
            self.transition("backup:" + scope, "ok", scope + " backup succeeded")
        self.progress("%s: backup complete" % scope)
        print(json.dumps({"host": self.config["host"], "scope": scope,
                          "capturedAt": captured_at.isoformat(), "complete": True}))

    def upload(self, scope, specification, captured_at, selection):
        paths = list(map(Path, specification.get("paths", [])))
        if selection:
            paths.extend(selection.paths)
        paths = list(dict.fromkeys(paths))
        if not paths:
            raise Failure("Backup scope has no source paths")
        if any(not Path(path).is_absolute() or not (Path(path).exists() or Path(path).is_symlink())
               for path in paths):
            raise Failure("A required backup source is missing or is not an absolute path")
        arguments = ["backup", "--json", "--host", self.config["host"],
                     "--tag", "machine-backup", "--tag", scope,
                     "--group-by", "host,tags", "--time",
                     captured_at.strftime("%Y-%m-%d %H:%M:%S"),
                     "--exclude", ".direnv"]
        for exclusion in specification.get("excludes", []):
            arguments.extend(["--exclude", exclusion])
            if exclusion.startswith("/"):
                arguments.extend(["--exclude", str(self.state / "staging" / scope / "tree") + exclusion])
        if selection:
            for exclusion in selection.excludes:
                arguments.extend(["--exclude", exclusion])
        # File selection is literal and NUL-delimited: spaces, globs and even
        # newlines in source names cannot alter the backup scope.
        sources = self.state / ("sources-" + scope + ".raw")
        sources.write_bytes(b"".join(os.fsencode(path) + b"\0" for path in paths))
        sources.chmod(0o600)
        arguments.extend(["--files-from-raw", str(sources)])
        with self.phase("%s: scanning and uploading backup" % scope):
            return self.restic(*arguments, stream=True)

    def snapshots(self, complete=False):
        tags = "machine-backup,complete" if complete else "machine-backup"
        return json.loads(self.restic("snapshots", "--json", "--tag", tags).stdout) or []

    def maintain(self, dry_run=False):
        if self.config["host"] != "loem":
            raise Failure("Shared repository maintenance is owned by loem")
        if not dry_run:
            self.unlock_stale()
        # Verify repository structure and one deterministic quarter before deleting data.
        quarter = self.update(lambda data: data.get("nextCheckQuarter", 1))
        if not dry_run:
            self.restic("check", "--read-data-subset", str(quarter) + "/4")
        candidates = [point["id"] for point in self.snapshots()
                      if "complete" not in point.get("tags", [])
                      and (utcnow() - parsed_time(point["time"])).total_seconds() > 7 * 86400]
        if candidates:
            options = ["--dry-run"] if dry_run else []
            self.restic("forget", *options, *candidates)
        options = ["--dry-run"] if dry_run else []
        result = self.restic(
            "forget", "--tag", "machine-backup,complete", "--group-by", "host,tags",
            "--keep-within", "7d", "--keep-within-daily", "30d",
            "--keep-within-weekly", "84d", "--keep-within-monthly", "1y", *options,
        )
        print(result.stdout.strip())
        if not dry_run:
            self.restic("prune")
            self.update(lambda data: data.update({
                "nextCheckQuarter": quarter % 4 + 1,
                "lastIntegrityCheck": {"at": utcnow().isoformat(), "quarter": quarter},
                "lastMaintenance": utcnow().isoformat(),
            }))
            self.transition("maintain:repository", "ok", "Repository maintenance succeeded")

    def archive_snapshots(self, name, host=None):
        arguments = ["snapshots", "--json", "--tag", ARCHIVE_TAG + "," + name]
        if host:
            arguments.extend(["--host", host])
        return json.loads(self.restic(*arguments).stdout) or []

    def archive_candidates(self, archive):
        try:
            pattern = re.compile(archive["namePattern"])
        except re.error as error:
            raise Failure("Archive %s has an invalid name pattern" % archive["name"]) from error
        prefix = archive.get("contentPrefix", "").encode()
        cutoff = time.time_ns() - archive["minAgeSeconds"] * 10**9
        ready, pending = [], []
        try:
            entries = list(os.scandir(archive["directory"]))
        except FileNotFoundError as error:
            raise Failure("Archive %s source directory is missing" % archive["name"]) from error
        for entry in entries:
            if not pattern.fullmatch(entry.name):
                continue
            try:
                if not entry.is_file(follow_symlinks=False):
                    continue
                info = entry.stat(follow_symlinks=False)
                # Empty files are names reserved by writers that have not finished.
                if not info.st_size:
                    continue
                if prefix:
                    descriptor = os.open(entry.path, os.O_RDONLY | os.O_NOFOLLOW)
                    with os.fdopen(descriptor, "rb") as stream:
                        if stream.read(len(prefix)) != prefix:
                            continue
            except FileNotFoundError:
                continue
            (ready if info.st_mtime_ns <= cutoff else pending).append((entry.name, info))
        return sorted(ready, key=lambda item: item[0]), pending

    def archive(self, dry_run=False, scheduled=False):
        archives = self.config.get("archives", [])
        if not archives:
            raise Failure("No archives are registered on this machine")
        if not dry_run:
            self.unlock_stale()
        reports = [self.archive_one(archive, dry_run, scheduled) for archive in archives]
        if not dry_run:
            waiting = [report["archive"] for report in reports if report.get("awaitingFirstArchive")]
            if waiting:
                self.transition("archive:repository", "warning",
                                "Archive %s awaits its first manual run of machine-backup archive" %
                                ", ".join(waiting))
            else:
                self.update(lambda data: data.setdefault("lastFailure", {}).pop("archive:repository", None))
                self.transition("archive:repository", "ok", "Permanent archive succeeded")
        for report in reports:
            print(json.dumps(report))

    def archive_one(self, archive, dry_run, scheduled):
        name = archive["name"]
        directory = Path(archive["directory"])
        staging = self.state / "archives" / name
        ready, pending = self.archive_candidates(archive)
        report = {"archive": name, "files": len(ready), "bytes": sum(info.st_size for _, info in ready),
                  "pendingFiles": len(pending)}
        if dry_run:
            report["dryRun"] = True
            if ready:
                oldest = min(ready, key=lambda item: item[1].st_mtime_ns)
                newest = max(ready, key=lambda item: item[1].st_mtime_ns)
                report.update(oldest=oldest[0], newest=newest[0])
            return report
        def record_pending(record, files):
            record["pending"] = {"files": len(files), "bytes": sum(info.st_size for _, info in files)}
        if scheduled and not self.archive_snapshots(name, self.config["host"]):
            # Deletion starts only after an operator has reviewed and run the first archive.
            def awaiting(data):
                record_pending(data.setdefault("archives", {}).setdefault(name, {"files": 0, "bytes": 0}),
                               ready + pending)
            self.update(awaiting)
            report["awaitingFirstArchive"] = True
            return report
        staging.mkdir(parents=True, exist_ok=True, mode=0o700)
        staged = {}
        try:
            for entry in os.scandir(staging):
                if not entry.is_file(follow_symlinks=False):
                    raise Failure("Archive %s staging contains an unexpected entry" % name)
                info = entry.stat(follow_symlinks=False)
                # An interrupted run leaves its links behind. A lone link is the only
                # remaining copy of that file, so it is archived rather than discarded.
                if info.st_nlink > 1:
                    os.unlink(entry.path)
                else:
                    staged[entry.name] = (None, info)
            # Eligible files this run leaves on the machine still count as backlog.
            retained = []
            for file_name, selected in ready:
                if file_name in staged:
                    retained.append((file_name, selected))
                    continue
                link = staging / file_name
                try:
                    os.link(directory / file_name, link, follow_symlinks=False)
                except FileNotFoundError:
                    continue
                except OSError as error:
                    if error.errno == 18:
                        raise Failure("Archive %s source must share a filesystem with %s" %
                                      (name, self.state)) from error
                    raise
                info = link.stat(follow_symlinks=False)
                if (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns) != (
                        selected.st_dev, selected.st_ino, selected.st_size, selected.st_mtime_ns):
                    link.unlink()
                    continue
                staged[file_name] = (directory / file_name, info)
            if not staged:
                def unchanged(data):
                    record = data.setdefault("archives", {}).setdefault(name, {"files": 0, "bytes": 0})
                    record_pending(record, pending)
                    record["succeededAt"] = utcnow().isoformat()
                self.update(unchanged)
                report.update(files=0, bytes=0)
                return report
            with self.phase("archive %s: uploading %d files" % (name, len(staged))):
                result = self.restic("backup", "--json", "--host", self.config["host"],
                                     "--tag", ARCHIVE_TAG, "--tag", name, "--group-by", "host,tags",
                                     str(staging), stream=True)
            snapshot = next((json.loads(line).get("snapshot_id") for line in result.stdout.splitlines()
                             if line.strip() and json.loads(line).get("message_type") == "summary"), None)
            if not snapshot:
                raise Failure("Successful archive upload did not return a restore point")
            with self.phase("archive %s: verifying restore point" % name):
                listing = self.restic("ls", "--json", snapshot).stdout
            nodes = {}
            for line in listing.splitlines():
                node = json.loads(line) if line.strip() else {}
                if node.get("type") == "file" and Path(node.get("path", "")).parent == staging:
                    nodes[node["name"]] = (node["size"], timestamp_ns(node["mtime"]))
            archived_files, archived_bytes, unverified = 0, 0, []
            for file_name, (original, info) in sorted(staged.items()):
                if nodes.get(file_name) != (info.st_size, info.st_mtime_ns):
                    unverified.append((file_name, info))
                    continue
                if original is not None:
                    try:
                        current = original.lstat()
                    except FileNotFoundError:
                        current = None
                    if current and (current.st_dev, current.st_ino) == (info.st_dev, info.st_ino):
                        if (current.st_size, current.st_mtime_ns) != (info.st_size, info.st_mtime_ns):
                            unverified.append((file_name, current))
                            continue
                        original.unlink()
                (staging / file_name).unlink()
                archived_files += 1
                archived_bytes += info.st_size
            def archived(data):
                record = data.setdefault("archives", {}).setdefault(name, {"files": 0, "bytes": 0})
                record["files"] += archived_files
                record["bytes"] += archived_bytes
                record["lastArchive"] = {"at": utcnow().isoformat(), "files": archived_files,
                                         "bytes": archived_bytes, "snapshot": snapshot}
                record_pending(record, pending + retained + unverified)
                if not unverified:
                    record["succeededAt"] = utcnow().isoformat()
            self.update(archived)
            report.update(files=archived_files, bytes=archived_bytes, snapshot=snapshot,
                          pendingFiles=len(pending) + len(retained) + len(unverified))
            if unverified:
                raise Failure("%d archived files did not match the restore point and remain local" %
                              len(unverified))
            return report
        finally:
            # Discarding extra links leaves every unarchived original in place.
            for entry in os.scandir(staging):
                if entry.is_file(follow_symlinks=False) and entry.stat(follow_symlinks=False).st_nlink > 1:
                    os.unlink(entry.path)

    def archive_export(self, name, target, host=None):
        destination = self.isolated_target(target)
        self.unlock_stale()
        points = sorted(self.archive_snapshots(name, host), key=lambda point: parsed_time(point["time"]))
        if not points:
            raise Failure("No archive restore points exist for that archive")
        destination.mkdir(parents=True, exist_ok=True, mode=0o700)
        destination.chmod(0o700)
        file_count = 0
        for point in points:
            if len(point.get("paths", [])) != 1:
                raise Failure("Archive restore point has an unexpected layout")
            # One directory per restore point: a name reused by a later batch
            # cannot overwrite an earlier exchange.
            batch = destination / "-".join([point["hostname"],
                                            parsed_time(point["time"]).strftime("%Y%m%dT%H%M%SZ"),
                                            point["short_id"]])
            with self.phase("Exporting archive restore point %s" % point["short_id"]):
                self.restic("restore", point["id"] + ":" + point["paths"][0], "--target", str(batch), "--verify")
            file_count += sum(1 for path in batch.rglob("*") if path.is_file() and not path.is_symlink())
        print(json.dumps({"archive": name, "restorePoints": len(points), "files": file_count,
                          "target": str(destination)}))

    def rehearsal_reminder(self):
        quarter = str(utcnow().year) + "-Q" + str((utcnow().month - 1) // 3 + 1)
        def change(data):
            if data.get("rehearsalReminder") == quarter:
                return
            data["rehearsalReminder"] = quarter
            data.setdefault("notifications", []).append({
                "title": "Backup recovery rehearsal",
                "message": "Run this quarter's isolated home and service restore rehearsal; "
                           "record recovery time and coverage gaps in the backup runbook.",
                "priority": 3,
            })
        self.update(change)

    def capacity_unavailable(self):
        previous = self.update(lambda data: data.get("capacity", {}).get("checkedAt"))
        if not previous or (utcnow() - parsed_time(previous)).total_seconds() > 12 * 3600:
            self.transition("capacity", "warning", "Storage Box capacity cannot be measured")

    def check_capacity(self):
        try:
            result = subprocess.run(self.ssh + ["df", "-kP", "."], env=self.env,
                                    capture_output=True, text=True, timeout=45)
        except subprocess.TimeoutExpired as error:
            raise Failure("Storage Box capacity request timed out", transient=True) from error
        if result.returncode:
            if "permission denied" in result.stderr.lower():
                self.transition("capacity", "critical", "Storage Box capacity credentials were rejected")
            else:
                self.capacity_unavailable()
            return
        rows = [line.split() for line in result.stdout.splitlines()
                if len(line.split()) >= 6 and line.split()[3].isdigit()
                and line.split()[4].endswith("%")]
        if not rows:
            raise Failure("Storage Box df did not report filesystem quota usage", transient=True)
        free_bytes = int(rows[-1][3]) * 1024
        quota_bytes = self.config.get("capacity", {}).get(
            "quotaBytes", self.config.get("quotaBytes", 1099511627776))
        if quota_bytes <= 0:
            raise Failure("Storage Box purchased quota must be positive")
        # ZFS's reported filesystem total can shrink while provider snapshots
        # retain data. Measure unavailable quota against the purchased capacity.
        used = round(100 * max(0, quota_bytes - free_bytes) / quota_bytes, 2)
        self.update(lambda data: data.update({"capacity": {
            "percent": used, "freeBytes": free_bytes, "quotaBytes": quota_bytes,
            "checkedAt": utcnow().isoformat(), "measurement": "free-quota-estimate",
        }}))
        self.transition("capacity", "critical" if used >= 85 else "warning" if used >= 70 else "ok",
                        "Storage Box occupied quota is approximately %.2f%%; "
                        "confirm provider-snapshot usage in the dashboard" % used)

    def monitor(self):
        failure = None
        try:
            self.unlock_stale()
            snapshots = self.snapshots(complete=True)
            latest = {}
            for snapshot in snapshots:
                for scope in ["home", "services"]:
                    if scope not in snapshot.get("tags", []):
                        continue
                    key = snapshot["hostname"] + ":" + scope
                    if key not in latest or parsed_time(snapshot["time"]) > parsed_time(latest[key]):
                        latest[key] = snapshot["time"]
            def contacted(data):
                data.update({"observedComplete": latest,
                             "lastRepositoryContact": utcnow().isoformat()})
                data.setdefault("lastFailure", {}).pop("repository", None)
            self.update(contacted)
            self.transition("repository", "ok", "Repository access succeeded")
        except Failure as error:
            failure = error
            latest = self.update(lambda data: dict(data.get("observedComplete", {})))
            local = self.update(lambda data: dict(data.get("lastComplete", {})))
            for scope, complete in local.items():
                latest.setdefault(self.config["host"] + ":" + scope, complete["capturedAt"])
            if not error.transient:
                self.transition("repository", "critical", str(error))
        for host in {self.config["host"], self.config.get("peerHost") or self.config["host"]}:
            for scope, hours in [("services", 2), ("home", 12)]:
                recorded = latest.get(host + ":" + scope)
                age = (utcnow() - parsed_time(recorded)).total_seconds() if recorded else None
                overdue = age is None or age > hours * 3600
                self.transition(
                    "freshness:" + host + ":" + scope,
                    "warning" if overdue else "ok",
                    host + " " + scope + (" backup is overdue (no complete restore point)" if age is None
                    else " complete backup data age is %.1f hours (limit %d hours)" % (age / 3600, hours)),
                )
        if self.ssh:
            try:
                self.check_capacity()
            except Failure as error:
                if error.transient:
                    self.capacity_unavailable()
                else:
                    self.transition("capacity", "critical", str(error))
                failure = failure or error
        if self.config.get("inventory", {}).get("enabled"):
            self.inventory()
        def growth_review(data):
            first = data.get("firstCompleteAt")
            if not first or data.get("growthReviewReminder") or (utcnow() - parsed_time(first)).days < 30:
                return
            data["growthReviewReminder"] = utcnow().isoformat()
            data.setdefault("notifications", []).append({
                "title": "Review backup storage growth",
                "message": "The first month of backups is complete. Review deduplication, "
                           "compression, provider-snapshot usage and retained history before changing retention.",
                "priority": 3,
            })
        self.update(growth_review)
        self.notify()
        if failure:
            raise failure

    def inventory(self):
        specification = self.config["inventory"]
        covered = list(map(Path, specification.get("coveredPaths", [])))
        ignored = list(map(lambda entry: Path(entry["path"]),
                           specification.get("classifiedRegenerable", [])))
        observed, issues = [], []
        try:
            result = subprocess.run(
                ["systemctl", "list-units", "--type=service", "--all", "--no-legend", "--plain"],
                capture_output=True, text=True, timeout=30,
            )
            if result.returncode:
                issues.append("Cannot inspect system service state directories")
            else:
                units = [line.split()[0] for line in result.stdout.splitlines() if line.split()]
                for unit in units:
                    detail = subprocess.run(
                        ["systemctl", "show", "--value", "--property=StateDirectory", unit],
                        capture_output=True, text=True, timeout=10,
                    )
                    if detail.returncode:
                        issues.append("Cannot inspect " + unit)
                        continue
                    for value in detail.stdout.split():
                        # systemd StateDirectory values are relative to /var/lib.
                        value = value.split(":", 1)[0]
                        path = Path(value) if value.startswith("/") else Path("/var/lib") / value
                        if path.exists():
                            observed.append({"path": str(path), "service": unit})
            if shutil.which("docker"):
                containers = subprocess.run(["docker", "ps", "--all", "--quiet"],
                                            capture_output=True, text=True, timeout=30)
                if containers.returncode:
                    issues.append("Cannot inspect Docker persistent mounts")
                else:
                    for container in containers.stdout.split():
                        mounts = subprocess.run(
                            ["docker", "inspect", "--format", "{{json .Mounts}}", container],
                            capture_output=True, text=True, timeout=10,
                        )
                        if mounts.returncode:
                            issues.append("Cannot inspect container " + container)
                            continue
                        for mount in json.loads(mounts.stdout) or []:
                            if mount.get("Type") in ["bind", "volume"] and mount.get("Source"):
                                observed.append({"path": mount["Source"], "container": container,
                                                 "target": mount["Destination"]})
        except (OSError, ValueError, subprocess.TimeoutExpired):
            issues.append("Runtime state inventory is incomplete")
        def contained(path, roots):
            resolved = Path(path).resolve()
            return any(resolved == root.resolve() or root.resolve() in resolved.parents for root in roots)
        scaffolds = {Path(entry["path"]).resolve() for entry in specification.get("scaffolds", [])}
        checked = []
        for entry in observed:
            path = Path(entry["path"]).resolve()
            if path in scaffolds and path.is_dir():
                try:
                    checked.extend(dict(entry, path=str(child)) for child in path.iterdir())
                except OSError:
                    issues.append("Cannot inspect state directory scaffold " + entry["path"])
                    checked.append(entry)
            else:
                checked.append(entry)
        uncovered = [entry for entry in checked
                     if not contained(entry["path"], covered) and not contained(entry["path"], ignored)]
        self.update(lambda data: data.update({"inventory": {
            "checkedAt": utcnow().isoformat(), "observedPaths": observed,
            "uncoveredPaths": uncovered, "issues": issues,
            "classifiedRegenerable": specification.get("classifiedRegenerable", []),
        }}))
        self.transition("inventory", "warning" if uncovered or issues else "ok",
                        "Persistent service state coverage has %d unclassified paths and %d inspection issues" %
                        (len(uncovered), len(issues)))

    def isolated_target(self, target):
        destination = Path(target).absolute()
        if destination.is_symlink() or (destination.exists() and
                                        (not destination.is_dir() or any(destination.iterdir()))):
            raise Failure("Restore requires a new or empty isolated directory")
        destination = destination.resolve()
        sources = [self.state]
        sources.extend(map(Path, self.config.get("inventory", {}).get("coveredPaths", [])))
        sources.extend(Path(archive["directory"]) for archive in self.config.get("archives", []))
        for specification in self.config["scopes"].values():
            sources.extend(map(Path, specification.get("paths", [])))
            for entry in specification.get("captures", []):
                sources.extend(map(Path, entry.get("paths", [])))
                for name in ["storagePath", "flakePath"]:
                    if entry.get(name):
                        sources.append(Path(entry[name]))
                for coordinated in entry.get("coordinated", []):
                    sources.extend(map(Path, coordinated.get("paths", [])))
        for source in sources:
            resolved = source.resolve()
            if destination == resolved or destination in resolved.parents or resolved in destination.parents:
                raise Failure("Restore target overlaps backup source or staging state")
        return destination

    def restore_test(self, host, scope, target, includes):
        started = time.monotonic()
        destination = self.isolated_target(target)
        self.unlock_stale()
        points = [point for point in self.snapshots(complete=True)
                  if point["hostname"] == host and scope in point.get("tags", [])]
        if not points:
            raise Failure("No complete restore point exists for that machine and scope")
        snapshot = max(points, key=lambda point: parsed_time(point["time"]))
        destination.mkdir(parents=True, exist_ok=True, mode=0o700)
        destination.chmod(0o700)
        arguments = ["restore", snapshot["id"], "--target", str(destination), "--verify"]
        for pattern in includes:
            arguments.extend(["--include", pattern])
        self.restic(*arguments)
        sqlite_count, archive_count, file_count, manifest_count = 0, 0, 0, 0
        for directory, directories, files in os.walk(destination, followlinks=False):
            directories[:] = [name for name in directories
                              if not (Path(directory) / name).is_symlink()]
            for name in files:
                path = Path(directory) / name
                if path.is_symlink() or not path.is_file():
                    continue
                file_count += 1
                with path.open("rb") as stream:
                    header = stream.read(16)
                if header == b"SQLite format 3\0":
                    try:
                        with sqlite3.connect(path.as_uri() + "?mode=ro", uri=True) as database:
                            if database.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                                raise Failure("Restored SQLite database failed integrity verification")
                    except sqlite3.Error as error:
                        raise Failure("Restored SQLite database is unreadable") from error
                    sqlite_count += 1
                if header.startswith(b"PGDMP"):
                    result = subprocess.run(["pg_restore", "--list", str(path)],
                                            capture_output=True, text=True)
                    if result.returncode:
                        raise Failure("Restored PostgreSQL archive cannot be read by installed pg_restore")
                    archive_count += 1
                if name == "capture-manifest.json":
                    manifest = json.loads(path.read_text())
                    for entry in manifest["captures"]:
                        for metadata in entry.get("paths", []):
                            logical = Path(metadata["path"])
                            if not logical.is_absolute() or ".." in logical.parts:
                                raise Failure("Capture manifest contains an invalid source path")
                            if manifest.get("version", 1) >= 2:
                                snapshot_path = Path(metadata["snapshotPath"])
                                if not snapshot_path.is_absolute() or ".." in snapshot_path.parts:
                                    raise Failure("Capture manifest contains an invalid snapshot path")
                                restored = destination / snapshot_path.relative_to("/")
                            else:
                                restored = path.parent / "tree" / logical.relative_to("/")
                            if not restored.exists():
                                if includes:
                                    continue
                                raise Failure("Capture manifest source is missing from restore")
                            attributes = restored.stat()
                            if stat.S_IMODE(attributes.st_mode) != metadata["mode"]:
                                raise Failure("Restored capture permissions differ from recovery manifest")
                            if os.geteuid() == 0 and (attributes.st_uid, attributes.st_gid) != (metadata["uid"], metadata["gid"]):
                                raise Failure("Restored capture ownership differs from recovery manifest")
                        for database in entry.get("databases", []):
                            if "dump" in database and not (path.parent / database["dump"]).is_file() and not includes:
                                raise Failure("A database listed in the recovery manifest is missing")
                        if entry.get("captureMethod") == "restic-native-snapshot" and not includes:
                            from capture import CaptureError, restore_victoria
                            try:
                                restore_victoria(entry, destination, path.parent / "native-snapshots" / entry["name"])
                            except (CaptureError, OSError, ValueError) as error:
                                raise Failure("Restored VictoriaMetrics snapshot cannot be reconstructed") from error
                    manifest_count += 1
        if not file_count:
            raise Failure("Restore rehearsal did not restore any regular files")
        report = {"host": host, "scope": scope, "snapshotId": snapshot["id"],
                  "capturedAt": snapshot["time"], "partialSelection": bool(includes),
                  "verifiedAt": utcnow().isoformat(),
                  "target": str(destination), "seconds": round(time.monotonic() - started, 3),
                  "verifiedFiles": file_count, "verifiedSqliteDatabases": sqlite_count,
                  "readablePostgresArchives": archive_count, "captureManifests": manifest_count,
                  "applicationStartupVerified": False}
        def completed(data):
            data["lastRestoreRehearsal"] = report
            data.setdefault("restoreRehearsals", {})[host + ":" + scope] = report
            data.setdefault("lastFailure", {}).pop("restore-test:" + scope, None)
        self.update(completed)
        self.transition("restore-test:" + scope, "ok", scope + " restore rehearsal succeeded")
        print(json.dumps(report))

    def admin_restic(self, arguments):
        if arguments and arguments[0] == "--":
            arguments = arguments[1:]
        if not arguments:
            raise Failure("Supply a restic command after --")
        protected = ["--repo", "--repository-file", "--password-file", "--password-command",
                     "--option", "--insecure-no-password", "--insecure-tls", "--no-lock"]
        if any(argument.split("=", 1)[0] in protected
               or argument.startswith(("-r", "-p", "-o")) for argument in arguments):
            raise Failure("Repository, credentials, locking and SSH options are fixed by backup configuration")
        self.credentials()
        return subprocess.run(self.base + arguments, env=self.env).returncode


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    commands = parser.add_subparsers(dest="command", required=True)
    backup = commands.add_parser("backup")
    backup.add_argument("--scope", required=True, choices=["home", "services"])
    commands.add_parser("status")
    commands.add_parser("metrics", help="Push persisted state without contacting the backup repository")
    maintain = commands.add_parser("maintain")
    maintain.add_argument("--dry-run", action="store_true")
    commands.add_parser("rehearsal-reminder")
    commands.add_parser("monitor")
    commands.add_parser("inventory")
    restore = commands.add_parser("restore-test")
    restore.add_argument("--host", required=True)
    restore.add_argument("--scope", required=True, choices=["home", "services"])
    restore.add_argument("--target", required=True)
    restore.add_argument("--include", action="append", default=[])
    archive = commands.add_parser("archive", help="Move settled files into permanent archive restore points")
    archive.add_argument("--dry-run", action="store_true", help="Report what would be archived; change nothing")
    archive.add_argument("--scheduled", action="store_true",
                         help="Archive only after an operator-run first archive exists")
    export = commands.add_parser("archive-export", help="Restore every archive restore point into a new directory")
    export.add_argument("--name", required=True)
    export.add_argument("--target", required=True)
    export.add_argument("--host")
    restic = commands.add_parser("restic")
    restic.add_argument("arguments", nargs=argparse.REMAINDER)
    arguments = parser.parse_args()
    run_key = None
    try:
        runner = Runner(json.loads(Path(arguments.config).read_text()))
        if arguments.command == "metrics":
            return 0 if runner.push_metrics() else 75
        returncode = 0
        # Exports only read the repository; a long download must not block local captures.
        lock_name = ("monitor.lock" if arguments.command in ["monitor", "status", "inventory", "rehearsal-reminder"]
                     else "export.lock" if arguments.command == "archive-export" else "operation.lock")
        with (runner.state / lock_name).open("a") as lock:
            # Scheduled jobs queue behind each other instead of failing, which
            # would leave the unit failed until its retry. Holding the operation
            # lock also keeps archive deletions out of a running upload's scan.
            waits = arguments.command in ["backup", "maintain", "archive"]
            deadline = time.monotonic() + (runner.config.get("localLockWaitSeconds", 900) if waits else 0)
            reported = False
            while True:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError as error:
                    if time.monotonic() >= deadline:
                        raise Failure("Another local backup operation is running", transient=True) from error
                    if not reported:
                        runner.log_progress("Waiting for another local backup operation to finish")
                        reported = True
                    time.sleep(1)
            if arguments.command in ["backup", "monitor", "restore-test", "maintain", "archive"] and not getattr(arguments, "dry_run", False):
                run_key = arguments.command + ":" + getattr(arguments, "scope", "repository")
                started = time.monotonic()
            if arguments.command == "backup":
                runner.backup(arguments.scope)
            elif arguments.command == "status":
                print(json.dumps(runner.update(lambda data: dict(data))))
            elif arguments.command == "maintain":
                runner.maintain(arguments.dry_run)
            elif arguments.command == "rehearsal-reminder":
                runner.rehearsal_reminder()
            elif arguments.command == "monitor":
                runner.monitor()
            elif arguments.command == "inventory":
                runner.inventory()
                print(json.dumps(runner.update(lambda data: data["inventory"])))
            elif arguments.command == "restore-test":
                runner.restore_test(arguments.host, arguments.scope, arguments.target, arguments.include)
            elif arguments.command == "archive":
                runner.archive(arguments.dry_run, arguments.scheduled)
            elif arguments.command == "archive-export":
                runner.archive_export(arguments.name, arguments.target, arguments.host)
            elif arguments.command == "restic":
                returncode = runner.admin_restic(arguments.arguments)
            if run_key:
                runner.record_run(run_key, started, True)
                run_key = None
        if arguments.command == "backup" and runner.config.get("gotify"):
            with runner.phase("Delivering backup notifications"):
                runner.notify()
        else:
            runner.notify()
    except (Failure, OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired) as error:
        if not isinstance(error, Failure):
            if isinstance(error, subprocess.TimeoutExpired):
                error = Failure("External backup command timed out", transient=True)
            elif isinstance(error, OSError):
                error = Failure("Backup operation cannot access runtime credentials or local state (errno %s)" % error.errno)
            else:
                error = Failure("Invalid backup configuration or repository metadata")
        if "runner" in locals():
            key = ("repository" if arguments.command == "monitor" else
                   arguments.command + ":" + getattr(arguments, "scope", "repository"))
            try:
                if run_key:
                    runner.record_run(run_key, started, False)
                runner.update(lambda data: data.setdefault("lastFailure", {}).update({
                    key: {"at": utcnow().isoformat(), "message": str(error),
                          "transient": error.transient},
                }))
                if not error.transient:
                    runner.transition(key, "critical", str(error))
                runner.notify()
            except OSError:
                print("Cannot persist backup health in local state", file=sys.stderr)
        print(str(error), file=sys.stderr)
        return 75 if error.transient else 1
    finally:
        if "runner" in locals() and arguments.command in ["backup", "monitor", "maintain", "inventory", "restore-test",
                                                          "rehearsal-reminder", "archive"]:
            # Telemetry availability never changes the backup's exit status.
            runner.push_metrics()
    return returncode


if __name__ == "__main__":
    sys.exit(main())
