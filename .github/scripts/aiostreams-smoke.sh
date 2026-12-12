#!/usr/bin/env bash
# Smoke-test a pinned AIOStreams image update before update.yml may commit it.
#
# `nix flake check` and the host matrix prove the declaration evaluates and builds;
# they never pull the image, so a release that crashes on startup or cannot migrate
# its SQLite schema would otherwise reach main (and the fleet) untested. This runs
# the previous image once to initialise a data directory, then the new image
# against the same directory - the upgrade path a fleet deploy actually takes -
# and requires the configure page to answer. A failure fails the prepare job, and
# no update is committed.
set -euo pipefail

manifest_path="${AIOSTREAMS_MANIFEST:-features/services/aiostreams/manifest.json}"
port="${AIOSTREAMS_SMOKE_PORT:-13000}"
name="aiostreams-smoke"

say() { printf '%s\n' "$*"; }
fail() { printf '::error::%s\n' "$*" >&2; exit 1; }

image_of() {
  jq -r '"\(.upstream.repository):\(.upstream.tagPrefix)\(.version)@\(.digest)"' "$1"
}

[[ -f "$manifest_path" ]] || fail "Manifest $manifest_path not found; run from the checkout root."
new_image=$(image_of "$manifest_path")
[[ "$new_image" != "null" && -n "$new_image" ]] || fail "Could not derive an image reference from $manifest_path."

workdir=$(mktemp -d)
# A named volume, not a bind mount: the image runs as root, so its files would be
# root-owned in a runner-owned directory and the cleanup could not remove them.
volume="aiostreams-smoke-data"
secret=$(openssl rand -hex 32)

cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker volume rm -f "$volume" >/dev/null 2>&1 || true
  rm -rf "$workdir"
}
trap cleanup EXIT

run_image() {
  local image="$1"
  docker rm -f "$name" >/dev/null 2>&1 || true
  # Host networking with the app on the smoke port, matching production: a bridged
  # container is a different topology (and on the fleet host its egress is dropped
  # by the firewall's forward chain), so it would smoke-test the wrong thing.
  docker run -d --name "$name" \
    --network=host \
    -v "$volume:/app/data" \
    -e "BASE_URL=http://127.0.0.1:$port" \
    -e "PORT=$port" \
    -e "SECRET_KEY=$secret" \
    "$image" >/dev/null
}

wait_ready() {
  local label="$1"
  local attempt code
  for attempt in $(seq 1 45); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/stremio/configure" || true)
    case "$code" in
      200|302|307)
        say "$label answered /stremio/configure with HTTP $code after ${attempt} tries."
        return 0
        ;;
    esac
    sleep 2
  done
  docker logs --tail 50 "$name" >&2 || true
  fail "$label did not answer /stremio/configure within 90 seconds (last HTTP code: ${code:-none})."
}

# The previous pin is whatever the base commit carries; a first introduction has
# none, and then only the new image is smoked (against a fresh data directory).
old_image=""
old_manifest="$workdir/old-manifest.json"
if git show "HEAD:$manifest_path" > "$old_manifest" 2>/dev/null; then
  candidate=$(image_of "$old_manifest" || true)
  if [[ -n "$candidate" && "$candidate" != "null" && "$candidate" != "$new_image" ]]; then
    old_image="$candidate"
  fi
fi

docker volume rm -f "$volume" >/dev/null 2>&1 || true
docker volume create "$volume" >/dev/null

say "Pulling $new_image ..."
docker pull "$new_image" >/dev/null

if [[ -n "$old_image" ]]; then
  say "Initialising a data directory with the previous image ($old_image) ..."
  docker pull "$old_image" >/dev/null
  run_image "$old_image"
  wait_ready "Previous image"
  docker rm -f "$name" >/dev/null
  say "Starting the new image against the existing data directory (migration check) ..."
else
  say "No previous pin at HEAD; smoking the new image against a fresh data directory ..."
fi

run_image "$new_image"
wait_ready "New image"
say "✅ AIOStreams smoke test passed for $new_image."
