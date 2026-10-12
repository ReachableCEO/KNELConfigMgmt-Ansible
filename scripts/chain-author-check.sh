#!/bin/bash
# chain-author-check.sh — D34 author-class gate (PILLAR-LAW section 12, D34).
#
# Chains start at builder-ic: the PR author on a guarded repo MUST be the
# owning lane's builder_ic from registry/lane-chain-map.tsv (or an explicit,
# unexpired break-glass exception row — never a bypass; see the map header).
# Coordinator identities (coo, SVPs, VPs, directors) NEVER author
# implementation; a coordinator-authored PR fails this check.
#
# Wired as a REQUIRED status context on guarded branches:
#   workflow .gitea/workflows/d34-chain-author-check.yml
#   context: "d34 / chain-author-check (pull_request)"
#
# Semantics (fail-closed, mirrors registry/repo-ticket-map.tsv):
#   - repo mapped, mode=enforce : pass iff author == builder_ic
#   - repo mapped, mode=exception (break-glass row for the repo, unexpired):
#         the exception row's builder_ic may author until expiry=YYYY-MM-DD
#   - repo mapped, mode=deferred (ownership_review=yes): WARN + pass until
#         the founder settles ownership (tracked, never silent)
#   - repo NOT in the map: FAIL (an unmapped guarded repo has no chain)
#
# Red/green fixtures: tests/fixtures/d34/ (selftest battery, offline).
# Lint gate (D22): shellcheck-clean at error severity (tsysos-ci shellcheck).
#
# Usage:
#   chain-author-check.sh --selftest
#   chain-author-check.sh [--repo ORG/REPO] [--author LOGIN] [--map PATH]
# Env fallbacks (Gitea Actions): GITHUB_REPOSITORY, GITHUB_ACTOR.
# Exit codes: 0 pass; 1 FAIL (author-class violation); 2 system error;
#             3 selftest failed.
set -uo pipefail

MAP_DEFAULT="$(cd "$(dirname "$0")/.." && pwd)/registry/lane-chain-map.tsv"
REPO="${GITHUB_REPOSITORY:-}"
AUTHOR="${GITHUB_ACTOR:-}"
MAP="$MAP_DEFAULT"
MODE="check"

while [ $# -gt 0 ]; do
  case "$1" in
    --selftest) MODE="selftest"; shift ;;
    --repo) REPO="${2:-}"; shift 2 ;;
    --author) AUTHOR="${2:-}"; shift 2 ;;
    --map) MAP="${2:-}"; shift 2 ;;
    *) echo "usage: $0 [--selftest] [--repo ORG/REPO] [--author LOGIN] [--map PATH]" >&2; exit 2 ;;
  esac
done

fail()  { printf 'D34-FAIL: %s\n' "$1"; exit 1; }
warn()  { printf 'D34-WARN: %s\n' "$1"; }
ok()    { printf 'D34-PASS: %s\n' "$1"; }

today() { date +%F; }

