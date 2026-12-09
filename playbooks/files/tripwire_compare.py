#!/usr/bin/env python3
"""Tripwire drift comparator (CR 444 canon, wired under CR 600).

Usage: tripwire_compare.py OK_BASELINE DARK_BASELINE OK_CSV DARK_CSV FAILED_CSV

Prints drift classes: NEW-OK, REGRESSION, NEW-DARK, FAILED-HOSTS, NO-DRIFT.
Report-only: always exits 0. OWUI tripwire lineage: ok-post445/unre-post445
baselines; re-cut 2026-12-09 as post566 from AWX ad-hoc job 3970 evidence
(post-CR-566 credential-80 world), with the ^[a-z0-9-]+$ filter excluding
GLPI-imported non-host CIs.
"""
import sys


def read_names(path):
    with open(path, "r", encoding="utf-8") as fh:
        return {line.strip() for line in fh if line.strip()}


def csv_to_set(raw):
    return {name for name in raw.split(",") if name}


def main():
    ok_base = read_names(sys.argv[1])
    dark_base = read_names(sys.argv[2])
    ok_now = csv_to_set(sys.argv[3])
    dark_now = csv_to_set(sys.argv[4])
    failed_now = csv_to_set(sys.argv[5])

    new_ok = sorted(ok_now - ok_base)
    regression = sorted(ok_base - ok_now)
    new_dark = sorted(dark_now - dark_base)
    ok_still_dark = sorted(set(dark_base) & ok_now)

    print("=== Fleet key-conformance tripwire drift report ===")
    print("VERIFIED (ok now): %d | DARK (unreachable): %d | FAILED: %d" % (
        len(ok_now), len(dark_now), len(failed_now)))
    if new_ok:
        print("NEW-OK (in ok set, not in baseline): " + ",".join(new_ok))
    if regression:
        print("REGRESSION (baseline-ok hosts lost): " + ",".join(regression))
    if new_dark:
        print("NEW-DARK (new unreachable vs dark baseline): " + ",".join(new_dark))
    if failed_now:
        print("FAILED-HOSTS (reachable, conformance failed): " + ",".join(failed_now))
    if ok_still_dark:
        print("OK-STILL-DARK (baseline-dark hosts now ok — candidate NEW-OK): " + ",".join(ok_still_dark))
    if not (new_ok or regression or new_dark or failed_now or ok_still_dark):
        print("NO-DRIFT: ok set identical to baseline; dark set unchanged.")


if __name__ == "__main__":
    main()
