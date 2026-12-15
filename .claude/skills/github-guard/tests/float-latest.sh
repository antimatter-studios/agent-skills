#!/usr/bin/env bash
# float-latest.sh keeps the remote's `latest` tag on its highest stable version tag, vN.N.N,
# compared as versions (v0.10.0 is above v0.9.0) and never a release candidate. It does nothing
# unless the repository opts in with `[guards] float-latest = true` in .github-guard. With
# --check it is read-only and fails while `latest` is missing or names anything else, which is
# the CI side: a job with no write access can say the tag is wrong, and never move it.
#
#   tests/float-latest.sh [skill-dir]
set -uo pipefail

skill=${1:-$(cd "$(dirname "$0")/.." && pwd)}
script="$skill/float-latest.sh"
[ -f "$script" ] || { echo "missing float-latest.sh under $skill" >&2; exit 2; }

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
pass=0
fail=0

# new_repo NAME [ENABLED]: a clone of a bare remote holding commits a..e, tagged v0.9.0 (a),
# v0.10.0 (b, annotated), v0.2.0 (c), v0.11.0-rc1 (d) and release-notes (e), all pushed.
new_repo() {
  local name="$1" enabled="${2:-true}" c
  remote="$root/$name.git"
  repo="$root/$name"
  git init -q --bare "$remote"
  git init -q -b main "$repo"
  git -C "$repo" config user.email tests@example.invalid
  git -C "$repo" config user.name 'Guard tests'
  git -C "$repo" remote add origin "$remote"
  if [ "$enabled" != absent ]; then
    printf '[guards]\n\tfloat-latest = %s\n' "$enabled" >"$repo/.github-guard"
    git -C "$repo" add .github-guard
  fi
  for c in a b c d e; do
    git -C "$repo" commit -q --allow-empty -m "$c"
    sha[$c]=$(git -C "$repo" rev-parse HEAD)
  done
  git -C "$repo" tag v0.9.0 "${sha[a]}"
  git -C "$repo" tag -a v0.10.0 -m release "${sha[b]}"
  git -C "$repo" tag v0.2.0 "${sha[c]}"
  git -C "$repo" tag v0.11.0-rc1 "${sha[d]}"
  git -C "$repo" tag release-notes "${sha[e]}"
  git -C "$repo" push -q origin main --tags
}
declare -A sha

remote_latest() {
  git --git-dir="$remote" rev-parse --quiet --verify 'refs/tags/latest^{commit}' 2>/dev/null
}

# verdict LABEL EXPECTED-EXIT PHRASE -- ARGS...
verdict() {
  local label="$1" expected="$2" phrase="$3" output rc
  shift 4
  output=$(cd "$repo" && bash "$script" "$@" 2>&1); rc=$?
  if [ "$rc" = "$expected" ] && [[ "$output" == *"$phrase"* ]]; then
    pass=$((pass + 1)); printf 'ok   %s\n' "$label"
  else
    fail=$((fail + 1)); printf 'FAIL %s — exit %s, wanted %s; output: %s\n' "$label" "$rc" "$expected" "$output"
  fi
}

# is LABEL ACTUAL EXPECTED
is() {
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1)); printf 'ok   %s\n' "$1"
  else
    fail=$((fail + 1)); printf 'FAIL %s — got %s, wanted %s\n' "$1" "$2" "$3"
  fi
}

# --- check, before latest exists ----------------------------------------------------------
new_repo fresh
verdict 'check fails when the remote has no latest' 1 'latest is missing' -- --check
is 'check moved nothing' "$(remote_latest)" ''

# --- float ---------------------------------------------------------------------------------
verdict 'float creates latest on the highest stable version' 0 'v0.10.0' --
is 'latest names v0.10.0, not v0.9.0 or the rc' "$(remote_latest)" "${sha[b]}"
verdict 'check passes once latest is on the highest version' 0 'v0.10.0' -- --check
verdict 'float again is a no-op' 0 'already' --
is 'the no-op left latest where it was' "$(remote_latest)" "${sha[b]}"

# --- latest left behind, then a newer release ----------------------------------------------
git -C "$repo" push -q --force origin "${sha[a]}:refs/tags/latest"
verdict 'check fails when latest is behind' 1 'v0.10.0' -- --check
is 'check did not move it' "$(remote_latest)" "${sha[a]}"
git -C "$repo" tag v0.10.1 "${sha[e]}"
git -C "$repo" push -q origin v0.10.1
verdict 'float moves latest forward to a new release' 0 'v0.10.1' --
is 'latest names v0.10.1' "$(remote_latest)" "${sha[e]}"

# --- latest ahead of every release ---------------------------------------------------------
git -C "$repo" push -q --force origin "${sha[d]}:refs/tags/latest"
verdict 'check fails when latest names an rc' 1 'v0.10.1' -- --check
verdict 'float brings it back to the highest stable version' 0 'v0.10.1' --
is 'latest names v0.10.1 again' "$(remote_latest)" "${sha[e]}"

# --- the remote, not the clone, decides ----------------------------------------------------
git -C "$repo" tag v9.0.0 "${sha[a]}"
verdict 'a version tag only in the clone is not a release' 0 'v0.10.1' -- --check

# --- no stable version at all --------------------------------------------------------------
new_repo bare-tags
git -C "$repo" push -q origin :refs/tags/v0.9.0 :refs/tags/v0.10.0 :refs/tags/v0.2.0
verdict 'float refuses when there is no stable version' 1 'no stable version tag' --
verdict 'check refuses when there is no stable version' 1 'no stable version tag' -- --check
is 'nothing was created' "$(remote_latest)" ''

# --- opt-in --------------------------------------------------------------------------------
for state in false absent; do
  new_repo "off-$state" "$state"
  verdict "float is a no-op with float-latest $state" 0 'not enabled' --
  verdict "check is a no-op with float-latest $state" 0 'not enabled' -- --check
  is "nothing was created with float-latest $state" "$(remote_latest)" ''
done
new_repo clone-override false
git -C "$repo" config github-guard.guards.float-latest true
verdict 'the per-clone switch turns it on' 0 'v0.10.0' --

# --- arguments -----------------------------------------------------------------------------
verdict 'an unknown option is refused' 2 'usage' -- --frobnicate
verdict 'a remote that does not exist is refused' 1 'nowhere' -- --remote nowhere


[ "$fail" = 0 ] || exit 1
echo "float-latest: all $pass checks passed"
