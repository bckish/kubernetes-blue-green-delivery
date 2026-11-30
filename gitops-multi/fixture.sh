#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp/source" "$tmp/repo.git"; rm -f "$tmp/git_server.py" "$tmp/Dockerfile"; rmdir "$tmp"' EXIT
mkdir "$tmp/source"
cp -R release "$tmp/source/release"
git -C "$tmp/source" init -q -b candidate
git -C "$tmp/source" add release
git -C "$tmp/source" -c user.name=Local -c user.email=local@example.invalid commit -qm 'Initial synthetic release'
for stage in dev qa prod; do git -C "$tmp/source" branch "$stage"; done
sed 's/release: v1/release: v2/' release/configmap.yaml > "$tmp/source/release/configmap.yaml"
git -C "$tmp/source" add release
git -C "$tmp/source" -c user.name=Local -c user.email=local@example.invalid commit -qm 'Candidate synthetic release'
git clone -q --bare "$tmp/source" "$tmp/repo.git"
cp git_server.py Dockerfile "$tmp/"
docker build -t gitops-promotion-source:local "$tmp"
