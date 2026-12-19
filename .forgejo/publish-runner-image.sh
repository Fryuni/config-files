#!/usr/bin/env bash
set -euo pipefail

case "$1" in
  x86)   system=x86_64-linux; architecture=X86_64 ;;
  arm64) system=aarch64-linux; architecture=ARM64 ;;
  *) exit 2 ;;
esac
family="fj-bellows-$1"
attr=".#packages.$system.fj-bellows-image"
: "${CLOUDSDK_CORE_PROJECT:?Set the worker project}" "${GCE_IMAGE_BUCKET:?Set the staging bucket name}"

# Use the Nix output hash so unrelated pushes skip even the disk build.
out=$(nix eval --raw "$attr.outPath")
hash=${out#/nix/store/}
hash=${hash%%-*}
[[ $hash =~ ^[0-9a-z]{32}$ ]]
current=$(gcloud compute images list --no-standard-images \
  --filter="family=$family AND status=READY" --sort-by='~creationTimestamp' \
  --limit=1 --format='value(labels.nix_hash)')
if [[ $hash == "$current" ]]; then
  echo "$family already has $hash"
  exit 0
fi

nix build --no-link "$attr"
# A rollback can publish the same hash again under a fresh family member.
name="$family-$(date -u +%Y%m%d%H%M%S)-${hash:0:12}"
object="gs://$GCE_IMAGE_BUCKET/$name.tar.gz"
gcloud storage cp "$out"/*.raw.tar.gz "$object"
trap 'gcloud storage rm "$object"' EXIT
gcloud compute images create "$name" --family="$family" --labels="nix_hash=$hash" \
  --architecture="$architecture" --guest-os-features=UEFI_COMPATIBLE,GVNIC \
  --storage-location=us-central1 --source-uri="$object"
