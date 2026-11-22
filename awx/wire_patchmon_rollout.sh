#!/usr/bin/env bash
# wire_patchmon_rollout.sh — idempotent AWX wiring for the PatchMon+Wazuh
# agent rollout job template (RD#1400 workstream 5; CR covers the AWX object
# additions — run only under that CR).
#
# Creates/updates by NAME (never duplicates):
#   * JT "KNELIAC - PatchMon+Wazuh Agent Rollout"
#       playbooks/patchmon_wazuh_agent_deploy.yml
#       project KNELIAC (id 10), credential fleet-root-ssh (id 5),
#       inventory 3 — GLPI Dynamic CMDB (the estate's ONLY inventory since
#       the 2026-11-22 consolidation; wire_cluster_ops.sh predates it and
#       still points at deleted inventory 4 — that script is due for the
#       same re-point).
#   * Survey: patchmon_api_url (text, required), wazuh_skip (boolean).
#     patchmon_api_token is NEVER surveyed — inject at launch via extra
#     vars fetched from the vault (house rule: secrets from env, never
#     argv, never git).
#   * pfv-bms excluded at LAUNCH (limit), per founder deferral in RD#1400.
#
# KNOWN PLATFORM DEFECT (inherited from wire_cluster_ops.sh): AWX 24.6.1
# project updates fail at result-delivery. If the KNELIAC project cache has
# not seen this branch's playbook, JT creation 400s on playbook validation —
# STOP, leave the CR open, attach this script as the replay. Do not hammer.
#
# Usage (secrets from env):
#   AWX_TOKEN=$(sm get creds/awx --field AWX_KEY) \
#     PATCHMON_API_TOKEN=$(sm get creds/patchmon-api --field jwt) \
#     bash awx/wire_patchmon_rollout.sh

set -euo pipefail

AWX_URL="${AWX_URL:-https://tsys-awx.knel.net}"
API="$AWX_URL/api/v2"
ORG_ID="${ORG_ID:-1}"
PROJECT_ID="${PROJECT_ID:-10}"     # KNELIAC
CRED_ID="${CRED_ID:-5}"            # fleet-root-ssh
INV_ID="${INV_ID:-3}"              # GLPI Dynamic CMDB (post-consolidation)
CR_ID="${CR_ID:-TBD}"

JT_NAME="KNELIAC - PatchMon+Wazuh Agent Rollout"

jt_payload=$(cat <<EOF
{
  "name": "$JT_NAME",
  "description": "PatchMon enroll + Wazuh agent deploy, fleet minus pfv-bms (RD#1400, CR $CR_ID)",
  "job_type": "run",
  "inventory": $INV_ID,
  "project": $PROJECT_ID,
  "playbook": "playbooks/patchmon_wazuh_agent_deploy.yml",
  "credential": $CRED_ID,
  "forks": 10,
  "limit": "!pfv-bms*",
  "verbosity": 1,
  "extra_vars": "{\"wazuh_skip\": false}",
  "ask_variables_on_launch": true,
  "survey_enabled": true,
  "survey_spec": {
    "name": "",
    "description": "",
    "spec": [
      {
        "question_name": "PatchMon server URL",
        "question_description": "e.g. https://patchmon.knownelement.com",
        "required": true,
        "type": "text",
        "variable": "patchmon_api_url",
        "min": 0,
        "max": 1024,
        "default": ""
      },
      {
        "question_name": "Skip Wazuh leg (PatchMon-only run)",
        "question_description": "Manager tsys-siem.knel.net is live; skip only for PatchMon-only rollout",
        "required": true,
        "type": "boolean",
        "variable": "wazuh_skip",
        "default": false
      }
    ]
  }
}
EOF
)

# Create-or-update by name (idempotent; never duplicates)
existing=$(curl -sk -H "Authorization: Bearer ${AWX_TOKEN:?}" \
  "$API/job_templates/?name=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$JT_NAME")")
jt_id=$(echo "$existing" | jq -r '.results[0].id // empty')

if [ -n "$jt_id" ]; then
  code=$(curl -sk -o /tmp/wpr.json -w '%{http_code}' -X PATCH \
    -H "Authorization: Bearer ${AWX_TOKEN}" -H "Content-Type: application/json" \
    -d "$jt_payload" "$API/job_templates/$jt_id/")
  echo "JT $jt_id updated (HTTP $code)"
else
  code=$(curl -sk -o /tmp/wpr.json -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${AWX_TOKEN}" -H "Content-Type: application/json" \
    -d "$jt_payload" "$API/job_templates/")
  jt_id=$(jq -r '.id // empty' /tmp/wpr.json)
  echo "JT created id=$jt_id (HTTP $code)"
fi

[ -n "$jt_id" ] || { echo "JT wiring FAILED — see /tmp/wpr.json; STOP and replay under CR" >&2; exit 1; }
echo "Wired $JT_NAME (inventory $INV_ID, limit !pfv-bms*). Launch-time extras: patchmon_api_url (survey), patchmon_api_token (vault-injected)."
