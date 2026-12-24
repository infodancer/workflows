#!/usr/bin/env bash
# Exercise the dependabot-auto-merge.yml decision step against a fake `gh`.
#
# The script under test is pulled out of the workflow at run time rather than
# copied here, so this tests the step callers actually run. Each case starts
# from API responses describing a PR that should merge, changes one thing, and
# checks the exit status and whether a merge or a dispatch was attempted.
#
# Requires: jq, and yq or python3 with PyYAML.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
workflow="$here/../.github/workflows/dependabot-auto-merge.yml"
step_name="Merge if every condition holds"

extract_step() {
  if command -v yq >/dev/null 2>&1; then
    yq -r ".jobs.merge.steps[] | select(.name == \"$step_name\") | .run" "$workflow"
  else
    python3 - "$workflow" "$step_name" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
for s in wf["jobs"]["merge"]["steps"]:
    if s.get("name") == sys.argv[2]:
        print(s["run"])
        break
else:
    sys.exit("step not found")
PY
  fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

step="$work/step.sh"
extract_step > "$step"
[ -s "$step" ] || { echo "FAIL: could not extract '$step_name' from $workflow"; exit 1; }

# The fake serves $FIX/<name>.json for each endpoint and records writes. An
# endpoint with no fixture answers the way GitHub does when the token lacks a
# permission. --jq is refused so the step keeps its filtering in jq, where
# these tests can see it.
mkdir "$work/bin"
cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  "pr merge"|"workflow run")
    echo "$*" >> "$FIX/writes"
    [ ! -e "$FIX/fail-${1}" ] || { echo "GraphQL: refused" >&2; exit 1; }
    exit 0 ;;
esac
[ "$1" = api ] || { echo "fake gh: unexpected: $*" >&2; exit 64; }
url=
for a in "${@:2}"; do
  case "$a" in
    --paginate|--slurp) ;;
    -*) echo "fake gh: unexpected flag $a" >&2; exit 64 ;;
    *) url=$a ;;
  esac
done
case "$url" in
  */commits/*/pulls*) f=pulls ;;
  */pulls/*/commits*) f=commits ;;
  */pulls/*/files*) f=files ;;
  */actions/runs*) f=runs ;;
  */check-runs*) f=checks ;;
  *) echo "fake gh: unexpected url $url" >&2; exit 64 ;;
esac
[ -e "$FIX/$f.json" ] || { echo "gh: Resource not accessible by integration (HTTP 403)" >&2; exit 1; }
cat "$FIX/$f.json"
GH
chmod +x "$work/bin/gh"

sha=1111111111111111111111111111111111111111

message() { # update-type...
  printf 'Bump things\n\nBody text\n\n---\nupdated-dependencies:\n'
  local t
  for t in "$@"; do
    printf -- '- dependency-name: example.com/dep\n  dependency-version: 1.2.3\n  dependency-type: direct:production\n'
    [ "$t" = none ] || printf '  update-type: version-update:semver-%s\n' "$t"
  done
  printf '...\n\nSigned-off-by: dependabot[bot] <support@github.com>\n'
}

# Every response is the --slurp shape: an array of pages.
baseline() {
  FIX="$work/$1"; export FIX; mkdir "$FIX"
  jq -n --arg s "$sha" '[[{number:7,state:"open",draft:false,user:{login:"dependabot[bot]"},
    head:{sha:$s,repo:{full_name:"o/r"}},base:{ref:"main",repo:{full_name:"o/r"}}}]]' > "$FIX/pulls.json"
  jq -n --arg s "$sha" --arg m "$(message minor patch)" '[[{sha:$s,author:{login:"dependabot[bot]"},
    committer:{login:"web-flow"},commit:{message:$m,verification:{verified:true}}}]]' > "$FIX/commits.json"
  jq -n '[[{filename:"go.mod",status:"modified",patch:"@@ -1 +1 @@\n github.com/hashicorp/unchanged v1.0.0\n-example.com/dep v1.2.2\n+example.com/dep v1.2.3"},
    {filename:"vendor/example.com/dep/big.go",status:"modified"}]]' > "$FIX/files.json"
  jq -n '[{workflow_runs:[{name:"CI",status:"completed",conclusion:"success"}]}]' > "$FIX/runs.json"
  jq -n '[{check_runs:[{name:"test",status:"completed",conclusion:"success"},
    {name:"opt",status:"completed",conclusion:"skipped"}]}]' > "$FIX/checks.json"
}

change() { # fixture jq-filter [jq args...]
  local f="$FIX/$1.json" q=$2; shift 2
  jq "$@" "$q" "$f" > "$f.new"
  mv "$f.new" "$f"
}

pass=0 fail=0
# check want-exit want-writes(none|merge|merge+dispatch) [text the log must contain]
check() {
  local name got=0 writes=none
  name=$(basename "$FIX")
  # Subshell environment mirrors the step's env block.
  PATH="$work/bin:$PATH" REPO=o/r SHA=$sha DEFAULT_BRANCH=main \
    DISPATCH_WORKFLOW="${dispatch:-}" GH_TOKEN=x GITHUB_STEP_SUMMARY="$FIX/summary" \
    bash -e "$step" > "$FIX/log" 2>&1 || got=$?
  if [ -e "$FIX/writes" ]; then
    writes=$(sed -E 's/^pr merge.*/merge/; s/^workflow run.*/dispatch/' "$FIX/writes" | paste -sd+)
  fi
  if [ "$got" -eq "$1" ] && [ "$writes" = "$2" ] && grep -qF -- "${3:-}" "$FIX/log"; then
    echo "ok   $name"
    pass=$((pass + 1))
  else
    echo "FAIL $name: want exit $1, writes $2, log containing '${3:-}'; got exit $got, writes $writes"
    sed 's/^/     | /' "$FIX/log"
    fail=$((fail + 1))
  fi
}

