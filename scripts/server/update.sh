#!/usr/bin/env bash
# Updates BeamHaven on the VM to the newest version on GitHub (ADR-048).
# Run on the VM from /opt/beamhaven:
#
#   ./scripts/server/update.sh              update now
#   ./scripts/server/update.sh --auto       for cron: update only if a newer
#                                           version is ready and safe to apply
#   ./scripts/server/update.sh --rollback   go back to the version before the
#                                           last update
#   ./scripts/server/update.sh --build      update now, building the images
#                                           here instead of downloading them
#
# Every update:
# 1. Takes a backup (database and photos), so a bad update can be undone.
# 2. Moves the code to the newest commit on main (refuses if files were
#    edited here).
# 3. Gets the images for that commit. If IMAGE_REPO is set in .env, it
#    downloads the ones GitHub built after CI passed (only the parts that
#    changed). Otherwise it builds them here, as before.
# 4. Restarts. The "migrate" step updates the database tables first; the
#    website only starts once that has worked, and the command waits until
#    it reports healthy.
# 5. Keeps the images of this version and the one before (for --rollback),
#    and clears out older ones so the disk doesn't fill up.
#
# --auto never applies an update whose database changes (new migrations)
# unless AUTO_UPDATE_MIGRATIONS=yes is in .env: those wait for you to run
# update.sh yourself. If an automatic update fails, it goes back to the
# previous version by itself, and skips that commit until a newer one arrives.
#
# What it last did is in backups/update/status.txt.
set -euo pipefail

# Everything is inside main(), so bash has read the whole script before
# step 2 can replace this file with a newer copy.
main() {
  cd "$(dirname "$0")/../.."

  mode="now"
  case "${1:-}" in
    "") ;;
    --auto) mode="auto" ;;
    --rollback) mode="rollback" ;;
    --build) mode="build" ;;
    *)
      echo "Unknown option: $1 (use --auto, --rollback or --build)" >&2
      exit 2
      ;;
  esac

  state_dir="backups/update"
  mkdir -p "$state_dir" backups/status

  # Only one update at a time (cron and you could otherwise overlap).
  exec 9> "$state_dir/lock"
  if ! flock -n 9; then
    say "Another update is already running. Try again in a few minutes."
    [[ "$mode" == "auto" ]] && exit 0
    exit 1
  fi

  image_repo="$(setting IMAGE_REPO)"
  if [[ "$mode" == "build" ]]; then image_repo=""; fi

  case "$mode" in
    rollback) rollback ;;
    auto) auto_update ;;
    *) update_now ;;
  esac
}

setting() { sed -nE "s/^$1=(.*)$/\1/p" .env 2>/dev/null | tail -n 1; }
say() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
# note: only into status.txt (so cron's log stays quiet when nothing happens).
# status: there and on screen.
note() { say "$*" > "$state_dir/status.txt"; }
status() {
  note "$*"
  echo "$*" >&2
}
short() { git rev-parse --short "$1"; }

# Both images for a commit exist in the registry (CI pushes them only after
# all its checks pass).
# (This only asks the registry; nothing is downloaded.)
image_ready() {
  docker buildx imagetools inspect "$image_repo-app:$1" > /dev/null 2>&1 &&
    docker buildx imagetools inspect "$image_repo-ops:$1" > /dev/null 2>&1
}

fetch_main() {
  if ! git fetch --quiet origin main; then
    status "Couldn't reach GitHub (git fetch failed). Nothing was changed."
    exit 1
  fi
  git rev-parse FETCH_HEAD
}

update_now() {
  local target
  target="$(fetch_main)"
  if [[ -n "$image_repo" ]] && ! image_ready "$target"; then
    status "There are no images for $(short "$target") yet. Nothing was changed."
    echo "GitHub builds them after CI passes (about 10 minutes after merging). Check the"
    echo "Actions tab on GitHub. To build here instead:  ./scripts/server/update.sh --build"
    exit 1
  fi
  deploy "$target" || exit 1
}

auto_update() {
  if [[ -z "$image_repo" ]]; then
    status "Automatic updates need IMAGE_REPO in .env (see DEPLOYMENT.md). Nothing was changed."
    exit 1
  fi
  local current target
  current="$(git rev-parse HEAD)"
  target="$(fetch_main)"
  if [[ "$current" == "$target" ]]; then
    note "Up to date ($(short "$current"))."
    exit 0
  fi
  if [[ "$(cat "$state_dir/skip" 2> /dev/null)" == "$target" ]]; then
    note "Skipping $(short "$target"): it failed or was rolled back before. Run update.sh yourself once it's fixed, or wait for a newer version."
    exit 0
  fi
  if ! image_ready "$target"; then
    note "Waiting for $(short "$target"): its images aren't on GitHub yet (CI may still be running, or it failed)."
    exit 0
  fi
  if ! git diff --quiet "$current" "$target" -- prisma/migrations &&
    [[ "$(setting AUTO_UPDATE_MIGRATIONS)" != "yes" ]]; then
    note "Waiting for you: $(short "$target") changes the database. Run ./scripts/server/update.sh yourself."
    exit 0
  fi

  say "Updating automatically to $(short "$target")."
  local result=0
  deploy "$target" || result=$?
  if [[ "$result" == 0 ]]; then exit 0; fi

  # 1 means it stopped before changing anything (say the backup failed), so
  # there's nothing to undo, and the next run tries again.
  if [[ "$result" == 1 ]]; then exit 1; fi
  echo "$target" > "$state_dir/skip"
  say "The update failed, so going back to $(short "$current")."
  if switch_to "$current"; then
    status "Automatic update to $(short "$target") failed and was undone. Still on $(short "$current"). See backups/update/update.log."
  else
    status "Automatic update to $(short "$target") failed, and going back didn't work either. BeamHaven may be down: run ./scripts/server/update.sh --rollback and paste the output to Claude."
  fi
  exit 1
}

