#!/usr/bin/env bash
# install.sh — install DeepSeek Harness (dsh) from this tarball into $HOME/.local
#
# Contract: see docs/install-protocol.md
#
# Design:
#   - Runtime (Node.js) is NOT bundled. The target machine is expected to
#     already have Node.js >= 24.9.0 installed — dsh declares
#     `engines.node: ">=24.9.0"` and refuses to boot on anything older.
#     See manifest.runtime_requirements.
#   - The dsh npm package + its ~340 transitive deps ARE bundled in
#     payload/dsh/ as an npm global-prefix tree (bin/ + lib/node_modules/).
#     install.sh just copies the pre-resolved tree to $DEPLOY_ROOT — fully
#     offline, no npm on the target.
#   - The payload tree was resolved on linux/amd64. That matters: dsh pulls
#     platform-specific optional deps (node-addon-require-builtin,
#     sherpa-onnx-node, @img/sharp-*, @vscode/ripgrep, @deepseek-ai/
#     node-addon-system, koffi). Resolving on a macOS build host silently
#     ships the darwin builds and the agent breaks on Linux.
#
# Naming: AGENT is the MARKETPLACE name (deepseek-harness) — it must equal
# manifest.agent, because agentpkg derives the state file and the systemd
# unit name from the marketplace name, not from this script. The upstream
# CLI is still named `dsh` (the npm package @deepseek-ai/dsh installs
# `bin/dsh`), so the deployed binary and the harness home keep that name.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

AGENT="deepseek-harness"
SOURCE_TREE="upstream"
VERSION="0.2.2-rc.3"
TARGET_ROOT="${AGENT_MARKETPLACE_TARGET_ROOT:-$HOME/.local}"
STATE_DIR="$TARGET_ROOT/state"
STATE_FILE="$STATE_DIR/deepseek-harness.state.json"
DEPLOY_ROOT="$TARGET_ROOT/deepseek-harness/$VERSION"
DSH_HOME="${DSH_HOME:-$HOME/.dsh}"

# --- helpers ------------------------------------------------------------------
log()  { echo "[$AGENT/$VERSION] $*" >&2; }
ok()   { echo "[$AGENT/$VERSION] OK: $*" >&2; }
warn() { echo "[$AGENT/$VERSION] WARN: $*" >&2; }
fail() { echo "[$AGENT/$VERSION] FAIL: $*" >&2; exit "${2:-1}"; }
emit() { printf '%s=%s\n' "$1" "$2"; }

# --- 1. refuse root -----------------------------------------------------------
if [[ "$(id -u)" -eq 0 ]]; then
  fail "this installer must not run as root (uses $TARGET_ROOT); exit 20" 20
fi

# --- 2. check system tools ----------------------------------------------------
REQUIRED_TOOLS=(tar gzip sha256sum bash grep sed awk find xargs mkdir cp chmod ln jq node)
for tool in "${REQUIRED_TOOLS[@]}"; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    fail "required system tool '$tool' not found on PATH (exit 40)" 40
  fi
done

# --- 3. parse manifest --------------------------------------------------------
if [[ ! -f manifest.json ]]; then
  fail "manifest.json not found in $SCRIPT_DIR (corrupt tarball?)" 30
fi
m() { jq -r "$1" manifest.json; }
CHANNEL=$(m '.channel // "stable"')
REQUIRES_OS=$(m '.requires.os | join(",")')
REQUIRES_ARCH=$(m '.requires.arch | join(",")')

# --- 4. platform checks -------------------------------------------------------
case "$(uname -s)" in Linux) CURRENT_OS="linux" ;; *) fail "unsupported OS: $(uname -s)" 20 ;; esac
case "$(uname -m)"    in x86_64) CURRENT_ARCH="x86_64" ;; *) fail "unsupported arch: $(uname -m)" 20 ;; esac

if [[ ",$REQUIRES_OS," != *",$CURRENT_OS,"* ]]; then
  fail "manifest requires os=$REQUIRES_OS, host is $CURRENT_OS" 20
fi
if [[ ",$REQUIRES_ARCH," != *",$CURRENT_ARCH,"* ]]; then
  fail "manifest requires arch=$REQUIRES_ARCH, host is $CURRENT_ARCH" 20
