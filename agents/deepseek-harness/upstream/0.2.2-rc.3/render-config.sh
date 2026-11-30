#!/usr/bin/env bash
# render-config.sh — schema-driven renderer for DeepSeek Harness (dsh).
# Invoked by `agentpkg config generate deepseek-harness`.
#
# Two slots, two files:
#   dsh             -> ~/.dsh/cordis.patch.yml   (the provider route + default model)
#   dsh-credentials -> ~/.dsh/.credentials.yaml  (the credential store)
#
# Each slot reads $MARKETPLACE_CONFIG_<SLOT> (base64-encoded JSON, set by
# agentpkg from the platform's config payload, or by the OVA firstboot from
# the platform's guestinfo.marketplace_config.<slot> guestinfo key).
#
# WHY JSON INSIDE A .yml FILE
# dsh parses user patch layers with `yaml.load(content, { schema: JSON_SCHEMA
# .extend(JsExpr) })` — js-yaml's JSON schema — and its credential document
# with the `yaml` package's YAML 1.2 parser. JSON is valid in both dialects,
# so we emit JSON rather than block YAML: it needs no YAML emitter on the
# target (jq is already a required system tool), it is deterministic, and it
# cannot mis-quote a model id or an endpoint URL. dsh reads both files back
# without complaint.
#
# Exit codes:
#   0  — success
#   1  — env var missing
#   70 — required key absent from the config payload
#   71 — base64 decode or JSON validation failed

set -euo pipefail

: "${AGENT_MARKETPLACE_AGENT:?AGENT_MARKETPLACE_AGENT is required}"
: "${AGENT_MARKETPLACE_VERSION:?AGENT_MARKETPLACE_VERSION is required}"

DSH_HOME="${DSH_HOME:-$HOME/.dsh}"
PATCH_TO="$DSH_HOME/cordis.patch.yml"
CREDS_TO="$DSH_HOME/.credentials.yaml"
MODE="0600"

decode_slot() {
  # decode_slot <env var name> <slot label>
  # Prints the decoded JSON body on stdout. Exits 71 on a bad payload.
  local env_var="$1" slot="$2" decoded
  if [[ -z "${!env_var:-}" ]]; then
    echo "render-config.sh [deepseek-harness]: $env_var is required (the OVA firstboot must export it from guestinfo.marketplace_config.$slot)" >&2
    exit 1
  fi
  decoded="$(printf '%s' "${!env_var}" | base64 -d)" || {
    echo "render-config.sh [deepseek-harness]: $env_var is not valid base64" >&2
    exit 71
  }
  if ! printf '%s' "$decoded" | jq empty 2>/dev/null; then
    echo "render-config.sh [deepseek-harness]: $env_var is not valid JSON" >&2
    exit 71
  fi
  printf '%s' "$decoded"
}

mkdir -p "$DSH_HOME"
chmod 0700 "$DSH_HOME"

# --- slot "dsh" -> ~/.dsh/cordis.patch.yml ------------------------------------
#
# The platform's slot body is a friendly shape (provider / defaultModel /
# deepseek). dsh's native shape is a Cordis patch list: a top-level array of
# rows, each overriding one entry of the composed tree. The row ids below
# are the ids the shipped dsh-base bundle inserts:
#
#   llm-pi-ai          the multi-provider (pi-ai) adapter — its `providers`
#                      dict is the whole configuration surface of that plugin
#   agent-default-model the model new sessions start with
#   llm-deepseek       the native DeepSeek Messages route
#
# A patch REPLACES the targeted row's whole `config`, so each row restates
# every key it owns. The base rows carry no config for llm-pi-ai and
# llm-deepseek, and agent-default-model's base config holds exactly the two
# keys we restate, so nothing is lost.
#
# The file lands in the HARNESS home, which dsh composes AFTER the profile's
# own ~/.dsh/profiles/web/cordis.patch.yml — so these values win over
# anything the Web UI's Models page writes.
#
# TWO MORE ROWS COME FROM `web`:
#
#   connection            dsh's Connection plugin owns the Web UI's Host /
#                         Origin fence. The row is restated only when the
#                         deployment declares extra authorities to serve; the
#                         bundle's own row already reads --trusted-host.
#   marketplace-no-auth   dsh's own browser authentication (launch token +
#                         signed cookie). The row inserts a small plugin that
#                         relaxes it, for deployments that sit behind an
#                         authenticating reverse proxy. It is left out in
#                         `token` mode, where upstream's behaviour is kept.
DSH_SLOT="$(decode_slot MARKETPLACE_CONFIG_DSH dsh)"

