#!/usr/bin/env bash
# Qualify the exact release-runtime artifact from one PR run on the trusted Logic
# host, then post an exact-SHA commit status that the required `build` job consumes. Invoke this
# entrypoint only from a clean checkout of protected `origin/main`; the candidate checkout is a
# separate argument. Same-repository and fork pull requests are both accepted: the candidate runs
# with neither the status token nor stdin, and only this trusted wrapper can publish the status.
# Fork PRs: a maintainer runs this only after reviewing the exact head; candidate code runs on this host with the invoking user's local access.
set -euo pipefail

SHA="${1:-}"
RUN_ID="${2:-}"
CANDIDATE_ROOT="${3:-}"
REPO="MongLong0214/logic-pro-mcp"
CONTEXT="logic-native-e2e"
TRUSTED_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
readonly API_SOCKET_TIMEOUT_SECONDS=120
readonly API_CALL_DEADLINE_SECONDS=600

reuse_only=0
readonly_verify=0
expected_attempt=""
policy=cancel
if [ "$#" -eq 4 ] && [[ "$4" =~ ^--reuse-pass=([1-9][0-9]*)$ ]]; then
  expected_attempt="${BASH_REMATCH[1]}"
  policy=pass
  reuse_only=1
fi
if [ "$#" -eq 4 ] && [[ "$4" =~ ^--verify-pass=([1-9][0-9]*)$ ]]; then
  expected_attempt="${BASH_REMATCH[1]}"
  policy=pass
  reuse_only=1
  readonly_verify=1
fi
if [ "$#" -eq 4 ] && [ "$4" = --reuse-only ]; then reuse_only=1; fi
if { [ "$#" -ne 3 ] && [ "$reuse_only" != 1 ]; } || ! [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || ! [[ "$RUN_ID" =~ ^[1-9][0-9]*$ ]] \
    || [ ! -d "$CANDIDATE_ROOT" ]; then
  echo "Usage: $0 EXACT_CANDIDATE_SHA CI_RUN_ID /path/to/clean-candidate-worktree [--reuse-only|--reuse-pass=ATTEMPT|--verify-pass=ATTEMPT]" >&2
  exit 1
fi
command -v python3 >/dev/null
if [ "${LOGIC_NATIVE_STATUS_TOKEN+x}" = x ] || [ "${GH_TOKEN+x}" = x ] \
    || [ "${GITHUB_TOKEN+x}" = x ]; then
  echo "Error: pass the trusted status token on stdin; token environment variables are refused." >&2
  exit 1
fi
unset status_token
if ! IFS= read -r status_token || [ -z "$status_token" ]; then
  echo "Error: a trusted status token is required on stdin (gh auth token | bash $0 ...)." >&2
  exit 1
fi
# The wrapper reads the token once and keeps it in one non-exported shell variable. Trusted API
# children receive it through stdin only; candidate code receives neither the token nor stdin.

CANDIDATE_ROOT="$(cd "$CANDIDATE_ROOT" && pwd -P)"
cd "$TRUSTED_ROOT"
require_release_origin() {
  local root="$1" origin_url
  origin_url="$(git -C "$root" remote get-url origin)"
  case "$origin_url" in
    git@github.com:MongLong0214/logic-pro-mcp.git|https://github.com/MongLong0214/logic-pro-mcp.git|https://github.com/MongLong0214/logic-pro-mcp) ;;
    *)
      echo "Error: refusing repository origin '$origin_url' at $root." >&2
      exit 1
      ;;
  esac
}
require_release_origin "$TRUSTED_ROOT"
require_release_origin "$CANDIDATE_ROOT"
git -C "$TRUSTED_ROOT" fetch --quiet origin main
require_clean() {
  local root="$1" changes
  changes="$(git -C "$root" status --porcelain)" || return 1
  [ -z "$changes" ] || { printf 'not clean: %s\n%s\n' "$root" "$changes" >&2; return 1; }
}
trusted_sha="$(git -C "$TRUSTED_ROOT" rev-parse origin/main)"
[[ "$trusted_sha" =~ ^[0-9a-f]{40}$ ]]
test "$(git -C "$TRUSTED_ROOT" rev-parse HEAD)" = "$trusted_sha"
require_clean "$TRUSTED_ROOT"
test "$(git -C "$CANDIDATE_ROOT" rev-parse HEAD)" = "$SHA"
require_clean "$CANDIDATE_ROOT"

