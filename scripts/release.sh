#!/usr/bin/env bash
#
# Publish the tagged version of this repository to GitHub Releases. One implementation for every
# Soundness-ecosystem repository, replacing the three that preceded it (release-launcher.sh here,
# and etc/ci/release.sh in Soundness and Pyrocosm).
#
# A release is cut by tagging — `git tag -s X.Y.Z && git push --tags` — which fires the caller's
# .github/workflows/release.yml, which calls scala-release.yml in this repository, which runs this
# script through etc/shared at the commit pinned in etc/github-ref. The tag therefore exists
# BEFORE anything is built: it is the trigger, not the last step, which is the one substantive
# difference from the scripts this replaces.
#
# Usage: etc/shared release.sh [X.Y.Z]      the version defaults to $GITHUB_REF_NAME
#
# Everything that varies between repositories is declared in the caller's `etc/release`, one
# `key<TAB>value` line each (a run of spaces separates them just as well, so the file can be
# aligned), `#` for comments:
#
#   name       the repository and application name; `propensive/<name>`, and <NAME>_RELEASE_VERSION
#   title      the release title prefix — `flare`, but `Soundness`
#   build      mill targets run, in order, before `release.stage`
#   launcher   the launcher module, when executables are published; absent for a library
#   hints      the `--github` publication homes Burdock matches the classpath against
#   probes     modules whose `publishVersion` must equal the tag before anything is published
#   migration  the migration-notes directory, when the repository keeps them
#   verify     an extra gate command; may be repeated, and each is run in order
#   tag        the tag prefix, for a repository whose tags are not bare versions (`xek-`), then
#              any earlier prefixes whose tags also count as releases, for the notes (`xeq-`)
#   assemble   a command writing this release's assets into $RELEASE_ASSETS, for a repository
#              whose release is not a set of Mill-staged jars; it replaces the build and staging.
#              If it writes a `<name>-<platform>[.exe]` executable for every platform, the
#              release gets an upgrade manifest, and may be keyed (see SIGNING below)
#   after      a command run once the release is public, which cannot fail it; may be repeated
#   env        `NAME value`, a variable set for the build and staging, and nothing before them;
#              may be repeated. It may not replace a variable which is already set
#   group      `<group> <target>…`, a part of the release staged in a job of its own; may be
#              repeated, once for each part. Its mill targets are run in order, and the last one
#              stages the part: what it writes into its `Task.dest` (`out/<path>.dest`) is that
#              part's assets. With groups there is no `build` and no `release.stage`, and the
#              release is made in phases (RELEASE_PHASE, below); a library's release alone may
#              have them
#
# Two things are deliberately NOT declared, because they can be derived: the library list (the
# filenames `release.stage` produces) and the version pin (`val <name>Version` in build.mill).
#
# RELEASE_PHASE runs one phase of a release with groups, each in a job of its own, as
# scala-release.yml does: `gate` runs the gates alone; `stage` builds and stages the group
# RELEASE_GROUP into the directory RELEASE_STAGE_OUT; and `publish` publishes what the groups
# staged, from RELEASE_STAGED, which holds a directory for each group, named after it. The
# default, `all`, does everything in one process, as for a release without groups. A release with
# groups is never rolled back: a part which fails is built again by running its job again, while
# the tag stays, and nothing is published until every part is staged.
#
# Environment: GITHUB_TOKEN authenticates `gh` and lifts the API rate limit; RELEASE_REPO
# overrides `propensive/<name>`; RELEASE_DRY_RUN=1 runs every gate, builds, stages and prints the
# notes without publishing, deleting or uploading anything; PROPAGATE_TOKEN, a token with write
# access to the repositories named in `etc/downstream`, lets the published release be proposed to
# them (see propagate.py) — without it, nothing is proposed and the release is unaffected.
# UPGRADE_SIGNING_SEED, the seed of the release key as 64 hexadecimal digits, signs the
# executables of a repository with committed keys (see SIGNING below); RELEASE_ALLOW_OLDER=1
# lets such a release through when its build id is not higher than the latest release's;
# RELEASE_ALLOW_SNAPSHOTS=1 lets one through while a pin in etc/refs is still a snapshot (a
# published one), for breaking a cycle in which two repositories can each be released only after
# the other — a debt the release notes should name, paid by pinning the release once it exists.
#
# Requires: `gh`, authenticated with contents write access to the repository.

set -euo pipefail

# The release key's seed is taken out of the environment before anything else runs, so that
# nothing the release runs — Mill, the compiler and its plugins, `java`, `gh`, a repository's own
# `verify`, `assemble` and `after` commands — inherits it. From here it lives only in this
# unexported variable, and reaches `xek` alone, through the environment of that one command; it is
# never written to disk, passed as an argument, or echoed. The repository's own commands are run
# in a subshell without it, since `eval` would otherwise let them read it. The one exception is
# the `assemble` command of a keyed repository, which builds and so must sign its own
# executables: it is given the seed as RELEASE_SIGNING_SEED, and owes it the same care.
SIGNING_SEED=${UPGRADE_SIGNING_SEED:-}
unset UPGRADE_SIGNING_SEED

cd "$(git rev-parse --show-toplevel)"

CONFIG=etc/release
DRY_RUN=${RELEASE_DRY_RUN:-0}

fail() { echo "release: $1" >&2; exit 1; }
note() { echo "release: $1" >&2; }

[[ -f "$CONFIG" ]] || fail "$CONFIG does not exist; this repository is not set up for releases"

# ---------------------------- CONFIGURATION ----------------------------

