#!/usr/bin/env bash
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Tests for .github/workflows/review-gate.yml. The gate's script is taken
# straight from the workflow's run: block, so these run the code callers
# get, against sample pull requests, under each awk installed: mawk is
# ubuntu-latest's awk, and gawk where present. The changed-files lookup is
# replaced by $FILES, and gh (used for the bot exemption's commit lookup) by
# a stub that prints $COMMITS.
#
# Usage: review-gate/test.sh
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
wf=$root/.github/workflows/review-gate.yml
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The step's run: block, without its indent.
awk '
  /^        run: \|$/ { f = 1; next }
  f && /^          / { sub(/^          /, ""); print; next }
  f && /^[[:space:]]*$/ { print; next }
  f { exit }
' "$wf" >"$work/gate.sh"
# shellcheck disable=SC2016 # the literal text of the gate's script
sed 's|^files=$(gh api .*|files="$FILES"|' "$work/gate.sh" >"$work/gate.sh.new" && mv "$work/gate.sh.new" "$work/gate.sh"
# shellcheck disable=SC2016
if ! grep -qx 'files="$FILES"' "$work/gate.sh" || [[ $(wc -l <"$work/gate.sh") -lt 50 ]]; then
  echo "review-gate/test.sh: couldn't take the gate's script out of $wf; update the extraction" >&2
  exit 1
fi

mkdir "$work/bin"
cat >"$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Stands in for: gh api repos/R/pulls/N/commits --paginate --jq '<author logins>'
case "$*" in
  *"/commits"*) printf '%s\n' "${COMMITS:?a bot-exemption case must set COMMITS}" ;;
  *) echo "gh stub: unexpected call: gh $*" >&2; exit 9 ;;
esac
STUB
chmod +x "$work/bin/gh"

pass=0
fail=0
long="Checked retries on 4xx, nil map handling, the close race, and the context cancel path; pinned each with a test."

