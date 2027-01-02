"""Select service files and prepare native database artifacts for restic.

``prepare`` pauses each capture's services and open writers only while that
capture's own state is staged, then runs its consumer over the staged and live
selections with everything running again; ``restore_victoria`` reconstructs
native snapshots in an isolated restore. System commands use PATH supplied by the NixOS backup unit. Staging
must be root-owned and private.
"""
from __future__ import annotations

from contextlib import closing, contextmanager, ExitStack
import json
import fnmatch
import fcntl
import os
from pathlib import Path
import stat
import signal
import shutil
import sqlite3
import subprocess
import select
import sys
import tempfile
import uuid
import time
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen
from urllib.error import URLError


class CaptureError(RuntimeError):
    """A capture is incomplete; its data must not become a complete restore point."""


class ServiceTransition(CaptureError):
    """Retry after the managed service has finished starting or stopping."""


class Selection:
    def __init__(self, staging):
        self.staging = staging
        self.paths = []
        self.excludes = [".direnv"]
        # Removes staged trees once the consumer has read them.
        self.stack = ExitStack()
        self.result = None

    def select(self, source, excludes=(), link=False, copy_until=None, skip=()):
        """Select a source: read live, hard-linked, or copied before ``copy_until``."""
        resolved = source.resolve()
        if self.staging.resolve().is_relative_to(resolved):
            raise CaptureError(f"Source must not contain the staging directory: {source}")
        # Restic preserves symlinks instead of following them. Select the real
        # root of private StateDirectories, while retaining its logical name in
        # the recovery manifest. Internal symlinks remain ordinary symlinks.
        root = resolved if source.is_symlink() else source
        if link or copy_until is not None:
            root = _destination(source, self.staging)
            self.stack.callback(_remove, root)
            # The staged tree replaces the live one, even where a parent directory is selected.
            self.excludes += [escape_pattern(str(source)), escape_pattern(str(resolved))]
            if not link:
                _copy(resolved, root, [path.relative_to(source) for path in skip], copy_until)
            elif resolved.is_dir():
                _link_tree(resolved, root)
            else:
                os.link(resolved, root)
        self.paths.append(root)
        for pattern in excludes:
            negate = pattern.startswith("!")
            pattern = pattern[1:] if negate else pattern
            # Anchor source-relative patterns to this root. Unanchored names
            # match at any depth within this source, never a different service.
            suffix = pattern.lstrip("/") if pattern.startswith("/") else "**/" + pattern
            self.excludes.append(("!" if negate else "") + escape_pattern(str(root)) + "/" + suffix)
        metadata = source.stat()
        return {"path": str(source), "resolvedSource": str(resolved), "snapshotPath": str(root),
                "uid": metadata.st_uid, "gid": metadata.st_gid, "mode": stat.S_IMODE(metadata.st_mode)}


def _link_tree(source, destination, git=False):
    """Hard-link a live tree; return whether entries vanished while linking.

    Files later replaced by rename keep their linked inode, so writers that
    never rewrite files in place stay at their linked state during upload.
    """
    try:
        metadata = os.lstat(source)
        names = os.listdir(source)
    except FileNotFoundError:
        return True
    git = git or {"HEAD", "refs", "objects"} <= set(names)
    if git and "refs" in names:
        # pack-refs writes packed-refs before pruning loose refs, possibly
        # after this listing: always read packed-refs after walking refs.
        names = [name for name in names if name != "packed-refs"] + ["packed-refs"]
    # Git writes objects before the refs naming them; link every ref first.
    names.sort(key=lambda name: {"refs": 0, "packed-refs": 1, "objects": 3}.get(name, 2))
    destination.mkdir(exist_ok=True)
    vanished = False
    for name in names:
        path, target = source / name, destination / name
        try:
            if not stat.S_ISDIR(os.lstat(path).st_mode):
                # A live transaction's lock would block that ref after restore.
                if not (git and name.endswith(".lock")):
                    os.link(path, target, follow_symlinks=False)
            elif name != "objects":
                vanished |= _link_tree(path, target, git)
            else:
                # A concurrent repack writes new packs before deleting old
                # ones; rescan until one pass links every object it listed.
                for _ in range(5):
                    if not _link_tree(path, target, git):
                        break
                else:
                    raise CaptureError(f"Git objects kept moving while linking {path}")
        except FileExistsError:
            pass
        except FileNotFoundError:
            vanished = True
    os.chown(destination, metadata.st_uid, metadata.st_gid)
    try:
        shutil.copystat(source, destination, follow_symlinks=False)
    except FileNotFoundError:
        return True
    return vanished


def _copy(source, destination, skip, deadline):
    """Copy paused state into staging, so its writer resumes before upload."""
    # shortcut: copies restic-excluded files too; translate the capture's excludes if one grows large.
    args = ["rsync", "-aHAX", "--numeric-ids"]
    for path in skip:
        pattern = "/" + str(path)
        # rsync reads a backslash as an escape only in patterns containing wildcards.
        args.append("--exclude=" + (escape_pattern(pattern) if set(pattern) & set("*?[") else pattern))
    _run([*args, str(source) + ("/" if source.is_dir() else ""), str(destination)], timeout=_remaining(deadline))


def escape_pattern(path):
    """Quote a literal path prefix for restic's Go filepath.Match syntax."""
    return "".join("\\" + character if character in "\\*?[" else character for character in path)


def _run(args, *, timeout=None, stdout=None, accepted_codes=(0,)):
    try:
        result = subprocess.run(args, check=False, timeout=timeout, stdout=stdout if stdout is not None else subprocess.PIPE, stderr=subprocess.PIPE)
        if result.returncode not in accepted_codes:
            raise subprocess.CalledProcessError(result.returncode, args, result.stdout, result.stderr)
        return result.stdout
    except (OSError, subprocess.SubprocessError) as error:
        detail = getattr(error, "stderr", b"") or b""
        message = detail.decode(errors="replace")[-2000:] or str(error)
        raise CaptureError(f"{args[0]} failed: {message}") from error


