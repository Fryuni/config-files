#!/usr/bin/env bash
set -euo pipefail

export CLOUDSDK_CORE_PROJECT=test GCE_IMAGE_BUCKET=staging
export hash_fixture=0123456789abcdfghijklmnpqrsvwxyz
nix() {
  echo "$*" >> calls
  if [[ $1 == eval ]]; then
    echo "/nix/store/$hash_fixture-google-compute-image"
  fi
}
gcloud() {
  echo "$*" >> calls
  case "$1 $2 $3" in
    "compute images list") echo "$current" ;;
    "compute images create") return "${create_status:-0}" ;;
  esac
}
export -f nix gcloud

current=$hash_fixture bash "$1" x86
grep -q 'x86_64-linux' calls
test "$(wc -l < calls)" -eq 2

for current in '' old; do
  : > calls
  export current
  bash "$1" arm64
  grep -q '^build .*aarch64-linux' calls
  grep -q "^compute images create .*--family=fj-bellows-arm64 --labels=nix_hash=$hash_fixture .*--architecture=ARM64" calls
  grep -q '^storage rm ' calls
done

: > calls
if create_status=1 bash "$1" x86; then exit 1; fi
grep -q '^compute images create .*--architecture=X86_64' calls
grep -q '^storage rm ' calls
