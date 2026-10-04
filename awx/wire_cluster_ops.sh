#!/usr/bin/env bash
# wire_cluster_ops.sh — idempotent AWX wiring for the recurring cluster-ops
# job templates (K8S-Production charter item, #1220; CR covers the AWX
# object additions — run only under that CR).
#
# Creates/updates (by name, never duplicates), all on project KNELIAC (id 10)
# with the pre-existing fleet-root-ssh machine credential (id 5 — the
# proven exec lever on pfv-k8s nodes since 2026-10-04, #1273):
#   * JT  "KNELIAC - etcd Backup Verify"       playbooks/etcd_backup_verify.yml
#         + daily schedule 06:20 America/Chicago (trails the 06:00 snapshot
#           cadence; shipper observed ~06:16 CDT — ETCD-RESTORE.md)
#   * JT  "KNELIAC - Node Drain/Return"        playbooks/node_drain_return.yml
#         + survey: node (text, required), phase (choice drain|return),
#           cr_number (text, required), override_pdb (boolean)
#   * JT  "KNELIAC - k3s Upgrade Prep"         playbooks/k3s_upgrade_prep.yml
#         + survey: target_version (text, optional)
#
# KNOWN PLATFORM DEFECT (inherited from wire_lab_wave1.sh notes): this AWX
# (24.6.1, VM-local k3s, degraded-latency storage) FAILS project updates at
# the result-delivery stage. If the KNELIAC project cache has not yet seen
# this branch's playbooks, JT creation 400s on playbook validation — that is
# the signal to STOP and leave the CR open with this script attached as the
# replay (do not hammer; do not touch the parked operator deployment).
#
# Usage (secrets from env, never argv, never git):
#   AWX_TOKEN=$(sm get creds/awx --field AWX_KEY) \
#     SCHEDULE_ENABLED=false bash awx/wire_cluster_ops.sh
# Schedules default to disabled on first wiring; enable after UAT.

set -euo pipefail

AWX_URL="${AWX_URL:-https://tsys-awx.knel.net}"
API="$AWX_URL/api/v2"
ORG_ID="${ORG_ID:-1}"
PROJECT_ID="${PROJECT_ID:-10}"          # KNELIAC
CRED_ID="${CRED_ID:-5}"                 # fleet-root-ssh (pre-existing)
INV_ID="${INV_ID:-4}"                   # SVPKNEL Lab (repo) — carries pfv_k8s_nodes group
SCHEDULE_ENABLED="${SCHEDULE_ENABLED:-false}"
CR_ID="${CR_ID:-TBD}"

: "${AWX_TOKEN:?AWX_TOKEN env required (vault creds/awx field AWX_KEY)}"

awx() { # method path [json-body] — retry on endpoint stalls (CR 209 hardening)
  local method="$1" path="$2" body="${3:-}" out code
  for _ in 1 2 3; do
    if [ -n "$body" ]; then
      out=$(printf 'header = "Authorization: Bearer %s"\n' "$AWX_TOKEN" \
        | curl -sk -K - -X "$method" -H "Content-Type: application/json" \
            --max-time 90 -d "$body" -w '\n%{http_code}' "$API$path")
    else
      out=$(printf 'header = "Authorization: Bearer %s"\n' "$AWX_TOKEN" \
        | curl -sk -K - -X "$method" --max-time 90 -w '\n%{http_code}' "$API$path")
    fi
    code=$(echo "$out" | tail -1)
    case "$code" in
      000) sleep 5 ;;
      *) echo "$out"; return 0 ;;
    esac
  done
  echo "$out"
}

upsert() { # NAME SEARCH-PATH CREATE-BODY -> prints object id
  local name="$1" search="$2" create_body="$3" out code id
  out=$(awx GET "$search"); code=$(echo "$out" | tail -1)
  [ "$code" = "200" ] || { echo "FAIL search $search -> $code" >&2; exit 2; }
  id=$(echo "$out" | head -n -1 | jq -r '.results[] | select(.name == $n) | .id' --arg n "$name" | head -1)
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    echo "$name exists (id $id) — patching" >&2
    local base="${search%%\?*}"
    out=$(awx PATCH "$base/$id/" "$create_body"); code=$(echo "$out" | tail -1)
    [ "$code" = "200" ] || { echo "FAIL patch $name -> $code $(echo "$out" | head -n -1 | head -c 300)" >&2; exit 2; }
  else
    out=$(awx POST "$search" "$create_body"); code=$(echo "$out" | tail -1)
    if [ "$code" != "201" ]; then
      echo "FAIL create $name -> $code" >&2
      echo "$out" | head -n -1 | head -c 500 >&2
      echo "IF THIS IS PLAYBOOK-VALIDATION (400): the KNELIAC project cache has not" >&2
      echo "synced this branch — leave the CR open, replay this script after the" >&2
      echo "project-update platform defect heals. Do NOT touch the parked operator." >&2
      exit 2
    fi
    id=$(echo "$out" | head -n -1 | jq -r '.id')
    echo "$name created (id $id)" >&2
  fi
  echo "$id"
}

# 1. Job templates (all: fleet-root-ssh cred, lab inventory with pfv_k8s_nodes).
# NOTE: this AWX (24.6.1) SILENTLY DROPS the legacy `credential` field on
# JT create/patch (200/201 but credential=null, observed CR 248 replay) —
# the machine credential must be attached via the related endpoint
# (attach_cred below), as the object-credential pattern.
mk_jt() { # NAME PLAYBOOK DESC EXTRA-JQ-VARS
  upsert "$1" "/job_templates/?name=$(printf %s "$1" | jq -rR @uri)" \
    "$(jq -n --arg n "$1" --arg pb "$2" --arg d "$3" \
      --argjson inv "$INV_ID" \
      '{name:$n, playbook:$pb, project:('"$PROJECT_ID"'), inventory:$inv,
        description:($d + " CR '"$CR_ID"'."),
        become_enabled:true, ask_limit_on_launch:true,
        verbosity:0, job_type:"run"}')"
}