def _run_service_command(unit, action, *, timeout):
    args = _unit_command(unit, action)
    try:
        # runuser -u USER -- PROGRAM keeps its child in the same session; only
        # shell -c mode creates another one. Isolate this command family so a
        # timeout cannot leave a systemctl child submitting STOP after recovery.
        # setsid changes the process group, not the guardian's systemd cgroup:
        # PID 1 still kills the whole family if the guardian itself dies.
        with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              start_new_session=True) as process:
            try:
                output, error_output = process.communicate(timeout=timeout)
            except BaseException:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait()
                raise
            if process.returncode:
                raise subprocess.CalledProcessError(process.returncode, args, output, error_output)
            return output
    except (OSError, subprocess.SubprocessError) as error:
        detail = getattr(error, "stderr", b"") or b""
        message = detail.decode(errors="replace")[-2000:] or str(error)
        raise CaptureError(f"{args[0]} failed: {message}") from error


def _paths(entry):
    sources = []
    for raw in entry.get("paths", []):
        source = Path(raw)
        if not source.is_absolute():
            raise CaptureError(f"Source path must be absolute: {source}")
        if not source.exists():
            if entry.get("optional", False):
                continue
            raise CaptureError(f"Required source is missing: {source}")
        sources.append(source)
    return sources



def _remove(path):
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    else:
        path.unlink(missing_ok=True)


