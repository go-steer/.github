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

# Tests for go-version-drift.sh against fixture repos and a fixed Go
# release list, without GitHub or Docker Hub.
# The expected lines are Markdown, so their backticks are literal:
# shellcheck disable=SC2016
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fx=$work/fixtures

cat >"$work/releases.json" <<'JSON'
[{"version": "go1.27.5", "stable": true}, {"version": "go1.26.12", "stable": true},
 {"version": "go1.28rc1", "stable": false}, {"version": "go1.26.11", "stable": false},
 {"version": "go1.25.9", "stable": true}]
JSON
D1=sha256:1111111111111111111111111111111111111111111111111111111111111111
D2=sha256:2222222222222222222222222222222222222222222222222222222222222222
mkdir -p "$fx"
printf '%s 1.26.11\n%s 1.26.12\n' "$D1" "$D2" >"$fx/digests"

# repo NAME PATH CONTENT... : write fixture files.
repo() {
  local name=$1
  shift
  while [[ $# -gt 0 ]]; do
    mkdir -p "$(dirname "$fx/$name/$1")"
    printf '%s\n' "$2" >"$fx/$name/$1"
    shift 2
  done
}

repo current go.mod $'module x\n\ngo 1.26.12' \
  Dockerfile $'ARG GO_VERSION=1.26.12\nFROM golang:${GO_VERSION}-alpine@'"$D2"' AS b' \
  .github/workflows/ci.yml $'env:\n  GO_VERSION: "1.26.12"'
repo toolchain go.mod $'module x\n\ngo 1.26.10\n\ntoolchain go1.27.5' Dockerfile 'FROM golang:1.26.12-alpine AS b'
repo floating go.mod $'module x\n\ngo 1.27' Dockerfile 'FROM golang:1.27-alpine' \
  .github/workflows/ci.yml '      go-version: "1.27"'
repo behind go.mod $'module x\n\ngo 1.26.11' sub/go.mod $'module y\n\ngo 1.24.3' \
  vendor/z/go.mod $'module z\n\ngo 1.20' dev/uat/fixture/go.mod $'module f\n\ngo 1.21'
repo stale-digest go.mod $'module x\n\ngo 1.26.12' \
  Dockerfile $'ARG GO_VERSION=1.26.12\nFROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine@'"$D1"' AS b'
repo arg-older go.mod $'module x\n\ngo 1.27.5' Dockerfile $'ARG GO_VERSION=1.26.12\nFROM golang:${GO_VERSION}-alpine AS b'
repo auto go.mod $'module x\n\ngo 1.27.5' \
  Dockerfile $'ARG GO_VERSION=1.26.12\nFROM golang:${GO_VERSION}-alpine AS b\nENV GOTOOLCHAIN=auto'
repo workflow-pin go.mod $'module x\n\ngo 1.26.12' .github/workflows/ci.yml $'env:\n  GO_VERSION: "1.26.6"'
repo no-go README.md hi
# Review cases: quoted ARGs, other ARG names, literal tags and digests
# against go.mod, nested modules, digest-pinned floating tags, problem lines
# kept apart, floating workflow pins, unreadable repos and files, and one
# Docker Hub lookup per digest.
repo quoted-arg go.mod $'module x\n\ngo 1.26.12' \
  Dockerfile $'ARG GO_VERSION="1.26.11"\nFROM golang:${GO_VERSION}-alpine AS b'
repo other-arg go.mod $'module x\n\ngo 1.26.11' \
  Dockerfile $'ARG GOLANG_VERSION=1.26.11\nFROM golang:${GOLANG_VERSION}-alpine AS b'
repo literal-older go.mod $'module x\n\ngo 1.27.5' Dockerfile 'FROM golang:1.26.12-alpine AS b' \
  build/Dockerfile 'FROM golang:1.27.5-alpine@'"$D2"' AS b'
repo nested go.mod $'module x\n\ngo 1.27.5' tools/go.mod $'module t\n\ngo 1.26.12' \
  tools/Dockerfile 'FROM golang:1.26.12-alpine AS b'
# A path holding a backtick could break out of the report's code spans, so
# it isn't checked (and nested stays clean).
repo nested 'odd`dir/Dockerfile' 'FROM golang:1.24-alpine AS b'
repo floating-digest go.mod $'module x\n\ngo 1.26' Dockerfile 'FROM golang:1.26-alpine@'"$D1"' AS b' \
  other.Dockerfile 'FROM golang:1.26.11-alpine@'"$D1"' AS b'
repo glued go.mod $'module x\n\ngo 1.26.12' \
  Dockerfile $'ARG GO_VERSION=1.24\nARG TOOLS_GO_VERSION=1.26.11\nARG PROTOC_GEN_GO_VERSION=1.36.5\nFROM golang:${GO_VERSION}-alpine AS b\nFROM golang:${TOOLS_GO_VERSION}-alpine AS t\nFROM golang:${GO_VERSION}-alpine AS c'
repo workflow-minor go.mod $'module x\n\ngo 1.27.5' .github/workflows/ci.yml $'      go-version: "1.24"\n      go-version: 1.26'
repo per-stage go.mod $'module x\n\ngo 1.27.5' \
  Dockerfile $'ARG ALPINE_VERSION=3.21\nARG DISTRO=bookworm\nFROM golang:1.27.5-alpine AS a\nENV GOTOOLCHAIN=auto\nFROM golang:1.26.12-alpine${ALPINE_VERSION} AS b\n# GOTOOLCHAIN=auto would fix this stage\nRUN go build ./...\nFROM golang:1.26.11-${DISTRO} AS c\nFROM golang:1.27.5@sha256:$(id) AS d'
repo prerelease go.mod $'module x\n\ngo 1.27rc1' tools/go.mod $'module t\n\ngo 1.26.12\n\ntoolchain go1.28rc1' \
  old/go.mod $'module o\n\ngo 1.24rc1' \
  .github/workflows/ci.yml $'      go-version: 1.28rc1\n      go-version: "1.27rc2"' \
  Dockerfile $'ARG GO_VERSION=1.28rc1\nFROM golang:${GO_VERSION}-alpine AS a\nFROM golang:1.26.12-alpine AS b\nENV GOTOOLCHAIN="auto"\nFROM golang:1.26.12-alpine AS c\nENV GOTOOLCHAIN=\'auto\''
repo toolchain-env go.mod $'module x\n\ngo 1.27.5' \
  Dockerfile $'ARG GO_VERSION=1.26.12\nARG GO_DIGEST=sha256:'"${D2#sha256:}"$'\nARG HEX='"${D1#sha256:}"$'\nARG TOOL_DIGEST\nFROM golang:${GO_VERSION}-alpine@${GO_DIGEST} AS a\nENV GOTOOLCHAIN=go1.27.5+auto\nFROM golang:1.26.12-alpine AS b\nENV GOTOOLCHAIN=go1.27.5\nFROM golang:1.26.12-alpine AS c\nENV GOTOOLCHAIN=go1.27.1\nFROM golang:1.26.12-alpine@sha256:${HEX} AS d\nENV GOTOOLCHAIN=auto\nFROM golang:1.26.12-bookworm@${TOOL_DIGEST} AS e\nENV GOTOOLCHAIN=auto\nENV GOTOOLCHAIN="local"'
D3=sha256:3333333333333333333333333333333333333333333333333333333333333333
repo stages go.mod $'module x\n\ngo 1.27.5' \
  Dockerfile $'FROM golang:1.26.12-alpine AS base\nFROM base AS build\nENV GOTOOLCHAIN=auto\nRUN go build ./...\nFROM golang:1.26.12-bookworm AS b2\nENV GOTOOLCHAIN=auto\nRUN GOTOOLCHAIN=local go version  # GOTOOLCHAIN=local\nFROM b2 AS c2\nRUN go build ./...\nFROM golang:1.26.12-trixie AS b3\nFROM alpine AS b4\nENV GOTOOLCHAIN=auto\nFROM golang:1.26.12-bullseye AS b6\nRUN GOTOOLCHAIN=auto go build ./...\nFROM b6 AS c6\nENV GOTOOLCHAIN=go1.26.12\nFROM golang:1.26.12-alpine3.20 AS b7\nENV GOTOOLCHAIN=auto\nRUN GOTOOLCHAIN=go1.26.12 go version\nFROM golang:1.26.12-alpine3.21 AS b8\nENV GOTOOLCHAIN=go1.27.5\nRUN GOTOOLCHAIN=go1.26.12 go version\nFROM golang:1.26.12-alpine3.22 AS b9\nRUN GOTOOLCHAIN=go1.27.5 go build ./...\nRUN GOTOOLCHAIN=go1.26.12 go version\nFROM golang:1.26.12-alpine3.19 AS b10\nENV GOTOOLCHAIN=${TC}\nFROM golang:1.26.12-alpine3.18 AS b11\nENV GOTOOLCHAIN="${GOTOOLCHAIN:-auto}"\nFROM golang:1.26.12-alpine3.17 AS b12\nENV GOTOOLCHAIN=go${GO_VERSION}\nFROM golang:1.26.12-alpine3.16 AS b13\nENV GOTOOLCHAIN="go${GO_VERSION}+auto" OTHER=1\nFROM golang:1.26.12-alpine3.15 AS b14\nRUN go build ./...  # with GOTOOLCHAIN=auto this would build' \
  digest.Dockerfile $'ARG GO_DIGEST=sha256:'"${D2#sha256:}"$'\nFROM golang:1.26.12-alpine@${GO_DIGEST:-sha256:'"${D1#sha256:}"$'} AS a\nENV GOTOOLCHAIN=auto\nFROM golang:1.27.5-alpine@'"$D3"' AS b'
repo hostile go.mod $'module x\n\ngo ![x](https://example.invalid/x.png)@someone\n\ntoolchain [y](https://example.invalid)' \
  Dockerfile $'ARG A=1\nARG B=2\nARG C=3\nARG D=4\nARG E=5\nFROM golang:1.26.12-alpine@${X:-&} AS a\nFROM golang:1.26.12-alpine3.20@${X:-a&b} AS b\nFROM golang:1.26.12-alpine3.21@${A}${B}${C}${D}${E} AS c'
repo old-minor go.mod $'module x\n\ngo 1.24.3' Dockerfile 'FROM golang:1.24-alpine AS b'
repo old-floating go.mod $'module x\n\ngo 1.24' .github/workflows/ci.yml '      go-version: 1.24.5'
repo stage-arg go.mod $'module x\n\ngo 1.26.12' \
  Dockerfile $'ARG GO_VERSION=1.26.11\nFROM golang:${GO_VERSION}-alpine AS a\nENV GOTOOLCHAIN=auto\nFROM golang:1.27.5-alpine AS b\nARG GO_VERSION=1.27.5\nRUN go build ./...'
repo ahead go.mod $'module x\n\ngo 1.28' tools/go.mod $'module t\n\ngo 1.28.0' \
  .github/workflows/ci.yml $'      go-version: 1.28.0\n      go-version: "1.28"' \
  Dockerfile 'FROM golang:1.28.0-alpine AS b'
repo unreadable-file go.mod $'module x\n\ngo 1.26.12'
ln -s missing "$fx/unreadable-file/Dockerfile"

# Under a timeout, so a parsing loop that never ends fails the test rather
# than hanging CI.
out=$(GO_RELEASES=$work/releases.json FIXTURES=$fx DIGEST_LOG=$work/lookups \
  REPOS="current toolchain floating behind stale-digest arg-older auto workflow-pin no-go
    quoted-arg other-arg literal-older nested floating-digest glued workflow-minor
    per-stage prerelease toolchain-env stages hostile old-minor old-floating stage-arg
    ahead unreadable-file not-there" \
  timeout 120 "$here/go-version-drift.sh")

fail=0
want() {
  if ! grep -qF -- "$1" <<<"$out"; then
    echo "FAIL: missing: $1"
    fail=1
  fi
}
wantnot() {
  if grep -qF -- "$1" <<<"$out"; then
    echo "FAIL: unexpected: $1"
    fail=1
  fi
}

want "drift: 20"
want "Latest Go: 1.27.5, 1.26.12 (supported minors: 1.26 1.27). Checked 25 repos with a go.mod; 19 drift. 1 couldn't be read."
# ahead: a minor newer than the newest release (1.28, 1.28.0 like 1.28rc1)
# isn't unsupported.
for clean in current toolchain floating auto no-go nested ahead; do
  if grep -qxF "### $clean" <<<"$out"; then
    echo "FAIL: unexpected: ### $clean"
    fail=1
  fi
done
want '- `go.mod`: Go 1.26.11, behind the latest patch 1.26.12'
want '- `sub/go.mod`: Go 1.24.3, a minor Go no longer supports (supported: 1.26 1.27)'
wantnot 'vendor/z/go.mod'
wantnot 'fixture/go.mod'
want '`Dockerfile`: `golang:1.26.12-alpine` is pinned to digest sha256:111111111111…, which is Go 1.26.11; the digest wins, so the build gets Go 1.26.11'
want '- `Dockerfile`: `golang:1.26.12-alpine` builds with Go 1.26.11, older than `go.mod`'"'"'s Go 1.26.12'
want '- `Dockerfile`: `golang:1.26.12-alpine` builds with Go 1.26.12, older than `go.mod`'"'"'s Go 1.27.5; with the image'"'"'s GOTOOLCHAIN=local the build fails (set GOTOOLCHAIN=auto, or move it to 1.27.5)'
want '`.github/workflows/ci.yml`: pins Go 1.26.6, but go.mod'"'"'s Go is 1.26.12'
# quoted-arg, other-arg
want '- `Dockerfile` `ARG GO_VERSION`: Go 1.26.11, behind the latest patch 1.26.12'
want '- `Dockerfile` `ARG GOLANG_VERSION`: Go 1.26.11, behind the latest patch 1.26.12'
# literal-older: the digest's Go (1.26.12), not the tag's, against go.mod
want '- `build/Dockerfile`: `golang:1.27.5-alpine` builds with Go 1.26.12, older than `go.mod`'"'"'s Go 1.27.5'
# floating-digest
want '- `Dockerfile` `golang:1.26-alpine` (digest sha256:111111111111…): Go 1.26.11, behind the latest patch 1.26.12'
# glued: two problems, two lines
want '- `Dockerfile` `ARG GO_VERSION`: Go 1.24, a minor Go no longer supports (supported: 1.26 1.27)'
want '- `Dockerfile` `ARG TOOLS_GO_VERSION`: Go 1.26.11, behind the latest patch 1.26.12'
wantnot 'PROTOC_GEN_GO_VERSION'
if [[ $(grep -cF '`ARG GO_VERSION`: Go 1.24,' <<<"$out") != 1 ]]; then
  echo "FAIL: an ARG used by two stages isn't reported once"
  fail=1
fi
if grep -qE '.- `' <<<"$out"; then
  echo "FAIL: two problems on one line"
  fail=1
fi
# workflow-minor
want '- `.github/workflows/ci.yml`: Go 1.24, a minor Go no longer supports (supported: 1.26 1.27)'
want '- `.github/workflows/ci.yml`: pins Go 1.26, but go.mod'"'"'s Go is 1.27.5'
# unreadable-file, not-there
want '- `Dockerfile`: couldn'"'"'t read it'
# per-stage: auto in one stage doesn't exempt the others, and a comment
# doesn't count; ARGs in a tag's suffix aren't the Go version; a pin that
# isn't a digest is reported, not used.
want '- `Dockerfile`: `golang:1.26.12-alpine${ALPINE_VERSION}` builds with Go 1.26.12, older than `go.mod`'"'"'s Go 1.27.5'
want '- `Dockerfile` `golang:1.26.11-${DISTRO}`: Go 1.26.11, behind the latest patch 1.26.12'
wantnot 'ARG ALPINE_VERSION'
want '- `Dockerfile`: `golang:1.27.5` is pinned to something that isn'"'"'t a sha256 digest'
# toolchain-env: +auto fetches go.mod's Go; go1.27.5 is new enough; go1.27.1
# isn't; digests from ARGs (whole, or the hex after sha256:) are resolved
# and checked; one with no default is skipped, not reported; "local" counts.
sect=$(sed -n '/^### toolchain-env$/,/^### /p' <<<"$out" | grep '^- ' || true)
want_sect=$(cat <<'EOF'
- `Dockerfile`: `golang:1.26.12-alpine` builds with Go 1.27.1, older than `go.mod`'s Go 1.27.5; with the image's GOTOOLCHAIN=local the build fails (set GOTOOLCHAIN=auto, or move it to 1.27.5)
- `Dockerfile`: `golang:1.26.12-alpine` is pinned to digest sha256:111111111111…, which is Go 1.26.11; the digest wins, so the build gets Go 1.26.11
- `Dockerfile`: `golang:1.26.12-bookworm` builds with Go 1.26.12, older than `go.mod`'s Go 1.27.5; with the image's GOTOOLCHAIN=local the build fails (set GOTOOLCHAIN=auto, or move it to 1.27.5)
EOF
)
if [[ "$sect" != "$want_sect" ]]; then
  echo "FAIL: toolchain-env: got:"
  echo "$sect"
  fail=1
fi
# stages: a stage built on a golang stage carries its GOTOOLCHAIN to it;
# ENV inherits; a RUN line's GOTOOLCHAIN=local (or a comment) doesn't undo
# ENV auto; a golang stage with no auto anywhere (trixie) is still held to
# go.mod, and auto in a non-golang stage doesn't help it. When it can't
# tell (auto in one stage on an image, a version in another), it doesn't
# report: auto anywhere on an image wins (bullseye), and the newest version
# wins over older ones; a RUN line's version doesn't replace ENV's auto or a
# newer version (alpine3.20, alpine3.21), nor does a later, older one
# (alpine3.22). A value from a variable is unknown, so it isn't held
# against the stage, wherever the variable is in it (alpine3.19 to 3.16).
# A trailing shell comment naming GOTOOLCHAIN=auto isn't a setting
# (alpine3.15). ${X:-default}
# takes the ARG's value; a Docker Hub failure (D3 isn't in the fixtures) is
# listed under "Not checked" and isn't drift.
sect=$(sed '/^## Not checked$/q' <<<"$out" | sed -n '/^### stages$/,/^### /p' | grep '^- ' || true)
want_sect=$(cat <<'EOF'
- `Dockerfile`: `golang:1.26.12-alpine3.15` builds with Go 1.26.12, older than `go.mod`'s Go 1.27.5; with the image's GOTOOLCHAIN=local the build fails (set GOTOOLCHAIN=auto, or move it to 1.27.5)
- `Dockerfile`: `golang:1.26.12-trixie` builds with Go 1.26.12, older than `go.mod`'s Go 1.27.5; with the image's GOTOOLCHAIN=local the build fails (set GOTOOLCHAIN=auto, or move it to 1.27.5)
EOF
)
if [[ "$sect" != "$want_sect" ]]; then
  echo "FAIL: stages: got:"
  echo "$sect"
  fail=1
fi
want "## Not checked"
nc=$(sed -n '/^## Not checked$/,$p' <<<"$out")
if ! grep -qF -- '- `digest.Dockerfile`: couldn'"'"'t read the Go version of golang@'"$D3"' from Docker Hub' <<<"$nc"; then
  echo "FAIL: Docker Hub failure not under Not checked"
  fail=1
fi
# hostile: a go.mod whose go/toolchain values aren't versions is skipped,
# so its text never reaches the report; a digest default holding & (which
# bash 5.2 puts back as the match in an unquoted replacement) or too many
# references is reported, not looped on.
wantnot 'example.invalid'
wantnot '@someone'
want '- `Dockerfile`: `golang:1.26.12-alpine` is pinned to something that isn'"'"'t a sha256 digest'
want '- `Dockerfile`: `golang:1.26.12-alpine3.20` is pinned to something that isn'"'"'t a sha256 digest'
want '- `Dockerfile`: `golang:1.26.12-alpine3.21` is pinned to something that isn'"'"'t a sha256 digest'
# prerelease: 1.27 has shipped, so 1.27rc1 is behind; 1.28rc1 is ahead;
# 1.24 is missing from the release list but older, so unsupported; the
# quoted GOTOOLCHAIN=auto stages aren't held to go.mod.
want '- `go.mod`: Go 1.27rc1, a prerelease of 1.27, which has shipped (latest patch 1.27.5)'
want '- `old/go.mod`: Go 1.24rc1, a prerelease of 1.24, a minor Go no longer supports (supported: 1.26 1.27)'
want '- `.github/workflows/ci.yml`: Go 1.27rc2, a prerelease of 1.27, which has shipped (latest patch 1.27.5)'
if [[ $(sed -n '/^### prerelease$/,/^### /p' <<<"$out" | grep -c '^- ') != 3 ]]; then
  echo "FAIL: prerelease: want only the 1.27rc1, 1.24rc1 and 1.27rc2 lines"
  fail=1
fi
# old-minor, old-floating: a minor no longer in the release list has no
# known latest patch, so a floating tag or go line on it is reported as
# unsupported and nothing is compared with it. stage-arg: an ARG inside a
# stage doesn't change the global one FROM uses.
sect_is() {
  local got
  got=$(sed '/^## Not checked$/q' <<<"$out" | sed -n "/^### $1\$/,/^### /p" | grep '^- ' || true)
  if [[ "$got" != "$2" ]]; then
    echo "FAIL: $1: got:"
    echo "$got"
    fail=1
  fi
}
sect_is old-minor "$(cat <<'EOF'
- `Dockerfile` `golang:1.24-alpine`: Go 1.24, a minor Go no longer supports (supported: 1.26 1.27)
- `go.mod`: Go 1.24.3, a minor Go no longer supports (supported: 1.26 1.27)
EOF
)"
sect_is old-floating "$(cat <<'EOF'
- `.github/workflows/ci.yml`: Go 1.24.5, a minor Go no longer supports (supported: 1.26 1.27)
- `go.mod`: Go 1.24, a minor Go no longer supports (supported: 1.26 1.27)
EOF
)"
sect_is stage-arg '- `Dockerfile` `ARG GO_VERSION`: Go 1.26.11, behind the latest patch 1.26.12'
want "### not-there"
want "- couldn't list the repo's files: \`no such fixture repo\`"
# A minor-only go.mod requires x.0, so an older patch of it still builds.
wantnot '`Dockerfile`: `golang:1.26-alpine` builds with'
wantnot '`other.Dockerfile`: `golang:1.26.11-alpine` builds with'
# D1 is pinned in three Dockerfiles but looked up once.
if [[ $(grep -c "$D1" "$work/lookups") != 1 ]]; then
  echo "FAIL: $D1 looked up $(grep -c "$D1" "$work/lookups") times"
  fail=1
fi

# The org's repo list: archived repos and ones with the maintenance topic
# are skipped, and the skipped ones are named.
cat >"$work/repos.jsonl" <<'JSON'
{"name": "current", "archived": false, "topics": []}
{"name": "behind", "archived": false, "topics": ["maintenance", "go"]}
{"name": "workflow-pin", "archived": true, "topics": []}
{"name": "no-go", "archived": false, "topics": null}
JSON
out2=$(GO_RELEASES=$work/releases.json FIXTURES=$fx REPO_LIST=$work/repos.jsonl \
  timeout 120 "$here/go-version-drift.sh")
for w in "drift: 0" "Checked 1 repos with a go.mod; 0 drift." 'Not checked, as they carry the `maintenance` topic: behind.'; do
  if ! grep -qF -- "$w" <<<"$out2"; then
    echo "FAIL: repo list: missing: $w"
    fail=1
  fi
done

if [[ $fail != 0 ]]; then
  echo "--- output:"
  echo "$out"
  exit 1
fi
echo "go-version-drift: ok"
