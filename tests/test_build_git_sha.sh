#!/usr/bin/env bash
# tests/test_build_git_sha.sh
#
# Guards the GIT_SHA that build.rs bakes into the extension (build_info() and
# the "loaded (release build, ... git <sha>)" log line).  The value must follow
# HEAD in an incremental build; build.rs used to rerun only when .versions.toml
# changed, so a rebuild after a commit or a checkout reported the previous SHA.
#
# The probe is a tiny crate that reuses the repository's build.rs and
# .versions.toml unchanged, so the test runs in seconds and needs no
# PostgreSQL.  It builds the probe in a throwaway git repo, moves HEAD (new
# commit, branch switch, commit from a linked worktree, packed refs) and
# checks the SHA printed by the rebuilt binary each time.
#
# Usage:  bash tests/test_build_git_sha.sh   (from anywhere)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

export CARGO_TARGET_DIR="${WORK}/target"
unset GIT_SHA SOURCE_DATE_EPOCH
# Keep a developer's own git config from changing what the probe commits.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

REPO="${WORK}/probe"
mkdir -p "${REPO}/src"
cp "${ROOT}/build.rs" "${ROOT}/.versions.toml" "${REPO}/"
cat > "${REPO}/Cargo.toml" <<'EOF'
[package]
name = "git-sha-probe"
version = "0.0.0"
edition = "2024"
build = "build.rs"
publish = false
EOF
echo 'fn main() { println!("{}", env!("GIT_SHA")); }' > "${REPO}/src/main.rs"

fail() { echo "[FAIL] $*" >&2; exit 1; }

build_sha() { (cd "$1" && cargo run -q --offline); }
head_sha()  { git -C "$1" rev-parse --short HEAD; }
commit()    { git -C "$1" commit -q --allow-empty -m "$2"; }

check() {
    local label=$1 dir=$2 got want
    got="$(build_sha "${dir}")"
    want="$(head_sha "${dir}")"
    [ "${got}" = "${want}" ] || fail "${label}: binary reports git ${got}, HEAD is ${want}"
    echo "[  ok] ${label}: ${got}"
}

git -C "${REPO}" init -q -b main
git -C "${REPO}" add -A
commit "${REPO}" first
check "first build" "${REPO}"

commit "${REPO}" second
check "new commit on the same branch" "${REPO}"

git -C "${REPO}" checkout -q -b other
commit "${REPO}" on-other
check "commit on a new branch" "${REPO}"

git -C "${REPO}" checkout -q main
check "checkout back to main" "${REPO}"

# Refs that only exist in packed-refs after a gc must still be followed.
git -C "${REPO}" pack-refs --all
commit "${REPO}" after-pack
check "commit after pack-refs" "${REPO}"

# A linked worktree keeps HEAD in .git/worktrees/<name>, and its .git is a file.
git -C "${REPO}" worktree add -q -b wt "${WORK}/wt"
check "linked worktree, first build" "${WORK}/wt"
commit "${WORK}/wt" in-worktree
check "commit inside a linked worktree" "${WORK}/wt"

# GIT_SHA in the environment (CI) wins, and dropping it goes back to git.
got="$(cd "${REPO}" && GIT_SHA=cafef00d cargo run -q --offline)"
[ "${got}" = "cafef00d" ] || fail "GIT_SHA from the environment ignored: got ${got}"
echo "[  ok] GIT_SHA from the environment: ${got}"
check "GIT_SHA unset again" "${REPO}"

echo "all GIT_SHA checks passed"
