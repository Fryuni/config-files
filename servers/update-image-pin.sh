#!/usr/bin/env nix-shell
#!nix-shell -i bash -p skopeo git gnused
# shellcheck shell=bash
# Re-pin a container image in a Nix file to the digest its tag currently points at.
#
# Usage: servers/update-image-pin.sh <file> <tag>
#
# The file must hold exactly one `<image>@sha256:<digest>` reference. A changed
# pin is committed, like the overlay updaters, so `just update` can run it in CI.
set -euo pipefail

[[ $# -eq 2 ]] || {
  echo "usage: $0 <file> <tag>" >&2
  exit 2
}
file=$1
tag=$2

mapfile -t pins < <(grep -oE '[a-z0-9./_-]+@sha256:[0-9a-f]{64}' "$file")
if [[ ${#pins[@]} -ne 1 ]]; then
  echo "Expected exactly one image pin in $file, found ${#pins[@]}" >&2
  exit 1
fi
current=${pins[0]}
image=${current%@*}

digest=$(skopeo inspect --format '{{.Digest}}' "docker://$image:$tag")
if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "Registry returned an invalid digest for $image:$tag: $digest" >&2
  exit 1
fi

if [[ "$current" == "$image@$digest" ]]; then
  echo "$image already matches :$tag"
  exit 0
fi

sed -i "s|$current|$image@$digest|" "$file"
old=${current##*@sha256:}
# Leave no uncommitted pin behind: the next run would report it as up to date.
git commit --quiet -m "${image##*/}: ${old:0:12} -> ${digest:7:12}" -- "$file" || {
  git checkout --quiet -- "$file"
  exit 1
}
echo "$image: ${old:0:12} -> ${digest:7:12}"
