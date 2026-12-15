#!/usr/bin/env bash
# Print the "what changed" part of a GitHub Release's notes, in Markdown.
#   release-notes.sh <tag> [<commit>]
# <tag> is the release being made: release-<commit hash>, or vX.Y.Z. Prints:
#   1. from CHANGELOG.md (Keep a Changelog): the "## [X.Y.Z]" section, or for a
#      release by commit hash "## [Unreleased]" (everything since the last version);
#   2. the conventional-commit subjects since the previous release tag (the
#      newest one that is an ancestor of <commit>, default HEAD), grouped by type.
# main is kept as one commit that is amended, so the previous release is often
# not an ancestor: then it is the newest release tag of all, and the notes link
# to the comparison instead of listing commits.
# Needs the full history and tags (actions/checkout with fetch-depth: 0).
# Env: GITHUB_REPOSITORY (owner/repo) turns commit ids into links.
set -euo pipefail

tag="${1:?release tag (release-<commit hash> or vX.Y.Z)}"
head="$(git rev-parse --verify "${2:-HEAD}^{commit}")"
repo="${GITHUB_REPOSITORY:-}"
tags() { git tag --list 'v*' 'release-*' --sort=-creatordate "$@" | grep -vxF "$tag" | head -n1 || true; }
prev="$(tags --merged "$head")"
rewritten=""
if [ -z "$prev" ]; then
	prev="$(tags)"
	[ -n "$prev" ] && rewritten=1
fi
case "$tag" in
	release-*) ver=Unreleased ;;
	*) ver="${tag#v}" ;;
esac
root="$(cd "$(dirname "$0")/.." && pwd)"

link() { # <sha>
	if [ -n "$repo" ]; then
		printf '[%s](https://github.com/%s/commit/%s)' "${1::7}" "$repo" "$1"
	else
		printf '%s' "${1::7}"
	fi
}

# 1. curated changelog section
if [ -f "$root/CHANGELOG.md" ]; then
	section="$(awk -v v="$ver" '
		/^## / { if (found) exit; if (index($0, "## [" v "]") == 1) { found = 1; next } }
		found { print }
	' "$root/CHANGELOG.md")"
	if [ -n "$(tr -d '[:space:]' <<<"$section")" ]; then
		printf '## Changelog\n%s\n\n' "$section"
	fi
fi

# 2. commits since the previous release
printf '## Commits\n\n'
if [ -z "$prev" ]; then
	echo "First release: all changes up to this commit."
	range="$head"
else
	if [ -n "$repo" ]; then
		echo "Changes since [\`$prev\`](https://github.com/$repo/compare/$prev...${head})."
	else
		echo "Changes since \`$prev\`."
	fi
	range="$prev..$head"
fi
if [ -n "$rewritten" ]; then
	printf '\nThe history was rewritten since `%s`, so its commits are not listed: see the comparison.\n' "$prev"
	range=""
fi

declare -A sections=()
order=(feat fix perf docs other)
declare -A titles=([feat]="Features" [fix]="Fixes" [perf]="Performance" [docs]="Documentation" [other]="Other changes")
re='^([a-z]+)(\([^)]*\))?(!)?: (.*)$'

while IFS=$'\x1f' read -r -d $'\x1e' sha subject body; do
	sha="${sha#$'\n'}"
	[ -n "$sha" ] || continue
	type=other text="$subject" bang=""
	if [[ "$subject" =~ $re ]]; then
		case "${BASH_REMATCH[1]}" in
			feat|fix|perf|docs) type="${BASH_REMATCH[1]}" ;;
		esac
		bang="${BASH_REMATCH[3]}"
		text="${BASH_REMATCH[1]}${BASH_REMATCH[2]}: ${BASH_REMATCH[4]}"
		if [ "$type" != other ]; then
			scope="${BASH_REMATCH[2]#(}"
			text="${scope:+**${scope%)}:** }${BASH_REMATCH[4]}"
		fi
	fi
	if [ -n "$bang" ] || grep -q '^BREAKING[ -]CHANGE:' <<<"$body"; then
		text="**BREAKING:** $text"
	fi
	sections[$type]+="- $text ($(link "$sha"))"$'\n'
done < <([ -z "$range" ] || git log --no-merges --format='%H%x1f%s%x1f%b%x1e' "$range")

any=""
for t in "${order[@]}"; do
	[ -n "${sections[$t]:-}" ] || continue
	any=1
	printf '\n### %s\n\n%s' "${titles[$t]}" "${sections[$t]}"
done
[ -n "$any" ] || [ -n "$rewritten" ] || printf '\nNo source changes (rebuild).\n'

if [ -n "$repo" ]; then
	printf '\nFull history: [CHANGELOG.md](https://github.com/%s/blob/%s/CHANGELOG.md)\n' "$repo" "$tag"
fi
