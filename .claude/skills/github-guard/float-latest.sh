#!/usr/bin/env bash
# float-latest — keep the remote's `latest` tag on its highest stable version tag.
#
#   float-latest.sh [--check] [--remote NAME]
#
# A consumer that pins `latest` (an action at @latest, a sibling cloned at latest) gets
# whatever that tag names, so it has to name the newest release and nothing else. The
# highest stable version is the highest vMAJOR.MINOR.PATCH tag ON THE REMOTE, compared
# as versions (v0.10.0 is above v0.9.0); a release candidate (v1.0.0-rc1) or any other
# name is never a candidate, and a tag that exists only in this clone is not a release.
#
# Without --check it moves `latest` there with a lease on the value it read, so a
# concurrent move fails instead of being overwritten. It is run by a person, with
# their own credentials, after a release tag is pushed: a pipeline needs no write
# access for this.
#
# With --check it is read-only, for CI: exit 1 while `latest` is missing or names any
# other commit, exit 0 when it is right. It never pushes.
#
# Off unless the repository opts in, with `[guards] float-latest = true` in
# .github-guard (or `git config github-guard.guards.float-latest true` for one clone);
# while off, both modes say so and exit 0.
#
# Exit: 0 right or moved, 1 wrong or failed, 2 usage.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=githooks/lib/common.sh
. "$here/githooks/lib/common.sh"

usage() { echo "usage: float-latest.sh [--check] [--remote NAME]" >&2; exit 2; }
die() { echo "latest: $*" >&2; exit 1; }

check=0
remote=origin
while [ $# -gt 0 ]; do
  case "$1" in
    --check) check=1 ;;
    --remote) [ $# -ge 2 ] || usage; remote="$2"; shift ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
  shift
done

if ! guard_enabled float-latest false 2>/dev/null; then
  echo "latest: float-latest is not enabled for this repository ([guards] float-latest in $GG_DECL_FILE)"
  exit 0
fi

refs=$(git ls-remote --tags "$remote" 2>/dev/null) || die "could not list the tags on $remote"

# name -> commit, peeling annotated tags; the raw value of latest is kept for the lease.
stable='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
declare -A raw peeled
while read -r sha ref; do
  name=${ref#refs/tags/}
  if [[ "$name" == *'^{}' ]]; then
    peeled[${name%'^{}'}]=$sha
  else
    raw[$name]=$sha
  fi
done <<<"$refs"
target() { local n="$1"; printf '%s' "${peeled[$n]:-${raw[$n]:-}}"; }

best=$(for name in "${!raw[@]}"; do [[ "$name" =~ $stable ]] && printf '%s\n' "$name"; done |
  sort -V | tail -n 1)
[ -n "$best" ] || die "$remote has no stable version tag (vMAJOR.MINOR.PATCH) for latest to name"
want=$(target "$best")
have=$(target latest)

if [ "$have" = "$want" ]; then
  if [ "$check" = 1 ]; then
    echo "latest: on $best ($want)"
  else
    echo "latest: already on $best ($want)"
  fi
  exit 0
fi

if [ "$check" = 1 ]; then
  if [ -z "$have" ]; then
    die "latest is missing on $remote; it should name $best ($want). Run float-latest.sh to move it"
  fi
  die "latest on $remote names $have, not $best ($want). Run float-latest.sh to move it"
fi

# The push needs the object here; fetch the release tag without touching local tags.
git fetch --quiet --no-tags "$remote" "refs/tags/$best" 2>/dev/null ||
  die "could not fetch $best from $remote"
commit=$(git rev-parse --verify --quiet 'FETCH_HEAD^{commit}') || die "$best does not name a commit"
[ "$commit" = "$want" ] || die "$best changed on $remote while it was read; run it again"

if ! git push --quiet --force-with-lease="refs/tags/latest:${raw[latest]:-}" "$remote" \
  "$commit:refs/tags/latest"; then
  die "could not move latest on $remote (did someone else move it?); run it again"
fi
echo "latest: moved to $best ($commit)${have:+, was $have}"