# This macOS host is the only trusted publisher. Hold the same lock across both
# live and reuse invocations, through final validation and status readback.
# All trusted invocations on this account share the lock even under different HOME values.
proof_dir="$(python3 -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')/.cache/logic-pro-mcp/native"
(umask 077; mkdir -p "$proof_dir")
exec 9>>"$proof_dir/$SHA.lock"
python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' || {
  echo "A trusted publisher already owns this merge" >&2
  exit 75
}
proof() { python3 -I "$TRUSTED_ROOT/Scripts/ci_native_proof.py" "$@"; }

work="$(mktemp -d "${TMPDIR:-/tmp}/logic-pro-mcp-native-ci.XXXXXX")"
# Results are posted only once the run attempt is known; `target_url` stays empty until then.
target_url=""
receipt=""
identity_confirmed=0
succeeded=0
run_ended=0

trusted_api() {
  local method="$1" endpoint="$2"
  shift 2
  printf '%s\n' "$status_token" | python3 -I -c '
import json, math, signal, sys, urllib.error, urllib.parse, urllib.request

class StripCrossOriginAuthorization(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, new_url):
        redirected = super().redirect_request(request, fp, code, message, headers, new_url)
        if redirected is None:
            return None
        old = urllib.parse.urlsplit(request.full_url)
        new = urllib.parse.urlsplit(new_url)
        old_origin = (old.scheme.lower(), old.hostname, old.port)
        new_origin = (new.scheme.lower(), new.hostname, new.port)
        if old_origin != new_origin:
            redirected.remove_header("Authorization")
        return redirected

method, url, socket_timeout_text, overall_deadline_text, *fields = sys.argv[1:]
socket_timeout = float(socket_timeout_text)
overall_deadline = int(overall_deadline_text)
if not math.isfinite(socket_timeout) or socket_timeout <= 0 or overall_deadline <= 0:
    raise SystemExit("trusted GitHub API timeouts must be finite and positive")
token = sys.stdin.readline().rstrip("\n")
if not token:
    raise SystemExit("trusted GitHub API token was empty")
if len(fields) % 2:
    raise SystemExit("trusted GitHub API fields must be key/value pairs")
payload = dict(zip(fields[::2], fields[1::2]))
data = json.dumps(payload).encode("utf-8") if method == "POST" else None
request = urllib.request.Request(
    url,
    data=data,
    method=method,
    headers={
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
        "X-GitHub-Api-Version": "2022-11-28",
    },
)
def overall_timeout(signum, frame):
    raise TimeoutError("trusted GitHub API overall deadline exceeded")

previous_handler = signal.signal(signal.SIGALRM, overall_timeout)
signal.alarm(overall_deadline)
try:
    try:
        opener = urllib.request.build_opener(StripCrossOriginAuthorization())
        with opener.open(request, timeout=socket_timeout) as response:
            while True:
                chunk = response.read(1024 * 1024)
                if not chunk:
                    break
                sys.stdout.buffer.write(chunk)
    except urllib.error.HTTPError as error:
        sys.stderr.buffer.write(error.read())
        raise
finally:
    signal.alarm(0)
    signal.signal(signal.SIGALRM, previous_handler)
' "$method" "https://api.github.com/$endpoint" \
    "$API_SOCKET_TIMEOUT_SECONDS" "$API_CALL_DEADLINE_SECONDS" "$@"
}

post_status() {
  local state="$1" description="$2"
  trusted_api POST "repos/$REPO/statuses/$SHA" \
    state "$state" context "$CONTEXT" description "$description" \
    target_url "$target_url" > "$work/status-ack.json"
}

# GitHub lists statuses newest first. Stop when the target is known. For
# reuse we instead need every consecutive PASS back to the live start.
read_native_statuses() {
  local target="$1" page=1 suffix="" more
  while true; do
    trusted_api GET "repos/$REPO/commits/$SHA/statuses?per_page=100$suffix" \
      > "$work/status-page.json" 2>/dev/null || return 2
    more="$(python3 -I - "$work" "$page" "$CONTEXT" "$target" <<'PY'
import json, sys
from pathlib import Path
work, page, context, target = Path(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
path = work / "statuses.json"
rows = json.loads((work / "status-page.json").read_text(encoding="utf-8"))
if not isinstance(rows, list) or len(rows) > 100 or any(
        not isinstance(row, dict) or not isinstance(row.get("context"), str)
        or type(row.get("id")) is not int or row["id"] < 1 for row in rows):
    sys.exit("invalid status page")
history = [] if page == 1 else json.loads(path.read_text(encoding="utf-8"))
history.extend(rows)
if len({row["id"] for row in history}) != len(history):
    sys.exit("overlapping status pages")
native = [row for row in history if row["context"].casefold() == context]
found = (any(row["context"] == context and row.get("target_url") == target for row in native)
         if target else any(row.get("state") != "success" for row in native))
path.write_text(json.dumps(history), encoding="utf-8")
print("more" if len(rows) == 100 and not found else "done")
PY
)" || return 2
    [ "$more" != "done" ] || return 0
    [ "$more" = more ] || return 2
    page=$((page + 1))
    suffix="&page=$page"
  done
}