# check_one REPO AUTHOR MAP -> exit 0/1; prints verdict lines.
# Split out so the selftest can drive it without re-exec (fixtures).
check_one() {
  _repo="$1"; _author="$2"; _map="$3"
  [ -n "$_repo" ] || fail "no repo resolved (set --repo or GITHUB_REPOSITORY)"
  [ -n "$_author" ] || fail "no author resolved (set --author or GITHUB_ACTOR)"
  [ -f "$_map" ] || fail "map not found: $_map"

  # rows for this repo (all modes)
  rows="$(awk -F'\t' -v r="$_repo" '$1 == r && $1 !~ /^#/ { print }' "$_map")"
  if [ -z "$rows" ]; then
    fail "repo ${_repo} is not in the lane-chain map — a guarded repo without a chain of record cannot merge (add it by PR: registry/lane-chain-map.tsv)"
  fi

  # an unexpired exception row wins over the plain-row verdict (break-glass)
  exc_row="$(printf '%s\n' "$rows" | awk -F'\t' '$8 == "exception" { print }' | head -n 1)"
  if [ -n "$exc_row" ]; then
    exc_builder="$(printf '%s' "$exc_row" | awk -F'\t' '{print $3}')"
    exc_ref="$(printf '%s' "$exc_row" | awk -F'\t' '{print $9}')"
    exc_expiry="$(printf '%s' "$exc_ref" | grep -oE 'expiry=[0-9]{4}-[0-9]{2}-[0-9]{2}' | cut -d= -f2)"
    if [ -z "$exc_expiry" ]; then
      fail "break-glass row for ${_repo} has no expiry=YYYY-MM-DD in exception_ref — malformed, refusing"
    fi
    if [ "$(today)" \> "$exc_expiry" ]; then
      fail "break-glass window for ${_repo} expired ${exc_expiry} (${exc_ref}) — renew by PR or lose the exception"
    fi
    if [ "$_author" = "$exc_builder" ]; then
      ok "author ${_author} is the DOCUMENTED break-glass author for ${_repo} (window until ${exc_expiry}; ${exc_ref}) — audited, rare"
      return 0
    fi
  fi

  plain="$(printf '%s\n' "$rows" | awk -F'\t' '$8 != "exception" { print }' | head -n 1)"
  [ -n "$plain" ] || fail "repo ${_repo} has only a break-glass row and no plain chain row — malformed map entry"
  mode="$(printf '%s' "$plain" | awk -F'\t' '{print $8}')"
  builder="$(printf '%s' "$plain" | awk -F'\t' '{print $3}')"
  lane="$(printf '%s' "$plain" | awk -F'\t' '{print $2}')"

  if [ "$mode" = "deferred" ]; then
    warn "repo ${_repo} lane ownership is under review (ownership_review=yes, lane=${lane}) — enforcement deferred; author ${_author} passed ONLY pending the founder ruling"
    return 0
  fi

  [ "$mode" = "enforce" ] || fail "repo ${_repo} has unknown mode '${mode}' in the map — refusing"

  if [ "$_author" = "$builder" ]; then
    ok "author ${_author} is the mapped builder_ic of ${_repo} (lane ${lane}) — chain starts at builder-ic (D34)"
    return 0
  fi
  fail "author ${_author} is NOT the mapped builder_ic (${builder}, lane ${lane}) of ${_repo} — chains start at builder-ic (D34, PILLAR-LAW section 12); coordinator/dispatcher identities never author implementation"
}

case "$MODE" in
  check)
    check_one "$REPO" "$AUTHOR" "$MAP"
    ;;
  selftest)
    FIX="$(cd "$(dirname "$0")/.." && pwd)/tests/fixtures/d34/lane-chain-map-fixture.tsv"
    [ -f "$FIX" ] || { echo "selftest: fixture map missing: $FIX" >&2; exit 3; }
    fails=0
    # red/green corpus: case -> expected(pass|fail)
    run_case() {
      desc="$1"; expect="$2"; repo="$3"; author="$4"
      out="$(check_one "$repo" "$author" "$FIX" 2>&1)"
      rc=$?
      if [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; then
        echo "selftest FAIL ($desc): unexpected exit $rc: $out"; fails=$((fails+1)); return
      fi
      if [ "$expect" = "pass" ] && [ "$rc" -ne 0 ]; then
        echo "selftest FAIL ($desc): expected pass, got: $out"; fails=$((fails+1)); return
      fi
      if [ "$expect" = "fail" ] && [ "$rc" -ne 1 ]; then
        echo "selftest FAIL ($desc): expected fail, got rc=$rc: $out"; fails=$((fails+1)); return
      fi
      echo "selftest ok ($desc)"
    }
    run_case "compliant builder_ic author passes"        pass  "KNEL/KNELBMS"          "facilities-builder-ic"
    run_case "coordinator-identity author fails"         fail  "KNEL/KNELBMS"          "coo"
    run_case "wrong-lane builder fails"                  fail  "KNEL/KNELBMS"          "sre-builder-ic"
    run_case "reviewer_ic is not an author"              fail  "KNEL/KNELBMS"          "facilities-reviewer-ic"
    run_case "manager is not an author"                  fail  "KNEL/KNELBMS"          "facilities-manager"
    run_case "unmapped guarded repo fails closed"        fail  "ACME/some-repo"        "sre-builder-ic"
    run_case "deferred (ownership-review) row passes"    pass  "TSYSGroupCorporate/TSYSOS" "coo"
    run_case "unexpired break-glass author passes"       pass  "KNEL/KNELInventory"    "ic-builder"
    run_case "non-exception author during window fails"  fail  "KNEL/KNELInventory"    "coo"
    run_case "expired break-glass window fails"          fail  "KNEL/KNELMonitoring"   "ic-builder"
    if [ "$fails" -gt 0 ]; then
      echo "selftest: $fails case(s) FAILED"; exit 3
    fi
    echo "selftest: all cases green"
    ;;
  *) exit 2 ;;
esac