baseline minor-and-patch-merges; check 0 merge
# The merge is pinned to the commit that was checked.
if grep -qF -- "--match-head-commit $sha" "$FIX/writes"; then
  echo "ok   merge-is-pinned"; pass=$((pass + 1))
else
  echo "FAIL merge-is-pinned"; fail=$((fail + 1))
fi

dispatch=image.yml
baseline dispatches-after-merge; check 0 merge+dispatch
baseline no-dispatch-when-merge-fails; touch "$FIX/fail-pr"; check 1 merge
baseline dispatch-failure-is-reported; touch "$FIX/fail-workflow"; check 1 merge+dispatch "could not start"
dispatch=

# --- update size
baseline major-is-held
change commits '.[0][0].commit.message=$m' --arg m "$(message minor major)"; check 0 none "major"
baseline missing-update-type-is-held
change commits '.[0][0].commit.message=$m' --arg m "$(message minor none)"; check 0 none "Held"
baseline no-metadata-is-held
change commits '.[0][0].commit.message="Bump things"'; check 0 none "Held"
# Release notes are quoted in the message body, above the metadata block.
baseline metadata-in-body-is-ignored
change commits '.[0][0].commit.message=$m' --arg m "  update-type: version-update:semver-patch
$(message none)"; check 0 none "Held"

# --- HashiCorp
baseline hashicorp-in-manifest-is-held
change files '.[0][0].patch="@@ -1 +1 @@\n+github.com/HashiCorp/go-retry v1.0.0 // indirect"'; check 0 none "HashiCorp"
baseline hashicorp-in-vendor-path-is-held
change files '.[0] += [{filename:"vendor/github.com/hashicorp/x/a.go",status:"added"}]'; check 0 none "HashiCorp"
baseline hashicorp-on-second-page-is-held
change files '. += [[{filename:"a/.terraform.lock.hcl",patch:"+provider registry.terraform.io/hashicorp/aws"}]]'; check 0 none "HashiCorp"
baseline unreadable-manifest-diff-is-held
change files '.[0] += [{filename:"go.sum",status:"modified"}]'; check 0 none "go.sum"
baseline truncated-file-list-is-held
change files '[[range(3000)|{filename:"vendor/x/\(.).go"}]]'; check 0 none "Held"
baseline no-files-is-held
change files '[[]]'; check 0 none "Held"

# --- who wrote it
baseline human-commit-is-held
change commits '.[0] += [.[0][0] | .author.login="someone"]'; check 0 none "Held"
baseline unverified-commit-is-held
change commits '.[0][0].commit.verification.verified=false'; check 0 none "Held"
baseline author-without-account-is-held
change commits '.[0][0].author=null'; check 0 none "Held"
baseline human-pr-is-ignored
change pulls '.[0][0].user.login="someone"'; check 0 none "No open Dependabot PR"
baseline fork-pr-is-ignored
change pulls '.[0][0].head.repo.full_name="x/r"'; check 0 none "No open Dependabot PR"
baseline moved-head-is-ignored
change pulls '.[0][0].head.sha="2222"'; check 0 none "No open Dependabot PR"
baseline closed-pr-is-ignored
change pulls '.[0][0].state="closed"'; check 0 none "No open Dependabot PR"
baseline other-base-is-ignored
change pulls '.[0][0].base.ref="release"'; check 0 none "No open Dependabot PR"
baseline no-pr-is-ignored
change pulls '[[]]'; check 0 none "No open Dependabot PR"

# --- checks
baseline failed-check-is-held
change checks '.[0].check_runs[0].conclusion="failure"'; check 0 none "test"
baseline failed-check-on-second-page-is-held
change checks '. += [{check_runs:[{name:"late",status:"completed",conclusion:"failure"}]}]'; check 0 none "late"
baseline pending-check-is-held
change checks '.[0].check_runs[0] |= (.status="in_progress"|.conclusion=null)'; check 0 none "test"
baseline pending-workflow-is-named
change runs '.[0].workflow_runs += [{name:"Slow Test",status:"queued",conclusion:null}]'; check 0 none "Slow Test"
baseline failed-workflow-is-held
change runs '.[0].workflow_runs += [{name:"Slow Test",status:"completed",conclusion:"failure"}]'; check 0 none "Slow Test"
baseline all-skipped-is-held
change checks '.[0].check_runs |= map(.conclusion="skipped")'; check 0 none "Held"
baseline no-checks-is-held
change checks '[{check_runs:[]}]'; check 0 none "Held"

# --- an API error is a failure, never "nothing to do"
for f in pulls commits files runs checks; do
  baseline "denied-$f-fails"; rm "$FIX/$f.json"; check 1 none "HTTP 403"
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
