#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p python3 git
"""Update the Horizon launcher package from GitHub or Horizon's download mirror."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import urllib.error
import urllib.request

ASSET_NAME = "horizon-launcher-linux-x86_64.tar.gz"
GITHUB_RELEASES_URL = "https://api.github.com/repos/horizon-rust/horizon/releases?per_page=20"
MIRROR_URLS = (
    "https://dl.playhorizon.dev/releases.json",
    "https://dl.playhorizon.dev/launchers.json",
)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def output(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


def replace_once(pattern, replacement, text):
    result, count = re.subn(pattern, lambda _: replacement, text, flags=re.MULTILINE)
    if count != 1:
        raise ValueError(f"Expected exactly one match for {pattern!r}, found {count}")
    return result


def fetch_json(url, headers=None):
    request = urllib.request.Request(url, headers=headers or {"User-Agent": "horizon-launcher-nix-updater"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def probe_downloadable(url):
    opener = urllib.request.build_opener(_NoRedirect)
    request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "horizon-launcher-nix-updater"})
    try:
        with opener.open(request, timeout=15) as response:
            return 200 <= response.status < 400
    except urllib.error.HTTPError as err:
        return 200 <= err.code < 400
    except urllib.error.URLError:
        return False


def extract_launcher_releases(releases, source_rank):
    found = []
    for release in releases:
        if release.get("draft"):
            continue
        tag = release.get("tag_name", "")
        if not tag.startswith("launcher@"):
            continue
        asset = next((a for a in release.get("assets", []) if a.get("name") == ASSET_NAME), None)
        if not asset or not asset.get("browser_download_url"):
            continue
        published = release.get("published_at") or ""
        found.append((published, source_rank, tag.removeprefix("launcher@"), asset["browser_download_url"]))
    return found


def latest_launcher_release():
    candidates = []

    github_headers = {"Accept": "application/vnd.github+json", "User-Agent": "horizon-launcher-nix-updater"}
    if token := os.environ.get("GITHUB_TOKEN"):
        github_headers["Authorization"] = f"Bearer {token}"
    try:
        github_releases = fetch_json(GITHUB_RELEASES_URL, headers=github_headers)
        for candidate in extract_launcher_releases(github_releases, source_rank=1):
            # GitHub API can return releases while public asset downloads 404.
            if probe_downloadable(candidate[3]):
                candidates.append(candidate)
                break
    except (urllib.error.URLError, ValueError):
        pass

    for mirror_url in MIRROR_URLS:
        try:
            mirror_releases = fetch_json(mirror_url)
            candidates.extend(extract_launcher_releases(mirror_releases, source_rank=0))
        except urllib.error.HTTPError as err:
            if err.code != 404:
                raise
        except (urllib.error.URLError, ValueError):
            pass

    if not candidates:
        raise ValueError("No downloadable Horizon launcher Linux release found")

    candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
    _, _, version, url = candidates[0]
    return version, url


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-commit", action="store_true", help="leave the update uncommitted")
    args = parser.parse_args()

    repo = Path(__file__).resolve().parents[2]
    os.chdir(repo)

    package_path = Path("overlay/packages/horizon-launcher.nix")
    icon_path = Path("overlay/packages/horizon-launcher/horizon.svg")
    original = package_path.read_bytes()
    package = original.decode()

    versions = re.findall(r'^  version = "([^"]+)";$', package, re.MULTILINE)
    urls = re.findall(r'^      url = "([^"]+)";$', package, re.MULTILINE)
    if len(versions) != 1 or len(urls) != 1:
        raise ValueError("Expected exactly one version and url in horizon-launcher.nix")
    current_version, current_url = versions[0], urls[0]

    version, url = latest_launcher_release()
    if version == current_version and url == current_url:
        print(f"Horizon launcher {version} is already current; nothing to update.")
        return

    if not args.no_commit and output("git", "status", "--porcelain", "--", str(package_path)):
        raise ValueError("horizon-launcher.nix has local changes; use --no-commit to preserve them for review")

    print(f"Updating Horizon launcher {current_version} -> {version}", flush=True)
    fetched = json.loads(output("nix", "store", "prefetch-file", "--json", "--hash-type", "sha256", url))
    updated = replace_once(r'^  version = "[^"]+";$', f'  version = "{version}";', package)
    updated = replace_once(r'^      url = "[^"]+";$', f'      url = "{url}";', updated)
    updated = replace_once(r'^      hash = "[^"]+";$', f'      hash = "{fetched["hash"]}";', updated)

    system = output("nix", "eval", "--raw", "--impure", "--expr", "builtins.currentSystem")
    with tempfile.TemporaryDirectory(prefix="update-horizon-launcher-") as temp:
        temp_dir = Path(temp)
        candidate = temp_dir / "horizon-launcher.nix"
        candidate.write_text(updated)
        (temp_dir / "horizon-launcher").mkdir()
        shutil.copyfile(icon_path, temp_dir / "horizon-launcher/horizon.svg")
        subprocess.check_call([
            "nix", "build", "--no-link", "--impure", "--expr",
            "{ repo, package, system }: (builtins.getFlake repo).legacyPackages.${system}.callPackage package {}",
            "--argstr", "repo", str(repo),
            "--argstr", "package", str(candidate),
            "--argstr", "system", system,
        ])
        if package_path.read_bytes() != original:
            raise ValueError("horizon-launcher.nix changed while the update was running; leaving it untouched")
        shutil.copyfile(candidate, package_path)

    if not args.no_commit:
        subprocess.check_call(["git", "add", "--", str(package_path)])
        subprocess.check_call([
            "git", "commit", "-m", f"horizon-launcher: {current_version} -> {version}", "--", str(package_path),
        ])
    print(f"Updated Horizon launcher to {version}.")


if __name__ == "__main__":
    main()