# `read -r key value` splits on the first run of whitespace and keeps the rest verbatim, so a
# value may contain spaces (`build` and `probes` are lists) and the file may be tab- or
# space-aligned. A key may repeat: every value is printed, in order.
config() {
  local want=$1 key value
  while read -r key value; do
    [[ -z "$key" || "$key" == \#* ]] && continue
    [[ "$key" == "$want" ]] && printf '%s\n' "$value"
  done < "$CONFIG"
  # Explicitly: the loop ends on the `read` that hits EOF, whose status is 1, and `set -e` would
  # otherwise kill the script at the first `NAME=$(config name)`. An absent key is not an error.
  return 0
}

# A typo in a key would otherwise be silently ignored — and a mistyped `migration` or `probes`
# silently drops a gate, which is exactly the kind of failure a release must not have.
KNOWN=" name title build launcher hints probes migration verify tag assemble after env group "
while read -r key _; do
  [[ -z "$key" || "$key" == \#* ]] && continue
  [[ "$KNOWN" == *" $key "* ]] || fail "$CONFIG: unknown key '$key'"
done < "$CONFIG"

NAME=$(config name)
TITLE=$(config title)
[[ -n "$NAME" ]] || fail "$CONFIG: no 'name'"
[[ -n "$TITLE" ]] || TITLE=$NAME
LAUNCHER=$(config launcher)
HINTS=$(config hints)
MIGRATION=$(config migration)
UPPER=$(printf '%s' "$NAME" | tr '[:lower:]-' '[:upper:]_')
REPO=${RELEASE_REPO:-propensive/$NAME}

ASSEMBLE=$(config assemble)
[[ -z "$ASSEMBLE" || -z "$LAUNCHER" ]] || fail "$CONFIG: 'assemble' and 'launcher' cannot both be set"

# The groups, by name, in the order they are declared.
GROUPS_DECLARED=$(config group | awk '{ print $1 }' | tr '\n' ' ')
GROUPS_DECLARED=${GROUPS_DECLARED% }
if [[ -n "$GROUPS_DECLARED" ]]; then
  [[ -z "$(config build)" ]] || fail "$CONFIG: 'build' and 'group' cannot both be set"
  [[ -z "$ASSEMBLE" && -z "$LAUNCHER" ]] ||
    fail "$CONFIG: a release with groups is a library's, without 'assemble' or 'launcher'"
  [[ -z "$(tr ' ' '\n' <<< "$GROUPS_DECLARED" | sort | uniq -d)" ]] ||
    fail "$CONFIG: a group is declared more than once"
fi

PHASE=${RELEASE_PHASE:-all}
case "$PHASE" in
  all) ;;
  gate|stage|publish)
    [[ -n "$GROUPS_DECLARED" ]] || fail "RELEASE_PHASE=$PHASE needs a release with groups, and $CONFIG declares none" ;;
  *) fail "RELEASE_PHASE is '$PHASE', which is none of all, gate, stage and publish" ;;
esac
if [[ "$PHASE" == stage ]]; then
  [[ " $GROUPS_DECLARED " == *" ${RELEASE_GROUP:-} "* ]] ||
    fail "RELEASE_GROUP is '${RELEASE_GROUP:-}', which is not a group of $CONFIG ($GROUPS_DECLARED)"
  [[ -n "${RELEASE_STAGE_OUT:-}" ]] || fail "RELEASE_STAGE_OUT, where the group is staged, is unset"
fi
[[ "$PHASE" != publish || -n "${RELEASE_STAGED:-}" ]] ||
  fail "RELEASE_STAGED, where the groups were staged, is unset"

# The tag is the version, unless the repository's tags carry a prefix: xek's were `xek-0.10`. Either
# may be given as the argument; in the workflow the tag arrives as GITHUB_REF_NAME, and must carry
# the prefix. Everything that names the tag or the release uses $TAG, and $VERSION is the version.
# A `tag` line beginning `-` says the tag is the bare version now, while the prefixes after it
# still name earlier releases, for the notes: xek's is `- xek- xeq-`.
PREFIXES=$(config tag)
PREFIX=${PREFIXES%% *}
[[ "$PREFIX" == "-" ]] && PREFIX=""
REF=${1:-${GITHUB_REF_NAME:-}}
[[ -n "$REF" ]] || fail "no version given and GITHUB_REF_NAME is unset"
if [[ -z "${1:-}" && -n "$PREFIX" && "$REF" != "$PREFIX"* ]]; then
  fail "the tag '$REF' does not start with '$PREFIX'"
fi
VERSION=${REF#"$PREFIX"}
TAG="$PREFIX$VERSION"
if [[ -n "$ASSEMBLE" ]]; then
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail "'$VERSION' is not of the form X.Y or X.Y.Z"
else
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "'$VERSION' is not of the form X.Y.Z"
fi

note "$TITLE $VERSION from $REPO$([[ "$PHASE" == all ]] || echo ", the $PHASE phase${RELEASE_GROUP:+ of $RELEASE_GROUP}")$([[ "$DRY_RUN" == 1 ]] && echo ' (dry run)')"

# ---------------------------- PHASE A: GATES ----------------------------
#
# Nothing has been published yet, so a failure here simply exits: the tag stays, and the fix is
# a new commit and a re-tag. Past this phase the rollback trap below is armed.
#
# In a release with groups, they are run by the `gate` phase alone, before any part is built.

gates() {

command -v gh >/dev/null 2>&1 || fail "the GitHub CLI (gh) is required"
gh auth status >/dev/null 2>&1 || fail "gh is not authenticated"

if [[ -n "$(git status --porcelain)" ]]; then
  # Always clean in the workflow, which checks out the tag; a dry run is a rehearsal, and is
  # often wanted with the change still uncommitted.
  [[ "$DRY_RUN" == 1 ]] || fail "the working tree is not clean"
  note "dry run: the working tree is not clean; a real release would stop here"
fi

HEAD_SHA=$(git rev-parse HEAD)

# The tag must exist on the remote and name this commit. In the workflow it does by construction.
# A dry run is most useful BEFORE the tag exists — rehearsing the release about to be cut — so
# there the tag gates are reported as skipped rather than failing.
# On a 404 `gh api` writes the error body to stdout and exits non-zero, so the absence of the tag
# is read from the status, never from the output being empty.
if ! REMOTE_TAG=$(gh api "repos/$REPO/git/ref/tags/$TAG" \
     --jq '.object.sha + " " + .object.type' 2>/dev/null); then
  REMOTE_TAG=""
fi

if [[ -z "$REMOTE_TAG" ]]; then
  [[ "$DRY_RUN" == 1 ]] || fail "$REPO has no tag $TAG; push it with \`git push --tags\`"
  note "dry run: $REPO has no tag $TAG yet, so the tag gates are skipped"
else
  TAG_OBJECT=${REMOTE_TAG%% *}
  TAG_TYPE=${REMOTE_TAG##* }

  # An annotated tag points at a tag object which points at the commit; a lightweight tag points
  # at the commit directly — and cannot carry a signature, so it fails the next check anyway.
  if [[ "$TAG_TYPE" == "tag" ]]; then
    TAGGED_SHA=$(gh api "repos/$REPO/git/tags/$TAG_OBJECT" --jq .object.sha)
    VERIFIED=$(gh api "repos/$REPO/git/tags/$TAG_OBJECT" --jq '.verification.verified')
  else
    TAGGED_SHA=$TAG_OBJECT
    VERIFIED=false
  fi

  [[ "$TAGGED_SHA" == "$HEAD_SHA" ]] ||
    fail "tag $TAG names ${TAGGED_SHA:0:12}, but this is ${HEAD_SHA:0:12}"

  if [[ "$VERIFIED" != "true" ]]; then
    echo "release: tag $TAG is not a verified signed tag." >&2
    echo "  Tag with \`git tag -s $TAG\` — a lightweight tag carries no signature — and make" >&2
    echo "  sure the signing key is uploaded to the GitHub account that owns it. Soundness signs" >&2
    echo "  its tags with a PGP key, which is separate from its SSH attestation key; GitHub" >&2
    echo "  verifies only keys it has been given." >&2
    exit 1
  fi
  note "tag $TAG is signed and verified, at ${HEAD_SHA:0:12}"
fi

# The gate is a CI run that has already passed on this exact commit — the release does not re-run
# the suite. Runs of the release workflow itself are excluded, so that a rolled-back first
# attempt does not block the retry on the same commit.
if ! RUNS=$(gh api "repos/$REPO/actions/runs?head_sha=$HEAD_SHA&per_page=100" \
     --jq '.workflow_runs[] | select(.path != ".github/workflows/release.yml")
           | [.name, .status, (.conclusion // "-")] | @tsv' 2>/dev/null); then
  fail "could not read the CI runs for ${HEAD_SHA:0:12} from $REPO"
fi
# A dry run may rehearse a commit which CI has not yet passed, as it may one not yet tagged: there,
# this gate is reported, and does not stop the rehearsal.
ci_fail() {
  [[ "$DRY_RUN" == 1 ]] || fail "$1"
  note "dry run: $1; a real release would stop here"
}

successes=0
[[ -n "$RUNS" ]] || ci_fail "no CI run on ${HEAD_SHA:0:12}; a release is cut from a commit CI has passed"
while IFS=$'\t' read -r run_name status conclusion; do
  [[ -z "$run_name" ]] && continue
  case "$status:$conclusion" in
    completed:success)                 successes=$((successes + 1)) ;;
    completed:skipped|completed:neutral) ;;
    completed:*) ci_fail "the '$run_name' run on ${HEAD_SHA:0:12} concluded $conclusion" ;;
    *)           ci_fail "the '$run_name' run on ${HEAD_SHA:0:12} is still $status; wait for CI" ;;
  esac
done <<< "$RUNS"
if (( successes > 0 )); then
  note "CI is green on ${HEAD_SHA:0:12} ($successes successful run(s))"
else
  ci_fail "no CI run on ${HEAD_SHA:0:12} succeeded"
fi

if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  [[ "$DRY_RUN" == 1 ]] || fail "$REPO already has a release $TAG"
  note "dry run: $REPO already has a release $TAG; nothing here will touch it"
fi

# The version the build compiles into its POMs — and, in a launcher repository, the fixed
# coordinate at which the launcher resolves its own libraries — must be the version being
# released. Soundness has no such `val` (its publishVersion comes from the tag), so an empty
# result means the check does not apply rather than that it failed.
# An assembled release is versioned by its tag alone: a `val` in its build.mill, if it has one,
# versions something else (xek's is its Scala packager's).
PINNED=$([[ -n "$ASSEMBLE" ]] || sed -n "s/.*val ${NAME}Version = \"\\(.*\\)\".*/\\1/p" build.mill)
if [[ -n "$PINNED" && "$PINNED" != "$VERSION" ]]; then
  fail "build.mill pins ${NAME}Version=$PINNED, not $VERSION; bump it, merge, and re-tag"
fi

# The migration notes accumulate in <version>.md, named from the start after the release they
# will be part of: the first change after a release creates the next one, so no change has to
# merge before the tag. The notes for this version must exist, and no other notes may be
# unreleased: tagging 0.70.1 while the changes are recorded in 0.71.0.md would publish the wrong
# file and strand the right one. A pending.md is from the earlier convention, which renamed it.
if [[ -n "$MIGRATION" ]]; then
  [[ ! -e "$MIGRATION/pending.md" ]] ||
    fail "$MIGRATION/pending.md exists; rename it to $MIGRATION/$VERSION.md and merge that first"
  [[ -f "$MIGRATION/$VERSION.md" ]] ||
    fail "$MIGRATION/$VERSION.md is missing; the migration notes for $VERSION must be committed before tagging"
  TAGS=$(gh api --paginate "repos/$REPO/git/matching-refs/tags/$PREFIX" --jq '.[].ref') ||
    fail "could not list the tags of $REPO"
  for notes in "$MIGRATION"/*.md; do
    other=$(basename "$notes" .md)
    [[ "$other" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ && "$other" != "$VERSION" ]] || continue
    grep -qxF "refs/tags/$PREFIX$other" <<< "$TAGS" ||
      fail "$notes is unreleased; record its changes in $MIGRATION/$VERSION.md, or tag $PREFIX$other instead"
  done
  note "migration notes for $VERSION are in place"
fi

while read -r command; do
  [[ -z "$command" ]] && continue
  note "gate: $command"
  ( unset SIGNING_SEED; eval "$command" ) || fail "the gate \`$command\` failed"
done < <(config verify)

# A release may depend only on releases: every pin in etc/refs, transitively, must be a published
# X.Y.Z, and every tool in etc/tools a published release. Then install exactly those, so the
# build compiles against the released jars and not against an earlier snapshot under the same
# version. RELEASE_ALLOW_SNAPSHOTS=1 admits a published snapshot pin, for breaking a release
# cycle; the check still refuses a pin nobody has published.
if [[ "${RELEASE_ALLOW_SNAPSHOTS:-0}" == 1 ]]; then
  note "RELEASE_ALLOW_SNAPSHOTS: a snapshot pin in etc/refs is allowed; release it, and pin the release, once it exists"
  "$PROPENSIVE_SHARED" deps.py check --allow-snapshots
else
  "$PROPENSIVE_SHARED" deps.py check
fi
# The pinned libraries and the compiler are resolved by the build itself, through crux
# (propensive/crux), from their GitHub releases; nothing is installed first.

}

[[ "$PHASE" == stage || "$PHASE" == publish ]] || gates

# A part is built on a machine of its own, where the gate commands did not run; so the tools the
# repository runs, which a gate installs where there are no groups, are installed for it here.
if [[ "$PHASE" == stage && -f etc/tools ]]; then
  "$PROPENSIVE_SHARED" tools.sh || fail "installing the tools of etc/tools failed"
fi

# The `xek` builder packages the executables. Fetch and verify it before anything is published,
# so a failed download cannot leave a half-made release behind.
#
# Which builder that is, the pin in etc/xek.tsv decides: the `xek` command, an XEK executable
# itself, run on a JVM its launcher finds, or downloads where none is suitable (`XEK_DOWNLOAD`).
# The installers are written by `xek installer`, which xek 1.2 introduced, so that is the oldest
# pin accepted; an older one fails here, before the tag is at risk, rather than after the
# executables are published. Every command line from xek 1.1 begins with a subcommand, and those
# below are written for that. The builder is run once here, so that one which cannot run fails
# the release before anything is published.
if [[ -n "$LAUNCHER" ]]; then
  "$PROPENSIVE_SHARED" xek-fetch.sh
  xek_version=$(awk -F'\t' '$1=="version"{print $2}' etc/xek.tsv)
  awk -F. '{ exit !($1 > 1 || ($1 == 1 && $2 >= 2)) }' <<< "$xek_version" ||
    fail "xek $xek_version cannot write the installers; pin xek 1.2.0 or later in etc/xek.tsv"
  XEK_DOWNLOAD=1 dist/xek --version || fail "the xek $xek_version builder did not run"
fi

# ---------------------------- SIGNING ----------------------------
#
# A tool upgrades itself (Pyrocosm's `upgrade`) by staging a newer executable, which the xek
# launcher swaps in only if it carries a signature that the keys embedded in the RUNNING binary
# verify. Signing is turned on by committed public keys, each the raw 1312-byte ML-DSA-44 key that
# `xek keygen` writes:
#
#   etc/keys/release.pub    embedded in this release; the key the NEXT release is verified against
#   etc/keys/recovery.pub   an offline key, also embedded, which may sign any release
#   etc/keys/signing.pub    only in the one release that rotates the release key: the previous
#                           release key, which signs this release although it embeds the new one
#
# The application id, `propensive/<name>`, and the build id, `major*1000000 + minor*1000 + patch`,
# are derived, never declared; the application id comes from `name` and not from RELEASE_REPO, so
# a rehearsal against a fork builds the same bytes. The gates below run before anything is
# published, so a wrong secret or a careless rotation stops the release while the tag is all
# there is.
#
# A repository which assembles its own release (`assemble`) — xek, whose executables are built by
# the `xek` it has just compiled, not by a pinned one — is keyed in the same way, and goes
# through the same gates but one: there is no `xek` here yet to derive the seed's public key
# with, so that check, the embedding of the keys and the signing are its assemble command's, which
# is given what it needs in its environment:
#
#   RELEASE_APP_ID, RELEASE_BUILD_ID   to embed, with the keys; the build id is empty if the
#                                      version has none
#   RELEASE_KEYS                       the directory of the public keys, or empty when not keyed
#   RELEASE_SIGNING_KEY                the public key the release is to be signed with
#   RELEASE_PREVIOUS_KEY               the latest release's copy of that key, if it had keys, under
#                                      which the signed executables must also verify
#   RELEASE_SIGNING_SEED               the seed, when there is one: the command takes it out of
#                                      its environment at once, checks that it is the seed of
#                                      RELEASE_SIGNING_KEY, and gives it to `xek sign` alone

KEYS=etc/keys
APP_ID="propensive/$NAME"
KEYED=""          # the executables embed keys and a build id
SIGNED=""         # and are signed, with the seed of $SIGNING_KEY
SIGNING_KEY=""
PREVIOUS_KEY=""   # the latest release's key that this one is signed with, when it had keys

# The build id of the version `$1`; fails for a minor or patch version of 1000 or more, which
# would collide with the next field.
build_id() {
  [[ "$1" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
  (( 10#${BASH_REMATCH[2]} < 1000 && 10#${BASH_REMATCH[3]} < 1000 )) || return 1
  echo $(( 10#${BASH_REMATCH[1]} * 1000000 + 10#${BASH_REMATCH[2]} * 1000 + 10#${BASH_REMATCH[3]} ))
}

BUILD_ID=""
PREVIOUS_TAG=""

if [[ -n "$LAUNCHER" ]]; then
  BUILD_ID=$(build_id "$VERSION") ||
    fail "$VERSION has a minor or patch version of 1000 or more, so it has no build id"
elif [[ -n "$ASSEMBLE" ]]; then
  # An assembled release may be `X.Y`, which is built as `X.Y.0`; one with no build id is
  # released all the same, without a manifest, unless it is keyed.
  BUILD_ID=$(build_id "$VERSION" || build_id "$VERSION.0") || BUILD_ID=""
fi

if [[ -n "$LAUNCHER" || -n "$ASSEMBLE" ]]; then
  # The release installed copies are running: GitHub's `latest`, which is also the one whose
  # manifest their `upgrade` reads. Absent before a first release.
  PREVIOUS_TAG=$(gh api "repos/$REPO/releases/latest" --jq .tag_name 2>/dev/null) || PREVIOUS_TAG=""
  [[ "$PREVIOUS_TAG" != "$TAG" ]] || PREVIOUS_TAG=""
fi

if [[ -f "$KEYS/release.pub" ]]; then
  [[ -n "$LAUNCHER" || -n "$ASSEMBLE" ]] ||
    fail "$KEYS/release.pub exists, but $CONFIG names no launcher to embed it in, and no assemble command"
  [[ -n "$BUILD_ID" ]] ||
    fail "$KEYS/release.pub exists, but $VERSION has a minor or patch version of 1000 or more, so it has no build id"
  KEYED=1

  # 1. The keys: recovery.pub beside release.pub, and each the size of an ML-DSA-44 public key.
  [[ -f "$KEYS/recovery.pub" ]] ||
    fail "$KEYS/release.pub needs $KEYS/recovery.pub beside it; a keyed release embeds both"
  for key in "$KEYS"/*; do
    case "$(basename "$key")" in
      release.pub|recovery.pub|signing.pub) ;;
      *) fail "$key is not one of release.pub, recovery.pub and signing.pub" ;;
    esac
    [[ $(wc -c < "$key" | tr -d ' ') == 1312 ]] ||
      fail "$key is not a 1312-byte ML-DSA-44 public key, as \`xek keygen\` writes"
  done
  SIGNING_KEY=$KEYS/release.pub
  [[ ! -f "$KEYS/signing.pub" ]] || SIGNING_KEY=$KEYS/signing.pub

  # 2. The builder accepts `--app-id` from 1.1, which the 1.2 gate above already ensures; and
  # `xek sign` needs the ML-DSA provider of Java 24 or later.
  java_version=$(java -version 2>&1 | sed -n '1s/[^"]*"\([0-9]*\).*/\1/p')
  (( ${java_version:-0} >= 24 )) ||
    fail "signing needs Java 24 or later, and \`java -version\` reports ${java_version:-nothing}"

  # 3. The seed signs with exactly the key this release is expected to be signed with, so that a
  # wrong or stale secret is caught now, rather than by a launcher refusing the upgrade.
  if [[ -z "$SIGNING_SEED" ]]; then
    [[ "$DRY_RUN" == 1 ]] ||
      fail "$KEYS/release.pub exists, but UPGRADE_SIGNING_SEED is not set; it is the secret of the \`release\` environment"
    note "dry run: UPGRADE_SIGNING_SEED is not set, so the seed gate is skipped and nothing would be signed"
  else
    [[ "$SIGNING_SEED" =~ ^[0-9a-fA-F]{64}$ ]] ||
      fail "UPGRADE_SIGNING_SEED is not 64 hexadecimal digits"
    if [[ -n "$LAUNCHER" ]]; then
      derived=$(mktemp)
      XEK_SIGN_SEED="$SIGNING_SEED" XEK_DOWNLOAD=1 \
        dist/xek public-key --key-env XEK_SIGN_SEED --out "$derived" >/dev/null ||
        fail "could not derive the public key of UPGRADE_SIGNING_SEED"
      cmp -s "$derived" "$SIGNING_KEY" ||
        fail "UPGRADE_SIGNING_SEED is not the seed of $SIGNING_KEY; the secret is wrong or stale"
      note "UPGRADE_SIGNING_SEED is the seed of $SIGNING_KEY"
    else
      note "\`$ASSEMBLE\` is to check that UPGRADE_SIGNING_SEED is the seed of $SIGNING_KEY"
    fi
    SIGNED=1
  fi

  # 4. Continuity: the release most users are running must be able to upgrade to this one, so
  # this release must be signed with a key that release embeds. Without this, a careless
  # rotation strands everybody silently. The first keyed release has no keyed predecessor.
  if [[ -n "$PREVIOUS_TAG" ]]; then
    git cat-file -e "refs/tags/$PREVIOUS_TAG^{commit}" 2>/dev/null ||
      git fetch -q origin "refs/tags/$PREVIOUS_TAG:refs/tags/$PREVIOUS_TAG" ||
      fail "could not fetch $PREVIOUS_TAG, the latest release, to read its keys"
    previous_keys=$(mktemp -d)
    for key in release recovery; do
      if git show "refs/tags/$PREVIOUS_TAG:$KEYS/$key.pub" > "$previous_keys/$key.part" 2>/dev/null
      then mv "$previous_keys/$key.part" "$previous_keys/$key.pub"
      fi
    done
    if [[ -f "$previous_keys/release.pub" ]]; then
      for key in release recovery; do
        if [[ -f "$previous_keys/$key.pub" ]] && cmp -s "$previous_keys/$key.pub" "$SIGNING_KEY"; then
          PREVIOUS_KEY=$previous_keys/$key.pub
          break
        fi
      done
      if [[ -z "$PREVIOUS_KEY" ]]; then
        echo "release: $SIGNING_KEY is neither the release key nor the recovery key of $PREVIOUS_TAG," >&2
        echo "  the latest release, so no installed copy could upgrade to $TAG. To rotate the release" >&2
        echo "  key, commit the new one as release.pub and the old one as signing.pub, and keep the" >&2
        echo "  old seed in the environment until this release is out." >&2
        exit 1
      fi
      note "continuity: $PREVIOUS_TAG embeds the key this release is signed with, as its $(basename "$PREVIOUS_KEY")"
    else
      note "$PREVIOUS_TAG has no keys, so this is the first keyed release: installed copies cannot upgrade to it, and must be reinstalled"
    fi
  fi

  # 5. The build id increases, or no installed copy would accept this release as an upgrade: a
  # patch release cut for an older line fails here, and should, unless deliberately let through.
  if [[ -n "$PREVIOUS_TAG" ]] && previous_build=$(build_id "${PREVIOUS_TAG#"$PREFIX"}"); then
    if (( BUILD_ID <= previous_build )); then
      [[ "${RELEASE_ALLOW_OLDER:-0}" == 1 ]] ||
        fail "build $BUILD_ID is not higher than $previous_build, of $PREVIOUS_TAG, the latest release, so no installed copy would accept $TAG as an upgrade; set RELEASE_ALLOW_OLDER=1 to release it anyway"
      note "RELEASE_ALLOW_OLDER: build $BUILD_ID is not higher than $previous_build, of $PREVIOUS_TAG; no installed copy will upgrade to it"
    fi
  fi

  note "keyed: $APP_ID, build $BUILD_ID, signed with $SIGNING_KEY$([[ -n "$SIGNED" ]] || echo ' (not in this dry run)')"
elif [[ -f "$KEYS/signing.pub" || -f "$KEYS/recovery.pub" ]]; then
  fail "$KEYS has no release.pub, which every other key there accompanies"
elif [[ -n "$LAUNCHER" ]]; then
  note "there is no $KEYS/release.pub, so the executables carry no key and cannot upgrade themselves"
fi

# Every executable published requires Java 25 or later: its launcher runs the `java` it finds
# only if that is at least JAVA_MINIMUM, and otherwise downloads Java 25.
JAVA_MINIMUM=25

# The executable for platform `$2` from the JAR `$1`, written to `$3`; with the keys and the build
# id, when the release is keyed.
xek_native() {
  local keys=()
  [[ -z "$KEYED" ]] || keys=(--build-id "$BUILD_ID" --public-key "$KEYS/release.pub"
                             --recovery-key "$KEYS/recovery.pub" --app-id "$APP_ID")
  XEK_DOWNLOAD=1 dist/xek build --java-min "$JAVA_MINIMUM" --java "$JAVA_MINIMUM" "${keys[@]}" \
    --platform "$2" "$1" "$3"
}

# Signs the executable `$1` in place, then checks that it verifies, as this application and with
# this build id, under the key it was signed with and under the latest release's matching key.
# The seed reaches `xek sign` alone, through its environment.
xek_sign() {
  local foreign=()
  [[ ! -f "$KEYS/signing.pub" ]] || foreign=(--foreign-key)
  XEK_SIGN_SEED="$SIGNING_SEED" XEK_DOWNLOAD=1 \
    dist/xek sign --key-env XEK_SIGN_SEED "${foreign[@]}" --in "$1" --out "$1.signed" >/dev/null ||
    return 1
  mv -f "$1.signed" "$1"
  xek_verify "$1" "$SIGNING_KEY" || return 1
  [[ -z "$PREVIOUS_KEY" ]] || xek_verify "$1" "$PREVIOUS_KEY"
}

# Does the executable `$1` verify under the public key `$2`, for this application and build?
xek_verify() {
  local build
  build=$(XEK_DOWNLOAD=1 dist/xek verify --public-key "$2" --app-id "$APP_ID" --in "$1") || return 1
  [[ "$build" == "$BUILD_ID" ]]
}

# The dispatcher `$2`, from the manifest `$1` of `label<TAB>url<TAB>sha256` rows.
xek_dispatch() {
  XEK_DOWNLOAD=1 dist/xek build --dispatch "$1" "$2"
}

# ---------------------------- ROLLBACK ----------------------------
#
# From here the tag can become a release, so a failure must undo both. Deleting the remote tag is
# what makes a retry clean: `git tag -d X && git tag -s X && git push --tags` after the fix.

published=""

rollback() {
  local status=$?
  (( status == 0 )) && return 0
  [[ "$DRY_RUN" == 1 ]] && return 0

  local left=""

  if [[ -n "$published" ]]; then
    if gh release delete "$TAG" --repo "$REPO" --yes >/dev/null 2>&1; then
      echo "release: deleted the release $TAG" >&2
    else
      left="the release"
      echo "release: COULD NOT delete the release $TAG; delete it by hand" >&2
    fi
  fi

  if gh api -X DELETE "repos/$REPO/git/refs/tags/$TAG" >/dev/null 2>&1; then
    echo "release: deleted the tag $TAG from $REPO" >&2
  else
    left="${left:+$left and }the tag"
    echo "release: COULD NOT delete the tag $TAG; delete it with" >&2
    echo "  git push --delete origin $TAG" >&2
  fi

  if [[ -n "$left" ]]; then
    echo "release: rolled back, but $left could not be removed — see above." >&2
  else
    echo "release: rolled back; nothing is published and the tag is gone from origin." >&2
  fi
  echo "release: fix, then: git tag -d $TAG && git tag -s $TAG && git push --tags" >&2
}

# What the build is to find in its environment: checked here, the last of the gates, while a
# mistake still costs nothing, and set below. A name which is already a variable is refused: by
# now that is every variable of this script and everything the workflow passes it, the tokens
# among them.
ENVIRONMENT=()
while read -r variable value; do
  [[ -z "$variable" ]] && continue
  [[ "$variable" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || fail "$CONFIG: 'env $variable' is not a variable's name"
  [[ -n "$value" ]] || fail "$CONFIG: 'env $variable' has no value"
  [[ "$variable" != *_RELEASE_VERSION && ! -v "$variable" ]] ||
    fail "$CONFIG: 'env $variable' would replace a variable the release sets"
  ENVIRONMENT+=("$variable=$value")
done < <(config env)

if [[ "$PHASE" == gate ]]; then
  note "every gate passed; the groups ($GROUPS_DECLARED) may be staged"
  exit 0
fi

# A release with groups is not rolled back: a part which fails is staged again by running its job
# again, and nothing is published before every part is staged.
[[ -n "$GROUPS_DECLARED" ]] || trap rollback EXIT

# ---------------------------- PHASE B: BUILD AND STAGE ----------------------------

# The single source of truth for the version, read by `publishVersion` (a `Task.Input`, so a
# running Mill daemon sees this export) in every repository's build.mill.
export "${UPPER}_RELEASE_VERSION=$VERSION"

# The `env` lines of the configuration, for everything from here on.
for setting in "${ENVIRONMENT[@]}"; do
  note "environment: $setting"
  export "$setting"
done

if [[ -n "$ASSEMBLE" ]]; then

  # A release that is not a set of jars — xek's runner stubs and builder script — is assembled by
  # the repository's own command, into a directory holding exactly the files to attach. The gates
  # before it and the upload, digest check, notes and rollback after it are a library's; `jars`
  # below is those files, the name every other repository's assets have earned.
  ASSETS_DIR=$(mktemp -d)
  export RELEASE_VERSION="$VERSION" RELEASE_TAG="$TAG" RELEASE_ASSETS="$ASSETS_DIR" \
         RELEASE_REPO_NAME="$REPO" RELEASE_APP_ID="$APP_ID" RELEASE_BUILD_ID="$BUILD_ID" \
         RELEASE_KEYS="" RELEASE_SIGNING_KEY="" RELEASE_PREVIOUS_KEY=""
  if [[ -n "$KEYED" ]]; then
    export RELEASE_KEYS="$PWD/$KEYS" RELEASE_SIGNING_KEY="$PWD/$SIGNING_KEY" \
           RELEASE_PREVIOUS_KEY="$PREVIOUS_KEY"
  fi
  note "assembling: $ASSEMBLE"
  # Without the seed, unless the release is to be signed: then the command, which builds the
  # executables, is what signs them (see SIGNING above).
  ( if [[ -n "$SIGNED" ]]; then export RELEASE_SIGNING_SEED="$SIGNING_SEED"; fi
    unset SIGNING_SEED
    eval "$ASSEMBLE"
  ) || fail "assembling the release failed"

  # The upgrade manifest, as a launcher's release has (see it written below): for a release
  # holding an executable for every platform, named as a launcher's are. Its digests are the
  # local files', which the draft's are checked against before it is published.
  executables=()
  for platform in linux-x64 linux-arm64 macos-x64 macos-arm64 windows-x64; do
    ext=""; [[ "$platform" == windows-* ]] && ext=".exe"
    [[ -f "$ASSETS_DIR/$NAME-$platform$ext" ]] && executables+=("$platform")
  done
  if (( ${#executables[@]} == 5 )) && [[ -n "$BUILD_ID" ]]; then
    [[ ! -e "$ASSETS_DIR/upgrade.tsv" ]] ||
      fail "\`$ASSEMBLE\` wrote upgrade.tsv, which is written here"
    signed_by=""
    if [[ -n "$SIGNED" ]]; then
      signed_by=$(shasum -a 256 "$SIGNING_KEY" | cut -d' ' -f1)
    fi
    { printf 'version\t%s\nbuild\t%s\nsigned-by\t%s\n' "$VERSION" "$BUILD_ID" "$signed_by"
      for platform in "${executables[@]}"; do
        ext=""; [[ "$platform" == windows-* ]] && ext=".exe"
        printf '%s\t%s\t%s\n' "$platform" \
          "https://github.com/$REPO/releases/download/$TAG/$NAME-$platform$ext" \
          "$(shasum -a 256 "$ASSETS_DIR/$NAME-$platform$ext" | cut -d' ' -f1)"
      done
    } > "$ASSETS_DIR/upgrade.tsv"
    note "wrote the upgrade manifest: build $BUILD_ID$([[ -n "$SIGNED" ]] && echo ", signed with $SIGNING_KEY" || echo ', unsigned')"
  elif [[ -n "$KEYED" ]]; then
    fail "$KEYS/release.pub exists, but \`$ASSEMBLE\` did not write a $NAME-<platform> executable for each of the five platforms to embed it in"
  fi
  mapfile -t jars < <(find "$ASSETS_DIR" -maxdepth 1 -type f | sort)
  count=${#jars[@]}
  (( count > 0 )) || fail "\`$ASSEMBLE\` wrote nothing into \$RELEASE_ASSETS"
  assets=("${jars[@]}")
  total=$count
  descriptors=()
  LIBRARIES=""
  note "assembled $count assets for $TAG"

else

  # In a part's own job, each mill target runs in a Mill of its own, which exits once it is done:
  # a daemon would keep everything the part compiled in its heap while the next target runs, and a
  # target which runs a tool of its own, as Soundness's documentation runs `fuel compile`, would
  # share the machine's memory with it.
  MILL=(./mill)
  [[ "$PHASE" != stage ]] || MILL=(./mill --no-daemon)

  # Every released module must resolve to exactly this version before anything leaves the machine.
  # The env var makes all modules resolve identically, so a handful of probes suffice.
  probe() {
    while read -r modules; do
      [[ -z "$modules" ]] && continue
      for module in $modules; do
        resolved=$("${MILL[@]}" show "$module.publishVersion" | tr -d '"')
        [[ "$resolved" == "$VERSION" ]] ||
          fail "$module.publishVersion=$resolved, expected $VERSION"
      done
    done < <(config probes)
  }

  # Builds the group `$1` and copies what it stages into the directory `$2`, which the other
  # groups may stage into too: an asset two groups would stage is a mistake, and fails.
  stage_group() {
    local group=$1 out=$2 targets target last="" dest file base staged=0
    targets=$(config group | awk -v group="$group" '$1 == group { $1 = ""; print }')
    [[ -n "${targets// /}" ]] || fail "$CONFIG: the group '$group' names no target"
    for target in $targets; do
      note "building $target, for the group '$group'"
      "${MILL[@]}" "$target" || fail "building $target failed"
      last=$target
    done
    dest="out/${last//.//}.dest"
    [[ -d "$dest" ]] || fail "the group '$group' ends with $last, which wrote nothing into $dest"
    mkdir -p "$out"
    for file in "$dest"/*; do
      [[ -f "$file" ]] || continue
      base=$(basename "$file")
      [[ ! -e "$out/$base" ]] || fail "$base is staged by more than one group"
      cp "$file" "$out/$base"
      staged=$((staged + 1))
    done
    (( staged > 0 )) || fail "the group '$group' staged nothing"
    note "the group '$group' staged $staged files"
  }

  if [[ -z "$GROUPS_DECLARED" ]]; then

    while read -r targets; do
      [[ -z "$targets" ]] && continue
      for target in $targets; do
        note "building $target"
        ./mill "$target" || fail "building $target failed"
      done
    done < <(config build)
    probe

  # `release.stage` builds every released jar into one directory under its release asset name, with
  # its POM and ivy.xml embedded under META-INF/maven/, so the jar alone describes itself — and
  # beside each jar its
  # `<artifactId>-<version>.ivy.xml`, the descriptor Coursier reads when crux (propensive/crux)
  # uses the release as an Ivy-pattern repository. The jars become the release's assets; the
  # descriptors go to the `ivy` branch (`publish_descriptors`, below), since GitHub allows a
  # release a thousand assets and Soundness's jars alone are most of that.
    ./mill release.stage || fail "staging the release jars failed"
    STAGE_DIR="out/release/stage.dest"

  elif [[ "$PHASE" == stage ]]; then

    probe
    stage_group "$RELEASE_GROUP" "$RELEASE_STAGE_OUT"
    note "the group '$RELEASE_GROUP' is staged in $RELEASE_STAGE_OUT"
    exit 0

  elif [[ "$PHASE" == publish ]]; then

    # Publishing starts again from nothing (an earlier draft is deleted), and the groups' staged
    # jars outlive a failed run as its artifacts, so this job alone can be run again.
    if [[ -n "${GITHUB_RUN_ID:-}" ]]; then
      trap '(( $? == 0 )) || note "to publish again from what was staged, without building anything: gh run rerun $GITHUB_RUN_ID --repo $REPO --failed"' EXIT
    fi

    # What each group's job staged, in a directory named after the group, gathered into one.
    STAGE_DIR=$(mktemp -d)
    for group in $GROUPS_DECLARED; do
      [[ -d "$RELEASE_STAGED/$group" ]] ||
        fail "nothing was staged for the group '$group' in $RELEASE_STAGED"
      for file in "$RELEASE_STAGED/$group"/*; do
        [[ -f "$file" ]] || continue
        base=$(basename "$file")
        [[ ! -e "$STAGE_DIR/$base" ]] || fail "$base is staged by more than one group"
        cp "$file" "$STAGE_DIR/$base"
      done
    done

  else

    # Every group in turn, in this one process: a rehearsal of the jobs the workflow runs.
    probe
    STAGE_DIR=$(mktemp -d)
    for group in $GROUPS_DECLARED; do
      stage_group "$group" "$STAGE_DIR"
    done

  fi
  mapfile -t jars < <(find "$STAGE_DIR" -maxdepth 1 -name '*.jar' | sort)
  mapfile -t descriptors < <(find "$STAGE_DIR" -maxdepth 1 -name '*.ivy.xml' | sort)
  count=${#jars[@]}
  (( count > 0 )) || fail "release.stage produced no jars"
  (( ${#descriptors[@]} == count )) ||
    fail "release.stage produced $count jars but ${#descriptors[@]} ivy.xml descriptors; does its stage task emit both?"
  assets=("${jars[@]}")
  total=$count

  LIBRARIES=""
  for jar in "${jars[@]}"; do
    base=$(basename "$jar")
    [[ "$base" == *"-$VERSION.jar" ]] || fail "staged jar $base does not carry version $VERSION"
    LIBRARIES="$LIBRARIES ${base%-"$VERSION".jar}"
  done
  LIBRARIES=${LIBRARIES# }
  note "staged $count jars and their descriptors for $VERSION"

  # Installed over whatever publishLocal left, so that a launcher's compile classpath holds exactly
  # the bytes being released — which is what Burdock hashes and matches against the release assets.
  # A release with groups has no launcher, and its publishing job built nothing to install over.
  [[ -n "$GROUPS_DECLARED" ]] || "$PROPENSIVE_SHARED" sync_releases.py --staged "$STAGE_DIR"

fi

export RELEASE_NAME="$NAME" RELEASE_TITLE="$TITLE" RELEASE_REPO_NAME="$REPO" \
       RELEASE_LIBRARIES="$LIBRARIES" RELEASE_LAUNCHER="$LAUNCHER" RELEASE_MIGRATION="$MIGRATION" \
       RELEASE_TAG="$TAG" RELEASE_TAG_PREFIXES="$PREFIXES" RELEASE_ASSETS="${ASSETS_DIR:-}"

if [[ "$DRY_RUN" == 1 ]]; then
  note "dry run: nothing will be published. The notes would be:"
  echo
  "$PROPENSIVE_SHARED" release_notes.py "$VERSION"
  echo
  # What the release would propose to its consumers, read from GitHub but written nowhere.
  "$PROPENSIVE_SHARED" propagate.py --dry-run "$VERSION" ||
    note "dry run: previewing the pull requests to consumers failed"
  note "dry run complete: $([[ -n "$ASSEMBLE" ]] && echo "$count assets assembled in $ASSETS_DIR" || echo "$count jars staged ($LIBRARIES)")"
  trap - EXIT
  exit 0
fi

# ---------------------------- PHASE C: PUBLISH ----------------------------
#
# Two paths, and the asymmetry between them is inherent. A library repository publishes a DRAFT
# and only makes it visible once every asset's digest has been checked, so nothing partial is
# ever seen. A launcher repository cannot: the repackaged executables externalize each library by
# matching its SHA-256 against the release's PUBLISHED assets, and a draft's asset URLs live
# under an `untagged-…` path that changes when the draft is published, which would bake dead URLs
# into the executables. So its release is made in two steps, exactly as it must be consumed.

# Every asset's digest, as `<name> sha256:<hex>` lines, for the release id in `$1`.
#
# ONE paginated request for the whole list, not one per asset: Soundness attaches six hundred
# jars, and polling each separately is six hundred requests returning the same payload — minutes
# of latency, and enough write-adjacent traffic to trip the very secondary rate limit the uploads
# just survived. The dedicated assets endpoint paginates properly; the release object's own
# `assets` array does not.
#
# GitHub computes the digests asynchronously, so poll until none is blank, then let the caller
# compare them all locally.
release_digests() {
  local out=""
  for _ in $(seq 1 60); do
    out=$(gh api "repos/$REPO/releases/$1/assets?per_page=100" --paginate \
      --jq '.[] | .name + " " + (.digest // "")' 2>/dev/null || true)
    if [[ -n "$out" ]] && ! grep -q ' $' <<< "$out"; then
      printf '%s\n' "$out"
      return 0
    fi
    sleep 5
  done
  printf '%s\n' "$out"
  return 1
}

# Checks every staged jar against the digest GitHub recorded for it. `$1` is the release id.
verify_digests() {
  local listing name local_digest got
  listing=$(release_digests "$1") ||
    fail "GitHub had not computed every asset digest within five minutes of upload"

  declare -A remote=()
  while read -r name got; do
    [[ -n "$name" ]] && remote["$name"]=$got
  done <<< "$listing"

  for asset in "${assets[@]}"; do
    name=$(basename "$asset")
    local_digest=$(shasum -a 256 "$asset" | cut -d' ' -f1)
    got=${remote[$name]:-}
    [[ -n "$got" ]] || fail "the release has no asset named $name"
    [[ "$got" == "sha256:$local_digest" ]] ||
      fail "released digest '$got' for $name does not match local sha256:$local_digest"
  done
  note "every asset's digest matches ($total checked in one request)"
}

# Publishes the staged descriptors as `<version>/<artifactId>-<version>.ivy.xml` on the orphan
# `ivy` branch of this repository — created if absent — where crux reads them at
# https://raw.githubusercontent.com/<repo>/ivy/<version>/. The push is the job's own token's
# (`contents: write`), through the credential helper `gh` provides. Done before the release is
# made visible, so a consumer never sees jars without their descriptors; a failure fails the
# release before anything is public.
publish_descriptors() {
  (( ${#descriptors[@]} > 0 )) || return 0
  local dir branch=ivy
  dir=$(mktemp -d)
  if git ls-remote --exit-code --heads "https://github.com/$REPO.git" "$branch" >/dev/null 2>&1; then
    git clone --quiet --depth 1 --branch "$branch" "https://github.com/$REPO.git" "$dir" ||
      fail "could not clone the $branch branch"
  else
    git clone --quiet --depth 1 --no-checkout "https://github.com/$REPO.git" "$dir" ||
      fail "could not clone $REPO"
    git -C "$dir" checkout --quiet --orphan "$branch"
    git -C "$dir" rm -rfq --cached . 2>/dev/null || true
    find "$dir" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
    printf '%s\n' "# Descriptors" "" \
      "One directory per released version, holding the \`<artifactId>-<version>.ivy.xml\` of every" \
      "module in that release: the metadata Coursier reads when crux (propensive/crux) uses the" \
      "release as an Ivy-pattern repository. The jars are the release's assets. Written by the" \
      "release pipeline; not for editing." > "$dir/README.md"
    git -C "$dir" add README.md
  fi
  rm -rf "$dir/$VERSION"
  mkdir -p "$dir/$VERSION"
  cp "${descriptors[@]}" "$dir/$VERSION/"
  git -C "$dir" add -A "$VERSION" README.md
  # A retry of a release which got this far and was then rolled back finds its descriptors
  # already on the branch: the rollback leaves them, as nothing reads a version's descriptors
  # until its release exists. Identical ones are no failure, and different ones are replaced.
  if git -C "$dir" diff --cached --quiet; then
    note "the $branch branch already has the ${#descriptors[@]} descriptors of $VERSION"
    rm -rf "$dir"
    return 0
  fi
  git -C "$dir" -c user.name="github-actions[bot]" \
    -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit --quiet -m "Descriptors for $VERSION" || fail "committing the descriptors failed"
  git -C "$dir" -c credential.helper='!gh auth git-credential' push --quiet origin "HEAD:$branch" ||
    fail "pushing the $branch branch failed"
  note "published ${#descriptors[@]} descriptors to the $branch branch"
}

# Uploads one batch, retrying a transient failure rather than discarding the build.
#
# GitHub applies a SECONDARY rate limit to asset uploads, which six hundred jars reach in under a
# minute — it is what stopped the first 0.68.0 release at jar 451 of 626, after a fifteen-minute
# build. The limit is explicitly temporary ("wait a few minutes"), so the batch is retried with
# growing backoff; `--clobber` makes a retry idempotent, so re-sending a batch that partly landed
# is safe. Stderr is left attached, so the 403 is visible in the log.
upload_batch() {
  local attempt delay attempts=5
  for (( attempt = 1; attempt <= attempts; attempt++ )); do
    if gh release upload "$TAG" --repo "$REPO" --clobber "$@" >/dev/null; then
      return 0
    fi
    if (( attempt == attempts )); then
      note "upload attempt $attempt of $attempts failed; giving up"
      return 1
    fi
    delay=$((60 * attempt))
    note "upload attempt $attempt of $attempts failed; retrying in ${delay}s"
    sleep "$delay"
  done
  return 1
}

# Runs one `gh` call which is safe to repeat (a read, or an edit which sets a value), retrying a
# transient failure, and prints its output only once it has succeeded, so a failed attempt's error
# body never reaches a caller capturing the output.
#
# GitHub answers an API call with a 502 or a 504 now and then, under load: 0.82.0's publishing job
# uploaded all 772 jars and then stopped on a 504 from the request for the draft's id, and had to
# be run again from the start.
retrying() {
  local out attempt attempts=5
  for (( attempt = 1; ; attempt++ )); do
    if out=$("$@"); then
      [[ -z "$out" ]] || printf '%s\n' "$out"
      return 0
    fi
    if (( attempt == attempts )); then
      note "\`$1 $2 …\` failed $attempts times; giving up"
      return 1
    fi
    note "\`$1 $2 …\` failed (attempt $attempt of $attempts); retrying in $((10 * attempt))s"
    sleep $((10 * attempt))
  done
}

# Lists the releases of this tag, one `<id> <draft>` line each, retrying a transient failure.
#
# Through GraphQL, asking for nothing but the id, tag and state of the latest hundred releases,
# drafts included. The REST listing (`repos/<repo>/releases`) carries every release's assets:
# for Soundness's hundred releases of some seven hundred jars each it is 31 MB, which takes GitHub
# ten seconds to answer, and so often longer than it allows itself before answering 504. That
# stopped 0.82.0 after its uploads and 0.83.0 before them. And on an HTTP error `gh api` skips
# `--jq` and prints the error body to stdout, so the output of a failed call must not be read:
# 0.83.0's job took the words of the 504's body for draft ids.
tag_releases() {
  local owner=${REPO%%/*} name=${REPO#*/}
  retrying gh api graphql -F owner="$owner" -F name="$name" -f query='
    query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) {
        releases(first: 100, orderBy: {field: CREATED_AT, direction: DESC}) {
          nodes { databaseId tagName isDraft } } } }' \
    --jq ".data.repository.releases.nodes[] | select(.tagName == \"$TAG\")
          | \"\\(.databaseId) \\(.isDraft)\""
}

# Deletes a draft release, retrying a transient failure. A 404 means it is gone already, as it is
# when an earlier attempt's request was carried out but its answer was lost.
delete_release() {
  local out attempt attempts=5
  for (( attempt = 1; ; attempt++ )); do
    out=$(gh api -X DELETE "repos/$REPO/releases/$1" 2>&1) && return 0
    [[ "$out" != *"(HTTP 404)"* ]] || return 0
    (( attempt < attempts )) || { note "deleting release $1 failed $attempts times: $out"; return 1; }
    note "deleting release $1 failed (attempt $attempt of $attempts); retrying in $((10 * attempt))s"
    sleep $((10 * attempt))
  done
}

# Creates the draft release, retrying a transient failure. Creation is not idempotent, so before
# each retry the releases are listed again: a request which timed out may have made the draft.
create_draft() {
  local attempt attempts=5
  for (( attempt = 1; ; attempt++ )); do
    gh release create "$TAG" --repo "$REPO" --draft --title "$TITLE $VERSION" \
      --notes "Publishing…" >/dev/null && return 0
    sleep $((10 * attempt))
    tag_releases | grep -q ' true$' && return 0
    (( attempt < attempts )) || { note "creating the draft failed $attempts times"; return 1; }
    note "creating the draft failed (attempt $attempt of $attempts); retrying"
  done
}

if [[ -z "$LAUNCHER" ]]; then

  # A release with groups is not rolled back, so its publishing job may be run again after a
  # failure which left a draft: a draft is seen by nobody, and is made again from the start. A
  # release already published is never touched.
  if [[ -n "$GROUPS_DECLARED" ]]; then
    earlier=$(tag_releases) || fail "could not list the releases of $REPO"
    while read -r id draft; do
      [[ -n "$id" ]] || continue
      [[ "$draft" == true ]] || fail "$REPO already has a published release $TAG"
      delete_release "$id" || fail "could not delete the earlier draft of $TAG"
      note "deleted an earlier draft of $TAG, left by a failed attempt"
    done <<< "$earlier"
  fi

  create_draft || fail "could not create the draft release"
  published="draft"

  # In batches, so each API session is short enough to retry cheaply; `--clobber` makes a
  # retried batch idempotent. Soundness attaches some seven hundred jars.
  batch=50
  for (( start = 0; start < total; start += batch )); do
    upload_batch "${assets[@]:start:batch}" ||
      fail "uploading assets $((start + 1))-$(( start + batch > total ? total : start + batch )) failed after five attempts"
    note "uploaded $(( start + batch > total ? total : start + batch ))/$total assets"
    # Paced so the common case never reaches the secondary limit in the first place; the retry
    # above is the safety net, not the plan. Skipped after the final batch.
    (( start + batch < total )) && sleep 10
  done

  # The draft's id, for the REST calls which follow: `gh release view --json assets` does not
  # expose the digest, and `releases/tags/<tag>` serves only published releases.
  RELEASE_ID=$(tag_releases | sed -n 's/ true$//p' | head -1)
  [[ "$RELEASE_ID" =~ ^[0-9]+$ ]] || fail "could not find the draft release $TAG through the API"

  verify_digests "$RELEASE_ID"

  uploaded=$(retrying gh api "repos/$REPO/releases/$RELEASE_ID/assets?per_page=100" --paginate --jq '.[].name' | wc -l | tr -d ' ')
  [[ "$uploaded" == "$total" ]] ||
    fail "the draft release has $uploaded assets but $total were staged"

  NOTES=$(mktemp)
  "$PROPENSIVE_SHARED" release_notes.py "$VERSION" > "$NOTES" || fail "generating the notes failed"
  [[ -s "$NOTES" ]] || fail "the generated notes are empty"
  retrying gh release edit "$TAG" --repo "$REPO" --notes-file "$NOTES" >/dev/null ||
    fail "could not write the release notes"
  publish_descriptors
  retrying gh release edit "$TAG" --repo "$REPO" --draft=false >/dev/null ||
    fail "could not publish the draft"

else

  # Step 1: the descriptors, then the release with the library jars alone — the exact bytes the
  # local publish put on the launcher's compile classpath, so the digests GitHub records are the
  # hashes Burdock computed at compile time.
  publish_descriptors
  gh release create "$TAG" --repo "$REPO" --title "$TITLE $VERSION" \
    --notes "Publishing…" "${assets[@]}" >/dev/null || fail "could not create the release"
  published="yes"

  RELEASE_ID=$(retrying gh api "repos/$REPO/releases/tags/$TAG" --jq .id)
  verify_digests "$RELEASE_ID"

  # Step 2: the launcher, repackaged against the now-published libraries. The `burdock.externalize`
  # macro embedded META-INF/burdock.deps at compile time; the repackager rewrites the JAR in place
  # so that published dependencies become on-demand `Burdock-Require` URLs.
  # `clean` first, and not because `out/` might be warm from a previous run — it never is here.
  # The launcher depends on its libraries at a FIXED coordinate, and `sync_releases.py --staged`
  # has just replaced those jars in ~/.ivy2/local under that same version, in this very run;
  # Mill's cached resolution would not notice, and the assembly would silently bundle whatever
  # was resolved before.
  ./mill clean "$LAUNCHER" >/dev/null
  ./mill "$LAUNCHER.assembly" || fail "assembling $LAUNCHER failed"
  # The repackager lists every release of each hinted repository through the GitHub API, in
  # responses of tens of megabytes, and one which is cut short fails it ("the releases listing
  # for propensive/soundness was cut short", which rolled back Jiku 0.8.0 after a full
  # build). That is the network's doing and not the release's, so it is tried again, each time
  # from the assembly as it was built: the repackager rewrites the JAR it is given in place.
  repackaged=""
  for (( attempt = 1; attempt <= 4; attempt++ )); do
    cp "out/$(echo "$LAUNCHER" | tr '.' '/')/assembly.dest/out.jar" "$NAME.jar"
    if java -cp "$NAME.jar" soundness.repackage --github "$HINTS" |
        tee "/tmp/$NAME-repackage.log"; then
      repackaged=1
      break
    fi
    (( attempt == 4 )) && break
    note "repackaging attempt $attempt of 4 failed; retrying in $((30 * attempt))s"
    sleep $((30 * attempt))
  done
  [[ -n "$repackaged" ]] || fail "repackaging $NAME.jar failed after four attempts"

  # The whole point of the two-step ordering: refuse to ship an executable that quietly inlined a
  # library instead of referring to the release.
  for lib in $LIBRARIES; do
    grep -q "propensive/$NAME/releases/download/$TAG/$lib-$VERSION.jar" \
      "/tmp/$NAME-repackage.log" ||
      fail "$lib did not externalize against this release; not uploading the executables"
  done

  # An XEK executable is a bare runner stub, a configuration record and the platform-independent
  # repackaged JAR joined end to end — not compiled — so one machine cross-"builds" every platform.
  PLATFORMS="linux-x64 linux-arm64 macos-x64 macos-arm64 windows-x64"
  DIST=$(mktemp -d)
  for platform in $PLATFORMS; do
    ext=""; [[ "$platform" == windows-* ]] && ext=".exe"
    xek_native "$NAME.jar" "$platform" "$DIST/$NAME-$platform$ext" ||
      fail "building the $platform executable failed"
    # Before upload, so the digests the dispatcher and the installers embed are the signed files'.
    if [[ -n "$SIGNED" ]]; then
      xek_sign "$DIST/$NAME-$platform$ext" ||
        fail "signing or verifying the $platform executable failed; not uploading the executables"
    fi
  done
  if [[ -n "$SIGNED" ]]; then
    note "signed every executable as $APP_ID, build $BUILD_ID, and verified each"
  fi
  gh release upload "$TAG" --repo "$REPO" "$DIST"/"$NAME"-* >/dev/null ||
    fail "uploading the executables failed"

  # The `<name>` polyglot bootstrap: a small any-shell script embedding each executable's URL and
  # checksum, which downloads the right one, verifies it, replaces itself and re-invokes.
  MANIFEST=$(mktemp)
  for _ in $(seq 1 60); do
    retrying gh api "repos/$REPO/releases/$RELEASE_ID" --jq \
      ".assets[] | select((.name | startswith(\"$NAME-\")) and (.name | endswith(\".jar\") | not))
       | .name + \"\\t\" + .browser_download_url + \"\\t\" + (.digest // \"\" | sub(\"sha256:\"; \"\"))" \
      > "$MANIFEST"
    grep -qv $'\t$' "$MANIFEST" && ! grep -q $'\t$' "$MANIFEST" && break
    sleep 5
  done
  sed -i.bak "s/^$NAME-//; s/\\.exe\t/\t/" "$MANIFEST"
  xek_dispatch "$MANIFEST" "$DIST/$NAME" || fail "building the dispatcher failed"
  gh release upload "$TAG" --repo "$REPO" "$DIST/$NAME" >/dev/null ||
    fail "uploading the dispatcher failed"

  # The installers https://propensive.dev/<name> serves: `install.sh` for `curl | sh` and
  # `install.ps1` for `irm | iex`, each embedding this release's per-platform digests. They are
  # computed from the executables here, so first check that GitHub recorded those same digests
  # for what was uploaded: an installer must refuse a download that differs from what it embeds,
  # never one that GitHub serves correctly.
  executables=()
  for platform in $PLATFORMS; do
    ext=""; [[ "$platform" == windows-* ]] && ext=".exe"
    executables+=("$DIST/$NAME-$platform$ext")
    local_digest=$(shasum -a 256 "$DIST/$NAME-$platform$ext" | cut -d' ' -f1)
    got=$(awk -F'\t' -v p="$platform" '$1==p{print $3}' "$MANIFEST")
    [[ "$got" == "$local_digest" ]] ||
      fail "GitHub's digest '$got' for $NAME-$platform$ext does not match local $local_digest"
  done
  XEK_DOWNLOAD=1 dist/xek installer --url "https://github.com/$REPO/releases/download/$TAG" \
    --release "$VERSION" --out "$DIST" "${executables[@]}" >/dev/null ||
    fail "generating the installers failed"
  gh release upload "$TAG" --repo "$REPO" "$DIST/install.sh" "$DIST/install.ps1" >/dev/null ||
    fail "uploading the installers failed"

  # The upgrade manifest, which a tool fetches from `releases/latest/download/upgrade.tsv` — no
  # API call, and so no rate limit — to learn of a newer release. It is not signed and need not
  # be: the executable it names is verified by the launcher of the RUNNING binary, so a forged
  # manifest can make an upgrade fail, but never make a bad one succeed. `signed-by` is the
  # SHA-256 of the key the executables were signed with, so that a tool can tell after a rotation
  # that it must upgrade through the bridging release; it is empty for an unkeyed release, whose
  # manifest is published all the same, so that tools can check before their first keyed release.
  signed_by=""
  if [[ -n "$SIGNED" ]]; then
    signed_by=$(shasum -a 256 "$SIGNING_KEY" | cut -d' ' -f1)
  fi
  { printf 'version\t%s\nbuild\t%s\nsigned-by\t%s\n' "$VERSION" "$BUILD_ID" "$signed_by"
    cat "$MANIFEST"
  } > "$DIST/upgrade.tsv"
  gh release upload "$TAG" --repo "$REPO" "$DIST/upgrade.tsv" >/dev/null ||
    fail "uploading the upgrade manifest failed"

  NOTES=$(mktemp)
  "$PROPENSIVE_SHARED" release_notes.py "$VERSION" > "$NOTES" || fail "generating the notes failed"
  [[ -s "$NOTES" ]] || fail "the generated notes are empty"
  retrying gh release edit "$TAG" --repo "$REPO" --notes-file "$NOTES" >/dev/null ||
    fail "could not write the release notes"

fi

trap - EXIT
note "$TAG published to https://github.com/$REPO/releases/tag/$TAG ($count assets)"

# Whatever the repository does once its release is public — xek records the hashes it published in
# a pull request of its own. Like what follows, it cannot fail a release that already exists.
while read -r command; do
  [[ -z "$command" ]] && continue
  note "after: $command"
  ( unset SIGNING_SEED; eval "$command" ) ||
    note "\`$command\` failed; the release is published, so finish that by hand"
done < <(config after)

# Propose the release to the repositories that consume it, one draft pull request each. This runs
# after the rollback trap is disarmed and never fails the job: the release is already public, and
# a consumer that could not be reached is a pull request to open by hand, not a release to undo.
"$PROPENSIVE_SHARED" propagate.py "$VERSION" ||
  note "proposing $VERSION to its consumers failed; open those pull requests by hand"
