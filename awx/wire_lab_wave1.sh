#!/usr/bin/env bash
# wire_lab_wave1.sh — idempotent AWX wiring for the SVP-KNEL lab wave-1.
#
# Creates/updates (by name, never duplicates):
#   * Inventory           "SVPKNEL Lab (repo)"          (org: Default)
#   * Inventory source    "lab-repo"                    (project: KNELIAC id 10,
#                          source_path inventory/lab_hosts.yml, sync on launch)
#   * Machine credential  "svp-knel lab lane key"       (vault-sourced, username root)
#   * Job templates:
#       SVPKNEL Lab - Ping/Facts            (lane credential)
#       SVPKNEL Lab - Cert Expiry Check     (lane credential)
#       SVPKNEL Lab - Lane Key Onboard      (bootstrap credential fleet-root-ssh id 5)
#       KNELIAC - etcd Snapshot Check       (bootstrap credential fleet-root-ssh id 5)
#
# REPO-FIRST (CR https://cmdb.knownelement.com/front/change.form.php?id=209):
# the playbooks + inventory file live in this repo; this script is the
# deterministic replay of the AWX-side objects. No secret values are read
# from git: the API token and the lane PRIVATE key come from the
# environment at run time (vault: creds/awx AWX_KEY; item "svp-knel
# Cloudron" field ssh_private_key).
#
# Usage:
#   AWX_TOKEN=<token> LANE_SSH_PRIVATE_KEY="$(sm get 'svp-knel Cloudron' --field ssh_private_key)" \
#     bash awx/wire_lab_wave1.sh
#
# Secrets never appear in argv (curl auth rides a stdin config via -K -).

set -euo pipefail

AWX_URL="${AWX_URL:-https://tsys-awx.knel.net}"
API="$AWX_URL/api/v2"
ORG_ID="${ORG_ID:-1}"
PROJECT_ID="${PROJECT_ID:-10}"          # KNELIAC
BOOTSTRAP_CRED_ID="${BOOTSTRAP_CRED_ID:-5}"  # fleet-root-ssh (pre-existing)

: "${AWX_TOKEN:?AWX_TOKEN env required (vault creds/awx field AWX_KEY)}"
: "${LANE_SSH_PRIVATE_KEY:?LANE_SSH_PRIVATE_KEY env required (vault svp-knel Cloudron field ssh_private_key)}"

awx() { # method path [json-body]  (the AWX endpoint intermittently stalls ~11s; retry hard)
  local method="$1" path="$2" body="${3:-}" out code
  for _ in 1 2 3; do
    if [ -n "$body" ]; then
      out=$(printf 'header = "Authorization: Bearer %s"\n' "$AWX_TOKEN" \
        | curl -sk -K - -X "$method" -H 'Content-Type: application/json' \
            --max-time 90 -d "$body" -w '\n%{http_code}' "$API$path")
    else
      out=$(printf 'header = "Authorization: Bearer %s"\n' "$AWX_TOKEN" \
        | curl -sk -K - -X "$method" --max-time 90 -w '\n%{http_code}' "$API$path")
    fi
    code=$(echo "$out" | tail -1)
    case "$code" in
      000) sleep 5 ;;                     # stalled endpoint: retry
      *) echo "$out"; return 0 ;;
    esac
  done
  echo "$out"  # last 000 after 3 tries — caller's code check handles it
}

# upsert NAME SEARCH-PATH CREATE-BODY -> prints object id (creates or patches)
upsert() {
  local name="$1" search="$2" create_body="$3" out code id
  out=$(awx GET "$search"); code=$(echo "$out" | tail -1)
  [ "$code" = "200" ] || { echo "FAIL search $search -> $code" >&2; exit 2; }
  id=$(echo "$out" | head -n -1 | jq -r '.results[] | select(.name == $n) | .id' --arg n "$name" | head -1)
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    echo "$name exists (id $id) — patching" >&2
    local base="${search%%\?*}"
    out=$(awx PATCH "$base/$id/" "$create_body"); code=$(echo "$out" | tail -1)
    [ "$code" = "200" ] || { echo "FAIL patch $name -> $code" >&2; exit 2; }
  else
    out=$(awx POST "$search" "$create_body"); code=$(echo "$out" | tail -1)
    [ "$code" = "201" ] || { echo "FAIL create $name -> $code $(echo "$out" | head -n -1 | head -c 300)" >&2; exit 2; }
    id=$(echo "$out" | head -n -1 | jq -r '.id')
    echo "$name created (id $id)" >&2
  fi
  echo "$id"
}

