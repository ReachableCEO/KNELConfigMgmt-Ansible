#!/bin/bash
# GLPI software-catalog dedup — bounded duplicate-definition merge (D12 wave 2-3).
# Tracking: https://projects.knownelement.com/issues/1348  CR: https://cmdb.knownelement.com/front/change.form.php?id=351
# Usage: build /tmp/allsoft.tsv (search/Software dumps: id?name?installs), then run.
# Applied 2026-10-07: glpi-agent (4 defs -> 1) + zstd/zlib1g/xz-utils/whiptail; 12 defs removed,
# 89 install rows relinked, 0 rows lost. Full 1415-name dedup queued on #1348.
# Bounded GLPI Software dedup — top-N installed duplicate-name groups (D12 wave 2-3, CR 351)
# Canonical = def with most install rows. Relink rows by exact version-name match;
# create the version under canonical if missing; delete emptied versions + defs.
export PATH=/data2/TSGCOO/.local/bin:$PATH
cp /tmp/top-dup20.txt /tmp/top-names.txt
LOG=/tmp/dedup-log.txt
: > "$LOG"

while IFS= read -r NAME; do
  [ -z "$NAME" ] && continue
  ENC=$(printf '%s' "$NAME" | sed 's/ /%20/g')
  IDS=$(mglpi raw GET "/search/Software?criteria%5B0%5D%5Bfield%5D=1&criteria%5B0%5D%5Bsearchtype%5D=contains&criteria%5B0%5D%5Bvalue%5D=$ENC&forcedisplay%5B0%5D=2" 2>/dev/null | jq -r --arg n "$NAME" '.data[]? | select(.["1"] == $n) | .["2"]')
  CNT=$(echo "$IDS" | grep -c . )
  if [ "$CNT" -le 1 ]; then
    echo "[$NAME] single def, skip" >> "$LOG"
    continue
  fi
  # gather def -> version -> rowcount (+ version name)
  BEST_DEF=""; BEST_ROWS=-1
  declare -A DEFVER VNAME
  for D in $IDS; do
    TV=$(mglpi raw GET "/Software/$D/SoftwareVersion" 2>/dev/null | jq -r '.[].id')
    for V in $TV; do
      RC=$(mglpi raw GET "/search/Item_SoftwareVersion?criteria%5B0%5D%5Bfield%5D=4&criteria%5B0%5D%5Bsearchtype%5D=equals&criteria%5B0%5D%5Bvalue%5D=$V" 2>/dev/null | jq -r '.totalcount')
      VN=$(mglpi raw GET "/SoftwareVersion/$V" 2>/dev/null | jq -r '.name')
      DEFVER[$V]=$D; DEFVER[$V]=$D; VNAME[$V]="$VN"
      if [ "$RC" -gt "$BEST_ROWS" ]; then BEST_ROWS=$RC; BEST_DEF=$D; fi
    done
  done
  echo "[$NAME] defs: $IDS | canonical def $BEST_DEF (rows $BEST_ROWS)" >> "$LOG"
  for V in "${!DEFVER[@]}"; do
    D=${DEFVER[$V]}
    [ "$D" = "$BEST_DEF" ] && continue
    VN="${VNAME[$V]}"
    # find/create same-name version under canonical
    TARGET=""
    for CV in $(mglpi raw GET "/Software/$BEST_DEF/SoftwareVersion" 2>/dev/null | jq -r '.[].id'); do
      CN=$(mglpi raw GET "/SoftwareVersion/$CV" 2>/dev/null | jq -r '.name')
      [ "$CN" = "$VN" ] && TARGET=$CV && break
    done
    if [ -z "$TARGET" ]; then
      TARGET=$(mglpi raw POST /SoftwareVersion -data "{\"input\":{\"softwares_id\":$BEST_DEF,\"name\":\"$VN\"}}" 2>/dev/null | jq -r '.id')
      echo "[$NAME] created version $TARGET ($VN) under def $BEST_DEF" >> "$LOG"
    fi
    if [ -z "$TARGET" ] || [ "$TARGET" = "null" ]; then
      echo "[$NAME] ERROR: no target version for $VN; skipping version $V" >> "$LOG"
      continue
    fi
    # relink rows (skip computers already holding the target version)
    mglpi raw GET "/search/Item_SoftwareVersion?criteria%5B0%5D%5Bfield%5D=4&criteria%5B0%5D%5Bsearchtype%5D=equals&criteria%5B0%5D%5Bvalue%5D=$TARGET&forcedisplay%5B0%5D=3" 2>/dev/null | jq -r '.data[] | .["3"] // "?"' | sort -n > /tmp/holders.txt
    mglpi raw GET "/search/Item_SoftwareVersion?criteria%5B0%5D%5Bfield%5D=4&criteria%5B0%5D%5Bsearchtype%5D=equals&criteria%5B0%5D%5Bvalue%5D=$V&forcedisplay%5B0%5D=3" 2>/dev/null | jq -r '.data[] | [.["2"], (.["3"] // "?")] | @tsv' | while IFS=$'\t' read -r RID COMP; do
      if grep -qx "$COMP" /tmp/holders.txt; then
        echo "[$NAME] SKIP row $RID comp $COMP already on target" >> "$LOG"
      else
        OUT=$(mglpi raw PUT "/Item_SoftwareVersion/$RID" -data "{\"input\":{\"softwareversions_id\":$TARGET}}" 2>/dev/null | tail -1)
        echo "[$NAME] relink row $RID comp $COMP -> $OUT" >> "$LOG"
      fi
    done
    # delete the now-emptied version
    mglpi raw DELETE "/SoftwareVersion/$V" 2>/dev/null | tail -1 >> "$LOG"
  done
  # delete non-canonical defs (their versions should now be empty/gone)
  for D in $IDS; do
    [ "$D" = "$BEST_DEF" ] && continue
    LEFT=$(mglpi raw GET "/Software/$D/SoftwareVersion" 2>/dev/null | jq -r '.[].id' | grep -c .)
    if [ "$LEFT" -eq 0 ]; then
      OUT=$(mglpi raw DELETE "/Software/$D" 2>/dev/null | tail -1)
      echo "[$NAME] deleted def $D -> $OUT" >> "$LOG"
    else
      echo "[$NAME] def $D still has $LEFT versions; NOT deleted" >> "$LOG"
    fi
  done
  unset DEFVER VNAME
done < /tmp/top-names.txt
echo "=== done ==="