def _trim_staging(scope_config, staging):
    names = set()
    for entry in scope_config.get("captures", []):
        name = entry["name"]
        if not name or any(character not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_" for character in name) or name in names:
            raise CaptureError(f"Capture name must be unique and contain letters, digits, '-' or '_': {name}")
        names.add(name)
        _paths(entry)
        for coordinated in entry.get("coordinated", []):
            _paths(coordinated)
    tree = staging / "tree"
    if tree.exists():
        if tree.is_symlink():
            raise CaptureError("Staging tree must not be a symlink")
        # Remove interrupted copies and link trees before preparing any new
        # artifacts. Only native SQLite backup files, and the copies and
        # hard-link trees removed after upload, may repopulate this tree.
        _remove(tree)
    for group, allowed in (("databases", {entry["name"] for entry in scope_config.get("captures", []) if entry["kind"] == "postgres"}), ("recovery", {entry["name"] for entry in scope_config.get("captures", []) if entry["kind"] == "nix"})):
        directory = staging / group
        if directory.exists():
            for child in directory.iterdir():
                if child.name not in allowed:
                    _remove(child)


def _destination(source, staging):
    tree = staging / "tree"
    tree.mkdir(parents=True, exist_ok=True)
    if tree.is_symlink():
        raise CaptureError("Staging tree must not be a symlink")
    destination = tree / source.relative_to("/")
    # Previously captured directory symlinks must never redirect subsequent
    # writes out of the private staging tree.
    parent = tree
    for component in source.relative_to("/").parts[:-1]:
        parent = parent / component
        if parent.is_symlink() or (parent.exists() and not parent.is_dir()):
            _remove(parent)
        parent.mkdir(exist_ok=True)
    if destination.is_symlink():
        destination.unlink()
    return destination

USER_RUNTIME_ROOT = Path("/run/user")


def _unit_command(unit, action):
    command = ["systemctl", action, unit["name"]]
    if unit.get("type", "system") == "user":
        runtime = USER_RUNTIME_ROOT / str(unit["uid"])
        command = ["runuser", "-u", unit["user"], "--", "env", f"XDG_RUNTIME_DIR={runtime}", f"DBUS_SESSION_BUS_ADDRESS=unix:path={runtime}/bus", "systemctl", "--user", action, unit["name"]]
    return command



def _capture_units(entry):
    units = list(entry.get("units", []))
    for query in entry.get("discoverUnits", []):
        if query.get("type", "system") == "user" and not (USER_RUNTIME_ROOT / str(query["uid"]) / "bus").exists():
            continue
        pattern = query["pattern"]
        command = _unit_command({**query, "name": pattern}, "list-units")
        output = _run([*command, "--all", "--plain", "--no-legend", "--type=service"])
        for line in output.decode().splitlines():
            fields = line.split()
            if fields and fnmatch.fnmatchcase(fields[0], pattern):
                units.append({**{key: value for key, value in query.items() if key != "pattern"}, "name": fields[0]})
    unique = {}
    for unit in units:
        key = (unit.get("type", "system"), unit.get("uid"), unit["name"])
        unique[key] = unit
    return list(unique.values())

# A freeze stalls requests without dropping connections; keep it well below
# client timeouts. The service guardian thaws at this limit even if the backup dies.
FREEZE_LIMIT_SECONDS = 30


def _remaining(deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise CaptureError("Local capture exceeded the service interruption budget")
    return remaining


def _launch_service_watchdog(plan, timeout):
    _run(["systemd-run", "--quiet", "--collect", "--service-type=exec",
          "--unit=machine-backup-services-" + uuid.uuid4().hex,
          "--property=Restart=on-failure", "--property=RestartSec=1s",
          "--property=StartLimitIntervalSec=0",
          "--property=RestartForceExitStatus=SIGTERM SIGINT",
          "--property=KillMode=control-group",
          "--setenv=PATH=" + os.environ["PATH"], "--", sys.executable,
          str(Path(__file__).resolve()), "--service-watchdog", str(plan)], timeout=timeout)


def _check_service_recovery(units, directory):
    if not directory.exists():
        return
    if directory.is_symlink() or directory.stat().st_uid != os.geteuid():
        raise CaptureError("Service watchdog directory must be private and owned by the backup user")
    selected = {(unit.get("type", "system"), unit.get("uid"), unit["name"]) for unit in units}
    for plan_path in directory.glob("capture-*/plan.json"):
        if plan_path.with_suffix(".done").exists():
            continue
        try:
            plan = json.loads(plan_path.read_text())
        except FileNotFoundError:
            continue
        claimed = {(unit.get("type", "system"), unit.get("uid"), unit["name"]) for unit in plan["units"]}
        if not selected.intersection(claimed):
            continue
        # A failed launch can leave a lease without a running guardian. Rearm
        # recovery only once STOP is forbidden (release requested or parent dead).
        try:
            parent_alive = _process_identity(plan["parent"]["pid"])["startTime"] == plan["parent"]["startTime"]
        except (FileNotFoundError, ProcessLookupError):
            parent_alive = False
        if plan_path.with_suffix(".release").exists() or not parent_alive:
            plan_path.with_suffix(".release").write_text("resume\n")
            _launch_service_watchdog(plan_path, timeout=5)
            wait_until = time.monotonic() + 1
            while not plan_path.with_suffix(".done").exists() and time.monotonic() < wait_until:
                time.sleep(0.01)
        if not plan_path.with_suffix(".done").exists():
            raise CaptureError("Previous managed-service recovery is still pending; retry after it completes")


@contextmanager
def _paused(units, timeout_seconds, staging, actions=("stop", "start")):
    directory = staging.parent / "service-watchdogs"
    # A retry must not mistake a service awaiting old recovery for an originally
    # inactive service: that old guardian could start it during the new backup.
    _check_service_recovery(units, directory)
    active = []
    for unit in units:
        if unit.get("type", "system") == "user" and not (USER_RUNTIME_ROOT / str(unit["uid"]) / "bus").exists():
            # No bus means this user manager cannot have the declared unit
            # running. Do not create a login session just to capture its files.
            continue
        result = subprocess.run(_unit_command(unit, "is-active"), capture_output=True, timeout=10)
        # Exit 3 also covers units whose start/stop hooks may still be writing.
        state = result.stdout.strip()
        if state in (b"activating", b"deactivating"):
            raise ServiceTransition(f"Cannot capture while {unit['name']} is {state.decode()}")
        if result.returncode == 0:
            active.append(unit)
        elif result.returncode not in (3, 4):
            raise CaptureError(f"Cannot determine availability of {unit['name']}")
    deadline = time.monotonic() + timeout_seconds
    # Reserve part of the interruption budget for availability restoration.
    capture_deadline = deadline - min(10.0, timeout_seconds / 4)
    if not active:
        yield capture_deadline
        # A freeze budget bounds frozen units; with none, it bounds nothing.
        if actions[0] != "freeze":
            _remaining(capture_deadline)
        return
    if not hasattr(os, "pidfd_open"):
        raise CaptureError("Safe service interruption requires Linux pidfd support")
    if directory.is_symlink():
        raise CaptureError("Service watchdog directory must not be a symlink")
    directory.mkdir(parents=True, mode=0o700, exist_ok=True)
    if directory.stat().st_uid != os.geteuid():
        raise CaptureError("Service watchdog directory is owned by another user")
    directory.chmod(0o700)
    for old in directory.iterdir():
        if old.is_dir() and (old / "plan.done").exists() and time.time() - old.stat().st_mtime > 60:
            shutil.rmtree(old)
    control = Path(tempfile.mkdtemp(prefix="capture-", dir=directory))
    plan = control / "plan.json"
    _control_json(plan, {"parent": _process_identity(os.getpid()), "units": active, "actions": list(actions),
                         "deadline": capture_deadline, "recoveryDeadline": deadline})
    try:
        # The guardian owns STOP/FREEZE too: a descheduled/orphaned capture cannot
        # submit a late interruption after independent recovery has already started.
        _launch_service_watchdog(plan, timeout=min(5.0, _remaining(capture_deadline)))
        while not plan.with_suffix(".ready").exists():
            if plan.with_suffix(".done").exists():
                raise CaptureError("Managed services could not be paused")
            _remaining(capture_deadline)
            time.sleep(0.01)
        yield capture_deadline
        _remaining(capture_deadline)
    finally:
        plan.with_suffix(".release").write_text("resume\n")
        # Keep the durable lease until the independent unit acknowledges every
        # restart. Failed starts keep retrying even after this capture fails.
        while not plan.with_suffix(".done").exists() and time.monotonic() < max(deadline, capture_deadline + 1):
            time.sleep(0.01)
        if not plan.with_suffix(".done").exists():
            raise CaptureError("Service watchdog has not acknowledged service recovery")
        result = json.loads(plan.with_suffix(".done").read_text())
        shutil.rmtree(control)
        if result["failures"]:
            raise CaptureError("Service capture failed: " + "; ".join(result["failures"]))


def _service_watchdog(plan_path):
    """Own managed-unit interruption outside the backup job's cgroup."""
    try:
        with (plan_path.parent / "recovery.lock").open("a") as lock:
            # Retried launch requests may create more than one supervised unit.
            # Only one may act on the lease. Duplicates leave its existing owner
            # supervised by PID 1 instead of accumulating across failed retries.
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
            _recover_service_lease(plan_path)
    except FileNotFoundError:
        if plan_path.parent.exists():
            raise


def _recover_service_lease(plan_path):
    try:
        plan = json.loads(plan_path.read_text())
    except FileNotFoundError:
        return
    if plan_path.with_suffix(".done").exists():
        return
    parent_handle = None
    try:
        try:
            parent_handle = os.pidfd_open(plan["parent"]["pid"])
            if _process_identity(plan["parent"]["pid"])["startTime"] != plan["parent"]["startTime"]:
                os.close(parent_handle)
                parent_handle = None
        except (FileNotFoundError, ProcessLookupError):
            pass
        poller = select.poll()
        if parent_handle is not None:
            poller.register(parent_handle, select.POLLIN)
        def released():
            return (parent_handle is None or bool(poller.poll(0))
                    or plan_path.with_suffix(".release").exists()
                    or time.monotonic() >= plan["deadline"])
        failures = []
        interrupt, resume = plan.get("actions", ["stop", "start"])
        ready = plan_path.with_suffix(".ready")
        if not ready.exists():
            try:
                for unit in plan["units"]:
                    if released():
                        raise CaptureError("Service capture was interrupted before all units stopped")
                    _run_service_command(unit, interrupt, timeout=_remaining(plan["deadline"]))
                if not released():
                    _control_json(ready, {})
            except CaptureError as error:
                failures.append(str(error))
        while ready.exists() and not released():
            time.sleep(0.01)
        pending = list(reversed(plan["units"]))
        while pending:
            retry = []
            for unit in pending:
                try:
                    # Bound each attempt so one broken unit cannot prevent the
                    # other services from recovering; PID 1 supervises retries.
                    _run_service_command(unit, resume, timeout=min(5.0, max(0.1, plan["recoveryDeadline"] - time.monotonic())))
                except CaptureError as error:
                    print(f"Service recovery will retry {unit['name']}: {error}", file=sys.stderr, flush=True)
                    retry.append(unit)
            pending = retry
            if pending:
                time.sleep(0.1 if time.monotonic() < plan["recoveryDeadline"] else 1)
        _control_json(plan_path.with_suffix(".done"), {"failures": failures})
    finally:
        if parent_handle is not None:
            os.close(parent_handle)


@contextmanager
def _interrupted(entry, staging, timeout_seconds):
    """Pause one capture's units and open writers while its own state is staged.

    Yields the interval's deadline and its suspended writers; the deadline is
    None for a capture declaring nothing to pause. Leaving the block resumes
    writers, then restarts units, before the next capture and the upload begin.
    """
    if not (entry.get("units") or entry.get("discoverUnits") or entry.get("pauseOpenWriters")):
        yield None, []
        return
    with _paused(_capture_units(entry), timeout_seconds, staging) as deadline:
        with _suspended_writers(entry, staging, deadline) as writers:
            yield deadline, writers


def _snapshot_paused(entry, staging, timeout_seconds):
    # Writers that buffer data in memory or append to linked files (RocksDB's WAL
    # and MANIFEST) need a clean stop; a restart then only writes new files.
    if entry.get("stopForSnapshot"):
        return _paused(entry.get("units", []), timeout_seconds, staging)
    return _paused(entry.get("units", []), FREEZE_LIMIT_SECONDS, staging, ("freeze", "thaw"))


def _files(entry, selection, timeout_seconds):
    sources = _paths(entry)
    if entry.get("hardlinkSnapshot"):
        with _snapshot_paused(entry, selection.staging, timeout_seconds):
            return [selection.select(source, entry.get("excludes", []), True) for source in sources]
    with _interrupted(entry if sources else {}, selection.staging, timeout_seconds) as (deadline, writers):
        return [selection.select(source, entry.get("excludes", []), copy_until=deadline) for source in sources]



def _sqlite_files(source, *, deadline=None):
    candidates = [source]
    if source.is_dir():
        candidates = []
        for directory, directories, files in os.walk(source, followlinks=False):
            if deadline is not None:
                _remaining(deadline)
            directories[:] = [name for name in directories if name != ".direnv"]
            candidates.extend(Path(directory) / name for name in files)
    databases = []
    for path in candidates:
        if deadline is not None:
            _remaining(deadline)
        if path.is_symlink() or not path.is_file():
            continue
        try:
            with path.open("rb") as stream:
                if stream.read(16) == b"SQLite format 3\0":
                    databases.append(path)
        except OSError as error:
            raise CaptureError(f"Cannot inspect SQLite candidate {path}: {error}") from error
    return databases


def _sqlite_backup(database, staging, *, deadline=None):
    destination = _destination(database, staging)
    temporary = destination.with_name(destination.name + ".backup-new")
    temporary.unlink(missing_ok=True)
    if deadline is None:
        deadline = time.monotonic() + 600
    def progress(status, remaining, total):
        _remaining(deadline)
    try:
        # Read-only URI is deliberate: never initialize or migrate source state.
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=min(10.0, _remaining(deadline)))) as source_db, closing(sqlite3.connect(temporary, timeout=min(10.0, _remaining(deadline)))) as target_db:
            source_db.set_progress_handler(lambda: int(time.monotonic() >= deadline), 1000)
            target_db.set_progress_handler(lambda: int(time.monotonic() >= deadline), 1000)
            # Pin one read snapshot: otherwise every commit by a live writer restarts
            # the copy from page 0, and a busy database never finishes. Only WAL
            # readers block no writer; a rollback journal keeps restarting instead.
            if source_db.execute("PRAGMA journal_mode").fetchone()[0] == "wal":
                source_db.execute("BEGIN")
                source_db.execute("SELECT count(*) FROM sqlite_schema").fetchone()
            source_db.backup(target_db, pages=1024, progress=progress, sleep=0.1)
            # Verifying the copy must not hold back the source's WAL checkpoints.
            source_db.rollback()
            target_db.execute("PRAGMA journal_mode=DELETE")
            if target_db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                raise CaptureError(f"SQLite capture failed integrity verification: {database}")
            metadata = {"path": str(database), "sqliteVersion": sqlite3.sqlite_version, "userVersion": target_db.execute("PRAGMA user_version").fetchone()[0]}
        _remaining(deadline)
        shutil.copystat(database, temporary)
        source_stat = database.stat()
        if os.geteuid() == 0:
            os.chown(temporary, source_stat.st_uid, source_stat.st_gid)
        temporary.replace(destination)
        _remaining(deadline)
        return metadata
    except sqlite3.Error as error:
        raise CaptureError(f"SQLite capture failed: {database}: {error}") from error
    finally:
        temporary.unlink(missing_ok=True)



