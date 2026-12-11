#!/usr/bin/env bash
#
# Publish the post-release screenshots into git, one folder per version:
#
#   1. Amend the release tag (console-operator-X.Y.Z) with a commit that adds
#      screenshots/X.Y.Z/ and re-points the README's Screenshot links to that
#      version, so browsing the repo at that tag shows exactly that version's
#      UI. Moving the tag is safe: the chart is consumed from the GitHub
#      release .tgz and the Pages helm index, never from the tag's git tree.
#   2. Publish the same set on main under screenshots/X.Y.Z/. Main keeps the
#      whole history — one folder per released version — and the README's
#      "Currently showing" links are bumped to the latest release only.
#      Publishing an older version's set (backfill) adds its folder without
#      touching the README.
#
# Intended to run in the post-release workflow, inside a full checkout
# (fetch-depth: 0) with the screenshots in smoketest/artifacts/.
#
# Usage:
#   ./smoketest/publish-screenshots.sh [VERSION]   # empty = latest released
set -euo pipefail

V="${1:-}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."

HELM_REPO_NAME="streamshub-console-community"
TAG_PREFIX="console-operator-"

log() { printf '\n\033[1;34m== %s ==\033[0m\n' "$*"; }

if [ -z "${V}" ]; then
  V="$(helm search repo "${HELM_REPO_NAME}/console-operator" --versions 2>/dev/null | awk 'NR==2{print $2}')"
fi
[ -n "${V}" ] || { echo "Could not determine the released chart version" >&2; exit 1; }
TAG="${TAG_PREFIX}${V}"

if ! ls smoketest/artifacts/console-*.png >/dev/null 2>&1; then
  echo "No screenshots found in smoketest/artifacts/ - nothing to publish" >&2
  exit 1
fi

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

# The fresh screenshots must survive every git ref switch below, so keep the
# authoritative copy outside the working tree. The checkout this script runs
# in contains files under smoketest/artifacts/ that some commits track (they
# were committed by accident before the path was gitignored); the smoke test
# overwrites them, and a dirty or colliding working tree makes `git checkout`
# abort. clean_worktree() reverts tracked modifications before each switch —
# nothing of value is lost, the shots live in STASH_DIR.
STASH_DIR="$(mktemp -d)"
cp smoketest/artifacts/console-*.png "${STASH_DIR}/"

clean_worktree() {
  git checkout -- . >/dev/null 2>&1 || true
}

# Idempotent README maintenance. Links are relative so the same README
# renders both on main and inside every amended tag - each ref carries a
# screenshots/ tree (main: all versions; tag: just its own).
update_readme() {
  if ! grep -q '^## Screenshots' README.md; then
    {
      printf '\n## Screenshots\n\n'
      printf 'Currently showing: console-operator %s\n\n' "${V}"
      printf 'How this chart version renders, captured automatically by the\n'
      printf '[post-release smoke test](.github/workflows/post-release.yml):\n\n'
      printf '![Overview](screenshots/%s/console-overview.png)\n\n' "${V}"
      printf '![Topics](screenshots/%s/console-topics.png)\n\n' "${V}"
      printf '![Kafka users](screenshots/%s/console-users.png)\n\n' "${V}"
      printf '![Kafka nodes](screenshots/%s/console-nodes.png)\n\n' "${V}"
      printf '![Consumer groups](screenshots/%s/console-groups.png)\n' "${V}"
    } >> README.md
  fi
  # Migrate links from the pre-versioned flat layout, then re-point any
  # other version's links to ${V}.
  sed -i "s#screenshots/console-#screenshots/${V}/console-#g" README.md
  sed -i "s#screenshots/[0-9][0-9A-Za-z.-]*/console-#screenshots/${V}/console-#g" README.md
  sed -i "s#^Currently showing: console-operator .*#Currently showing: console-operator ${V}#" README.md
  git add README.md
}

install_shots() {
  mkdir -p "screenshots/${V}"
  cp "${STASH_DIR}"/console-*.png "screenshots/${V}/"
  git add "screenshots/${V}"
}

# --- 1. Amend the release tag -------------------------------------------------
log "Publishing ${V} screenshots to tag ${TAG}"

clean_worktree
git fetch origin "refs/tags/${TAG}:refs/tags/${TAG}"
git checkout --quiet --detach "${TAG}"
update_readme
install_shots
if ! git diff --cached --quiet; then
  git commit -q -m "docs: add Console screenshots for ${V}"
  git tag -f "${TAG}" HEAD
  git push --force origin "refs/tags/${TAG}"
  echo "Tag ${TAG} now carries its screenshots (screenshots/${V}/)"
else
  echo "Tag ${TAG} already carries these screenshots"
fi

# --- 2. Publish the set on main ------------------------------------------------
log "Publishing ${V} screenshots to main"

clean_worktree
git checkout --quiet -B main origin/main
LATEST="$(helm search repo "${HELM_REPO_NAME}/console-operator" --versions 2>/dev/null | awk 'NR==2{print $2}')"
install_shots
if [ -z "${LATEST}" ] || [ "${V}" = "${LATEST}" ]; then
  echo "${V} is the latest release - bumping the README links"
  update_readme
else
  echo "${V} is not the latest release (${LATEST}) - adding its folder only, README untouched"
fi
if ! git diff --cached --quiet; then
  git commit -q -m "docs: add Console screenshots for ${V}"
  # Retry with rebase: the sync workflow or another post-release run can
  # push to main between our fetch and push.
  pushed=false
  for attempt in 1 2 3; do
    if git push origin main; then pushed=true; break; fi
    echo "Push to main failed (attempt ${attempt}/3) - rebasing and retrying..."
    git fetch origin main
    git rebase origin/main
  done
  if [ "${pushed}" != "true" ]; then
    echo "Could not push screenshots to main after 3 attempts" >&2
    exit 1
  fi
  echo "main now carries screenshots/${V}/"
else
  echo "main already carries these screenshots"
fi

# Put the fresh shots back for the workflow's artifact-upload step, which
# runs after this one and archives smoketest/artifacts/.
cp "${STASH_DIR}"/console-*.png smoketest/artifacts/
rm -rf "${STASH_DIR}"

echo "Screenshots for ${V} published."
