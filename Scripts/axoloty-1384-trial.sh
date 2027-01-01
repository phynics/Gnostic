#!/usr/bin/env bash
# Disposable experiment for phynics/axoloty#1384. Not for merge.
#
# Runs every case of the paired catalogue comparison at this checkout's Axoloty
# pin, one short filter at a time, and collects the TRIAL lines.
#
#   heavy Scripts/axoloty-1384-trial.sh [CASE...]
#   TRIAL_ARMS=reader,released heavy Scripts/axoloty-1384-trial.sh case1G8
#
# To try another Axoloty commit: change `revision:` in Package.swift, run
# `heavy make resolve`, commit, and run this script again.
set -uo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."

cases=("$@")
if (( ${#cases[@]} == 0 )); then
    cases=(case1G8 case2Withdraw case2RenewedSibling case2UnseenLateResolve case3Reconnect
        case4OneNode case4Objects case4Stalled case4Providers case5StaleResolve case5OverlapAndDrop)
    grep -q ORDERED_READER Package.swift && cases+=(case2IdentityType)
fi
axoloty=$(grep -A4 '"identity" : "axoloty"' Package.resolved | grep -A3 state | grep -o '[0-9a-f]\{40\}' ||
    grep -A6 '"identity" : "axoloty"' Package.resolved | grep -o '[0-9a-f]\{40\}')
out=".testing/trial-$(git rev-parse --short HEAD)-$(date +%H%M%S)"
mkdir -p "$out"
echo "gnostic $(git rev-parse HEAD) axoloty $axoloty" | tee "$out/results.txt"
status=0
for case in "${cases[@]}"; do
    SECONDS=0
    EXTRA_CONTAINER_ENV="-e TRIAL_ARMS=${TRIAL_ARMS:-} -e TRIAL_QUIET_POLLS=${TRIAL_QUIET_POLLS:-3}" make test-one TEST_SETUP=unit \
        FILTER="CatalogueTrialTests/$case" > "$out/$case.log" 2>&1 || { status=1; echo "INCOMPLETE $case, see $out/$case.log"; }
    grep -ho 'TRIAL | .*' "$out/$case.log" | tee -a "$out/results.txt"
    echo "# $case took ${SECONDS}s"
done
echo "results: $out/results.txt; $(grep -c 'TRIAL | PASS' "$out/results.txt") pass, $(grep -c 'TRIAL | FAIL' "$out/results.txt") fail"
exit $status