attach_cred() { # JT_ID — attach CRED_ID unless already attached
  local out code have
  out=$(awx GET "/job_templates/$1/credentials/"); code=$(echo "$out" | tail -1)
  [ "$code" = "200" ] || { echo "WARN cred-list jt=$1 -> $code" >&2; return 0; }
  have=$(echo "$out" | head -n -1 | jq -r --argjson c "$CRED_ID" '.results[] | select(.id == $c) | .id' | head -1)
  if [ -n "$have" ]; then
    echo "jt=$1 credential $CRED_ID already attached" >&2
  else
    out=$(awx POST "/job_templates/$1/credentials/" "{\"id\": $CRED_ID}"); code=$(echo "$out" | tail -1)
    case "$code" in 204|201) echo "jt=$1 credential $CRED_ID attached" >&2 ;;
      *) echo "FAIL attach cred jt=$1 -> $code $(echo "$out" | head -n -1 | head -c 200)" >&2; exit 2 ;;
    esac
  fi
}

JT_ETCD=$(mk_jt "KNELIAC - etcd Backup Verify" "playbooks/etcd_backup_verify.yml" \
  "Daily etcd snapshot chain verify on cnode1: latest snapshot + sha256 roundtrip + off-node shipper health (read-only). Extends etcd Snapshot Check. #1220.")
JT_DRAIN=$(mk_jt "KNELIAC - Node Drain/Return" "playbooks/node_drain_return.yml" \
  "Parameterized cordon/drain/verify/uncordon with ITAR-fence abort + PDB gate (NODE-LOSS.md sections 3-5). CR-first via cr_number survey. #1220.")
JT_UPGR=$(mk_jt "KNELIAC - k3s Upgrade Prep" "playbooks/k3s_upgrade_prep.yml" \
  "Report-only pre-flight: k3s pin audit + CRD/chart surface + snapshot freshness (UPGRADE-PATH.md step 1). #1220.")

attach_cred "$JT_ETCD"
attach_cred "$JT_DRAIN"
attach_cred "$JT_UPGR"

# 2. Surveys (node/cr_number/phase for drain; target_version for upgrade prep)
survey() { # JT_ID SPEC-JSON
  local out code
  out=$(awx PATCH "/job_templates/$1/" "$2"); code=$(echo "$out" | tail -1)
  case "$code" in 200) echo "survey jt=$1 ok" >&2 ;; *) echo "WARN survey jt=$1 -> $code" >&2 ;; esac
}

survey "$JT_DRAIN" "$(jq -n \
  '{survey_enabled:true,
    survey_spec:{"name":"","description":"Node rotation parameters (NODE-LOSS.md gates)","spec":[
      {"type":"text","question_name":"Worker node","question_description":"e.g. pfv-k8s-wnode-tsys6","variable":"node","required":true,"default":""},
      {"type":"multiplechoice","question_name":"Phase","question_description":"drain = cordon+drain+verify; return = Ready-check+uncordon","variable":"phase","required":true,"default":"drain","choices":["drain","return"]},
      {"type":"text","question_name":"GLPI CR number","question_description":"CR id covering this rotation (fail-closed without it)","variable":"cr_number","required":true,"default":""},
      {"type":"boolean","question_name":"Override PDB blockers","question_description":"Only with an explicit ruling recorded on the CR","variable":"override_pdb","required":false,"default":false}]}}')"

survey "$JT_UPGR" "$(jq -n \
  '{survey_enabled:true,
    survey_spec:{"name":"","description":"Target version (optional pre-roll pin audit)","spec":[
      {"type":"text","question_name":"Target k3s version","question_description":"e.g. v1.37.1+k3s1 — pin audit fails on mismatch","variable":"target_version","required":false,"default":""}]}}')"

# 3. Daily schedule for the etcd backup verify (disabled until UAT).
# rrule encoding: this AWX (24.6.1) rejects zone-name DTSTART ("naive
# datetime" 400); the working fleet convention is CT-as-UTC under CDT
# (cf. "fleet-ping daily 0630 CT" = DTSTART:20260927T113000Z). 06:20 CDT
# = 11:20 UTC; shifts an hour earlier in CST, same as fleet-ping.
if [ "$SCHEDULE_ENABLED" = "true" ]; then
  SCHED_BODY=$(jq -n --argjson jt "$JT_ETCD" \
    '{name:"daily etcd backup verify 0620 CT", rrule:"DTSTART:20261005T112000Z RRULE:FREQ=DAILY;INTERVAL=1",
      unified_job_template:$jt, enabled:true}')
else
  SCHED_BODY=$(jq -n --argjson jt "$JT_ETCD" \
    '{name:"daily etcd backup verify 0620 CT", rrule:"DTSTART:20261005T112000Z RRULE:FREQ=DAILY;INTERVAL=1",
      unified_job_template:$jt, enabled:false}')
fi
SCHED_ID=$(upsert "daily etcd backup verify 0620 CT" "/schedules/?unified_job_template=$JT_ETCD" "$SCHED_BODY")

echo "WIRED: jt_etcd=$JT_ETCD jt_drain=$JT_DRAIN jt_upgrade=$JT_UPGR schedule=$SCHED_ID (enabled=$SCHEDULE_ENABLED) CR=$CR_ID"
