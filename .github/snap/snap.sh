#!/bin/bash
# usage: snap.sh base OUT | snap.sh fix OUT BASE_RESULT
# Runs from the root of the repository. Exits 0 only when each check passes.
set -u -o pipefail
export LC_ALL=C

mode=$1 out=$2 base_result=${3:-}
tools=$(cd "$(dirname "$0")" && pwd)
snapshots=Tests/__Snapshots__
device="iPhone SE (3rd generation)"
bundle_limit_kb=$((200 * 1024))
red=0

mkdir -p "$out"
work=$(mktemp -d)

say() { echo "$*" | tee -a "$out/report.txt"; }
problem() { red=1; echo "::error::$*"; say "RED: $*"; }
count() { wc -l < "$1" | tr -d ' '; }

finish() {
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    { echo "### $mode"; echo '```'; cat "$out/report.txt"; echo '```'; } >> "$GITHUB_STEP_SUMMARY"
  fi
  exit "$red"
}
stop() { problem "$*"; finish; }

# run_pass NAME CLASSES: runs the tests ("all", or classes separated by commas).
# Returns 1 when the list of failed snapshots is not complete.
run_pass() {
  local name=$1 classes=$2 code class artifacts="$out/$1-images" bundle="$work/$1.xcresult"
  local filter=()
  if [ "$classes" != all ]; then
    for class in ${classes//,/ }; do filter+=("-only-testing:LottieTests/$class"); done
  fi
  mkdir -p "$artifacts"

  # The same command as `rake test:package`. xcodebuild gives TEST_RUNNER_X to the tests as X.
  TEST_RUNNER_SNAPSHOT_ARTIFACTS="$artifacts" xcodebuild test -scheme "Lottie (iOS)" \
    -destination "platform=iOS Simulator,name=$device" \
    -resultBundlePath "$bundle" ${filter[@]+"${filter[@]}"} > "$work/$name.log" 2>&1
  code=$?
  gzip -c "$work/$name.log" > "$out/$name-xcodebuild.log.gz"
  say "$name: xcodebuild exit $code"

  if [ ! -d "$bundle" ] ||
    ! xcrun xcresulttool get test-results tests --path "$bundle" > "$out/$name-tests.json"; then
    tail -40 "$work/$name.log"
    problem "$name: no test result. The build failed or the simulator is missing."
    return 1
  fi
  if [ "$name" = "$mode" ] && [ "$(du -sk "$bundle" | cut -f1)" -lt "$bundle_limit_kb" ]; then
    cp -R "$bundle" "$out/$name.xcresult"
  fi

  if ! python3 -I "$tools/analyze.py" "$out/$name-tests.json" "$artifacts" "$code" "$classes" "$out/$name" \
    > "$work/$name-problems.txt" 2>&1; then
    tail -40 "$work/$name.log"
    tee -a "$out/report.txt" < "$work/$name-problems.txt"
    problem "$name: the list of failed snapshots is not complete"
    return 1
  fi
  say "$name: $(tr '\n' ',' < "$out/$name-counts.txt")"
}

changed_snapshots() { git status --porcelain --untracked-files=all -- "$snapshots" | sed "s|^...$snapshots/||" | sort; }

# --- The first pass, on the snapshots of the repository -----------------------

{
  echo "image ${ImageOS:-?} ${ImageVersion:-?}"
  sw_vers
  xcodebuild -version
  xcrun simctl list devices available | grep -F "$device ("
} > "$out/runner.txt" 2>&1 || stop "$device is not available on this runner"

if [ "$mode" = base ]; then source_sha=$BASE_SHA; else source_sha=$FIX_SHA; fi
[ "$(git rev-parse HEAD)" = "$source_sha" ] || stop "the checkout is not at $source_sha"

run_pass "$mode" all || finish
[ -z "$(changed_snapshots)" ] || problem "$mode: a snapshot without a reference: $(changed_snapshots | head -3 | tr '\n' ' ')"
say "$mode: $(count "$out/$mode-failed.txt") failed snapshots, $(count "$out/$mode-other.txt") other failures"

if [ "$mode" = base ]; then
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "usable=true" >> "$GITHUB_OUTPUT"; fi
  finish
fi

# --- FIX: the names that fail here and not on BASE ----------------------------

[ "$(git rev-parse HEAD^)" = "$BASE_SHA" ] || stop "the parent of FIX is not BASE"
if [ ! -f "$base_result/base-failed.txt" ] || [ ! -f "$base_result/base-other.txt" ]; then stop "the BASE lists are missing"; fi

comm -13 <(cut -f1 "$base_result/base-other.txt" | sort -u) <(cut -f1 "$out/fix-other.txt" | sort -u) > "$out/other-only-on-fix.txt"
[ ! -s "$out/other-only-on-fix.txt" ] || problem "tests that fail only on FIX: $(tr '\n' ' ' < "$out/other-only-on-fix.txt")"

comm -13 "$base_result/base-failed.txt" "$out/fix-failed.txt" > "$out/only-on-fix.txt"
[ -s "$out/only-on-fix.txt" ] || stop "no snapshot fails only on FIX: there is nothing to record"
say "only on FIX: $(count "$out/only-on-fix.txt")"

while IFS= read -r name; do
  git ls-files --error-unmatch -- "$snapshots/$name" > /dev/null 2>&1 || stop "$name is not in the repository"
done < "$out/only-on-fix.txt"
classes=$(cut -d/ -f1 "$out/only-on-fix.txt" | sort -u | paste -sd, -)

# --- Record: a snapshot without a reference is written and its test fails -----

while IFS= read -r name; do
  mkdir -p "$out/old-snapshots/$(dirname "$name")"
  mv "$snapshots/$name" "$out/old-snapshots/$name" || stop "cannot take away $name"
done < "$out/only-on-fix.txt"
run_pass record "$classes" || finish
while IFS= read -r name; do
  [ -s "$snapshots/$name" ] || stop "$name was not recorded"
  mkdir -p "$out/new-snapshots/$snapshots/$(dirname "$name")"
  cp "$snapshots/$name" "$out/new-snapshots/$snapshots/$name"
done < "$out/only-on-fix.txt"
changed_snapshots | cmp -s - "$out/only-on-fix.txt" || problem "the changed files are not the recorded files"

# --- Verify: the recorded names must pass -------------------------------------

run_pass verify "$classes" || finish
comm -12 "$out/only-on-fix.txt" "$out/verify-failed.txt" > "$out/recorded-but-fails.txt"
[ ! -s "$out/recorded-but-fails.txt" ] || problem "recorded, but fails again: $(tr '\n' ' ' < "$out/recorded-but-fails.txt")"
sort -u "$out/record-failed.txt" "$out/verify-failed.txt" | comm -13 "$out/fix-failed.txt" - > "$out/unstable.txt"
[ ! -s "$out/unstable.txt" ] || say "WARNING: passed in the first pass, failed later: $(tr '\n' ' ' < "$out/unstable.txt")"

# --- Control: BASE sources and old snapshots on this same machine -------------
# A name that also fails here fails because of the runner, not because of FIX.

if ! git checkout -q "$FIX_SHA" -- "$snapshots" || ! git checkout -q "$BASE_SHA" -- Sources ||
  ! git diff --quiet "$BASE_SHA" -- Sources || [ -n "$(changed_snapshots)" ]; then
  stop "cannot restore BASE for the control"
fi
run_pass control "$classes" || finish
comm -12 "$out/only-on-fix.txt" "$out/control-failed.txt" > "$out/noise.txt"
comm -23 "$out/only-on-fix.txt" "$out/control-failed.txt" > "$out/real.txt"
while IFS= read -r name; do
  mkdir -p "$out/noise-snapshots/$(dirname "$name")"
  mv "$out/new-snapshots/$snapshots/$name" "$out/noise-snapshots/$name"
done < "$out/noise.txt"
[ -s "$out/real.txt" ] || problem "each name that fails only on FIX also fails with the BASE sources on this machine"

grep -vE "$EXPECTED" "$out/real.txt" > "$out/unexpected.txt"
if [ -s "$out/unexpected.txt" ]; then
  echo "::warning::Look at the names in unexpected.txt before use"
  say "WARNING: not one of the expected samples: $(tr '\n' ' ' < "$out/unexpected.txt")"
fi
say "real changes: $(count "$out/real.txt"), runner noise: $(count "$out/noise.txt"), unexpected: $(count "$out/unexpected.txt")"
sed 's/^/  /' "$out/real.txt" | tee -a "$out/report.txt"
finish