def _process_identity(pid):
    text = Path(f"/proc/{pid}/stat").read_text()
    fields = text.rsplit(")", 1)[1].split()
    uid = next(line.split()[1] for line in Path(f"/proc/{pid}/status").read_text().splitlines() if line.startswith("Uid:"))
    return {"pid": int(pid), "startTime": int(fields[19]), "state": fields[0], "parentPid": int(fields[1]), "uid": int(uid)}


def _backup_ancestors():
    excluded, pid = set(), os.getpid()
    while pid and pid not in excluded:
        excluded.add(pid)
        try:
            pid = _process_identity(pid)["parentPid"]
        except FileNotFoundError:
            break
    return excluded


def _source_writer_path(raw, roots):
    if not raw.startswith("/"):
        return False
    path = Path(raw.removesuffix(" (deleted)")).resolve()
    return any(path.is_relative_to(root) if directory else path == root or str(path) in (str(root) + "-wal", str(root) + "-journal", str(root) + "-shm") for root, directory in roots)


def _open_writers(sources, uid):
    roots = [(source.resolve(), source.is_dir()) for source in sources]
    ancestors = _backup_ancestors()
    writers = []
    for entry in list(Path("/proc").iterdir()):
        if not entry.name.isdigit():
            continue
        pid = int(entry.name)
        try:
            identity = _process_identity(pid)
            if identity["uid"] != uid or identity["state"] in ("T", "t", "Z"):
                continue
            writable = False
            for descriptor in list(Path(f"/proc/{pid}/fd").iterdir()):
                try:
                    target = os.readlink(descriptor)
                    if not _source_writer_path(target, roots):
                        continue
                    flags = next(line.split()[1] for line in Path(f"/proc/{pid}/fdinfo/{descriptor.name}").read_text().splitlines() if line.startswith("flags:"))
                    if (int(flags, 8) & os.O_ACCMODE) in (os.O_WRONLY, os.O_RDWR):
                        writable = True
                        break
                except FileNotFoundError:
                    continue
            # A process can close its descriptor after creating a shared writable
            # mapping. Such a mapping still makes it a writer of the selected data.
            if not writable:
                for line in Path(f"/proc/{pid}/maps").read_text().splitlines():
                    fields = line.split(maxsplit=5)
                    if len(fields) == 6 and fields[1][1:2] == "w" and fields[1][3:4] == "s" and _source_writer_path(fields[5], roots):
                        writable = True
                        break
            if writable:
                if pid in ancestors:
                    raise CaptureError(f"Backup process or ancestor {pid} holds writable source data; unsafe to suspend")
                if _process_identity(pid)["startTime"] == identity["startTime"]:
                    writers.append(identity)
        except (FileNotFoundError, ProcessLookupError):
            continue
        except PermissionError as error:
            raise CaptureError(f"Cannot safely inspect writer {pid}") from error
    return writers


