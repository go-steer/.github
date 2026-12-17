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

# go-version-drift.sh: check every public repo's Go versions against the
# latest Go releases and against themselves, and print a Markdown report.
#
# Environment:
#   ORG          organization (default go-steer)
#   GH_TOKEN     any token that can read the org's public repos
#   REPOS        optional space-separated subset of repo names (checked as
#                given, topics and all)
#   SKIP_TOPIC   repos with this GitHub topic are skipped and listed as such
#                (default maintenance: a repo kept as is, not upgraded)
#   REPO_LIST    optional file of {"name","archived","topics"} lines standing
#                in for the org's repo list (tests)
#   GO_RELEASES  optional file holding https://go.dev/dl/?mode=json (tests)
#   FIXTURES     optional directory standing in for GitHub: FIXTURES/<repo>/
#                holds the repo's files, and FIXTURES/digests maps
#                "<digest> <Go version>" for golang images (tests)
#   DIGEST_LOG   optional file to append each digest looked up to (tests)
#
# A repo drifts when:
#   - a go.mod's effective Go (the newer of its go and toolchain lines) is
#     behind the latest patch of its minor, or on a minor Go no longer
#     supports (only the two newest get security fixes);
#   - a Dockerfile's `golang:` tag, literal or from an ARG default, is
#     behind the latest patch;
#   - a `golang` build stage's Go (its digest's when pinned, else its tag's)
#     is older than the go line of the nearest go.mod at or above the
#     Dockerfile (a build with the image's GOTOOLCHAIN=local then fails),
#     unless the stage sets GOTOOLCHAIN=auto or <version>+auto, which fetch
#     the go.mod's Go instead (GOTOOLCHAIN=go<version> is compared as that
#     version);
#   - a `golang:<tag>@sha256:<digest>` base's digest is a different Go than
#     its tag says (the digest wins, so the build gets the digest's Go);
#   - a workflow pins a patch version (go-version: or GO_VERSION:) other
#     than the root go.mod's, or a minor other than the root go.mod's.
# A version naming only a minor ("go 1.26", "golang:1.26-alpine",
# go-version: "1.26") floats to that minor's latest patch, so only its
# minor is checked, unless a digest pins it.
#
# A repo whose files can't be listed or read is reported too, and counts
# toward N below, so an API error never reads as "no drift".
#
# Exit status: 0 when the report was produced; the first line of output is
# "drift: N" for the caller.
set -euo pipefail

ORG=${ORG:-go-steer}

if [[ -n "${GO_RELEASES:-}" ]]; then
  releases=$(cat "$GO_RELEASES")
else
  releases=$(curl -fsSL --max-time 60 --retry 2 'https://go.dev/dl/?mode=json')
