#!/bin/sh
# Fixture: reproduces the #1601 (bd-wnmi62) shape —
#   Round 1: REQUEST_CHANGES with a code finding F1.1 (guard.txt:1), FULL.
#   Round 2: REQUEST_CHANGES with VERIFICATION: PARTIAL raising a
#            verification-only finding F2.1 citing test/check_test.exs and .env
#            (re-prompted once by :partial_verification, still PARTIAL, raising F2.2).
#   Round 3+: APPROVE with CRITERIA [MET] and DISPOSITIONS for F2.1 & F2.2:
#     $1 = "VERIFIED"             -> [VERIFIED] with commands+outcome + FULL
#     $1 = "VERIFIED_PARTIAL"     -> [VERIFIED] with commands+outcome + PARTIAL
#     $1 = "VERIFIED_NO_COMMANDS" -> [VERIFIED] with no command cited + FULL
#     $1 = "ADDRESSED_UNTOUCHED"  -> [ADDRESSED] with no touched file + FULL
#
# Never invokes the paid CLI.
mode="${1:-VERIFIED}"
git_dir="$(git rev-parse --git-common-dir)"
counter_file="$git_dir/review_verified_finding_pass"
pass=0
[ -f "$counter_file" ] && pass="$(cat "$counter_file")"
pass=$((pass + 1))
echo "$pass" > "$counter_file"

if [ "$pass" -eq 1 ]; then
  echo "VERDICT: REQUEST_CHANGES"
  echo "CRITERIA:"
  echo "- [NOT MET] over-match guard is implemented — guard is missing"
  echo "- [MET] format and checks pass — initial state"
  echo "- **Medium**: the over-match guard is missing (guard.txt:1)."
  echo "  Suggested fix: anchor the match."
  echo "VERIFICATION: FULL"
elif [ "$pass" -le 3 ]; then
  # Pass 2 is round 2's initial review (VERIFICATION: PARTIAL); pass 3 is
  # round 2's :partial_verification re-prompt (sandbox still lacks .env).
  echo "VERDICT: REQUEST_CHANGES"
  echo "CRITERIA:"
  echo "- [MET] over-match guard is implemented — guard.txt:1 now anchors the match"
  echo "- [NOT MET] format and checks pass — tests were not run"
  echo "DISPOSITIONS:"
  echo "- [ADDRESSED] F1.1 — guard.txt:1 now anchors the match"
  if [ "$pass" -eq 3 ]; then
    echo "- [NOT ADDRESSED] F2.1 — tests still not run in sandbox"
  fi
  echo "- **Medium**: verification-only finding: run the tests in test/check_test.exs with .env sourced and record output."
  echo "VERIFICATION: PARTIAL — missing .env in sandbox; tests not run"
else
  echo "VERDICT: APPROVE"
  echo "CRITERIA:"
  echo "- [MET] over-match guard is implemented — guard.txt:1"
  echo "- [MET] format and checks pass — ran mix test (27/27 passed), mix format, mix credo, mix sobelow"
  echo "DISPOSITIONS:"
  case "$mode" in
    VERIFIED)
      echo "- [VERIFIED] F2.1 — ran \`mix test test/check_test.exs\` (27/27 passed), \`mix format --check-formatted\`, \`mix credo\`, \`mix sobelow\` (all passed)"
      echo "- [VERIFIED] F2.2 — ran \`mix test test/check_test.exs\` (27/27 passed), \`mix format --check-formatted\`, \`mix credo\`, \`mix sobelow\` (all passed)"
      echo "VERIFICATION: FULL"
      ;;
    VERIFIED_PARTIAL)
      echo "- [VERIFIED] F2.1 — ran \`mix test test/check_test.exs\` (27/27 passed)"
      echo "- [VERIFIED] F2.2 — ran \`mix test test/check_test.exs\` (27/27 passed)"
      echo "VERIFICATION: PARTIAL — dialyzer not run"
      ;;
    VERIFIED_NO_COMMANDS)
      echo "- [VERIFIED] F2.1 — all checks pass; no code change needed"
      echo "- [VERIFIED] F2.2 — all checks pass; no code change needed"
      echo "VERIFICATION: FULL"
      ;;
    ADDRESSED_UNTOUCHED)
      echo "- [ADDRESSED] F2.1 — I ran the checks myself this round; no code change was needed"
      echo "- [ADDRESSED] F2.2 — I ran the checks myself this round; no code change was needed"
      echo "VERIFICATION: FULL"
      ;;
  esac
fi
echo "arb done"
exit 0