def _control_json(path, value):
    temporary = path.with_name(path.name + ".new")
    temporary.write_text(json.dumps(value))
    temporary.chmod(0o600)
    temporary.replace(path)


def _resume_watchdog(plan_path):
    """PID 1 runs this process in a separate unit from the backup being watched."""
    try:
        plan = json.loads(plan_path.read_text())
    except FileNotFoundError:
        # A restart can arrive after its lease was already acknowledged and
        # removed. It has nothing left to resume and must not restart again.
        return
    ready = plan_path.with_suffix(".ready")
    handles, parent_handle = [], None
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, _terminated)
    try:
        previously_armed = ready.exists()
        claimed = json.loads(ready.read_text())["writers"] if previously_armed else plan["writers"]
        plan_path.with_suffix(".done").unlink(missing_ok=True)
        for expected in claimed:
            try:
                handle = os.pidfd_open(expected["pid"])
                current = _process_identity(expected["pid"])
                if current["startTime"] != expected["startTime"] or current["uid"] != expected["uid"]:
                    os.close(handle)
                    continue
                # On the first arm, a process already stopped by somebody else
                # is excluded. A restarted watchdog retains its original lease.
                if not previously_armed and current["state"] in ("T", "t"):
                    os.close(handle)
                    continue
                handles.append((expected, handle))
            except (FileNotFoundError, ProcessLookupError):
                continue
        try:
            parent_handle = os.pidfd_open(plan["parent"]["pid"])
            if _process_identity(plan["parent"]["pid"])["startTime"] != plan["parent"]["startTime"]:
                os.close(parent_handle)
                parent_handle = None
        except (FileNotFoundError, ProcessLookupError):
            parent_handle = None
        _control_json(ready, {"writers": [expected for expected, handle in handles]})
        poller = select.poll()
        if parent_handle is not None:
            poller.register(parent_handle, select.POLLIN)
        while parent_handle is not None and plan_path.exists() and not plan_path.with_suffix(".release").exists():
            if poller.poll(20):
                break
            if time.monotonic() >= plan["deadline"]:
                # The parent can be descheduled between its deadline check
                # and STOP. Keep the lease until it relinquishes that ability
                # or dies, including if a late STOP follows our first CONT.
                for expected, handle in handles:
                    try:
                        current = _process_identity(expected["pid"])
                        if current["startTime"] == expected["startTime"] and current["state"] in ("T", "t"):
                            signal.pidfd_send_signal(handle, signal.SIGCONT)
                    except (FileNotFoundError, ProcessLookupError):
                        pass
    finally:
        failures = []
        for expected, handle in handles:
            try:
                signal.pidfd_send_signal(handle, signal.SIGCONT)
            except ProcessLookupError:
                pass
            except OSError as error:
                failures.append(f"Cannot resume {expected['pid']}: {error}")
            finally:
                os.close(handle)
        if parent_handle is not None:
            os.close(parent_handle)
        try:
            if plan_path.exists():
                _control_json(plan_path.with_suffix(".done"), {"failures": failures})
        except FileNotFoundError:
            if plan_path.parent.exists():
                raise
        if failures:
            raise CaptureError("; ".join(failures))


def _wait_stopped(expected, deadline):
    while True:
        _remaining(deadline)
        try:
            current = _process_identity(expected["pid"])
            if current["startTime"] != expected["startTime"]:
                raise CaptureError("Writer identity changed during suspension")
            tasks = list(Path(f"/proc/{expected['pid']}/task").glob("*/stat"))
            if tasks and all(task.read_text().rsplit(")", 1)[1].split()[0] in ("T", "t") for task in tasks):
                return
        except FileNotFoundError:
            raise CaptureError("Writer exited during suspension; retry capture")
        time.sleep(0.005)


