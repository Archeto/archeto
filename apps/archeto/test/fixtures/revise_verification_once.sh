#!/bin/sh
# Fixture: paired implementer for `review_verified_finding.sh` (#1601 / bd-wnmi62).
# Pass 1 commits a real fix to `guard.txt`.
# Pass 2+ runs tests with no code change and declares `NO-FILE-CHANGE:`.
# With `$1 = DIRTY_AFTER_2`, pass 3+ instead leaves `guard.txt` uncommitted.
git_dir="$(git rev-parse --git-dir)"
counter_file="$git_dir/revise_verification_once_pass"
pass=0
[ -f "$counter_file" ] && pass="$(cat "$counter_file")"
pass=$((pass + 1))
echo "$pass" > "$counter_file"

if [ "$pass" -eq 1 ]; then
  echo "anchored guard (pass $pass)" >> guard.txt
  git add guard.txt >/dev/null 2>&1
  git -c user.email=fixture@example.com -c user.name=Fixture \
    commit -q -m "address F1.1 in guard.txt" >/dev/null 2>&1
  echo "FIXED: anchored the match in guard.txt:1"
elif [ "$pass" -ge 3 ] && [ "${1:-}" = "DIRTY_AFTER_2" ]; then
  echo "uncommitted edit (pass $pass)" >> guard.txt
  echo "FIXED: edited guard.txt"
else
  echo "NO-FILE-CHANGE: F2.1 — sourced .env and ran mix test test/check_test.exs (27/27 passed)"
fi
echo "arb done"
exit 0
