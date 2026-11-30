#!/usr/bin/env bash
# Checks scripts/server/update.sh end to end (ADR-048). CI runs it in the
# "docker" job, after the stack is up. It plays the VM's part against a
# throwaway registry (localhost:5000) and a bare repository standing in for
# GitHub, so it changes this checkout's git remote: run it only in CI or a
# throwaway clone, never on the VM.
set -euo pipefail
cd "$(dirname "$0")/../.."

repo=localhost:5000/beamhaven
docker run -d --rm --name ci-registry -p 127.0.0.1:5000:5000 registry:3 > /dev/null
git config user.email ci@example.invalid
git config user.name CI
git checkout --quiet -B main
rm -rf /tmp/beamhaven-origin.git
git init --quiet --bare /tmp/beamhaven-origin.git
# CI checks out a shallow copy; let it push that as the whole history.
git -C /tmp/beamhaven-origin.git config receive.shallowUpdate true
git push --quiet /tmp/beamhaven-origin.git main
git remote set-url origin /tmp/beamhaven-origin.git 2> /dev/null || git remote add origin /tmp/beamhaven-origin.git
echo "IMAGE_REPO=$repo" >> .env

step() { echo; echo "--- $*"; }
status() { cat backups/update/status.txt; }
expect_status() { status | grep -q "$1" || { echo "Expected status '$1', got: $(status)"; exit 1; }; }
expect_head() { [[ "$(git rev-parse HEAD)" == "$1" ]] || { echo "Expected HEAD $1, got $(git rev-parse HEAD)"; exit 1; }; }
healthy() { curl --fail --silent http://127.0.0.1:3000/api/health > /dev/null; }
# "Publish" the running images as a commit's, the way the publish job does.
publish() {
  local n
  for n in app ops; do
    docker tag "beamhaven-$n:local" "$repo-$n:$1"
    docker push --quiet "$repo-$n:$1" > /dev/null
  done
}
# A new commit on the stand-in GitHub's main, without touching this checkout.
# With a second argument, the commit also adds a (do-nothing) migration.
new_commit() {
  git fetch --quiet origin main
  local tree parent sha blob
  parent="$(git rev-parse FETCH_HEAD)"
  tree="$(git rev-parse "FETCH_HEAD^{tree}")"
  if [[ -n "${2:-}" ]]; then
    blob="$(echo 'SELECT 1;' | git hash-object -w --stdin)"
    tree="$(
      export GIT_INDEX_FILE=/tmp/beamhaven-ci-index
      git read-tree FETCH_HEAD
      git update-index --add --cacheinfo "100644,$blob,prisma/migrations/99999999999999_ci_only/migration.sql"
      git write-tree
    )"
  fi
  sha="$(git commit-tree "$tree" -p "$parent" -m "$1")"
  git push --quiet origin "$sha:refs/heads/main"
  echo "$sha"
}

first="$(git rev-parse HEAD)"

step "Updating by hand from published images"
publish "$first"
./scripts/server/update.sh
expect_status "Updated to"
healthy

step "Nothing new: --auto does nothing"
./scripts/server/update.sh --auto
expect_status "Up to date"

step "A new version whose images aren't published yet waits"
second="$(new_commit second)"
./scripts/server/update.sh --auto
expect_status "Waiting for"
expect_head "$first"

step "Once they are, --auto updates"
publish "$second"
./scripts/server/update.sh --auto
expect_head "$second"
expect_status "Updated to"
healthy

step "--rollback goes back, and --auto then leaves that version alone"
./scripts/server/update.sh --rollback
expect_head "$first"
healthy
./scripts/server/update.sh --auto
expect_status "Skipping"
expect_head "$first"

step "A version with a new migration waits for a person"
third="$(new_commit third with-migration)"
publish "$third"
./scripts/server/update.sh --auto
expect_status "Waiting for you"
expect_head "$first"

step "When an automatic update fails to start, it's undone by itself"
echo "AUTO_UPDATE_MIGRATIONS=yes" >> .env
# A website image that never becomes healthy, published as the third version's.
printf 'FROM beamhaven-app:local\nCMD ["node", "-e", "process.exit(1)"]\n' |
  docker build --quiet -t "$repo-app:$third" - > /dev/null
docker push --quiet "$repo-app:$third" > /dev/null
if ./scripts/server/update.sh --auto; then
  echo "Expected the update to fail"
  exit 1
fi
expect_status "failed and was undone"
expect_head "$first"
healthy

docker stop ci-registry > /dev/null
echo
echo "update.sh: all checks passed."