@contextmanager
def _suspended_writers(entry, staging, deadline):
    if not entry.get("pauseOpenWriters"):
        yield []
        return
    if not hasattr(os, "pidfd_open") or not hasattr(signal, "pidfd_send_signal"):
        raise CaptureError("Safe writer suspension requires Linux pidfd support")
    sources = _paths(entry)
    uid = int(entry["writerUid"])
    writers = _open_writers(sources, uid)
    if not writers:
        yield []
        _remaining(deadline)
        if _open_writers(sources, uid):
            raise CaptureError("A new source writer appeared during capture; retry")
        return
    directory = Path(entry.get("watchdogDirectory", staging.parent / "writer-watchdogs"))
    if directory.is_symlink():
        raise CaptureError("Writer watchdog directory must not be a symlink")
    directory.mkdir(parents=True, mode=0o700, exist_ok=True)
    if directory.stat().st_uid != os.geteuid():
        raise CaptureError("Writer watchdog directory is owned by another user")
    directory.chmod(0o700)
    for old in directory.iterdir():
        if old.is_dir() and (old / "plan.done").exists() and time.time() - old.stat().st_mtime > 60:
            shutil.rmtree(old)
    control = Path(tempfile.mkdtemp(prefix="capture-", dir=directory))
    plan = control / "plan.json"
    handles, stopped = [], []
    armed = False
    try:
        for expected in writers:
            handle = os.pidfd_open(expected["pid"])
            handles.append((expected, handle))
            if _process_identity(expected["pid"])["startTime"] != expected["startTime"]:
                raise CaptureError("Writer identity changed before suspension")
        _control_json(plan, {"parent": _process_identity(os.getpid()), "writers": writers, "deadline": deadline})
        unit = "machine-backup-writers-" + uuid.uuid4().hex
        # setsid alone would stay in the backup's cgroup and die with it.
        # PID 1 owns this watcher separately, including on backup SIGKILL.
        launch_timeout = min(5.0, _remaining(deadline))
        # A timed-out launch request may already have started its unit. Release
        # that possible guardian too; retain its plan until it acknowledges.
        armed = True
        _run(["systemd-run", "--quiet", "--collect", "--service-type=exec", "--unit=" + unit, "--property=Restart=on-failure", "--property=RestartSec=1s", "--", sys.executable, str(Path(__file__).resolve()), "--resume-watchdog", str(plan)], timeout=launch_timeout)
        ready = plan.with_suffix(".ready")
        arm_deadline = min(deadline, time.monotonic() + 5)
        while not ready.exists():
            _remaining(arm_deadline)
            time.sleep(0.01)
        claimed = json.loads(ready.read_text())["writers"]
        if {(writer["pid"], writer["startTime"]) for writer in claimed} != {(writer["pid"], writer["startTime"]) for writer in writers}:
            raise CaptureError("Writer exited or was already stopped while watchdog armed; retry")
        for expected, handle in handles:
            _remaining(deadline)
            signal.pidfd_send_signal(handle, signal.SIGSTOP)
            stopped.append((expected, handle))
        for expected, handle in stopped:
            _wait_stopped(expected, deadline)
        if _open_writers(sources, uid):
            raise CaptureError("A new source writer appeared while suspending; retry")
        yield writers
        _remaining(deadline)
        for expected, handle in stopped:
            current = _process_identity(expected["pid"])
            if current["startTime"] != expected["startTime"] or current["state"] not in ("T", "t"):
                raise CaptureError("A source writer resumed before capture completed; retry")
        if _open_writers(sources, uid):
            raise CaptureError("A new source writer appeared during capture; retry")
    finally:
        failures = []
        for expected, handle in stopped:
            try:
                signal.pidfd_send_signal(handle, signal.SIGCONT)
            except ProcessLookupError:
                pass
            except (OSError, CaptureError) as error:
                failures.append(f"Cannot resume writer {expected['pid']}: {error}")
        if armed:
            plan.with_suffix(".release").write_text("resume\n")
            release_deadline = time.monotonic() + 3
            while not plan.with_suffix(".done").exists() and time.monotonic() < release_deadline:
                time.sleep(0.01)
            if plan.with_suffix(".done").exists():
                failures.extend(json.loads(plan.with_suffix(".done").read_text())["failures"])
                shutil.rmtree(control)
            else:
                failures.append("Writer watchdog did not acknowledge resumption")
        else:
            shutil.rmtree(control)
        for expected, handle in handles:
            os.close(handle)
        if failures:
            raise CaptureError("Writer resumption failed: " + "; ".join(failures))


def _sqlite(entry, selection, timeout_seconds):
    sources = _paths(entry)
    details, databases = [], []
    with _interrupted(entry if sources else {}, selection.staging, timeout_seconds) as (deadline, writers):
        for source in sources:
            captured = _sqlite_files(source, deadline=deadline)
            replaced = []
            for database in captured:
                metadata = _sqlite_backup(database, selection.staging, deadline=deadline)
                destination = _destination(database, selection.staging)
                selection.paths.append(selection.staging / "tree")
                metadata["snapshotPath"] = str(destination)
                databases.append(metadata)
                # The native artifact replaces the live DB and all journal files.
                for suffix in ("", "-wal", "-shm", "-journal"):
                    replaced.append(Path(str(database) + suffix))
                    selection.excludes.append(escape_pattern(str(database) + suffix))
                    selection.excludes.append(escape_pattern(str(database.resolve()) + suffix))
            if source not in captured:
                details.append(selection.select(source, entry.get("excludes", []), copy_until=deadline, skip=replaced))
            else:
                metadata = source.stat()
                details.append({"path": str(source), "resolvedSource": str(source.resolve()),
                                "snapshotPath": str(_destination(source, selection.staging)),
                                "uid": metadata.st_uid, "gid": metadata.st_gid, "mode": stat.S_IMODE(metadata.st_mode)})
    return {"paths": details, "databases": databases, "pausedOpenWriters": writers}


def _postgres_command(entry, executable, database=None):
    # A URI keeps unusual database names from being interpreted as conninfo.
    connection = "postgresql:///" + quote(database or entry.get("database", "postgres"), safe="") + "?" + urlencode({"host": entry.get("socket", "/run/postgresql"), "port": entry.get("port", 5432)})
    command = [executable, "--dbname=" + connection]
    if entry.get("user"):
        command = ["runuser", "-u", entry["user"], "--", *command]
    return command


def _postgres_query(entry, statement, database=None, *, timeout=None):
    output = _run([*_postgres_command(entry, "psql", database), "--no-psqlrc", "--tuples-only", "--no-align", "--set=ON_ERROR_STOP=1", "--command=" + statement], timeout=timeout)
    try:
        return json.loads(output)
    except (ValueError, TypeError) as error:
        raise CaptureError("Invalid PostgreSQL inventory output") from error


def _postgres_dump(entry, database, destination, *, timeout=None, snapshot=None):
    # Root opens the target: the postgres account need not read private staging.
    temporary = destination.with_name(destination.name + ".new")
    try:
        with temporary.open("wb") as output:
            _run([*_postgres_command(entry, "pg_dump", database), "--format=custom", "--compress=none", "--create",
                  *(["--snapshot=" + snapshot] if snapshot else [])], timeout=timeout, stdout=output)
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


@contextmanager
def _postgres_snapshot(entry, database):
    """Connect now; the yielded function exports a snapshot held until exit."""
    command = [*_postgres_command(entry, "psql", database), "--no-psqlrc", "--quiet", "--tuples-only", "--no-align", "--set=ON_ERROR_STOP=1"]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as session:
        def export():
            session.stdin.write("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT pg_export_snapshot();\n")
            session.stdin.flush()
            if not select.select([session.stdout], [], [], 10)[0]:
                raise CaptureError("PostgreSQL did not export a snapshot")
            snapshot = session.stdout.readline().strip()
            if not snapshot:
                raise CaptureError("PostgreSQL snapshot export failed: " + session.stderr.read()[-2000:])
            return snapshot
        try:
            yield export
        finally:
            session.kill()