fi

# --- 5. verify runtime (Node.js) ---------------------------------------------
# dsh's own package.json declares `engines.node: ">=24.9.0"`; npm's engine
# check is only advisory, so dsh can still be *launched* on an older Node
# and then die inside a bundled dependency. We enforce the floor here.
log "verifying Node.js runtime..."
NODE_REQ=$(m '.runtime_requirements[] | select(.name=="node") | .version')
NODE_HINT=$(m '.runtime_requirements[] | select(.name=="node") | .install_hint')
NODE_ACTUAL_RAW=$(node --version 2>/dev/null || echo "")
if [[ -z "$NODE_ACTUAL_RAW" ]]; then
  fail "could not run 'node --version'. $NODE_HINT" 50
fi
NODE_ACTUAL="${NODE_ACTUAL_RAW#v}"
log "  required: $NODE_REQ"
log "  actual:   v$NODE_ACTUAL"

# The manifest constraint is a list of ">=" floors. The actual version must
# satisfy at least one of them. We let node do the comparison so the
# semantics match npm's own semver range check exactly.
NODE_OK=$(node -e '
const req = process.argv[1];
const cur = process.argv[2].split(".").map(Number);
const floors = [...req.matchAll(/>=\s*(\d+)\.(\d+)\.(\d+)/g)]
  .map((m) => m.slice(1).map(Number));
const ok = floors.some(([maj, min, pat]) =>
  cur[0] > maj || (cur[0] === maj && (cur[1] > min || (cur[1] === min && cur[2] >= pat))));
process.exit(ok ? 0 : 1);
' "$NODE_REQ" "$NODE_ACTUAL" && echo yes || echo no)

if [[ "$NODE_OK" != "yes" ]]; then
  fail "Node.js $NODE_REQ required (you have v$NODE_ACTUAL). $NODE_HINT

Or run 'tools/install-runtime.sh install --from-manifest $(pwd)/manifest.json' on the target machine (Ubuntu 24.04)." 50
fi
ok "Node.js v$NODE_ACTUAL satisfies $NODE_REQ"

# --- 6. verify file checksums --------------------------------------------------
log "verifying file checksums against manifest.checksums ..."
ENTRIES=$(m '.checksums | to_entries[]? | "\(.key)\t\(.value)"')
while IFS=$'\t' read -r path expected; do
  [[ -z "$path" ]] && continue
  expected_hex="${expected#sha256:}"
  if [[ "$expected_hex" == "TBD" || -z "$expected_hex" ]]; then
    continue
  fi
  if [[ ! -f "$path" ]]; then
    fail "manifest.checksums['$path'] references '$path' which is missing in this tarball" 30
  fi
  actual=$(sha256sum "$path" | awk '{print $1}')
  if [[ "$actual" != "$expected_hex" ]]; then
    fail "checksum mismatch for $path:
  expected: $expected_hex
  actual:   $actual
This tarball may be corrupted or tampered with. Re-download." 50
  fi
done <<< "$ENTRIES"
ok "manifest checksums verified"

# --- 7. check existing install + migration -----------------------------------
mkdir -p "$STATE_DIR"
PREV_VERSION=""
PREV_SOURCE=""
if [[ -f "$STATE_FILE" ]]; then
  PREV_VERSION=$(jq -r '.version // ""' "$STATE_FILE")
  PREV_SOURCE=$(jq -r '.source // ""' "$STATE_FILE")
  if [[ "$PREV_VERSION" == "$VERSION" && "$PREV_SOURCE" == "$SOURCE_TREE" ]]; then
    log "version $VERSION ($SOURCE_TREE) already installed — exit 10"
    emit "STATE_PATH" "$STATE_FILE"
    emit "INSTALLED_FILES" "$(jq -r '.installed_files | join(":")' "$STATE_FILE")"
    emit "INSTALLED_VERSION" "$(jq -r '.installed_version // ""' "$STATE_FILE")"
    exit 10
  fi
  log "previous install: $PREV_VERSION ($PREV_SOURCE); upgrading to $VERSION"
fi

# --- 8. run matching migration script ----------------------------------------
if [[ -n "$PREV_VERSION" && -n "$PREV_SOURCE" && "$PREV_SOURCE" == "$SOURCE_TREE" ]]; then
  MAJOR_MINOR="${PREV_VERSION%.*}"
  MAJOR="${MAJOR_MINOR%.*}"
  SCRIPT_EXACT="migrate/from-${PREV_VERSION}.sh"
  SCRIPT_WILDCARD="migrate/from-${MAJOR_MINOR}.x.sh"
  SCRIPT_MAJOR="migrate/from-${MAJOR}.x.x.sh"
  FOUND=""
  for s in "$SCRIPT_EXACT" "$SCRIPT_WILDCARD" "$SCRIPT_MAJOR"; do
    if [[ -x "$s" ]]; then
      FOUND="$s"; break
    fi
  done
  if [[ -n "$FOUND" ]]; then
    log "running migration: $FOUND"
    TARGET_ROOT="$TARGET_ROOT" AGENT_MARKETPLACE_PREVIOUS_VERSION="$PREV_VERSION" \
      "$FOUND" || fail "migration $FOUND failed" 20
  else
    log "no migration script for $PREV_VERSION → $VERSION (assumed compatible)"
  fi
fi

# --- 9. deploy bundled payload (offline) -------------------------------------
log "deploying pre-resolved payload to $DEPLOY_ROOT ..."
mkdir -p "$DEPLOY_ROOT"
# `cp -a` preserves the symlinks npm created (bin/dsh ->
# ../lib/node_modules/@deepseek-ai/dsh/lib/bin.js) and the mode bits on the
# bundled native binaries. Do NOT use `cp -rL` — dereferencing the bin
# symlink breaks the launcher's import.meta.url resolution.
cp -a payload/dsh/. "$DEPLOY_ROOT/" \
  || fail "copy payload/dsh/. to $DEPLOY_ROOT failed" 30
ok "  payload deployed"

if [[ ! -x "$DEPLOY_ROOT/bin/dsh" ]]; then
  fail "dsh entry point not found at $DEPLOY_ROOT/bin/dsh after install (exit 30)" 30
fi

# --- 10. symlink to $TARGET_ROOT/bin -----------------------------------------
mkdir -p "$TARGET_ROOT/bin"
ln -sf "$DEPLOY_ROOT/bin/dsh" "$TARGET_ROOT/bin/dsh"
ok "  linked: $TARGET_ROOT/bin/dsh -> $DEPLOY_ROOT/bin/dsh"

# --- 11. verify it runs -------------------------------------------------------
log "verifying install with 'dsh --version' ..."
set +e
VERSION_OUTPUT=$("$DEPLOY_ROOT/bin/dsh" --version 2>&1)
RC=$?
set -e
if [[ $RC -ne 0 ]] || [[ -z "$VERSION_OUTPUT" ]]; then
  fail "dsh --version failed (exit=$RC, output='$VERSION_OUTPUT')
This usually means the bundled dependency tree is incomplete or the native
prebuilds do not match this host's architecture." 60
fi
ok "verified: $VERSION_OUTPUT"

# --- 11.5. harness home -------------------------------------------------------
# dsh keeps every piece of user state under $DSH_HOME (default ~/.dsh):
# profiles, sessions, logs and the credential store. Create it up front with
# owner-only permissions — it will hold the rendered credential file.
mkdir -p "$DSH_HOME"
chmod 0700 "$DSH_HOME"
ok "  harness home: $DSH_HOME"

# --- 11.6. the no-auth plugin -------------------------------------------------
# The rendered patch ($DSH_HOME/cordis.patch.yml) inserts this plugin with the
# path "./no-auth.mjs", which dsh resolves RELATIVE to the patch file itself —
# so the plugin has to sit next to the patch, not next to the payload. Its
# version-independent path is what keeps a rendered config working across an
# agent upgrade: the patch always points at the same file.
#
# The plugin is what turns dsh's own browser authentication off. A deployment
# that wants upstream's launch-token behaviour simply does not render the row
# (web.auth.mode: token), and this file simply sits there unused.
if [[ -f "$SCRIPT_DIR/web/no-auth.mjs" ]]; then
  cp -f "$SCRIPT_DIR/web/no-auth.mjs" "$DSH_HOME/no-auth.mjs"
  chmod 0644 "$DSH_HOME/no-auth.mjs"
  ok "  no-auth plugin: $DSH_HOME/no-auth.mjs"
else
  warn "web/no-auth.mjs is missing from this tarball — the rendered patch's no-auth row will not load and dsh keeps its own browser authentication"
fi

# --- 12. write state ----------------------------------------------------------
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)