PATCH_JSON="$(printf '%s' "$DSH_SLOT" | jq '
  if (.provider // null) != null and ((.provider.id // "") | length) == 0 then
    error("provider.id is required")
  else . end
  | (.web.auth.mode // "trusted-proxy") as $mode
  | if ($mode | IN("token", "none", "trusted-proxy")) then . else
      error("web.auth.mode must be one of token, none, trusted-proxy")
    end
  | (.web.trustedHosts // []) as $hosts
  | ($hosts | map(select(contains("*")))) as $wildcards
  | ($hosts | map(select(contains("*") | not))) as $plain
  | if ($mode == "token") and (($wildcards | length) > 0) then
      error("web.trustedHosts wildcards need a no-auth mode: in token mode dsh keeps its own fence, and that fence has no wildcard")
    else . end
  | [
      ( if .provider then
          { id: "llm-pi-ai",
            config: { providers: { (.provider.id): (.provider | del(.id)) } } }
        else empty end ),
      ( if .defaultModel then
          { id: "agent-default-model", config: .defaultModel }
        else empty end ),
      ( if .deepseek then
          { id: "llm-deepseek", config: .deepseek }
        else empty end ),
      ( if ($plain | length) > 0 then
          { id: "connection",
            config: { trustedHosts: $plain } }
        else empty end ),
      ( if $mode == "token" then empty else
          { insert: [
              { id: "marketplace-no-auth",
                name: "./no-auth.mjs",
                config: { mode: $mode, trustedHosts: $wildcards } }
            ] }
        end )
    ]
' 2>&1)" || {
  echo "render-config.sh [deepseek-harness]: MARKETPLACE_CONFIG_DSH is not a valid dsh config: $PATCH_JSON" >&2
  exit 70
}

if [[ "$(printf '%s' "$PATCH_JSON" | jq '[.[] | select((.id // "") | IN("llm-pi-ai", "agent-default-model", "llm-deepseek"))] | length')" -eq 0 ]]; then
  echo "render-config.sh [deepseek-harness]: MARKETPLACE_CONFIG_DSH declares no provider, defaultModel or deepseek section — nothing to write" >&2
  exit 70
fi

printf '%s' "$PATCH_JSON" | jq . > "$PATCH_TO"
chmod "$MODE" "$PATCH_TO"
echo "render-config.sh [deepseek-harness]: wrote $PATCH_TO"

# --- slot "dsh-credentials" -> ~/.dsh/.credentials.yaml ------------------------
#
# dsh's credential document is exactly { version: 1, refs: { <name>: <secret> } }.
# The slot body already has that shape, so it is written through — with the
# version pinned, because dsh rejects an unversioned document.
CREDS_SLOT="$(decode_slot MARKETPLACE_CONFIG_DSH_CREDENTIALS dsh-credentials)"

CREDS_JSON="$(printf '%s' "$CREDS_SLOT" | jq '. + {version: 1}')" || {
  echo "render-config.sh [deepseek-harness]: MARKETPLACE_CONFIG_DSH_CREDENTIALS is not a valid credential document" >&2
  exit 71
}

printf '%s' "$CREDS_JSON" | jq . > "$CREDS_TO"
chmod "$MODE" "$CREDS_TO"
echo "render-config.sh [deepseek-harness]: wrote $CREDS_TO"

exit 0