# t NAME WANT_EXIT TITLE BODY [FILES] [CODE_PATTERN]; AUTHOR and COMMITS
# may be set for the bot exemption.
t() {
  local name=$1 want=$2 out got line
  out=$(PATH="$work/bin:$awkdir:$PATH" REPO=go-steer/example PR_NUMBER=1 \
    PR_AUTHOR="${AUTHOR:-someone}" EXEMPT_BOTS='["github-actions[bot]", "go-steer-bot[bot]"]' \
    PR_TITLE="$3" PR_BODY="$4" FILES="${5:-a.go}" CODE_PATTERN="${6:-\.go$}" \
    MIN_CHARS=80 REQUIRE_PREFIX=true bash "$work/gate.sh" 2>&1)
  got=$?
  if [[ $got == "$want" ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL [$awkname] $name: want exit $want, got $got:"
    while IFS= read -r line; do echo "    $line"; done <<<"$out"
  fi
}

cases() {
  t "no code" 0 "feat: x" "" "README.md"
  t "bad pattern" 1 "feat: x" "" "a.go" "("
  t "heading section" 0 "feat: x" $'## Summary\nx\n\n## Adversarial review\n'"$long"$'\n## Test plan\nok'
  t "short" 1 "feat: x" $'## Adversarial review\nlooked.'
  t "para lead" 0 "feat: x" "Adversarial review: $long"
  t "bold label own line" 0 "feat: x" $'**Adversarial review:**\n\n- '"$long"
  t "label then heading" 1 "feat: x" $'Adversarial review:\n\n## Test plan\n'"$long"
  t "backtick fence only" 1 "feat: x" $'## Adversarial review\n```\n'"$long"$'\n```'
  t "tilde fence only" 1 "feat: x" $'## Adversarial review\n~~~\n'"$long"$'\n~~~'
  t "tilde inside backtick" 1 "feat: x" $'## Adversarial review\n```\n~~~\n'"$long"$'\n```'
  t "text after tilde fence" 0 "feat: x" $'## Adversarial review\n~~~\ncode\n~~~\n'"$long"
  t "template comment only" 1 "feat: x" $'## Adversarial review\n<!-- Describe the risks you checked, what you found, and what you did about each one of them -->\n\n## Test plan'
  t "multiline comment only" 1 "feat: x" $'## Adversarial review\n<!--\n'"$long"$'\n-->'
  t "unclosed comment" 1 "feat: x" $'## Adversarial review\n<!-- '"$long"
  t "comment plus text" 0 "feat: x" $'## Adversarial review\n<!-- hint -->\n'"$long"
  t "fix without pre-fix" 1 "fix: y" "Adversarial review: $long"
  t "fix with pre-fix" 0 "Fix(core): y" $'Adversarial review: '"$long"$'\nThe test fails\nwithout the fix.'
  t "pre-fix only in comment" 1 "fix: y" $'Adversarial review: '"$long"$'\n<!-- note that the test fails before the fix -->'
  t "pre-fix only in tilde fence" 1 "fix: y" $'Adversarial review: '"$long"$'\n~~~\npre-fix: FAIL\n~~~'
  t "crlf body" 0 "feat: x" $'## Adversarial review\r\n'"$long"$'\r\n'
  t "comment mentioned in prose" 0 "feat: x" $'## Summary\nIgnore `<!--` in markdown.\n\n## Adversarial review\n'"$long"$'\n\n## Test plan\n<!-- template -->'
  t "comment syntax in review" 0 "feat: x" $'## Adversarial review\nStrips `<!--` to `-->` spans. '"$long"
  t "comment inside tilde fence only" 1 "feat: x" $'## Adversarial review\n~~~\n<!-- x -->\n'"$long"$'\n~~~'
  t "comment closes, text after" 0 "feat: x" $'## Adversarial review\n<!-- a\nb --> '"$long"
  t "comment inside paragraph" 0 "feat: x" $'Adversarial review: checked retries on 4xx and nil maps;\n<!-- hint -->\nthe close race and the cancel path are both pinned with tests now.'
  t "paragraph mention, then heading" 0 "feat: x" $'Adversarial review: see below.\n\n## Adversarial review\n'"$long"
  t "text on the heading line" 0 "feat: x" "## Adversarial review: $long"
  t "text after em dash on heading" 0 "feat: x" "## Adversarial review — $long"
  t "heading word run-on is not a heading" 1 "feat: x" "## Adversarial reviewers: $long"
  t "empty heading, paragraph form" 0 "feat: x" $'## Adversarial review\n## Test plan\nok\n\nAdversarial review: '"$long"
  t "inline code is not a fence" 0 "feat: x" $'```foo``` was checked.\n\n## Adversarial review\n'"$long"
  t "longer fence holds a short one" 1 "feat: x" $'## Adversarial review\nshort\n````\n```\n'"$long"$'\n````'
  t "closing fence with text is content" 1 "feat: x" $'## Adversarial review\n```\n``` not a close\n'"$long"$'\n```'
  t "four-space indent is not a fence" 0 "feat: x" $'## Adversarial review\n    ```\n'"$long"
  t "heading inside a fence is code" 1 "feat: x" $'```\n## Adversarial review\n'"$long"$'\n```\n## Adversarial review\nreal'
  t "paragraph ends at heading, heading wins" 0 "feat: x" $'Adversarial review: see below\n## Adversarial review\n'"$long"
  t "heading-line comment only" 1 "feat: x" "## Adversarial review <!-- List the risks you checked, what you found, and what you did about each one of them, in detail -->"
  t "heading-line comment, fix phrase hidden" 1 "fix: y" "## Adversarial review <!-- for a fix, say the test fails without the fix -->"$'\n'"$long"
  t "label-line comment only" 1 "feat: x" "Adversarial review: <!-- List the risks you checked, what you found, and what you did about each one of them -->"
  t "mid-line comment, real text" 0 "feat: x" "Adversarial review: <!-- hint --> $long"
  t "mid-line multi-line comment" 1 "feat: x" $'## Adversarial review\nshort <!-- '"$long"$'\nstill hidden -->'
  t "text, then unclosed comment" 0 "feat: x" $'## Adversarial review\n'"$long"' <!-- trailing'
  t "comment syntax in a double-backtick span" 0 "feat: x" $'## Adversarial review\nQuoted ``a ` <!-- b`` here. '"$long"
  AUTHOR="go-steer-bot[bot]" COMMITS="go-steer-bot[bot]" t "exempt bot, own commits" 0 "chore: bump" "" "a.go"
  AUTHOR="go-steer-bot[bot]" COMMITS=$'go-steer-bot[bot]\nalice' t "exempt bot, human commit" 1 "chore: bump" "" "a.go"
  AUTHOR="go-steer-bot[bot]" COMMITS=$'go-steer-bot[bot]\nalice' t "exempt bot, human commit, review" 0 "chore: bump" "Adversarial review: $long" "a.go"
  AUTHOR="github-actions[bot]" COMMITS="(an unlinked email)" t "exempt bot, unlinked commit" 1 "chore: x" "" "a.go"
  AUTHOR="dependabot[bot]" COMMITS="dependabot[bot]" t "unlisted bot" 1 "chore: x" "" "a.go"

  # core-agent's cases from before it moved to this workflow (#1385), the
  # soak dispatcher's commit-body paragraph among them.
  valid=$'## Summary\n\nFixes race.\n\n## Adversarial review\n\nSkeptic subagent over the staged diff. No correctness defects found after checking lock ordering and SQLite pragmas. Pre-fix failure verified.\n'
  t "bare phrase without heading is rejected" 1 "feat: add thing" "no adversarial review done"
  t "heading with trivial body is rejected" 1 "feat: add thing" $'## Adversarial review\n\nLGTM\n## Next section\nMore text here that should not count toward the adversarial review section.'
  t "fix PR without pre-fix mention is rejected" 1 "fix(attach): close race" $'## Adversarial review\n\nSkeptic subagent over the staged diff. Checked lock ordering, channel lifecycles, and goroutine teardown across all callers.'
  t "feat PR with substantive section passes" 0 "feat(attach): add endpoint" $'## Adversarial review\n\nSkeptic subagent over the staged diff. Checked lock ordering, channel lifecycles, and goroutine teardown across all callers.'
  t "fix PR with section and pre-fix mention passes" 0 "fix(attach): close race" "$valid"
  t "soak dispatcher Adversarial review: commit paragraph passes" 0 "fix(agent): fall back on empty summary" $'## Commits\n\nAdversarial review: skeptic subagent checked lock ordering, nil-slice returns, and pre-fix test failure before the fix landed.\n'
}

# mawk is the awk the gate runs under on ubuntu-latest: in CI, its absence
# is a failure, not a skip.
if [[ -n ${CI:-} ]] && ! command -v mawk >/dev/null; then
  echo "review-gate/test.sh: mawk not found; the gate runs under it on ubuntu-latest" >&2
  exit 1
fi

ran=0
for awkname in mawk gawk; do
  command -v "$awkname" >/dev/null || continue
  awkdir="$work/awk-$awkname"
  mkdir "$awkdir"
  ln -s "$(command -v "$awkname")" "$awkdir/awk"
  echo "review-gate: running under $awkname"
  cases
  ran=$((ran + 1))
done
if [[ $ran == 0 ]]; then
  awkname=awk awkdir=$work
  cases
fi

echo "review-gate: $pass passed, $fail failed"
[[ $fail == 0 ]]