fi
# {"1.27": "1.27.5", "1.26": "1.26.12", ...}: the latest patch of each
# minor among stable releases ("go1.27" is 1.27.0).
latest=$(jq -c '
  [.[] | select(.stable) | .version | ltrimstr("go")
   | if test("^[0-9]+\\.[0-9]+$") then . + ".0" else . end]
  | group_by(split(".")[0:2] | join("."))
  | map({key: (.[0] | split(".")[0:2] | join(".")),
         value: (max_by(split(".") | map(tonumber)))})
  | from_entries' <<<"$releases")
supported=$(jq -r 'keys | sort_by(split(".") | map(tonumber)) | .[-2:] | join(" ")' <<<"$latest")

# norm V: "1.26" -> "1.26.0"; "go1.26.3" -> "1.26.3".
norm() {
  local v=${1#go}
  [[ $v =~ ^[0-9]+\.[0-9]+$ ]] && v+=.0
  printf '%s' "$v"
}
# minor V: "1.26.3" -> "1.26"; a prerelease "1.27rc1" -> "1.27".
minor() { sed -E 's/(rc|beta)[0-9]+$//' <<<"$1" | cut -d. -f1-2; }
# prerelease V: V is a release candidate or beta ("1.27rc1").
prerelease() { [[ $1 =~ (rc|beta)[0-9]+$ ]]; }
# older A B: A is an older version than B.
older() { [[ $1 != "$2" && $(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1) == "$1" ]]; }
latest_of() { jq -r --arg m "$(minor "$1")" '.[$m] // empty' <<<"$latest"; }
# floating V: V names only a minor ("1.26"), which tracks its latest patch.
floating() { [[ ${1#go} =~ ^[0-9]+\.[0-9]+$ ]]; }
is_supported() { [[ " $supported " == *" $(minor "$1") "* ]]; }

errf=$(mktemp)
trap 'rm -f "$errf"' EXIT

# list_files REPO: the paths of the repo's files on its default branch;
# fails (with the error in $errf) when they can't be listed.
list_files() {
  if [[ -n "${FIXTURES:-}" ]]; then
    if [[ ! -d "$FIXTURES/$1" ]]; then
      echo "no such fixture repo" >"$errf"
      return 1
    fi
    (cd "$FIXTURES/$1" && find . \( -type f -o -type l \) | sed 's|^\./||')
    return
  fi
  local branch
  branch=$(gh api "repos/$ORG/$1" --jq .default_branch 2>"$errf") || return 1
  if ! gh api "repos/$ORG/$1/git/trees/$branch?recursive=1" \
    --jq 'if .truncated then error("the tree listing is truncated") else .tree[] | select(.type == "blob") | .path end' 2>"$errf"; then
    # A repo with no commits has no tree, and nothing to check.
    grep -q 'Git Repository is empty' "$errf" && return 0
    return 1
  fi
}
# read_file REPO PATH: a file's contents on the default branch.
read_file() {
  if [[ -n "${FIXTURES:-}" ]]; then
    cat "$FIXTURES/$1/$2" 2>/dev/null
    return
  fi
  local path
  path=$(jq -rn --arg p "$2" '$p | split("/") | map(@uri) | join("/")')
  gh api "repos/$ORG/$1/contents/$path" --jq .content 2>/dev/null | base64 -d
}

# image_go DIGEST: set image_go_v to the Go version (GOLANG_VERSION) of the
# golang image with that digest, read from Docker Hub, or to "" when it
# can't be read. Results are cached for the run (set here, not in a
# subshell, so the cache survives).
# Callers pass only well-formed digests (sha256: and 64 hex digits); the
# lookup uses ${a[k]+set}, which expands the key once, not [[ -v ]], which
# would evaluate it a second time.
declare -A image_go_cache=()
image_go() {
  if [[ -n "${image_go_cache[$1]+set}" ]]; then
    image_go_v=${image_go_cache[$1]}
    return
  fi
  image_go_v=$(image_go_fetch "$1")
  image_go_cache[$1]=$image_go_v
}
image_go_fetch() {
  local digest=$1 accept tok m cfg one
  [[ -z "${DIGEST_LOG:-}" ]] || echo "$digest" >>"$DIGEST_LOG"
  if [[ -n "${FIXTURES:-}" ]]; then
    awk -v d="$digest" '$1 == d {print $2}' "$FIXTURES/digests" 2>/dev/null || true
    return
  fi
  accept='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
  tok=$(curl -fsSL --max-time 30 --retry 2 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/golang:pull" | jq -r .token) || return 0
  m=$(curl -fsSL --max-time 30 --retry 2 -H "Authorization: Bearer $tok" -H "Accept: $accept" \
    "https://registry-1.docker.io/v2/library/golang/manifests/$digest") || return 0
  if jq -e '.manifests' <<<"$m" >/dev/null; then
    one=$(jq -r '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64")][0].digest // empty' <<<"$m")
    [[ $one =~ ^sha256:[0-9a-f]{64}$ ]] || return 0
    m=$(curl -fsSL --max-time 30 --retry 2 -H "Authorization: Bearer $tok" -H "Accept: $accept" \
      "https://registry-1.docker.io/v2/library/golang/manifests/$one") || return 0
  fi
  cfg=$(jq -r '.config.digest // empty' <<<"$m")
  [[ $cfg =~ ^sha256:[0-9a-f]{64}$ ]] || return 0
  curl -fsSL --max-time 30 --retry 2 -H "Authorization: Bearer $tok" \
    "https://registry-1.docker.io/v2/library/golang/blobs/$cfg" |
    jq -r '.config.Env[] | select(startswith("GOLANG_VERSION=")) | ltrimstr("GOLANG_VERSION=")' || true
}

# ahead V: V's minor is newer than the newest released one (gotip, or a
# prerelease toolchain), so it isn't behind or unsupported.
ahead() { older "${supported##* }" "$(minor "$1")"; }

# check_version WHERE V: problems with a pinned Go version V on its own.
check_version() {
  local where=$1 v=$2 want
  if prerelease "$v"; then
    want=$(latest_of "$v")
    if [[ -n "$want" ]]; then
      echo "- $where: Go $v, a prerelease of $(minor "$v"), which has shipped (latest patch $want)"
    elif ! ahead "$v"; then
      # go.dev lists only active releases, so an older minor is missing.
      echo "- $where: Go $v, a prerelease of $(minor "$v"), a minor Go no longer supports (supported: $supported)"
    fi
    # Otherwise it's a prerelease of a minor that hasn't shipped: ahead.
    return 0
  fi
  if floating "$v"; then
    is_supported "$(norm "$v")" || ahead "$v" ||
      echo "- $where: Go $v, a minor Go no longer supports (supported: $supported)"
    return 0
  fi
  v=$(norm "$v")
  if ! is_supported "$v"; then
    ahead "$v" || echo "- $where: Go $v, a minor Go no longer supports (supported: $supported)"
    return 0
  fi
  want=$(latest_of "$v")
  if older "$v" "$want"; then
    echo "- $where: Go $v, behind the latest patch $want"
  fi
}

# resolved V: the patch version V builds with ("1.26" -> its latest patch).
resolved() {
  local n
  n=$(norm "$1")
  if floating "$1"; then
    printf '%s' "$(latest_of "$n")"
  else
    printf '%s' "$n"
  fi
}

# add LINE: append a problem line (nothing when LINE is empty).
add() {
  if [[ -n "$1" ]]; then
    problems+="$1"$'\n'
  fi
}
# note LINE: something that couldn't be checked for a reason outside the
# repo (Docker Hub's rate limit, say). Listed apart; not drift.
note() {
  notes+="$1"$'\n'
}

# module_dir PATH: the directory of the nearest go.mod at or above PATH's
# directory ("." for the root), or "" when there is none.
declare -A modgo=()
module_dir() {
  local d
  d=$(dirname "$1")
  while :; do
    if [[ -n "${modgo[$d]:-}" ]]; then
      printf '%s' "$d"
      return
    fi
    [[ $d != . ]] || return 0
    d=$(dirname "$d")
  done
}

SKIP_TOPIC=${SKIP_TOPIC:-maintenance}
skipped=""
if [[ -n "${REPOS:-}" ]]; then
  read -r -d "" -a repos <<<"$REPOS" || true
else
  if [[ -n "${REPO_LIST:-}" ]]; then
    list=$(cat "$REPO_LIST")
  else
    # A failure here fails the run, so the issue is left as it was.
    list=$(gh api --paginate "orgs/$ORG/repos?type=public&per_page=100" \
      --jq '.[] | {name, archived, topics}')
  fi
  mapfile -t repos < <(jq -r --arg t "$SKIP_TOPIC" \
    'select((.archived | not) and ((.topics // []) | index($t) | not)) | .name' <<<"$list" | sort)
  skipped=$(jq -r --arg t "$SKIP_TOPIC" \
    'select((.archived | not) and ((.topics // []) | index($t))) | .name' <<<"$list" | sort | paste -sd, - | sed 's/,/, /g')
fi

skip='(^|/)(vendor|testdata|fixtures?|third_party|node_modules)/'
drifted=0 checked=0 unreadable=0
report="" unchecked=""
for r in "${repos[@]}"; do
  [[ -n "$r" ]] || continue
  if ! files=$(list_files "$r"); then
    unreadable=$((unreadable + 1))
    report+="### $r"$'\n\n'"- couldn't list the repo's files: \`$(head -1 "$errf" | tr -d '`')\`"$'\n\n'
    continue
  fi
  # Paths go into the report inside backticks; one holding a backtick
  # could break out of them, so it isn't checked.
  files=$(grep -vF '`' <<<"$files" || true)
  mapfile -t mods < <(grep -E '(^|/)go\.mod$' <<<"$files" | grep -Ev "$skip" || true)
  [[ ${#mods[@]} -gt 0 && -n "${mods[0]}" ]] || continue
  checked=$((checked + 1))
  problems="" notes=""
  modgo=()
  root="" hasroot=""

  for f in "${mods[@]}"; do
    if ! body=$(read_file "$r" "$f"); then
      add "- \`$f\`: couldn't read it"
      continue
    fi
    g=$(awk '$1 == "go" {print $2; exit}' <<<"$body")
    t=$(awk '$1 == "toolchain" {print $2; exit}' <<<"$body")
    # Only well-formed versions go on, since they reach the report as text.
    [[ $g =~ ^[0-9]+\.[0-9]+(\.[0-9]+|(rc|beta)[0-9]+)?$ ]] || continue
    [[ ${t#go} =~ ^[0-9]+\.[0-9]+(\.[0-9]+|(rc|beta)[0-9]+)?$ ]] || t=""
    eff=${g#go}
    if [[ -n "$t" && $t != default ]] && older "$(norm "$eff")" "$(norm "$t")"; then
      eff=${t#go}
    fi
    add "$(check_version "\`$f\`" "$eff")"
    # The Go the module requires, for the Dockerfile checks: its go line
    # alone, since GOTOOLCHAIN=local enforces only that (toolchain is a hint
    # for switching), and "go 1.26" requires 1.26.0 or newer. The root
    # module's effective Go is kept for the workflow checks, where setup-go
    # floats a minor-only version to its latest patch.
    modgo[$(dirname "$f")]=$(norm "$g")
    # (Empty when it floats on a minor that's no longer in the release
    # list: its patch isn't known, so nothing is compared with it.)
    if [[ $f == go.mod ]]; then
      hasroot=1
      root=$(resolved "$eff")
    fi
  done

  mapfile -t dockerfiles < <(grep -E '(^|/)(Dockerfile[^/]*|[^/]+\.Dockerfile|Containerfile)$' <<<"$files" | grep -Ev "$skip" || true)
  for f in "${dockerfiles[@]}"; do
    [[ -n "$f" ]] || continue
    if ! body=$(read_file "$r" "$f"); then
      add "- \`$f\`: couldn't read it"
      continue
    fi
    md=$(module_dir "$f")
    modv="" modf=""
    if [[ -n "$md" ]]; then
      modv=${modgo[$md]}
      modf=go.mod
      [[ $md == . ]] || modf=$md/go.mod
    fi
    # The ARG defaults FROM lines can use: only those before the first FROM
    # (an ARG inside a stage is scoped to it).
    declare -A args=()
    while read -r name val; do
      args[$name]=$val
    done < <(awk 'toupper($1) == "FROM" { exit } { print }' <<<"$body" |
      sed -nE "s/^[[:space:]]*ARG[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)=[\"']?([0-9][0-9.]*((rc|beta)[0-9]+)?|(sha256:)?[0-9a-f]{64})[\"']?[[:space:]]*(#.*)?\$/\\1 \\2/p")
    # One "<ref> <toolchain>" line per golang base image, where toolchain
    # sums up GOTOOLCHAIN across the stages built on it (FROM <stage>
    # follows earlier stages): "auto" when any of them builds with auto or
    # <version>+auto (the go command fetches the go.mod's Go, so the image
    # isn't held to it), else the newest go<version> (that Go is fetched
    # and used), else "-" (unset, local or a PATH search). ENV and ARG set
    # a stage's value (a stage built on it inherits it, which the sum over
    # stages already covers); a RUN line sets it for one command, so it can
    # add auto or a version but not take them away. Comment lines don't
    # count.
    while read -r ref tc; do
      [[ -n "$ref" ]] || continue
      tag=${ref#*:}
      tag=${tag%%@*}
      tag=${tag//\`/}
      digest=""
      if [[ $ref == *@* ]]; then
        digest=${ref#*@}
        # Substitute ${X}, ${X:-default} and $X from the ARG defaults
        # (digits, hex or a sha256 digest, so a value can't add another
        # reference). One with no value here (set with --build-arg) leaves
        # the stage checked as unpinned.
        # (At most 4 references, so a strange one can't loop forever.)
        for _ in 1 2 3 4; do
          [[ $digest == *'$'* ]] || break
          if [[ $digest =~ \$\{([A-Za-z_][A-Za-z0-9_]*)(:?-([^}$]*))?\} ]]; then
            val=${args[${BASH_REMATCH[1]}]:-${BASH_REMATCH[3]}}
          elif [[ $digest =~ \$([A-Za-z_][A-Za-z0-9_]*) ]]; then
            val=${args[${BASH_REMATCH[1]}]:-}
          else
            # Not a variable reference: reported below as not a digest.
            break
          fi
          if [[ -z "$val" || $val == *'$'* ]]; then
            digest=""
            break
          fi
          digest=${digest/"${BASH_REMATCH[0]}"/"$val"}
        done
        if [[ -n "$digest" && ! $digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
          add "- \`$f\`: \`golang:$tag\` is pinned to something that isn't a sha256 digest"
          continue
        fi
      fi
      # A tag that starts with ${X} / $X takes X's ARG default as its Go
      # version; ARGs later in the tag (a distro suffix) don't matter.
      var="" val=""
      if [[ $tag =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)(:?-([^}$]*))?\} ]]; then
        var=${BASH_REMATCH[1]}
        val=${args[$var]:-${BASH_REMATCH[3]}}
      elif [[ $tag =~ ^\$([A-Za-z_][A-Za-z0-9_]*) ]]; then
        var=${BASH_REMATCH[1]}
        val=${args[$var]:-}
      fi
      if [[ -n $var ]]; then
        [[ -n "$val" ]] || continue
        tag=$val${tag#"${BASH_REMATCH[0]}"}
      fi
      [[ $tag =~ ^([0-9]+\.[0-9]+(\.[0-9]+|(rc|beta)[0-9]+)?) ]] || continue
      v=${BASH_REMATCH[1]}
      # Only ARGs a golang stage uses count as Go versions (not, say,
      # PROTOC_GEN_GO_VERSION); one used by several stages is reported once.
      if [[ -n $var ]]; then
        add "$(check_version "\`$f\` \`ARG $var\`" "$v")"
      else
        add "$(check_version "\`$f\` \`golang:$tag\`" "$v")"
      fi
      # The Go this stage builds with: the digest's when pinned, else the
      # tag's (unknown when it floats on a minor no longer in the release
      # list).
      stage=$(resolved "$v")
      if [[ -n "$digest" ]]; then
        image_go "$digest"
        got=$image_go_v
        [[ $got =~ ^[0-9]+\.[0-9]+(\.[0-9]+|(rc|beta)[0-9]+)?$ ]] || got=""
        stage=""
        if [[ -z "$got" ]]; then
          note "- \`$f\`: couldn't read the Go version of golang@$digest from Docker Hub"
        else
          stage=$(norm "$got")
          if { floating "$v" && [[ $(minor "$stage") != "$v" ]]; } ||
            { ! floating "$v" && [[ $stage != "$(norm "$v")" ]]; }; then
            add "- \`$f\`: \`golang:$tag\` is pinned to digest ${digest:0:19}…, which is Go $got; the digest wins, so the build gets Go $got"
          elif floating "$v"; then
            # The digest stops the tag floating, so its patch can fall behind.
            add "$(check_version "\`$f\` \`golang:$tag\` (digest ${digest:0:19}…)" "$stage")"
          fi
        fi
      fi
      # GOTOOLCHAIN=go<version> builds with that version, whatever the image.
      [[ $tc == - || $tc == auto ]] || stage=$(norm "$tc")
      if [[ $tc != auto && -n "$stage" && -n "$modv" ]] && older "$stage" "$modv"; then
        add "- \`$f\`: \`golang:$tag\` builds with Go $stage, older than \`$modf\`'s Go $modv; with the image's GOTOOLCHAIN=local the build fails (set GOTOOLCHAIN=auto, or move it to $modv)"
      fi
    done < <(awk '
      function tcval(s, v) {
        v = substr(s, index(s, "GOTOOLCHAIN") + 11)
        sub(/^[= ]+/, "", v)
        # A value using a variable anywhere (${TC}, go${V}+auto) is unknown,
        # so it does not count against the stage: an ambiguous Dockerfile is
        # not reported.
        if (match(v, /^[^[:space:]]+/) && index(substr(v, 1, RLENGTH), "$")) return "auto"
        sub(/^[^[:alnum:]]/, "", v)
        if (match(v, /^[A-Za-z0-9.+_-]+/)) v = substr(v, 1, RLENGTH)
        else v = ""
        if (v == "auto" || v ~ /[+]auto$/) return "auto"
        if (v ~ /^go[0-9]+[.][0-9]+([.][0-9]+|(rc|beta)[0-9]+)?$/) return substr(v, 3)
        return "-"
      }
      # newer A B: version A is newer than B (a prerelease compares as its
      # minor, which is close enough here).
      function newer(a, b, x, y, i) {
        split(a, x, /[.]/)
        split(b, y, /[.]/)
        for (i = 1; i <= 3; i++)
          if ((x[i] + 0) != (y[i] + 0)) return (x[i] + 0) > (y[i] + 0)
        return 0
      }
      # add V: count V for the current image: auto beats any version, and
      # the newest version beats older ones.
      function add(v) {
        if (v == "-" || fold[cur] == "auto") return
        if (v == "auto" || fold[cur] == "-" || newer(v, fold[cur])) fold[cur] = v
      }
      function endstage() {
        if (cur) add(env)
      }
      BEGIN { cur = 0; n = 0 }
      /^[[:space:]]*#/ { next }
      toupper($1) == "FROM" {
        endstage()
        i = 2
        if ($2 ~ /^--platform=/) i = 3
        r = $i
        name = ""
        if (toupper($(i + 1)) == "AS") name = tolower($(i + 2))
        env = "-"
        if (r ~ /^(docker\.io\/)?(library\/)?golang:/) {
          n++
          ref[n] = r
          fold[n] = "-"
          cur = n
        } else if (tolower(r) in rootof) {
          cur = rootof[tolower(r)]
        } else {
          cur = 0
        }
        if (name != "") rootof[name] = cur
        next
      }
      # A trailing shell comment ("RUN go build # GOTOOLCHAIN=auto") is not
      # a setting.
      cur {
        line = $0
        sub(/[[:space:]]#.*$/, "", line)
        if (line !~ /GOTOOLCHAIN[= ]/) next
        if (toupper($1) ~ /^(ENV|ARG)$/) env = tcval(line)
        else add(tcval(line))
      }
      END {
        endstage()
        for (k = 1; k <= n; k++) print ref[k], fold[k]
      }' <<<"$body")
    unset args
  done

  mapfile -t workflows < <(grep -E '^\.github/workflows/[^/]+\.ya?ml$' <<<"$files" || true)
  for f in "${workflows[@]}"; do
    [[ -n "$f" && -n "$hasroot" ]] || continue
    if ! body=$(read_file "$r" "$f"); then
      add "- \`$f\`: couldn't read it"
      continue
    fi
    while read -r v; do
      if prerelease "$v"; then
        add "$(check_version "\`$f\`" "$v")"
        continue
      fi
      if floating "$v"; then
        add "$(check_version "\`$f\`" "$v")"
        if [[ -n "$root" && $v != "$(minor "$root")" ]]; then
          add "- \`$f\`: pins Go $v, but go.mod's Go is $root"
        fi
        continue
      fi
      [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
      if [[ -z "$root" ]]; then
        # go.mod's Go isn't known, so the pin is checked on its own.
        add "$(check_version "\`$f\`" "$v")"
      elif [[ $v != "$root" ]]; then
        add "- \`$f\`: pins Go $v, but go.mod's Go is $root"
      fi
    done < <(sed -nE "s/^[[:space:]]*(go-version|GO_VERSION):[[:space:]]*['\"]?([0-9][0-9.]*((rc|beta)[0-9]+)?)['\"]?[[:space:]]*(#.*)?$/\2/p" <<<"$body")
  done

  notes=$(grep -v '^$' <<<"$notes" | sort -u || true)
  [[ -z "$notes" ]] || unchecked+="### $r"$'\n\n'"$notes"$'\n\n'
  problems=$(grep -v '^$' <<<"$problems" | sort -u || true)
  if [[ -n "$problems" ]]; then
    drifted=$((drifted + 1))
    report+="### $r"$'\n\n'"$problems"$'\n\n'
  fi
done

echo "drift: $((drifted + unreadable))"
echo
echo "# Go version drift report"
echo
unread_note=""
[[ $unreadable == 0 ]] || unread_note=" $unreadable couldn't be read."
echo "Latest Go: $(jq -r --arg s "$supported" '. as $l | [$s | split(" ")[] | $l[.]] | reverse | join(", ")' <<<"$latest") (supported minors: $supported). Checked $checked repos with a go.mod; $drifted drift.$unread_note"
echo
if [[ -n "$report" ]]; then
  printf '%s' "$report"
else
  echo "Every repo is on the latest patch of a supported Go, and agrees with itself."
fi
if [[ -n "$unchecked" ]]; then
  echo
  echo "## Not checked"
  echo
  echo "These couldn't be checked this run, for reasons outside the repos; they don't count as drift."
  echo
  printf '%s' "$unchecked"
fi
if [[ -n "$skipped" ]]; then
  echo
  echo "Not checked, as they carry the \`$SKIP_TOPIC\` topic: $skipped."
fi
echo
echo "_Updated by [go-version-drift](https://github.com/$ORG/.github/blob/main/.github/workflows/go-version-drift.yml) on $(date -u '+%Y-%m-%d %H:%M UTC')._"