# Backup, move the code, get the images, restart. Returns 1 if it stopped
# before changing anything, 2 if it failed after (the caller may roll back).
# Callers use "deploy || ...", which turns off set -e in here, so every step
# that matters checks its own result.
deploy() {
  local target="$1" before
  before="$(git rev-parse HEAD)"

  echo "== 1/4 Taking a backup first"
  if ! ./scripts/server/backup.sh; then
    status "The backup failed, so nothing was changed. Paste the output above to Claude."
    return 1
  fi

  echo "== 2/4 Moving to the newest version"
  if ! git merge --ff-only --quiet "$target"; then
    status "Couldn't move the code to $(short "$target") (were files edited on the VM? see 'git status'). Nothing else was changed."
    return 1
  fi
  if [[ "$before" == "$target" ]]; then
    echo "Already on $(short "$target"). Restarting anyway, in case the last update stopped halfway."
  else
    echo "Updating from $(short "$before") to $(short "$target"):"
    git log --oneline "$before..$target"
  fi
  # Remembered first, so --rollback works even if the restart fails.
  if [[ "$before" != "$target" ]]; then echo "$before" > "$state_dir/previous"; fi

  echo "== 3/4 Getting the new version and restarting"
  if ! start_version "$target"; then
    status "Version $(short "$target") didn't start. The previous one was $(short "$before")."
    echo "Logs:          docker compose logs --tail 100 migrate app worker"
    echo "To go back:    ./scripts/server/update.sh --rollback"
    return 2
  fi
  echo "$target" > "$state_dir/current"

  echo "== 4/4 Tidying up old images"
  tidy_images
  docker compose ps
  status "Updated to $(short "$target")."
}

# Make beamhaven-app:local and beamhaven-ops:local (the names Compose uses)
# point at the images for a commit, then (re)start everything.
start_version() {
  local sha="$1" name
  if [[ -n "$image_repo" ]]; then
    for name in app ops; do
      # Already here (for example when rolling back): no download needed.
      docker image inspect "$image_repo-$name:$sha" > /dev/null 2>&1 ||
        docker pull --quiet "$image_repo-$name:$sha" > /dev/null || return 1
      docker tag "$image_repo-$name:$sha" "beamhaven-$name:local"
    done
    docker compose up -d --no-build --wait --wait-timeout 300 || return 1
  else
    docker compose up -d --build --wait --wait-timeout 900 || return 1
  fi
  # A local name for this version's images, so --rollback can use them.
  for name in app ops; do docker tag "beamhaven-$name:local" "beamhaven-$name:$sha"; done
}

# Code and images back to an earlier commit. The database is left alone.
switch_to() {
  local sha="$1"
  git reset --keep --quiet "$sha" || return 1
  # Without a registry, the images come from the local tags kept by
  # start_version, or are rebuilt from the code if they were tidied away.
  if [[ -z "$image_repo" ]] &&
    docker image inspect "beamhaven-app:$sha" "beamhaven-ops:$sha" > /dev/null 2>&1; then
    docker tag "beamhaven-app:$sha" beamhaven-app:local
    docker tag "beamhaven-ops:$sha" beamhaven-ops:local
    docker compose up -d --no-build --wait --wait-timeout 300 || return 1
  else
    start_version "$sha" || return 1
  fi
  echo "$sha" > "$state_dir/current"
}

rollback() {
  local previous current
  if [[ ! -s "$state_dir/previous" ]]; then
    echo "There's no earlier version recorded yet (it's recorded from the first update with this script on)." >&2
    echo "See 'If an update goes wrong' in DEPLOYMENT.md." >&2
    exit 1
  fi
  previous="$(cat "$state_dir/previous")"
  current="$(git rev-parse HEAD)"
  if [[ "$previous" == "$current" ]]; then
    echo "Already on the previous version ($(short "$previous"))."
    exit 0
  fi
  echo "Going back from $(short "$current") to $(short "$previous"). The database is not changed."
  if ! switch_to "$previous"; then
    status "Going back to $(short "$previous") didn't work. Paste the output above to Claude."
    exit 1
  fi
  # Automatic updates leave the bad version alone until a newer one arrives.
  echo "$current" > "$state_dir/skip"
  docker compose ps
  status "Rolled back to $(short "$previous") (from $(short "$current"))."
  echo
  echo "If $(short "$current") had changed the database, also restore the backup taken"
  echo "just before it: see BACKUP_AND_RECOVERY.md. When the fix is merged, run update.sh."
}

# Keeps the images of the current and previous versions; removes older ones.
tidy_images() {
  local keep=() ref
  for ref in "$state_dir/current" "$state_dir/previous"; do
    if [[ -s "$ref" ]]; then keep+=("$(cat "$ref")"); fi
  done
  { docker image ls --format '{{.Repository}}:{{.Tag}}' |
    grep -E "^(beamhaven-(app|ops)|${image_repo:-none}-(app|ops)):[0-9a-f]{40}$" || true; } |
    while read -r ref; do
      [[ " ${keep[*]} " == *" ${ref##*:} "* ]] || docker image rm "$ref" > /dev/null || true
    done
  docker image prune -f > /dev/null || true
}

main "$@"
exit
