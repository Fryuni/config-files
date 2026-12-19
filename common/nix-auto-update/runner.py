#!/usr/bin/env python3
"""Periodic flake auto-updater gated on clean main-branch ancestry and CI status."""

from __future__ import annotations

import argparse
import fcntl
import http.client
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

HEX_SHA_RE = re.compile(r"^[0-9a-f]{40}$")
PENDING_SWITCH_FILENAME = "pending-system-switch.json"


def log(message: str) -> None:
    print(f"nix-auto-update: {message}", flush=True)


def run_cmd(
    cmd: list[str],
    *,
    env: dict[str, str] | None = None,
    capture_output: bool = False,
    timeout: int | None = None,
    umask: int = -1,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        env=env,
        text=True,
        capture_output=capture_output,
        check=True,
        timeout=timeout,
        umask=umask,
    )


def read_revision_file(path: Path, label: str) -> tuple[str | None, str | None]:
    if not path.exists():
        return None, f"{label}: revision metadata missing at {path}"
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return None, f"{label}: failed to read revision metadata at {path}: {exc}"

    if not isinstance(data, dict):
        return None, f"{label}: revision metadata at {path} is not a JSON object"
    if data.get("dirty") is not False:
        return None, f"{label}: applied build is dirty"
    rev = data.get("rev")
    if not isinstance(rev, str) or not HEX_SHA_RE.match(rev):
        return None, f"{label}: applied revision is missing or invalid ({rev!r})"
    return rev, None


def revision_targets(config: dict[str, Any]) -> list[tuple[str, str, Path]]:
    targets = [
        ("systemCurrent", "system (current)", Path(config["systemCurrentRevisionFile"])),
        ("systemProfile", "system (boot profile)", Path(config["systemProfileRevisionFile"])),
    ]
    hm_cfg: dict[str, Any] | None = config.get("homeManager")
    if hm_cfg is not None:
        targets.append(
            ("homeManager", f"home-manager ({hm_cfg['flakeAttr']})", Path(hm_cfg["revisionFile"]))
        )
    return targets


def read_all_revisions(config: dict[str, Any]) -> tuple[dict[str, str], list[str]]:
    revisions: dict[str, str] = {}
    blockers: list[str] = []

    for key, label, path in revision_targets(config):
        rev, err = read_revision_file(path, label)
        if err:
            blockers.append(err)
        else:
            assert rev is not None
            revisions[key] = rev

    return revisions, blockers


