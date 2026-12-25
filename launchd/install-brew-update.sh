#!/usr/bin/env bash
set -euo pipefail

# Brokkr · install/manage the brew-update LaunchAgent — runs ON THE MAC (BROKKR-192).
#
# Copies scripts/brew-update.sh and its helpers as committed at HEAD into
# ~/.local/lib/brokkr/brew-update/releases/<full-sha>/, renders the versioned plist
# into ~/Library/LaunchAgents/ and (re)bootstraps it in the per-user GUI domain.
#
# Usage:
#   ./launchd/install-brew-update.sh            install/refresh + enable the schedule
#   ./launchd/install-brew-update.sh run        install/refresh, then start a run now
#   ./launchd/install-brew-update.sh status     show whether the agent is loaded + last exit
#   ./launchd/install-brew-update.sh uninstall  bootout + remove the plist

LABEL="io.grimnir.brokkr.brew-update"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BROKKR_DIR="$(cd "$HERE/.." && pwd)"
SRC="$HERE/${LABEL}.plist"
DEST_DIR="$HOME/Library/LaunchAgents"
DEST="$DEST_DIR/${LABEL}.plist"
DOMAIN="gui/$(id -u)"
FILES=(
  scripts/brew-update.sh
  scripts/lib/private-env.sh
  scripts/lib/notify.sh
)
RELEASE_ROOT="$HOME/.local/lib/brokkr/brew-update/releases"
REV=""
RELEASE=""

[ "$(uname -s)" = "Darwin" ] || { echo "ERROR: launchd is macOS-only (this is $(uname -s))" >&2; exit 1; }

case "$HOME" in
  /*) ;;
  *) echo "ERROR: '$HOME' is not an absolute path" >&2; exit 1 ;;
esac
case "$HOME" in
  *[\#\&\\\<\>\"]*|*$'\n'*) echo "ERROR: '$HOME' contains a character that cannot be rendered into the plist" >&2; exit 1 ;;
esac

resolve_release() {
  REV="$(git -C "$BROKKR_DIR" rev-parse --verify HEAD 2>/dev/null)" \
    || { echo "ERROR: $BROKKR_DIR is not a git checkout with a HEAD" >&2; exit 1; }
  [[ "$REV" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || { echo "ERROR: unexpected HEAD revision '$REV'" >&2; exit 1; }
  local f
  for f in "${FILES[@]}"; do
    if ! git -C "$BROKKR_DIR" cat-file -e "$REV:$f" 2>/dev/null; then
      echo "ERROR: $f is not committed at $REV" >&2
      exit 1
    fi
    if ! git -C "$BROKKR_DIR" diff --quiet HEAD -- "$f"; then
      echo "ERROR: $f has uncommitted changes; commit them so the release is exactly $REV" >&2
      exit 1
    fi
  done
  RELEASE="$RELEASE_ROOT/$REV"
}

install_release() {
  local f tmp mode
  mkdir -p "$RELEASE/scripts/lib"
  for f in "${FILES[@]}"; do
    tmp="$(mktemp "$RELEASE/$f.XXXXXX")"
    if ! git -C "$BROKKR_DIR" show "$REV:$f" >"$tmp"; then
      rm -f "$tmp"
      echo "ERROR: cannot read $f at $REV" >&2
      exit 1
    fi
    mode=644
    [[ "$f" == "scripts/brew-update.sh" ]] && mode=755
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$RELEASE/$f"
  done
  echo "installed release → $RELEASE"
}

RENDER_CHANGED=0
render() {
  local tmp
  mkdir -p "$DEST_DIR" "$HOME/Library/Logs/brokkr"
  tmp="$DEST.new.$$"
  sed -e "s#__RELEASE__#${RELEASE}#g" -e "s#__HOME__#${HOME}#g" "$SRC" > "$tmp"
  chmod 644 "$tmp"
  if command -v plutil >/dev/null 2>&1 && ! plutil -lint "$tmp" >/dev/null; then
    rm -f "$tmp"; echo "ERROR: rendered plist is invalid" >&2; exit 1
  fi
  if [ -f "$DEST" ] && cmp -s "$tmp" "$DEST"; then
    rm -f "$tmp"; RENDER_CHANGED=0; echo "unchanged → $DEST"
  else
    mv -f "$tmp" "$DEST"; RENDER_CHANGED=1; echo "rendered → $DEST"
  fi
}

loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
job_state() { launchctl print "$DOMAIN/$LABEL" 2>/dev/null | awk -F' = ' '/^[[:space:]]*state = /{print $2; exit}'; }
refuse_if_running() {
  if [ "$(job_state)" = running ]; then
    echo "ERROR: $LABEL is running an update right now; retry when it has finished" >&2
    exit 1
  fi
}

bootstrap() {
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  launchctl bootstrap "$DOMAIN" "$DEST"
  launchctl enable "$DOMAIN/$LABEL"
  echo "bootstrapped $DOMAIN/$LABEL (weekly Sunday 11:00 local)"
}

case "${1:-install}" in
  install)   resolve_release; refuse_if_running; install_release; render; bootstrap ;;
  run)       resolve_release; refuse_if_running; install_release; render
             if [ "$RENDER_CHANGED" = 1 ] || ! loaded; then bootstrap; fi
             echo "starting a run now..."; launchctl kickstart "$DOMAIN/$LABEL"; echo "started — tail ~/Library/Logs/brokkr/brew-update.launchd.log; state in ~/.local/state/brokkr/brew-update.json" ;;
  status)    launchctl print "$DOMAIN/$LABEL" 2>/dev/null | grep -E 'state|last exit|program =' || echo "not loaded" ;;
  uninstall) launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true; rm -f "$DEST"; echo "removed $DEST (release copies under $RELEASE_ROOT are kept)" ;;
  *)         echo "usage: $0 {install|run|status|uninstall}" >&2; exit 2 ;;
esac