def _postgres(entry, selection, timeout_seconds):
    staging = selection.staging
    destination = staging / "databases" / entry["name"]
    destination.mkdir(parents=True, exist_ok=True)
    databases = _postgres_query(entry, "SELECT coalesce(json_agg(row_to_json(d)), '[]'::json) FROM (SELECT datname AS name, pg_get_userbyid(datdba) AS owner, pg_encoding_to_char(encoding) AS encoding, datcollate AS collate, datctype AS ctype, datistemplate AS template, datallowconn AS allows_connections FROM pg_database WHERE datname != 'template0' ORDER BY datname) d")
    if any(not database["allows_connections"] for database in databases):
        raise CaptureError("A PostgreSQL database disallows connections; explicit recovery coverage is required")
    globals_path = destination / "globals.sql"
    with globals_path.open("wb") as output:
        # pg_dumpall uses --database rather than --dbname.
        command = _postgres_command(entry, "pg_dumpall")
        command = [argument.replace("--dbname=", "--database=", 1) for argument in command]
        _run([*command, "--globals-only"], stdout=output)
    server = _postgres_query(entry, "SELECT json_build_object('version', current_setting('server_version'), 'versionNumber', current_setting('server_version_num'))")
    tablespaces = _postgres_query(entry, "SELECT coalesce(json_agg(row_to_json(t)), '[]'::json) FROM (SELECT spcname AS name, pg_get_userbyid(spcowner) AS owner, pg_tablespace_location(oid) AS location FROM pg_tablespace ORDER BY spcname) t")
    file_details, captured_names, database_details = [], set(), []
    indexed = {database["name"]: (index, database) for index, database in enumerate(databases)}
    for coordinated in entry.get("coordinated", []):
        name = coordinated["database"]
        if name not in indexed:
            raise CaptureError(f"Coordinated service database is missing: {name}")
        index, database = indexed[name]
        dump_path = destination / f"database-{index:03d}.dump"
        if coordinated.get("hardlinkSnapshot"):
            # The snapshot and links are taken in one freeze; the slower dump
            # then reads that snapshot while the application runs again.
            with _postgres_snapshot(entry, name) as export:
                with _snapshot_paused(coordinated, selection.staging, timeout_seconds):
                    snapshot = export()
                    file_details.extend(selection.select(source, coordinated.get("excludes", []), True) for source in _paths(coordinated))
                _postgres_dump(entry, name, dump_path, snapshot=snapshot)
        else:
            with _interrupted(coordinated, selection.staging, timeout_seconds) as (deadline, writers):
                _postgres_dump(entry, name, dump_path, timeout=_remaining(deadline) if deadline is not None else None)
                file_details.extend(selection.select(source, coordinated.get("excludes", []), copy_until=deadline) for source in _paths(coordinated))
        captured_names.add(name)
    for index, database in enumerate(databases):
        name = database["name"]
        dump_path = destination / f"database-{index:03d}.dump"
        if name not in captured_names:
            _postgres_dump(entry, name, dump_path)
        extensions = _postgres_query(entry, "SELECT coalesce(json_agg(row_to_json(e)), '[]'::json) FROM (SELECT extname AS name, extversion AS version FROM pg_extension ORDER BY extname) e", name)
        database_details.append({**database, "dump": str(dump_path.relative_to(staging)), "extensions": extensions})
    valid = {Path(database["dump"]).name for database in database_details} | {"globals.sql"}
    for stale in destination.iterdir():
        if stale.name not in valid and stale.is_file():
            stale.unlink()
    selection.paths.append(destination)
    return {"paths": file_details, "databases": database_details, "globals": str(globals_path.relative_to(staging)), "server": server, "tablespaces": tablespaces, "simultaneousClusterSnapshot": False}



def _victoria_api(url):
    try:
        with urlopen(Request(url, method="POST"), timeout=30) as response:
            result = json.load(response)
        if result.get("status") != "ok":
            raise CaptureError("VictoriaMetrics snapshot API did not succeed")
        return result
    except (OSError, URLError, ValueError) as error:
        raise CaptureError(f"VictoriaMetrics snapshot API failed: {error}") from error


def _victoria(entry, selection, timeout_seconds):
    source = Path(entry["storagePath"])
    if not source.is_absolute() or not source.is_dir():
        raise CaptureError(f"VictoriaMetrics storage path is missing: {source}")
    url = entry["url"].rstrip("/")
    snapshot = _victoria_api(url + "/snapshot/create").get("snapshot")
    if not snapshot or "/" in snapshot or snapshot in (".", ".."):
        raise CaptureError("VictoriaMetrics returned an invalid snapshot name")
    # Keep native snapshot hardlinks alive until restic has finished. Register
    # cleanup immediately, including when snapshot inspection or upload fails.
    selection.stack.callback(_victoria_api, url + "/snapshot/delete?" + urlencode({"snapshot": snapshot}))
    root = source.resolve() / "snapshots" / snapshot
    if not root.is_dir():
        raise CaptureError(f"VictoriaMetrics snapshot is missing: {root}")
    selection.paths.append(root)
    links = {}
    def inspect(directory, relative=Path("."), ancestors=()):
        resolved = directory.resolve()
        if resolved in ancestors or not resolved.is_relative_to(source.resolve()):
            raise CaptureError("VictoriaMetrics snapshot has a cyclic or external symlink")
        for child in directory.iterdir():
            logical = relative / child.name
            if child.is_symlink():
                target = child.resolve(strict=True)
                if not target.is_relative_to(source.resolve()):
                    raise CaptureError("VictoriaMetrics snapshot link escapes its storage directory")
                links[logical.as_posix()] = str(target)
                selection.paths.append(target)
            if child.is_dir():
                inspect(child, logical, (*ancestors, resolved))
    inspect(root)
    return {"paths": _files(entry, selection, timeout_seconds), "storagePath": str(source),
            "resolvedSource": str(source.resolve()), "snapshotPath": str(root), "links": links,
            "captureMethod": "restic-native-snapshot", "snapshot": snapshot}