# 1. Inventory
INV_ID=$(upsert "SVPKNEL Lab (repo)" "/inventories/?organization=$ORG_ID&name=SVPKNEL%20Lab%20(repo)" \
  "{\"name\":\"SVPKNEL Lab (repo)\",\"organization\":$ORG_ID,\"description\":\"sectestbed-fence lab slice: tsys-* VMs + pfv-k8s-* nodes. Repo: KNELIAC inventory/lab_hosts.yml. CR 209.\"}")

# 2. Inventory source (SCM from KNELIAC project).
#    update_on_launch stays FALSE: the of-record AWX (24.6.1, VM-local k3s)
#    currently FAILS project updates at the result-delivery stage
#    ("Failed to JSON parse a line from worker stream", updates 108/112/113 —
#    clean playbook recap, worker traceback in the stream). Until that
#    platform defect is repaired, host population rides the repo-driven
#    populate step below; the SCM source stays attached for when it heals.
SRC_ID=$(upsert "lab-repo" "/inventory_sources/?inventory=$INV_ID" \
  "{\"name\":\"lab-repo\",\"inventory\":$INV_ID,\"source\":\"scm\",\"source_project\":$PROJECT_ID,\"source_path\":\"inventory/lab_hosts.yml\",\"update_on_launch\":false,\"overwrite_vars\":false}")

# 3. Machine credential from the vault-sourced lane key
CRED_BODY=$(jq -n --arg key "$LANE_SSH_PRIVATE_KEY" \
  '{"name":"svp-knel lab lane key","organization":1,"credential_type":1,
    "inputs":{"username":"root","ssh_key_data":$key},
    "description":"svp-knel lane keypair from TSGCOO vault (item svp-knel Cloudron). Lab VM class only. CR 209."}')
CRED_ID=$(upsert "svp-knel lab lane key" "/credentials/?credential_type=1&name=svp-knel%20lab%20lane%20key" "$CRED_BODY")

# 4. Job templates
mk_jt() { # NAME PLAYBOOK CRED_ID DESC
  upsert "$1" "/job_templates/?name=$(printf %s "$1" | jq -rR @uri)" \
    "$(jq -n --arg n "$1" --arg pb "$2" --arg d "$4" \
      --argjson inv "$INV_ID" --argjson cred "$3" \
      '{name:$n, playbook:$pb, project:('"$PROJECT_ID"'), inventory:$inv,
        credential:($cred), description:$d, become_enabled:true,
        ask_limit_on_launch:true,
        verbosity:0, job_type:"run"}')"
}
JT_PING=$(mk_jt "SVPKNEL Lab - Ping/Facts"        "playbooks/lab_ping_facts.yml"      "$CRED_ID" "Lab baseline: inventory + lane credential + python-on-target proof. CR 209.")
JT_CERT=$(mk_jt "SVPKNEL Lab - Cert Expiry Check" "playbooks/cert_expiry_check.yml"   "$CRED_ID" "Trust-store cert expiry scan feeding the fleet-CA line (#1219). CR 209.")
JT_ONBD=$(mk_jt "SVPKNEL Lab - Lane Key Onboard"  "playbooks/onboard_lane_key_lab.yml" "$BOOTSTRAP_CRED_ID" "Bootstrap: deploy lane public key to lab VMs (additive). Runs with pre-existing fleet credential. CR 209.")
JT_ETCD=$(mk_jt "KNELIAC - etcd Snapshot Check"   "playbooks/etcd_snapshot_check.yml" "$BOOTSTRAP_CRED_ID" "k3s etcd snapshot freshness + off-node copy state (read-only). CR 209.")

