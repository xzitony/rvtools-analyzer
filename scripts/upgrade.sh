#!/bin/bash
# Updates the copy you use for real: switches to main, pulls, and runs install-app.sh if there is anything new.
#   scripts/upgrade.sh            does nothing when the installed app is already the latest main
#   scripts/upgrade.sh --force    rebuilds even then, and installs even if a custom solution fails its check
set -euo pipefail
cd "$(dirname "$0")/.."

# Everything runs from a function, so bash has read the whole script before the checkout or pull can replace it.
main() {
  case "${1:-}" in
    ""|--force) ;;
    *) echo "usage: scripts/upgrade.sh [--force]"; exit 1 ;;
  esac

  # Untracked files count too: a stray source file would be compiled into the app.
  if [ -n "$(git status --porcelain)" ]; then
    echo "✗ There are uncommitted changes — commit or stash them first:"
    git status --short
    exit 1
  fi

  echo "▸ Updating main…"
  git checkout --quiet main
  git pull --ff-only --quiet
  if [ "$(git rev-parse HEAD)" != "$(git rev-parse '@{upstream}')" ]; then
    echo "✗ Local main has commits that aren't on GitHub — not installing:"
    git log --oneline '@{upstream}..HEAD'
    exit 1
  fi

  # The build the installed app came from, e.g. "v1.0-212-gcacf6ed" ("-dirty" builds never count as current).
  local plist="/Applications/RVTools Analyzer.app/Contents/Info.plist" build="" installed=""
  build="$(/usr/libexec/PlistBuddy -c "Print :RVTABuild" "$plist" 2>/dev/null || true)"
  if [ -n "$build" ]; then installed="$(git rev-parse --verify --quiet "${build%-dirty}^{commit}" || true)"; fi

  if [ -n "$installed" ] && [ "$installed" = "$(git rev-parse HEAD)" ] && [ "$build" = "${build%-dirty}" ] && [ "${1:-}" != "--force" ]; then
    echo "✓ Already up to date ($build)"
    exit 0
  fi

  if [ "$installed" = "$(git rev-parse HEAD)" ]; then
    echo "▸ Rebuilding the same commit ($build)"
  elif [ -n "$installed" ]; then
    echo "▸ New since the installed build ($build):"
    git log --first-parent --format='  %h %s%n%w(0,10,10)%b' "$installed..HEAD" | sed '/^ *$/d'
  else
    echo "▸ No installed build to compare with"
  fi

  scripts/install-app.sh "$@"
  exit
}

main "$@"
