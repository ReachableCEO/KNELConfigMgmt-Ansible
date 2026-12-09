#!/usr/bin/env bash
# wire_fleet_tripwire.sh — idempotent AWX wiring for the fleet key-conformance
# tripwire JT (CR 444 canon; wired under GLPI CR 600, OWUI->AWX migration).
#
# Creates/updates by NAME (never duplicates):
#   * JT "KNELIAC - Fleet Key-Conformance Tripwire"
#       playbooks/fleet_tripwire.yml, project KNELIAC (10),
#       credential fleet-machine-cert (80), inventory 3 (GLPI Dynamic CMDB).
#       scm_branch defaults to sre-fleet-tripwire (PR #30) — flip to main
#       after merge by re-running with TRIPWIRE_BRANCH=main.
#   * Schedule "Weekly Fleet Tripwire (Mon 09:00Z)" — attached to the JT,
#       DTSTART next Monday 09:00Z UTC, FREQ=WEEKLY;INTERVAL=1;BYDAY=MO
#       (AWX rrule POSTs REQUIRE INTERVAL).
#
# KNOWN PLATFORM DEFECT (AWX 24.6.1, see wire_patchmon_rollout.sh): project
# cache may not expose a newly added playbook at JT-validation time; JT POST
# then 400s with "Playbook not found for project." On that error this script
# exits 3 with replay instructions. Do NOT hammer the API.
#
# Usage (secrets from env, never git):
#   AWX_TOKEN="$(sm get creds/awx --field AWX_KEY)" \
#     bash awx/wire_fleet_tripwire.sh
#   TRIPWIRE_BRANCH=main AWX_TOKEN=... bash awx/wire_fleet_tripwire.sh  # post-merge
set -euo pipefail

AWX_URL="${AWX_URL:-https://tsys-awx.knel.net}"
API="$AWX_URL/api/v2"
PROJECT_ID="${PROJECT_ID:-10}"
CRED_ID="${CRED_ID:-80}"
INV_ID="${INV_ID:-3}"
BRANCH="${TRIPWIRE_BRANCH:-sre-fleet-tripwire}"
JT_NAME="KNELIAC - Fleet Key-Conformance Tripwire"
SCHED_NAME="Weekly Fleet Tripwire (Mon 09:00Z)"

[ -n "${AWX_TOKEN:-}" ] || { echo "AWX_TOKEN must be set in env (no defaults)" >&2; exit 2; }
auth=(-H "Authorization: Bearer $AWX_TOKEN" -H "Content-Type: application/json")

jt_json=$(mktemp); sched_json=$(mktemp); trap 'shred -u "$jt_json" "$sched_json" 2>/dev/null || rm -f "$jt_json" "$sched_json"' EXIT

printf '{"name":"%s","description":"Weekly fleet key-conformance tripwire (CR 444 canon; GLPI CR 600). Report-only drift vs post566 baselines. Replaces OWUI automation b74674d1.","job_type":"run","inventory":%s,"project":%s,"playbook":"playbooks/fleet_tripwire.yml","scm_branch":"%s","credential":%s,"verbosity":0,"extra_vars":{}}' \
  "$JT_NAME" "$INV_ID" "$PROJECT_ID" "$BRANCH" "$CRED_ID" > "$jt_json"

existing=$(curl -sf -m 20 "${auth[@]}" "$API/job_templates/?name=$(printf %s "$JT_NAME" | jq -sRr @uri)" | jq -r '.results[0].id // empty' || true)

if [ -n "$existing" ]; then
  code=$(curl -sk -m 20 -o /dev/null -w '%{http_code}' "${auth[@]}" -X PATCH "$API/job_templates/$existing/" -d @"$jt_json")
  echo "JT $existing PATCH -> HTTP $code"
else
  code=$(curl -sk -m 20 -o /tmp/wire-tw-last-body.txt -w '%{http_code}' "${auth[@]}" -X POST "$API/job_templates/" -d @"$jt_json")
  echo "JT POST -> HTTP $code"
fi

case "$code" in
  200|201) ;;
  400)
    echo "HTTP 400 (known AWX 24.6.1 playbook-cache defect). Replay AFTER the playbook" >&2
    echo "lands on the target branch + a successful project sync. Do not hammer." >&2
    exit 3 ;;
  *) echo "unexpected HTTP $code" >&2; exit 2 ;;
esac

if [ -z "$existing" ]; then
  existing=$(curl -sk -m 20 "${auth[@]}" "$API/job_templates/?name=$(printf %s "$JT_NAME" | jq -sRr @uri)" | jq -r '.results[0].id // empty')
fi
[ -n "$existing" ] || { echo "JT id unresolved after write" >&2; exit 2; }
echo "JT id=$existing branch=$BRANCH cred=$CRED_ID inv=$INV_ID"

# Schedule: attach weekly Monday 09:00Z (idempotent by name)
next_mon=$(date -u -d "next monday 09:00" +%Y%m%dT%H%M%SZ)
sched_body=$(printf '"DTSTART:%s\\nRRULE:FREQ=WEEKLY;INTERVAL=1;BYDAY=MO"' "$next_mon")
printf '{"name":"%s","enabled":true,"unified_job_template":%s,"rrule":%s}' \
  "$SCHED_NAME" "$existing" "$sched_body" > "$sched_json"

sched_existing=$(curl -sk -m 20 "${auth[@]}" "$API/schedules/?name=$(printf %s "$SCHED_NAME" | jq -sRr @uri)" | jq -r '.results[0].id // empty' || true)
if [ -n "$sched_existing" ]; then
  scode=$(curl -sk -m 20 -o /dev/null -w '%{http_code}' "${auth[@]}" -X PATCH "$API/schedules/$sched_existing/" -d @"$sched_json")
  echo "Schedule $sched_existing PATCH -> HTTP $scode"
else
  scode=$(curl -sk -m 20 -o /dev/null -w '%{http_code}' "${auth[@]}" -X POST "$API/schedules/" -d @"$sched_json")
  echo "Schedule POST -> HTTP $scode"
fi
[ "$scode" = "200" ] || [ "$scode" = "201" ] || { echo "schedule write failed" >&2; exit 2; }
echo "wire complete: JT=$existing schedule attached ($SCHED_NAME)"
