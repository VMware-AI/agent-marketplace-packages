#!/usr/bin/env bash
# uninstall.sh — remove DeepSeek Harness (dsh) deployed by install.sh
#
# Reads state.json, removes the deployed tree, then deletes the state file.
# Refuses to remove anything if no state file exists.
#
# The harness home ($DSH_HOME, default ~/.dsh) holds user state — sessions,
# logs, profiles and the rendered credential file. It is NOT removed here:
# it can contain work the user wants to keep, and the credential file in it
# may have been written by the platform rather than by this installer. The
# deployer's own uninstall path (agentpkg uninstall) stops the systemd unit
# before calling this script.

set -euo pipefail

AGENT="deepseek-harness"
SOURCE_TREE="upstream"
VERSION="0.2.2-rc.3"

TARGET_ROOT="${AGENT_MARKETPLACE_TARGET_ROOT:-$HOME/.local}"
STATE_DIR="$TARGET_ROOT/state"
STATE_FILE="$STATE_DIR/deepseek-harness.state.json"
DSH_HOME="${DSH_HOME:-$HOME/.dsh}"

fail() { echo "[$AGENT/$VERSION] FAIL: $*" >&2; exit 1; }

if [[ "$(id -u)" -eq 0 ]]; then
  fail "must not run as root"
fi

if [[ ! -f "$STATE_FILE" ]]; then
  echo "[$AGENT/$VERSION] no state file at $STATE_FILE — nothing to do"
  exit 0
fi

RECORDED_VERSION=$(jq -r '.version' "$STATE_FILE")
RECORDED_SOURCE=$(jq -r '.source' "$STATE_FILE")

if [[ "$RECORDED_VERSION" != "$VERSION" || "$RECORDED_SOURCE" != "$SOURCE_TREE" ]]; then
  fail "state file records version=$RECORDED_VERSION source=$RECORDED_SOURCE, but this uninstall script targets $VERSION/$SOURCE_TREE — refusing to act."
fi

DEPLOY_ROOT=$(jq -r '.deploy_root' "$STATE_FILE")

# Remove the symlink under $TARGET_ROOT/bin first (it lives outside DEPLOY_ROOT).
TARGET_LINK="$TARGET_ROOT/bin/dsh"
if [[ -L "$TARGET_LINK" || -f "$TARGET_LINK" ]]; then
  rm -f "$TARGET_LINK"
  echo "  removed link: $TARGET_LINK"
fi

# Wipe the whole deploy_root tree. install.sh places every payload file
# under $DEPLOY_ROOT, so a single rm -rf is the authoritative cleanup —
# iterating state.json.installed_files leaves the parent dirs behind as
# empty cruft. The per-file list is still written to state.json for
# auditability but uninstall doesn't trust it as the source of truth.
echo "[$AGENT/$VERSION] removing deploy_root: $DEPLOY_ROOT"
if [[ -d "$DEPLOY_ROOT" ]]; then
  rm -rf "$DEPLOY_ROOT"
fi

# Walk up the parent chain under TARGET_ROOT and rmdir anything that's now
# empty. We do this depth-first so child empties before parents (rmdir fails
# on non-empty dirs, hence the silent ||true). Stop at TARGET_ROOT itself —
# we never delete the user's install root.
parent="$(dirname "$DEPLOY_ROOT")"
while [[ "$parent" != "$TARGET_ROOT" && "$parent" != "/" && "$parent" != "." ]]; do
  if [[ -d "$parent" ]] && [[ -z "$(ls -A "$parent" 2>/dev/null)" ]]; then
    rmdir "$parent" 2>/dev/null || break
    echo "  removed empty dir: $parent"
  else
    break
  fi
  parent="$(dirname "$parent")"
done

rm -f "$STATE_FILE"
echo "[$AGENT/$VERSION] state file removed: $STATE_FILE"

# The no-auth plugin is installed next to the rendered patch (the harness
# home), not under DEPLOY_ROOT, so it needs its own removal. It is ours, so
# removing it does not touch any user state.
if [[ -f "$DSH_HOME/no-auth.mjs" ]]; then
  rm -f "$DSH_HOME/no-auth.mjs"
  echo "  removed plugin: $DSH_HOME/no-auth.mjs"
fi

echo "[$AGENT/$VERSION] uninstall complete"
echo "[$AGENT/$VERSION] note: the harness home ($DSH_HOME, default ~/.dsh) was left in place"
exit 0