# 5. Associate credentials to templates (machine cred slot; 204 on success,
#    also 204 when already associated — both fine)
assoc() { # JT_ID CRED_ID
  local out code
  out=$(awx POST "/job_templates/$1/credentials/" "{\"id\":$2}")
  code=$(echo "$out" | tail -1)
  case "$code" in 200|201|204) ;; *) echo "WARN assoc jt=$1 cred=$2 -> $code" >&2 ;; esac
}
assoc "$JT_PING" "$CRED_ID"
assoc "$JT_CERT" "$CRED_ID"
assoc "$JT_ONBD" "$BOOTSTRAP_CRED_ID"
assoc "$JT_ETCD" "$BOOTSTRAP_CRED_ID"

echo "WIRED: inv=$INV_ID src=$SRC_ID cred=$CRED_ID jts: ping=$JT_PING cert=$JT_CERT onboard=$JT_ONBD etcd=$JT_ETCD"

# 6. Populate hosts + groups into the lab inventory FROM THE REPO YAML
#    (fallback for the broken project-update path above — repo file stays
#    the single source of truth; idempotent: duplicate host create -> 400
#    tolerated, duplicate group assoc -> 204-tolerated).
#    Requires: yq (jq-wrapper syntax) + the repo checkout (REPO_DIR).
REPO_DIR="${REPO_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"
LAB_YML="$REPO_DIR/inventory/lab_hosts.yml"
populate() { # group yq-path
  local group="$1" path="$2" host ip gid hid out code
  out=$(awx POST "/inventories/$INV_ID/groups/" \
        "{\"name\":\"$group\",\"description\":\"managed from inventory/lab_hosts.yml (CR 209)\"}")
  gid=$(echo "$out" | head -n -1 | jq -r '.id // empty' 2>/dev/null)
  if [ -z "$gid" ]; then
    gid=$(awx GET "/inventories/$INV_ID/groups/?name=$group" | head -n -1 | jq -r '.results[0].id // empty')
  fi
  [ -n "$gid" ] || { echo "FAIL group $group" >&2; return 1; }
  while IFS=$'\t' read -r host ip; do
    [ -z "${host:-}" ] && continue
    out=$(printf 'header = "Authorization: Bearer %s"\n' "$AWX_TOKEN" \
      | curl -sk -K - -X POST -H 'Content-Type: application/json' --max-time 30 \
          -d "{\"name\":\"$host\",\"enabled\":true}" -w '\n%{http_code}' \
          "$API/inventories/$INV_ID/hosts/")
    code=$(echo "$out" | tail -1)
    case "$code" in 201|400) ;; *) echo "WARN host create $host -> $code" >&2 ;; esac
    hid=$(awx GET "/inventories/$INV_ID/hosts/?name=$host" | head -n -1 | jq -r '.results[0].id // empty')
    [ -n "$hid" ] || { echo "FAIL host $host (no id after create/search)" >&2; continue; }
    awx PATCH "/inventories/$INV_ID/hosts/$hid/" \
      "$(jq -n --arg ip "$ip" '{variables: ({ansible_host: $ip} | tostring)}')" >/dev/null
    awx POST "/groups/$gid/hosts/" "{\"id\":$hid}" >/dev/null 2>&1 || true
    echo "  host $host ($ip) -> group $group"
  done < <(yq -r "$path | to_entries[] | [(.key), (.value.ansible_host // \"\")] | @tsv" "$LAB_YML")
}

populate sectestbed_lab '.all.children.sectestbed_lab.hosts'
populate pfv_k8s_nodes '.all.children.pfv_k8s_nodes.hosts'

echo "POPULATED: inventory $INV_ID from $LAB_YML (repo-driven; SCM source id $SRC_ID attached for when project updates heal)"