success_already_published() {
  read_native_statuses "$target_url" || return 2
  python3 -I - "$work/statuses.json" "$CONTEXT" "$target_url" "$receipt" <<'PY'
import json, sys
context, target, receipt = sys.argv[2:5]
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError):
    raise SystemExit(2)
for row in rows:
    if row["context"] != context or row.get("target_url") != target:
        continue
    creator = row.get("creator")
    if not isinstance(creator, dict) or row.get("state") not in ("success", "pending", "failure", "error"):
        raise SystemExit(2)
    if (row["state"] == "success" and row.get("description") == receipt
            and creator.get("login") == "MongLong0214" and creator.get("id") == 97578200):
        raise SystemExit(0)
    raise SystemExit(3)
raise SystemExit(1)
PY
}

finish() {
  local status="$?" observed=0
  if [ "$succeeded" -ne 1 ] && [ "$identity_confirmed" -eq 1 ]; then
    success_already_published || observed=$?
    # A read error cannot establish that the delivered success is absent.
    if [ "$observed" -eq 1 ] || [ "$observed" -eq 3 ]; then
      if [ "$run_ended" -eq 1 ]; then
        post_status failure "CI run ended before native qualification finished; repeat it on a fresh attempt" || true
      else
        post_status failure "Exact artifact failed native Logic qualification" || true
      fi
    fi
  fi
  rm -rf "$work"
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

validate_run() {
  python3 -I - "$1" "$SHA" "$RUN_ID" "$REPO" "$2" "$CANDIDATE_ROOT" "${3:-}" "${4:-}" <<'PY'
import json, subprocess, sys
run = json.load(open(sys.argv[1], encoding="utf-8"))
expected_sha, expected_id, expected_repo = sys.argv[2], int(sys.argv[3]), sys.argv[4]
if run.get("id") != expected_id:
    raise SystemExit("CI run id mismatch")
if (run.get("repository") or {}).get("full_name") != expected_repo:
    raise SystemExit("CI run repository mismatch")
if run.get("event") != "pull_request":
    raise SystemExit("native CI qualification requires a pull_request run")
if run.get("path") != ".github/workflows/ci.yml":
    raise SystemExit("native CI qualification requires the exact ci.yml workflow")
# The run must be active both when qualification starts and when its result is published. A run
# that ended in between is a dead attempt: the status below names this attempt's URL and receipt,
# the consumer accepts only the CURRENT attempt's status, and every re-run is a new attempt, so a
# status posted for a dead attempt can never be consumed. Exit 75 tells the caller it ended.
# A run whose remaining jobs are waiting for a runner reports "queued", not "in_progress"; it is
# still alive and its native job will consume this attempt's status. Only a completed run, or one
# that already carries a conclusion, has ended.
ended = run.get("status") == "completed" or run.get("conclusion") is not None
if ended and sys.argv[8] == "final":
    print("ERROR: the CI run (attempt %s) ended (status=%s, conclusion=%s) before this native result "
          "could be published. Nothing is posted as success for it: any re-run is a new attempt, and "
          "the consumer accepts only the current attempt's status. A fresh attempt is needed, and the "
          "native qualification must be repeated against it."
          % (run.get("run_attempt"), run.get("status"), run.get("conclusion")), file=sys.stderr)
    raise SystemExit(75)
if ended and not (sys.argv[8] == "verified" and run.get("conclusion") == "success"):
    raise SystemExit("native CI qualification requires an active non-cancelled run")
run_attempt = run.get("run_attempt")
if isinstance(run_attempt, bool) or not isinstance(run_attempt, int) or run_attempt < 1:
    raise SystemExit("CI run attempt is not a positive integer")
if sys.argv[7] and run_attempt != int(sys.argv[7]):
    raise SystemExit("CI run attempt changed during native qualification")
pull_requests = run.get("pull_requests") or []
if len(pull_requests) != 1:
    raise SystemExit("native CI qualification requires exactly one pull request identity")
pull_request = pull_requests[0]
head_sha = (pull_request.get("head") or {}).get("sha")
base_sha = (pull_request.get("base") or {}).get("sha")
expected_repo_url = f"https://api.github.com/repos/{expected_repo}"
# The head repository may be a fork; only the base repository, base ref, merge SHA, run attempt
# and artifact bind the candidate.
if (pull_request.get("base") or {}).get("repo", {}).get("url") != expected_repo_url:
    raise SystemExit("pull request base repository identity mismatch")
if (pull_request.get("base") or {}).get("ref") != "main":
    raise SystemExit("native CI qualification requires pull request base main")
if run.get("head_sha") != head_sha:
    raise SystemExit("CI run head SHA differs from its pull request head")
if not all(isinstance(value, str) and len(value) == 40 for value in (head_sha, base_sha)):
    raise SystemExit("CI run lacks exact pull request head/base SHAs")

# For pull_request workflows GitHub checks out the synthetic merge candidate while the Actions
# run API exposes the source branch as `head_sha`. Bind both identities instead of pretending they
# are equal: the artifact/status SHA must be the exact checkout, whose ordered parents are the
# base and head recorded by this run. A source-only SHA or a merge made from another base fails.
parents = subprocess.check_output(
    ["git", "-C", sys.argv[6], "show", "-s", "--format=%P", expected_sha], text=True
).strip().split()
if parents != [base_sha, head_sha]:
    raise SystemExit(
        "candidate SHA is not the exact pull request merge of this run's base and head")
with open(sys.argv[5], "w", encoding="utf-8") as output:
    print(run_attempt, file=output)
PY
}

# A fork pull request run has an empty `pull_requests` array. Its identity is resolved through the
# trusted API: exactly one open PR for the run head SHA whose base is this repository's main.
# The API call (lookup_fork_pull_request) and the use of its answer (apply_fork_pull_request) are
# separate so the final liveness read can come AFTER the call and still see the identity: the read
# is then the last API call before the success POST on every branch.
lookup_fork_pull_request() {
  local run_file="$1" head_query
  rm -f "$work/resolved-pulls.json"
  head_query="$(python3 -I - "$run_file" <<'PY'
import json, sys, urllib.parse
run = json.load(open(sys.argv[1], encoding="utf-8"))
if not run.get("pull_requests") and run.get("event") == "pull_request":
    owner = ((run.get("head_repository") or {}).get("owner") or {}).get("login")
    branch = run.get("head_branch")
    if not owner or not branch or not run.get("head_sha"):
        raise SystemExit("CI run lacks a head repository owner, branch or SHA")
    print("state=open&base=main&per_page=100&head=" + urllib.parse.quote(f"{owner}:{branch}", safe=""))
PY
)"
  [ -n "$head_query" ] || return 0
  trusted_api GET "repos/$REPO/pulls?$head_query" > "$work/pulls.json"
  python3 -I - "$run_file" "$work/pulls.json" "$REPO" "$work/resolved-pulls.json" <<'PY'
import json, sys
run = json.load(open(sys.argv[1], encoding="utf-8"))
pulls = json.load(open(sys.argv[2], encoding="utf-8"))
repo = sys.argv[3]
head_repo = (run.get("head_repository") or {}).get("full_name")
if not isinstance(pulls, list) or not head_repo:
    raise SystemExit("pull request lookup did not return a list for a known head repository")
matches = [
    pull for pull in pulls
    if pull.get("state") == "open"
    and (pull.get("head") or {}).get("sha") == run.get("head_sha")
    and ((pull.get("head") or {}).get("repo") or {}).get("full_name") == head_repo
    and ((pull.get("base") or {}).get("repo") or {}).get("full_name") == repo
    and (pull.get("base") or {}).get("ref") == "main"
]
if len(matches) != 1:
    raise SystemExit(
        f"native CI qualification requires exactly one open main pull request for the run head, found {len(matches)}")
with open(sys.argv[4], "w", encoding="utf-8") as output:
    json.dump(matches, output)
PY
}
# No API call: put the resolved identity into a run response that has an empty `pull_requests`.
apply_fork_pull_request() {
  local run_file="$1"
  [ -f "$work/resolved-pulls.json" ] || return 0
  python3 -I - "$run_file" "$work/resolved-pulls.json" <<'PY'
import json, sys
run = json.load(open(sys.argv[1], encoding="utf-8"))
if not run.get("pull_requests"):
    run["pull_requests"] = json.load(open(sys.argv[2], encoding="utf-8"))
    with open(sys.argv[1], "w", encoding="utf-8") as output:
        json.dump(run, output)
PY
}

