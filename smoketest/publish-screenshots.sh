#!/usr/bin/env bash
#
# Publish the post-release screenshots into git:
#
#   1. Amend the release tag (console-operator-X.Y.Z) with a commit that adds
#      screenshots/ plus a README "Screenshots" section, so browsing the repo
#      at that tag shows how that version rendered. Moving the tag is safe:
#      the chart is consumed from the GitHub release .tgz and the Pages helm
#      index, never from the tag's git tree.
#   2. Mirror the same set on main, so the README always renders the latest
#      released version's screenshots. Only done when the version being
#      published is the latest release — re-running an older version's
#      post-release test never downgrades main.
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

# Idempotent README section with relative links, so it renders both on main
# and inside every amended tag - each ref carries its own screenshots/.
ensure_readme_section() {
  if ! grep -q '^## Screenshots' README.md; then
    {
      printf '\n## Screenshots\n\n'
      printf 'How this chart version renders, captured automatically by the\n'
      printf '[post-release smoke test](.github/workflows/post-release.yml):\n\n'
      printf '![Overview](screenshots/console-overview.png)\n\n'
      printf '![Topics](screenshots/console-topics.png)\n\n'
      printf '![Kafka users](screenshots/console-users.png)\n\n'
      printf '![Kafka nodes](screenshots/console-nodes.png)\n\n'
      printf '![Consumer groups](screenshots/console-groups.png)\n'
    } >> README.md
  fi
}

install_shots() {
  rm -rf screenshots
  mkdir screenshots
  cp smoketest/artifacts/console-*.png screenshots/
  ensure_readme_section
  git add screenshots README.md
}

# --- 1. Amend the release tag -------------------------------------------------
log() { printf '\n\033[1;34m== %s ==\033[0m\n' "$*"; }

log "Publishing screenshots for ${V}"

git fetch origin "refs/tags/${TAG}:refs/tags/${TAG}"
git checkout --quiet --detach "${TAG}"
install_shots
if ! git diff --cached --quiet; then
  git commit -q -m "docs: add Console screenshots for ${V}"
  git tag -f "${TAG}" HEAD
  git push --force origin "refs/tags/${TAG}"
  echo "Tag ${TAG} now carries its screenshots"
else
  echo "Tag ${TAG} already carries these screenshots"
fi

# --- 2. Mirror the latest set on main ------------------------------------------
git checkout --quiet -B main origin/main
LATEST="$(helm search repo "${HELM_REPO_NAME}/console-operator" --versions 2>/dev/null | awk 'NR==2{print $2}')"
if [ -z "${LATEST}" ] || [ "${V}" = "${LATEST}" ]; then
  install_shots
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
    echo "main now carries the ${V} screenshots"
  else
    echo "main already carries these screenshots"
  fi
else
  echo "${V} is not the latest release (${LATEST}) - leaving main's screenshots untouched"
fi

echo "Screenshots published to ${TAG} (tag) and main (if latest)."
