#!/usr/bin/env bash
# migrate/from-0.2.2-rc.x.sh — upgrade dsh from a 0.2.2 release candidate.
#
# Runs on every upgrade from 0.2.2-rc.1 / 0.2.2-rc.2 to 0.2.2-rc.3.
# Idempotent and safe to re-run. Failures WARN only — they never abort the
# install, because a half-migrated harness is still more useful than none.
#
# What actually changes between these candidates is the BUNDLED code, not
# the on-disk layout: the credential store, the patch file and the harness
# home all kept their shape across 0.2.2-rc.1 → rc.3. So this script only
# guards the invariants the new build depends on.

set -uo pipefail

AGENT="deepseek-harness"
VERSION="0.2.2-rc.3"
DSH_HOME="${DSH_HOME:-$HOME/.dsh}"

log()  { echo "[$AGENT/$VERSION] migrate: $*" >&2; }
warn() { echo "[$AGENT/$VERSION] migrate: WARN: $*" >&2; }

# 1. The harness home must exist and be owner-only — it holds the credential
#    store. install.sh creates it too; creating it here as well keeps the
#    migration honest when it runs standalone.
if [[ ! -d "$DSH_HOME" ]]; then
  if mkdir -p "$DSH_HOME" 2>/dev/null; then
    chmod 0700 "$DSH_HOME" 2>/dev/null || warn "could not chmod 0700 $DSH_HOME"
    log "created harness home: $DSH_HOME"
  else
    warn "could not create harness home $DSH_HOME — dsh will create it on first boot"
  fi
fi

# 2. The provider configuration lives in the HARNESS-home patch layer, which
#    dsh composes AFTER the profile's own patch — so it wins over anything
#    the Web UI wrote. It is rendered by `agentpkg config generate dsh`
#    BEFORE this installer runs. If it is missing, the harness still boots:
#    it just has no provider route, and the Models page can add one.
if [[ ! -f "$DSH_HOME/cordis.patch.yml" ]]; then
  warn "no provider config at $DSH_HOME/cordis.patch.yml — run 'agentpkg config generate dsh --config-input <file>' to render one (dsh will boot without a provider route)"
fi

# 3. The no-auth plugin has to sit NEXT TO THE PATCH: the patch inserts it
#    with the relative path "./no-auth.mjs", which dsh resolves relative to
#    the patch file itself. install.sh puts it there on every install (the
#    path is version-independent, so an upgrade does not stale it). If it is
#    missing, dsh's own launch-token authentication stays in force.
if [[ -f "$DSH_HOME/cordis.patch.yml" && ! -f "$DSH_HOME/no-auth.mjs" ]]; then
  warn "$DSH_HOME/no-auth.mjs is missing — the rendered patch's no-auth row will not load and the Web UI keeps dsh's own authentication (reinstall the agent to restore it)"
fi

# 4. A credential document without its version is rejected by dsh's
#    credential store ("uses the pre-release flat layout"). We cannot repair
#    it here without knowing the secret, but we can say so precisely.
CREDS="$DSH_HOME/.credentials.yaml"
if [[ -f "$CREDS" ]] && ! grep -q '^version:' "$CREDS"; then
  warn "$CREDS has no 'version:' key — dsh will refuse to read it. Re-render the dsh-credentials slot to write a versioned document."
fi

log "migration from 0.2.2-rc.x complete"
exit 0