trusted_api GET "repos/$REPO/actions/runs/$RUN_ID" > "$work/run.json"
cp "$work/run.json" "$work/run-raw.json"
lookup_fork_pull_request "$work/run-raw.json"
apply_fork_pull_request "$work/run.json"
phase=""
if [ "$policy" = pass ]; then phase=verified; fi
validate_run "$work/run.json" "$work/run-attempt.txt" "$expected_attempt" "$phase"

trusted_api GET "repos/$REPO/actions/runs/$RUN_ID/artifacts?per_page=100" \
  > "$work/artifacts.json"
run_attempt="$(cat "$work/run-attempt.txt")"

# `release-build` does not run again in a failed-only rerun, so the artifact it published lives in
# the most recent earlier attempt of this same run (same run id, same head SHA) in which it ran.
# Ask the run's jobs API; if release-build ran in THIS attempt only this attempt's artifact counts.
fetch_run_jobs() {
  local page=1 count
  trusted_api GET "repos/$REPO/actions/runs/$RUN_ID/attempts/$run_attempt" > "$work/attempt.json"
  while [ "$page" -le 20 ]; do
    trusted_api GET "repos/$REPO/actions/runs/$RUN_ID/jobs?filter=all&per_page=100&page=$page" \
      > "$work/jobs-page-$page.json"
    count="$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["jobs"]))' \
      "$work/jobs-page-$page.json")"
    [ "$count" -ge 100 ] || break
    page=$((page + 1))
  done
  [ "$page" -le 20 ] || page=20
  python3 -I - "$work" "$page" > "$work/jobs.json" <<'PY'
import json, sys
print(json.dumps([json.load(open(f"{sys.argv[1]}/jobs-page-{n}.json", encoding="utf-8"))
                  for n in range(1, int(sys.argv[2]) + 1)]))
PY
}
select_artifact_attempt() {
  python3 -I - "$1" "$run_attempt" "$work/attempt.json" <<'PY'
import json, sys
from datetime import datetime
def when(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00"))
pages = json.load(open(sys.argv[1], encoding="utf-8"))
current = int(sys.argv[2])
run_started = when(json.load(open(sys.argv[3], encoding="utf-8")).get("run_started_at"))
jobs = [job for page in pages for job in page["jobs"] if job.get("name") == "release-build"]
here = [job for job in jobs if job.get("run_attempt") == current]
if len(here) > 1:
    raise SystemExit(f"expected at most one release-build job for attempt {current}, found {len(here)}")
if here and when(here[0].get("started_at")) >= run_started:
    print(current)
    raise SystemExit(0)
def earlier(job):
    return (isinstance(job.get("run_attempt"), int) and not isinstance(job["run_attempt"], bool)
            and 0 < job["run_attempt"] < current and job.get("conclusion") == "success")
# GitHub writes the entry of a carried-over job some seconds after the attempt starts. Until then the
# latest earlier success stands for it; that entry may itself be carried over, so its times decide.
before = [job for job in jobs if earlier(job)]
same = here[0] if here else max(before, key=lambda job: job["run_attempt"], default=None)
origin = [job["run_attempt"] for job in before
          if job.get("started_at") == same.get("started_at")
          and job.get("completed_at") == same.get("completed_at")]
if not origin:
    raise SystemExit("carried-over release-build has no earlier successful attempt that ran it")
print(min(origin))
PY
}
validate_artifacts() {
  if [ "$2" -lt "$run_attempt" ]; then
    local strict="$reuse_only"
    if [ "$policy" = pass ]; then strict=0; fi
    if ! proof carry "$work" "$RUN_ID" "$run_attempt" "$2" "$strict"; then
      [ "$reuse_only" = 1 ] && return 76
      return 75
    fi
  fi
  python3 -I - "$1" "$RUN_ID" "$2" "$3" "$run_attempt" <<'PY'
import json, re, sys
body = json.load(open(sys.argv[1], encoding="utf-8"))
name = f"release-runtime-{sys.argv[2]}-{sys.argv[3]}"
if sys.argv[3] != sys.argv[5] and any(
        row.get("name") == f"release-runtime-{sys.argv[2]}-{sys.argv[5]}"
        for row in body.get("artifacts", [])):
    raise SystemExit("an artifact exists for this attempt, so an earlier attempt's is not used")
matches = [row for row in body.get("artifacts", []) if row.get("name") == name]
if len(matches) != 1:
    raise SystemExit(f"expected one current {name!r} artifact, found {len(matches)}")
artifact = matches[0]
if artifact.get("expired") is not False:
    raise SystemExit("release runtime artifact is expired or has unknown expiry state")
artifact_id = artifact.get("id")
digest = artifact.get("digest")
if isinstance(artifact_id, bool) or not isinstance(artifact_id, int) or artifact_id < 1:
    raise SystemExit("release runtime artifact id is not a positive integer")
if not isinstance(digest, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
    raise SystemExit("release runtime artifact has no canonical SHA-256 digest")
with open(sys.argv[4], "w", encoding="utf-8") as output:
    json.dump({"id": artifact_id, "digest": digest}, output, sort_keys=True)
PY
}
fetch_run_jobs
artifact_attempt="$(select_artifact_attempt "$work/jobs.json")"
validate_artifacts "$work/artifacts.json" "$artifact_attempt" "$work/artifact.json"

artifact_id="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' \
  "$work/artifact.json")"
artifact_digest="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["digest"])' \
  "$work/artifact.json")"
artifact_hash="${artifact_digest#sha256:}"
target_url="https://github.com/$REPO/actions/runs/$RUN_ID/attempts/$run_attempt"
receipt="Native PASS a=$run_attempt id=$artifact_id d=$artifact_hash"
test "${#receipt}" -le 140
# A failed-only retry can carry an identical runtime forward. Only protected main
# can reissue a trusted result. Exit 76 asks the train to perform a full live run.
verify_prior_success() {
  local limit="$run_attempt" prior attempts
  if [ "$policy" = pass ] && python3 -I -c 'import json,sys; sys.exit(json.load(open(sys.argv[1]))["status"] != "completed")' "$work/run.json"; then
    limit=$((run_attempt + 1))
    readonly_verify=1
  else
    [ "$readonly_verify" = 0 ] && [ "$artifact_attempt" -lt "$run_attempt" ] || return 76
  fi
  [ "$(git -C "$CANDIDATE_ROOT" rev-parse "$SHA^1")" = "$trusted_sha" ] || return 76
  local workflow=.github/workflows/ci.yml protected
  protected="$(git rev-parse "HEAD:$workflow")" || return 76
  [ "$(git -C "$CANDIDATE_ROOT" rev-parse "$SHA:$workflow")" = "$protected" ] || return 76
  git -C "$CANDIDATE_ROOT" show "$SHA:docs/canon/MANIFEST.json" > "$work/manifest.json" || return 76
  trusted_api GET "repos/$REPO/commits/$SHA/status?per_page=100" > "$work/combined.json" || return 76
  read_native_statuses "" || return 79
  attempts="$(proof attempts "$work" "$RUN_ID" "$limit")" || return 76
  for prior in $attempts; do
    trusted_api GET "repos/$REPO/actions/runs/$RUN_ID/attempts/$prior" > "$work/attempt-$prior.json" || return 76
  done
  proof check "$work" "$SHA" "$RUN_ID" "$run_attempt" "$policy" || return 76
}
if [ "$reuse_only" = 1 ]; then
  verify_prior_success
else
  # An interrupted caller can come back after a delivered success. Do not reset
  # it to pending, including when we cannot currently observe the status history.
  if success_already_published; then
    echo "This exact attempt already has a trusted native success."
    exit 0
  else
    history=$?
    if [ "$history" = 2 ]; then echo "Could not read native status history" >&2; exit 79; fi
  fi
  # Only the trusted parent retains the observed process token. GitHub records
  # the installation commitment before any candidate code gets to execute.
  before="$(proof observe "$SHA" "$target_url" "$receipt")" || before=""
  pending="Native RUN a=$run_attempt id=$artifact_id d=$artifact_hash"
  if [ -n "$before" ]; then pending="Native RUN a=$run_attempt id=$artifact_id i=${before#* }"; fi
  identity_confirmed=1
  post_status pending "$pending"
fi

mkdir "$work/runtime"
trusted_api GET "repos/$REPO/actions/artifacts/$artifact_id/zip" > "$work/runtime.zip"
test "$(shasum -a 256 "$work/runtime.zip" | awk '{print $1}')" = "$artifact_hash"
python3 -I - "$work/runtime.zip" "$work/runtime" <<'PY'
import os, shutil, stat, sys, zipfile

archive_path, destination = sys.argv[1], os.path.realpath(sys.argv[2])
expected = {"LogicProMCP", "candidate-sha.txt"}
limits = {"LogicProMCP": 256 * 1024 * 1024, "candidate-sha.txt": 128}
if not os.path.isdir(destination) or os.listdir(destination):
    raise SystemExit("runtime extraction directory is not a fresh empty directory")

with zipfile.ZipFile(archive_path, "r") as archive:
    members = archive.infolist()
    names = [member.filename for member in members]
    if len(members) != 2 or len(set(names)) != 2 or set(names) != expected:
        raise SystemExit("release runtime archive must contain exactly the two expected files")
    for member in members:
        name = member.filename
        mode = member.external_attr >> 16
        file_type = stat.S_IFMT(mode)
        if (member.is_dir() or name.startswith("/") or "\\" in name
                or member.external_attr & 0x10
                or any(part in ("", ".", "..") for part in name.split("/"))):
            raise SystemExit(f"unsafe release runtime member path: {name!r}")
        if member.flag_bits & 0x1:
            raise SystemExit(f"encrypted release runtime member: {name!r}")
        if file_type not in (0, stat.S_IFREG):
            raise SystemExit(f"non-regular release runtime member: {name!r}")
        if member.file_size < 1 or member.file_size > limits[name]:
            raise SystemExit(f"release runtime member has invalid size: {name!r}")
    bad_member = archive.testzip()
    if bad_member is not None:
        raise SystemExit(f"release runtime member failed CRC validation: {bad_member!r}")
    for member in members:
        destination_path = os.path.join(destination, member.filename)
        descriptor = os.open(
            destination_path,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            0o600,
        )
        with archive.open(member, "r") as source, os.fdopen(descriptor, "wb") as output:
            shutil.copyfileobj(source, output)
PY
test "$(cat "$work/runtime/candidate-sha.txt")" = "$SHA"
if [ "$reuse_only" = 0 ]; then
  # The verified merge's first parent is this run's exact PR base. Read only
  # added lines and the candidate's registry as data, never candidate Python.
  claims="$(python3 -I - "$CANDIDATE_ROOT" "$SHA" <<'PY'
import json, os, re, subprocess, sys

root, sha = sys.argv[1:]
def git(*args):
    return subprocess.check_output(["git", "-C", root, *args], encoding="utf-8")

diff = git("diff", "--no-ext-diff", "--no-textconv", "--text", "--no-color", "-U0",
           sha + "^1", sha, "--", "CHANGELOG.md")
added = "\n".join(line[1:] for line in diff.partition("\n@@ ")[2].splitlines() if line.startswith("+"))
claims = set()
if added:
    registry = git("show", sha + ":Sources/LogicProMCP/Server/OperationRegistry.swift").split("\n}", 1)[0]
    operations = set(re.findall(r'^    case \w+ = "([^"]+)"', registry, re.M))
    if not operations:
        raise SystemExit("cannot read candidate operation IDs")
    domains = {op.split(".", 1)[0] for op in operations}
    added = re.sub(r"\blogic_(\w+)[ .](\w+)", r"\1.\2", added)
    for domain, command in re.findall(r"\b(\w+)\.(\w+)\b", added):
        if domain in domains:
            claims.add(domain + "." + command)
    for name in re.findall(r"`(\w+)`", added):
        matches = [op for op in operations if op.endswith("." + name)]
        if len(matches) == 1:
            claims.update(matches)
    # As in qualification_summary.declared_claims: a line that says what changed is no claim for a command on
    # the public not-qualified list (#1586). A promise stays one: <!-- claims: a, b -->.
    listed = json.loads(git("show", sha + ":docs/qualification/not-qualified-logic13.json"))["entries"]
    claims -= {entry["operation"] for entry in listed}
    for names in re.findall(r"<!-- claims: (.*?) -->", added):
        claims.update(name.strip() for name in names.split(","))
existing = os.environ.get("LPM_CLAIMED_OPERATIONS", "").split(",")
print(",".join(sorted(claims.difference(existing))))
PY
)"
  if [ -n "$claims" ]; then
    export LPM_CLAIMED_OPERATIONS="${LPM_CLAIMED_OPERATIONS+${LPM_CLAIMED_OPERATIONS},}$claims"
  fi
  chmod 0755 "$work/runtime/LogicProMCP"
  env -u GH_TOKEN -u GITHUB_TOKEN -u LOGIC_NATIVE_STATUS_TOKEN -u status_token \
    GH_CONFIG_DIR="$work/candidate-gh-empty" \
    bash "$TRUSTED_ROOT/Scripts/release-qualify.sh" \
    "$work/runtime/LogicProMCP" "$CANDIDATE_ROOT" < /dev/null 9>&-
fi
test "$(cat "$work/runtime/candidate-sha.txt")" = "$SHA"
test "$(shasum -a 256 "$work/runtime.zip" | awk '{print $1}')" = "$artifact_hash"
test "$(git -C "$TRUSTED_ROOT" rev-parse origin/main)" = "$trusted_sha"
test "$(git -C "$TRUSTED_ROOT" rev-parse HEAD)" = "$trusted_sha"
require_clean "$TRUSTED_ROOT"
test "$(git -C "$CANDIDATE_ROOT" rev-parse HEAD)" = "$SHA"
require_clean "$CANDIDATE_ROOT"
if [ "$reuse_only" = 0 ] && [ -n "$before" ] && [ "$(proof observe "$SHA" "$target_url" "$receipt")" != "$before" ]; then
  echo "Logic process or installed image changed during live qualification" >&2
  exit 1
fi
trusted_api GET "repos/$REPO/actions/runs/$RUN_ID/artifacts?per_page=100" \
  > "$work/artifacts-success.json"
fetch_run_jobs
test "$(select_artifact_attempt "$work/jobs.json")" = "$artifact_attempt"
validate_artifacts "$work/artifacts-success.json" "$artifact_attempt" "$work/artifact-success.json"
cmp -s "$work/artifact.json" "$work/artifact-success.json"
if [ "$reuse_only" = 1 ]; then verify_prior_success; fi
# A completed green retry may have carried its successful native job too.
# Its receipt is read-only. Never publish to a finished attempt.
if [ "$policy" = pass ] && [ "$readonly_verify" = 1 ]; then
  trusted_api GET "repos/$REPO/actions/runs/$RUN_ID" > "$work/latest.json"
  python3 -I - "$work/run.json" "$work/latest.json" <<'PY'
import json, sys
before, after = (json.load(open(path)) for path in sys.argv[1:])
if any(before[k] != after[k] for k in ("id", "run_attempt", "head_sha", "status", "conclusion", "run_started_at")):
    raise SystemExit("completed run changed during verification")
PY
  echo "Verified carried native success on a completed run."
  exit 0
fi
# Liveness is judged LAST: after the final artifact, job and fork pull request calls and
# immediately before the success POST, so a run cancelled while those calls were made is seen. The
# fork identity is looked up first and applied to the final read without another call. What remains is the gap
# between this read and the POST. It fails safe: the status names this attempt's URL, a dead
# attempt has no consumer (the consumer accepts only the current attempt's status and every re-run
# is a new attempt), so a success that lands in that gap can never be used.
lookup_fork_pull_request "$work/run-raw.json"
trusted_api GET "repos/$REPO/actions/runs/$RUN_ID" > "$work/run-success.json"
apply_fork_pull_request "$work/run-success.json"
validate_run "$work/run-success.json" "$work/run-success-attempt.txt" "$run_attempt" final \
  || { validate_status="$?"; [ "$validate_status" -ne 75 ] || run_ended=1; exit "$validate_status"; }
# A dropped POST response can still mean success. Never overwrite an acknowledged
# or independently confirmed success with a failure from the EXIT trap.
identity_confirmed=0
acknowledged=0
if post_status success "$receipt" 2>"$work/post-error" &&
    proof ack "$target_url" "$receipt" < "$work/status-ack.json" 2>/dev/null; then
  acknowledged=1
fi
unavailable=1
for delay in 0 1 2; do
  sleep "$delay"
  if success_already_published; then
    succeeded=1
    break
  else
    observation=$?
    if [ "$observation" != 2 ]; then unavailable=0; fi
  fi
done
if [ "$succeeded" != 1 ]; then
  if [ "$unavailable" = 1 ] && [ "$acknowledged" = 1 ]; then
    echo "GitHub acknowledged this native success. The required hosted check must confirm it." >&2
  else
    echo "Native status delivery uncertain. Inspect this attempt before any further publication." >&2
    exit 79
  fi
fi
trap - EXIT INT TERM
rm -rf "$work"
if [ "$reuse_only" = 1 ]; then
  echo "Reused the prior exact-merge native success for this run."
else
  echo "Native Logic qualification passed and exact-SHA status was published."
fi