def read_pending_system_switch(state_dir: Path) -> str | None:
    marker = state_dir / PENDING_SWITCH_FILENAME
    if not marker.exists():
        return None
    try:
        data = json.loads(marker.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    rev = data.get("rev")
    if isinstance(rev, str) and HEX_SHA_RE.match(rev):
        return rev
    return None


def write_pending_system_switch(state_dir: Path, target_rev: str) -> None:
    marker = state_dir / PENDING_SWITCH_FILENAME
    tmp_marker = state_dir / f".{PENDING_SWITCH_FILENAME}.tmp.{os.getpid()}"
    payload = json.dumps({"rev": target_rev})
    tmp_marker.write_text(payload, encoding="utf-8")
    os.replace(tmp_marker, marker)


def clear_pending_system_switch(state_dir: Path) -> None:
    (state_dir / PENDING_SWITCH_FILENAME).unlink(missing_ok=True)


def git_env(base_env: dict[str, str]) -> dict[str, str]:
    env = dict(base_env)
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def sync_git_mirror(
    git_bin: str,
    state_dir: Path,
    repo_url: str,
    branch: str,
    base_env: dict[str, str],
) -> tuple[Path, str]:
    repo_dir = state_dir / "repo.git"
    env = git_env(base_env)
    refspec = f"+refs/heads/{branch}:refs/remotes/origin/{branch}"
    fetch_args = [
        "-c",
        "http.lowSpeedLimit=1000",
        "-c",
        "http.lowSpeedTime=30",
        "fetch",
        "--filter=tree:0",
        "--no-tags",
        "--prune",
        "origin",
        refspec,
    ]

    if not (repo_dir / "HEAD").is_file():
        tmp_repo = state_dir / f"repo.git.tmp.{os.getpid()}"
        if tmp_repo.exists():
            shutil.rmtree(tmp_repo)
        try:
            run_cmd(
                [git_bin, "-c", "init.defaultBranch=main", "init", "--bare", str(tmp_repo)],
                env=env,
                timeout=60,
            )
            run_cmd(
                [git_bin, "-C", str(tmp_repo), "remote", "add", "origin", repo_url],
                env=env,
                timeout=60,
            )
            run_cmd([git_bin, "-C", str(tmp_repo), *fetch_args], env=env, timeout=300)
            if repo_dir.exists():
                shutil.rmtree(repo_dir)
            os.replace(tmp_repo, repo_dir)
        except Exception:
            shutil.rmtree(tmp_repo, ignore_errors=True)
            raise
    else:
        remotes = run_cmd(
            [git_bin, "-C", str(repo_dir), "remote"],
            env=env,
            capture_output=True,
            timeout=60,
        ).stdout.splitlines()
        if "origin" in remotes:
            run_cmd(
                [git_bin, "-C", str(repo_dir), "remote", "set-url", "origin", repo_url],
                env=env,
                timeout=60,
            )
        else:
            run_cmd(
                [git_bin, "-C", str(repo_dir), "remote", "add", "origin", repo_url],
                env=env,
                timeout=60,
            )
        run_cmd([git_bin, "-C", str(repo_dir), *fetch_args], env=env, timeout=300)

    target_rev = run_cmd(
        [
            git_bin,
            "-C",
            str(repo_dir),
            "rev-parse",
            "--verify",
            f"refs/remotes/origin/{branch}^{{commit}}",
        ],
        env=env,
        capture_output=True,
        timeout=60,
    ).stdout.strip()

    if not HEX_SHA_RE.match(target_rev):
        raise RuntimeError(f"Unexpected target revision for {branch}: {target_rev!r}")

    return repo_dir, target_rev


def get_ancestors(
    git_bin: str,
    repo_dir: Path,
    target_rev: str,
    base_env: dict[str, str],
) -> set[str]:
    result = run_cmd(
        [git_bin, "-C", str(repo_dir), "rev-list", target_rev],
        env=git_env(base_env),
        capture_output=True,
        timeout=60,
    )
    return {line.strip() for line in result.stdout.splitlines() if line.strip()}


def check_ci_status(ci_cfg: dict[str, Any], target_rev: str) -> tuple[bool, str]:
    if not ci_cfg.get("enable", False):
        return True, "CI gating disabled"

    url = str(ci_cfg["statusApiUrlTemplate"]).format(rev=target_rev)
    timeout = int(ci_cfg.get("timeoutSeconds", 30))
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "User-Agent": "nix-auto-update",
        },
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        payload = json.loads(resp.read().decode("utf-8"))

    if not isinstance(payload, dict):
        raise RuntimeError(f"CI status endpoint {url} did not return a JSON object")

    state = str(payload.get("state") or "")
    total_count = int(payload.get("total_count") or 0)
    statuses = payload.get("statuses") or []

    if total_count <= 0:
        return False, f"no commit statuses reported yet (state={state!r}, total_count={total_count})"
    if state != "success":
        return False, f"combined commit status is {state!r} (total_count={total_count})"

    required_contexts = ci_cfg.get("requiredContexts") or []
    if required_contexts:
        status_by_context: dict[str, str] = {}
        for entry in statuses:
            if isinstance(entry, dict) and isinstance(entry.get("context"), str):
                status_by_context[entry["context"]] = str(entry.get("status") or "")
        for ctx in required_contexts:
            ctx_status = status_by_context.get(ctx)
            if ctx_status != "success":
                return False, f"required CI context {ctx!r} has status {ctx_status!r}"

    return True, f"CI passed (state='success', total_count={total_count})"