def restore_victoria(entry, restored_root, target):
    """Reconstruct a portable native snapshot using only isolated restored files."""
    restored_root, target = Path(restored_root), Path(target)
    def restored(path):
        source = restored_root / Path(path).relative_to("/")
        if not source.resolve().is_relative_to(restored_root.resolve()) or source.is_symlink():
            raise CaptureError("Restored VictoriaMetrics source escapes the restore directory")
        return source
    def materialize(source, destination, relative=Path(".")):
        if relative.as_posix() in entry["links"]:
            source = restored(entry["links"][relative.as_posix()])
        if source.is_symlink():
            raise CaptureError("Restored VictoriaMetrics snapshot has an unrecorded symlink")
        if source.is_dir():
            destination.mkdir(parents=True, exist_ok=True)
            for child in source.iterdir():
                materialize(child, destination / child.name, relative / child.name)
        else:
            shutil.copyfile(source, destination)
        if os.geteuid() == 0:
            attributes = source.stat()
            os.chown(destination, attributes.st_uid, attributes.st_gid)
        shutil.copystat(source, destination)
    materialize(restored(entry["snapshotPath"]), target)

def _archive_paths(archive):
    paths = {archive["path"]} if archive.get("path") else set()
    for dependency in archive.get("inputs", {}).values():
        paths.update(_archive_paths(dependency))
    return paths


def _nix(entry, selection, timeout_seconds):
    staging = selection.staging
    flake = Path(entry["flakePath"])
    if not flake.is_absolute() or not (flake / "flake.nix").is_file() or not (flake / "flake.lock").is_file():
        raise CaptureError(f"Recovery configuration and flake.lock are required: {flake}")
    recovery = staging / "recovery" / entry["name"]
    cache = recovery / "input-cache"
    recovery.mkdir(parents=True, exist_ok=True)
    store_dir = _run(["nix", "eval", "--raw", "--expr", "builtins.storeDir"]).decode().strip()
    cache_uri = cache.as_uri() + "?" + urlencode({"store": store_dir})
    output = _run(["nix", "flake", "archive", "--json", "--no-write-lock-file", "--to", cache_uri, str(flake)])
    try:
        archive = json.loads(output)
    except ValueError as error:
        raise CaptureError("Invalid Nix flake archive output") from error
    source_paths = _archive_paths(archive)
    # Selected sources may reference other sources. Preserve their closure, not
    # the entire machine's regenerable /nix/store.
    closure = json.loads(_run(["nix", "path-info", "--recursive", "--json", *sorted(source_paths)]))
    closure_paths = set(closure) if isinstance(closure, dict) else {path["path"] for path in closure}
    live_narinfos = {Path(path).name.split("-", 1)[0] + ".narinfo" for path in closure_paths}
    live_nars = set()
    for narinfo in cache.glob("*.narinfo"):
        if narinfo.name not in live_narinfos:
            narinfo.unlink()
            continue
        for line in narinfo.read_text().splitlines():
            if line.startswith("URL: "):
                live_nars.add(line[5:])
    if (cache / "nar").exists():
        for nar in (cache / "nar").iterdir():
            if str(nar.relative_to(cache)) not in live_nars and nar.is_file():
                nar.unlink()
    (recovery / "store-dir").write_text(store_dir + "\n")
    (recovery / "archive.json").write_text(json.dumps(archive, indent=2) + "\n")
    (recovery / "closure.json").write_text(json.dumps(sorted(closure_paths), indent=2) + "\n")
    sources = [flake, *_paths(entry)]
    paths = [selection.select(source, entry.get("excludes", [])) for source in sources]
    selection.paths.append(recovery)
    system = Path("/run/current-system")
    system_version = str(system.resolve()) if system.exists() else None
    version = _run(["nix", "--version"]).decode().strip()
    return {"paths": paths, "archive": str((recovery / "archive.json").relative_to(staging)), "inputCache": str(cache.relative_to(staging)), "sourcePaths": sorted(closure_paths), "nixVersion": version, "storeDir": store_dir, "systemClosure": system_version}

def _terminated(signum, frame):
    raise CaptureError(f"Capture interrupted by signal {signum}")


def prepare(scope_config: dict, staging: Path, *, timeout_seconds: int = 3600, progress=None, consume=None):
    """Stage every capture, then run a file consumer over the selection; return it."""
    staging = Path(staging)
    staging.mkdir(mode=0o700, parents=True, exist_ok=True)
    staging.chmod(0o700)
    manifest_path = staging / "capture-manifest.json"
    manifest_path.unlink(missing_ok=True)
    manifest = {"version": 2, "startedAt": time.time(), "captures": []}
    _trim_staging(scope_config, staging)
    previous_handlers = {signum: signal.getsignal(signum) for signum in (signal.SIGTERM, signal.SIGINT)}
    for signum in previous_handlers:
        signal.signal(signum, _terminated)
    selection = Selection(staging)
    try:
        with selection.stack:
            for entry in scope_config.get("captures", []):
                started = time.monotonic()
                if progress:
                    progress("Preparing capture %s (%s)" % (entry["name"], entry["kind"]))
                if entry["kind"] == "files":
                    details = {"paths": _files(entry, selection, timeout_seconds)}
                elif entry["kind"] == "sqlite":
                    details = _sqlite(entry, selection, timeout_seconds)
                elif entry["kind"] == "postgres":
                    details = _postgres(entry, selection, timeout_seconds)
                elif entry["kind"] == "nix":
                    details = _nix(entry, selection, timeout_seconds)
                elif entry["kind"] == "victoria":
                    details = _victoria(entry, selection, timeout_seconds)
                else:
                    raise CaptureError(f"Unknown capture kind: {entry['kind']}")
                record = {"name": entry["name"], "kind": entry["kind"], **details}
                if entry.get("writerCoverageNote"):
                    record["writerCoverageNote"] = entry["writerCoverageNote"]
                manifest["captures"].append(record)
                if progress:
                    progress("Capture %s prepared (%.1fs)" % (entry["name"], time.monotonic() - started))
            manifest["preparedAt"] = time.time()
            manifest_path.write_text(json.dumps(manifest, indent=2) + "\n")
            manifest_path.chmod(0o600)
            selection.paths.append(manifest_path)
            if consume:
                selection.result = consume(selection)
        return selection
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise CaptureError(f"Local capture failed: {error}") from error
    finally:
        if sys.exc_info()[0] is not None:
            manifest_path.unlink(missing_ok=True)
        for signum, handler in previous_handlers.items():
            signal.signal(signum, handler)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--resume-watchdog":
        _resume_watchdog(Path(sys.argv[2]))
    elif len(sys.argv) == 3 and sys.argv[1] == "--service-watchdog":
        _service_watchdog(Path(sys.argv[2]))
    else:
        raise SystemExit("Use capture.prepare, --resume-watchdog PLAN, or --service-watchdog PLAN")
