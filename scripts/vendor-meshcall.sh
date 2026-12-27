#!/usr/bin/env bash
# Copy MeshCall's Swift client into native/meshcall: the transport of Agents Anywhere v3 (remote
# control, app/DshIOS/Remote), one WebSocket carrying typed calls and streams, sealed end to end
# towards a computer where that is on. Its repository keeps the Swift package in a subfolder, which
# SwiftPM cannot name as a dependency, so the sources are kept here and compiled by the app (the
# MeshCall target in app/project.yml). They are MeshCall's own, unchanged.
#
# Run it again only to move to a newer release: change the version and commit below, run it, build,
# and go through docs/remote-control.md against a server of the version it belongs to.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/native/meshcall"

version="v0.5.2"
commit="d4b927a05187b0d9a75f6644f473df0682afc571"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git clone --quiet --depth 1 --branch "$version" https://github.com/t4wefan/meshcall.git "$work/meshcall"
got="$(git -C "$work/meshcall" rev-parse HEAD)"
if [ "$got" != "$commit" ]; then
  echo "meshcall $version is $got, not the pinned $commit" >&2
  exit 1
fi

rm -rf "$out"
mkdir -p "$out"
cp "$work/meshcall/meshcall-swift/Sources/MeshCall/"*.swift "$out/"
cp "$work/meshcall/LICENSE" "$out/LICENSE"
echo "native/meshcall: MeshCall $version ($commit)"