def build_hm_env(
    hm_cfg: dict[str, Any],
    runtime_path: str,
    *,
    extra_env: dict[str, str] | None = None,
) -> list[str]:
    user = str(hm_cfg["user"])
    uid = int(hm_cfg["uid"])
    home_dir = str(hm_cfg["homeDir"])
    env_pairs = [
        f"HOME={home_dir}",
        f"USER={user}",
        f"LOGNAME={user}",
        f"PATH={runtime_path}",
    ]
    runtime_dir = Path(f"/run/user/{uid}")
    if (runtime_dir / "bus").exists():
        env_pairs.append(f"XDG_RUNTIME_DIR={runtime_dir}")
        env_pairs.append(f"DBUS_SESSION_BUS_ADDRESS=unix:path={runtime_dir}/bus")
    for var in ("SSL_CERT_FILE", "NIX_SSL_CERT_FILE", "NIX_REMOTE", "NIX_CONFIG"):
        value = os.environ.get(var)
        if value:
            env_pairs.append(f"{var}={value}")
    if extra_env:
        for key, value in extra_env.items():
            env_pairs.append(f"{key}={value}")
    return env_pairs


def run_as_hm_user(
    commands: dict[str, Any],
    hm_cfg: dict[str, Any],
    argv: list[str],
    *,
    extra_env: dict[str, str] | None = None,
    capture_output: bool = False,
) -> subprocess.CompletedProcess[str]:
    env_pairs = build_hm_env(hm_cfg, str(commands["runtimePath"]), extra_env=extra_env)
    cmd = [
        str(commands["runuser"]),
        "-u",
        str(hm_cfg["user"]),
        "--",
        str(commands["env"]),
        *env_pairs,
        *argv,
    ]
    return run_cmd(cmd, capture_output=capture_output, umask=0o022)


def apply_system(
    commands: dict[str, Any],
    state_dir: Path,
    target_rev: str,
    system_profile_path: str,
    system_out: Path,
    base_env: dict[str, str],
) -> None:
    # Persist an updater-owned marker before mutating the system profile so an
    # interrupted or failed switch is retried on the next tick instead of being
    # mistaken for an intentional manual `nixos-rebuild boot`.
    write_pending_system_switch(state_dir, target_rev)
    run_cmd(
        [str(commands["nixEnv"]), "--profile", system_profile_path, "--set", str(system_out)],
        env=base_env,
    )
    switch_bin = str(system_out / "bin" / "switch-to-configuration")
    systemd_run = commands.get("systemdRun")
    if (
        systemd_run
        and Path("/run/systemd/system").is_dir()
        and not os.environ.get("NIX_AUTO_UPDATE_NO_SYSTEMD_RUN")
    ):
        cmd = [
            str(systemd_run),
            "--collect",
            "--no-ask-password",
            "--wait",
            "--pipe",
            "--service-type=exec",
            "-E",
            "NIXOS_INSTALL_BOOTLOADER=0",
        ]
        locale_archive = base_env.get("LOCALE_ARCHIVE")
        if locale_archive:
            cmd.extend(["-E", f"LOCALE_ARCHIVE={locale_archive}"])
        cmd.extend([switch_bin, "switch"])
        run_cmd(cmd, env=base_env)
    else:
        switch_env = dict(base_env)
        switch_env["NIXOS_INSTALL_BOOTLOADER"] = "0"
        run_cmd([switch_bin, "switch"], env=switch_env)
    clear_pending_system_switch(state_dir)


def notify_update(config: dict[str, Any], rev: str, applied: list[str]) -> None:
    try:
        token = Path(config["gotifyTokenFile"]).read_text().strip()
        if not token:
            raise ValueError("Empty Gotify token")
        payload = {
            "title": f"{config['flakeAttr']} updated",
            "message": f"{' and '.join(applied)} applied {config['branch']} @ {rev[:10]}",
            "priority": 5,
        }
        request = urllib.request.Request(
            config["gotifyUrl"] + "/message",
            data=json.dumps(payload).encode(),
            headers={"Content-Type": "application/json"},
        )
        request.add_unredirected_header("X-Gotify-Key", token)
        with urllib.request.urlopen(request, timeout=10):
            pass
    except (OSError, ValueError, http.client.HTTPException) as exc:
        log(f"Gotify notification failed ({type(exc).__name__})")