INSTALLED_FILES=(
  "bin/dsh"
  "$VERSION/bin/dsh"
  "$VERSION/lib/"
  "no-auth.mjs"
)

REL_BIN_LINK="../bin/dsh"

PREV_STATE_JSON="{}"
if [[ -f "$STATE_FILE" ]]; then
  PREV_STATE_JSON=$(jq -c 'del(.installed_at)' "$STATE_FILE" 2>/dev/null || echo "{}")
fi

# Mirror manifest.services[] and manifest.configs[] into state.json so
# uninstall (run by `agentpkg uninstall` OR by hand) can find the systemd
# --user unit + rendered config to remove. The unit_path is computed the
# same way the CLI's writeSystemdUserUnit does:
# $HOME/.config/systemd/user/<agent>-<svc.name>.service.
SERVICES_JSON=$(jq -c --arg agent "$AGENT" --arg home "$HOME" '
    .services // [] | map({
        name: .name,
        unit_path: ($home + "/.config/systemd/user/" + $agent + "-" + .name + ".service"),
        started: false
    })
' manifest.json)
CONFIGS_JSON=$(jq -c '
    .configs // [] | map({
        name: .name,
        render_to: .render_to,
        mode: .mode
    })
' manifest.json)

jq -n \
  --arg agent "$AGENT" \
  --arg source "$SOURCE_TREE" \
  --arg version "$VERSION" \
  --arg channel "$CHANNEL" \
  --arg deploy_root "$DEPLOY_ROOT" \
  --arg target_root "$TARGET_ROOT" \
  --arg installed_version "$VERSION_OUTPUT" \
  --argjson installed_files "$(printf '%s\n' "${INSTALLED_FILES[@]}" | jq -R . | jq -s .)" \
  --argjson services "$SERVICES_JSON" \
  --argjson configs "$CONFIGS_JSON" \
  --arg installed_at "$NOW" \
  --arg manifest_sha256 "$(sha256sum manifest.json | awk '{print $1}')" \
  --arg runtime_node_version "v$NODE_ACTUAL" \
  --arg dsh_home "$DSH_HOME" \
  --argjson previous "$PREV_STATE_JSON" \
  '{
    agent: $agent,
    source: $source,
    version: $version,
    channel: $channel,
    deploy_root: $deploy_root,
    target_root: $target_root,
    installed_version: $installed_version,
    installed_files: $installed_files,
    services: $services,
    configs: $configs,
    manifest_sha256: $manifest_sha256,
    installed_at: $installed_at,
    runtime: { node: $runtime_node_version },
    dsh_home: $dsh_home,
    previous: $previous
  }' > "$STATE_FILE.new"
mv "$STATE_FILE.new" "$STATE_FILE"
chmod 0644 "$STATE_FILE"
ok "wrote state file: $STATE_FILE"

# --- 13. summary --------------------------------------------------------------
emit "STATE_PATH"        "$STATE_FILE"
emit "INSTALLED_VERSION" "$VERSION_OUTPUT"
emit "DEPLOY_ROOT"       "$DEPLOY_ROOT"
emit "INSTALLED_FILES"   "$(IFS=:; echo "${INSTALLED_FILES[*]}")"

log "deepseek-harness $VERSION installed."
log "binary:      $TARGET_ROOT/bin/dsh"
log "node:        $(node --version 2>&1) (system)"
log "harness home: $DSH_HOME"
log "PATH:        $TARGET_ROOT/bin (add 'export PATH=\$HOME/.local/bin:\$PATH' to your shell rc)"
exit 0
