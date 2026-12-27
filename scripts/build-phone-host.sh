#!/usr/bin/env bash
# Build engine/plugins/ios-phone-host/host.mjs: the thread that lets the user's own computer
# reach the conversations on this phone through Agents Anywhere 3 (docs/remote-control.md).
# It is our own source, scripts/phone-host/src, packed into one file with
#
# - MeshCall (MIT), the connection and its end-to-end encryption;
# - @anywhere-labs/aap (MIT), the protocol of the conversations. It is not on npm: the
#   Agents Anywhere repository keeps its package;
# - parts of dsh-agent-bridge (MIT), which turn DSH's conversations into that protocol.
#
# The output is committed, so neither a local build nor Xcode Cloud runs this, and the app
# never fetches any of it. Run it after changing the source, or to move to newer versions:
# change scripts/phone-host/package.json and its lock file, or the commit below, rebuild,
# and go through the checks in CLAUDE.md. A bridge that says something new in Chinese only
# stops the build (build.mjs).
set -euo pipefail
# dsh-agent-bridge 1.2.1
bridge="025f9e2402aded4ace7e853d830619d78166f66e"
root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/engine/plugins/ios-phone-host/host.mjs"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git init --quiet "$work/bridge"
git -C "$work/bridge" fetch --quiet --depth 1 https://github.com/anywhere-labs/dsh-agent-bridge.git "$bridge"
git -C "$work/bridge" -c advice.detachedHead=false checkout --quiet FETCH_HEAD

mkdir "$work/tools"
cp "$root/scripts/phone-host/package.json" "$root/scripts/phone-host/package-lock.json" "$work/tools/"
npm ci --silent --no-audit --no-fund --ignore-scripts --prefix "$work/tools" >/dev/null
node "$root/scripts/phone-host/build.mjs" "$work/tools/node_modules/esbuild/lib/main.js" \
  "$work/bridge/src" "$work/tools/node_modules" "$out"
echo "phone host: $out ($(wc -c < "$out" | tr -d ' ') bytes)"