def run_auto_update(config: dict[str, Any], *, dry_run: bool = False) -> int:
    state_dir = Path(config["stateDir"])
    state_dir.mkdir(parents=True, exist_ok=True)
    lock_path = state_dir / "lock"

    with lock_path.open("w", encoding="utf-8") as lock_file:
        try:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log("another nix-auto-update instance is already running; exiting")
            return 0

        commands: dict[str, Any] = config["commands"]
        base_env = dict(os.environ)
        if commands.get("runtimePath"):
            base_env["PATH"] = str(commands["runtimePath"])

        hm_cfg: dict[str, Any] | None = config.get("homeManager")

        # 1. Inspect local applied revisions before touching the network.
        initial_revs, blockers = read_all_revisions(config)
        if blockers:
            log("skipping auto-update: " + "; ".join(blockers))
            return 0

        current_rev = initial_revs["systemCurrent"]
        profile_rev = initial_revs["systemProfile"]
        hm_rev = initial_revs.get("homeManager")

        pending_switch_rev = read_pending_system_switch(state_dir)
        if pending_switch_rev is not None and profile_rev != pending_switch_rev:
            clear_pending_system_switch(state_dir)
            pending_switch_rev = None

        # 2. Fetch upstream branch commit graph (treeless bare mirror) and verify ancestry.
        repo_url = str(config["repoUrl"])
        branch = str(config["branch"])
        git_bin = str(commands["git"])

        repo_dir, target_rev = sync_git_mirror(git_bin, state_dir, repo_url, branch, base_env)
        ancestors = get_ancestors(git_bin, repo_dir, target_rev, base_env)

        labels = {key: label for key, label, _ in revision_targets(config)}
        off_branch = [
            f"{labels[key]} revision {rev} is not an ancestor of {branch} ({target_rev})"
            for key, rev in initial_revs.items()
            if rev not in ancestors
        ]
        if off_branch:
            log("skipping auto-update: " + "; ".join(off_branch))
            return 0

        retrying_failed_switch = (
            profile_rev == target_rev and pending_switch_rev == target_rev
        )
        if retrying_failed_switch:
            log(
                f"retrying previously failed system switch to {target_rev} "
                f"(running {current_rev})"
            )
        elif profile_rev == target_rev and current_rev != target_rev:
            log(
                f"system boot profile is already at {target_rev} "
                f"(running {current_rev}); waiting for reboot"
            )

        need_system = retrying_failed_switch or (
            current_rev != target_rev and profile_rev != target_rev
        )
        need_hm = hm_cfg is not None and hm_rev != target_rev

        if not need_system and not need_hm:
            log(f"already up to date at {target_rev}")
            return 0

        # 3. Verify Forgejo CI commit status before building or applying.
        ci_ok, ci_reason = check_ci_status(config.get("ci") or {}, target_rev)
        if not ci_ok:
            log(f"deferring update to {target_rev}: {ci_reason}")
            return 0

        planned = []
        if need_system:
            planned.append(f"system ({config['flakeAttr']}: {current_rev[:10]} -> {target_rev[:10]})")
        if need_hm and hm_cfg is not None and hm_rev is not None:
            planned.append(
                f"home-manager ({hm_cfg['flakeAttr']}: {hm_rev[:10]} -> {target_rev[:10]})"
            )
        log(f"eligible update ({ci_reason}): " + ", ".join(planned))

        if dry_run:
            log("dry-run requested; not building or applying")
            return 0

        # 4. Pre-build all needed outputs in a root-owned temp directory before
        #    activating anything so both closures are realized and GC-pinned.
        flake_uri = f"git+{repo_url}?rev={target_rev}&shallow=1"
        nix_bin = str(commands["nix"])
        build_tmpdir = tempfile.mkdtemp(prefix="nix-auto-update-build-")
        applied: list[str] = []
        system_out: Path | None = None
        hm_out: Path | None = None

        try:
            if need_system:
                sys_link = Path(build_tmpdir) / "system"
                sys_installable = (
                    f'{flake_uri}#nixosConfigurations."{config["flakeAttr"]}".config.system.build.toplevel'
                )
                log(f"building {sys_installable}")
                run_cmd(
                    [nix_bin, "build", "--out-link", str(sys_link), sys_installable],
                    env=base_env,
                )
                system_out = Path(os.path.realpath(sys_link))
                if not (system_out / "nixos-version").is_file() or not (
                    system_out / "bin" / "switch-to-configuration"
                ).is_file():
                    raise RuntimeError(
                        f"Built system path {system_out} is missing nixos-version or switch-to-configuration"
                    )

            if need_hm and hm_cfg is not None:
                hm_link = Path(build_tmpdir) / "home-manager"
                hm_installable = (
                    f'{flake_uri}#homeConfigurations."{hm_cfg["flakeAttr"]}".activationPackage'
                )
                log(f"building {hm_installable}")
                run_cmd(
                    [nix_bin, "build", "--out-link", str(hm_link), hm_installable],
                    env=base_env,
                )
                hm_out = Path(os.path.realpath(hm_link))
                if not (hm_out / "activate").is_file():
                    raise RuntimeError(
                        f"Built Home Manager activation package {hm_out} is missing activate script"
                    )

            # 5. Re-verify all local revisions right before the first activation
            #    so a manual `nixos-rebuild test`/`boot`/`switch` or `home-manager switch`
            #    performed during the build is never overwritten.
            rechecked_revs, recheck_blockers = read_all_revisions(config)
            if recheck_blockers:
                log(
                    "skipping activation: revisions became ineligible during build: "
                    + "; ".join(recheck_blockers)
                )
                return 0
            if rechecked_revs != initial_revs:
                log(
                    "skipping activation: local applied revisions changed during build "
                    f"(initial={initial_revs}, current={rechecked_revs})"
                )
                return 0

            # 6. Apply built configurations directly from the verified store paths.
            if need_system and system_out is not None:
                log(f"activating NixOS generation {system_out}")
                apply_system(
                    commands,
                    state_dir,
                    target_rev,
                    str(config["systemProfilePath"]),
                    system_out,
                    base_env,
                )
                applied.append("NixOS")

            if need_hm and hm_cfg is not None and hm_out is not None:
                # Re-verify all tracked revisions (Home Manager, active system,
                # and boot profile) right before activating Home Manager.
                post_sys_revs, post_sys_blockers = read_all_revisions(config)
                if post_sys_blockers:
                    log(
                        "skipping Home Manager activation: revisions became ineligible "
                        "before activation: " + "; ".join(post_sys_blockers)
                    )
                    return 0
                if post_sys_revs.get("homeManager") != hm_rev:
                    log(
                        "skipping Home Manager activation: Home Manager revision changed "
                        f"before activation (expected {hm_rev}, found {post_sys_revs.get('homeManager')})"
                    )
                    return 0
                allowed_sys_revs = {current_rev, target_rev} if need_system else {current_rev}
                allowed_profile_revs = {profile_rev, target_rev} if need_system else {profile_rev}
                if (
                    post_sys_revs["systemCurrent"] not in allowed_sys_revs
                    or post_sys_revs["systemProfile"] not in allowed_profile_revs
                ):
                    log(
                        "skipping Home Manager activation: system revision changed unexpectedly "
                        f"before activation (current={post_sys_revs['systemCurrent']}, "
                        f"profile={post_sys_revs['systemProfile']})"
                    )
                    return 0

                backup_ext = time.strftime("bck-%Y%m%d%H%M%S", time.gmtime())
                activate_script = str(hm_out / "activate")
                log(f"activating Home Manager generation {hm_out}")
                run_as_hm_user(
                    commands,
                    hm_cfg,
                    [activate_script],
                    extra_env={"HOME_MANAGER_BACKUP_EXT": backup_ext},
                )
                applied.append("Home Manager")

            log(f"auto-update complete at {target_rev}")
            return 0
        finally:
            shutil.rmtree(build_tmpdir, ignore_errors=True)
            if applied:
                notify_update(config, target_rev, applied)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Periodic NixOS/Home Manager auto-updater")
    parser.add_argument("--config", required=True, help="Path to JSON configuration file")
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Check eligibility and CI status without building or applying",
    )
    args = parser.parse_args(argv)

    config = json.loads(Path(args.config).read_text(encoding="utf-8"))
    try:
        return run_auto_update(config, dry_run=args.dry_run)
    except (subprocess.CalledProcessError, urllib.error.URLError, OSError, RuntimeError, ValueError) as exc:
        log(f"error: {exc}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
