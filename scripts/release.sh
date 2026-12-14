#!/bin/bash
# Release appcues_agent from a maintainer's machine: check access and the tree, run the tests,
# bump the version, publish to hex.pm (the docs with it), then push and make the GitHub release.
#
# Usage: scripts/release.sh <version> [--dry-run]
#   --dry-run runs every check and the tests, shows the version change, and stops before the
#   first write (no commit, push, release or publish).

set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -n 's/^      version: "\(.*\)",$/\1/p' mix.exs)
echo "appcues_agent current version: $version"

if [ $# -eq 0 ]; then
	echo "Usage: scripts/release.sh <version> [--dry-run]"
	echo "   ex: scripts/release.sh 0.2.0"
	exit 0
fi

newVersion="$1"
dryRun="${2:-}"

# As mix.exs takes it, so "v0.2.0" or "0.2" stops here rather than after the push.
if ! elixir -e 'System.halt(if match?({:ok, _}, Version.parse(hd(System.argv()))), do: 0, else: 1)' "$newVersion"; then
	echo "Not a version Elixir accepts: $newVersion (for example 0.2.0, without a v)."
	exit 1
fi

# hex.pm: a logged-in user (mix hex.user auth) or HEX_API_KEY with api:write.
if [ -z "${HEX_API_KEY:-}" ] && ! mix hex.user whoami > /dev/null 2>&1; then
	echo "No hex.pm login. Run: mix hex.user auth (or set HEX_API_KEY)."
	exit 1
fi

if ! command -v gh > /dev/null 2>&1; then
	echo "The GitHub CLI is required: brew install gh"
	exit 1
fi

if ! gh auth status > /dev/null 2>&1; then
	echo "The GitHub CLI isn't logged in. Run: gh auth login"
	exit 1
fi

branch=$(git rev-parse --abbrev-ref HEAD)
if [ "$branch" != "main" ]; then
	echo "Release from main. You are on: $branch"
	exit 1
fi

if [ -n "$(git status --porcelain)" ]; then
	echo "There are uncommitted changes. Commit them in a pull request first."
	exit 1
fi

git fetch --quiet origin main
if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then
	echo "Your main isn't origin/main. Pull (or push) first."
	exit 1
fi
start=$(git rev-parse HEAD)

if [ "$(scripts/semver.sh "$newVersion" "$version")" != "1" ]; then
	echo "The new version must be greater than $version."
	exit 1
fi

if ! grep -q '^## Unreleased$' CHANGELOG.md; then
	echo "CHANGELOG.md has no '## Unreleased' section to release."
	exit 1
fi

echo "Running the tests..."
mix test

if [ "$dryRun" = "--dry-run" ]; then
	echo "Dry run: would set mix.exs to $newVersion, rename '## Unreleased' to '## $newVersion',"
	echo "commit, run mix hex.publish, push and run gh release create $newVersion. Stopping."
	exit 0
fi

read -r -p "Release $newVersion? [y/N] " response
case "$response" in
	[yY][eE][sS] | [yY]) ;;
	*) exit 1 ;;
esac

# The User-Agent reads the version from mix.exs, so the package file and the changelog are all.
sed -i.bak "s/^      version: \"$version\",$/      version: \"$newVersion\",/" mix.exs
sed -i.bak "s/^## Unreleased$/## $newVersion/" CHANGELOG.md
rm mix.exs.bak CHANGELOG.md.bak

git commit -am "Release $newVersion"
release=$(git rev-parse HEAD)

# main may have moved during the tests and the prompt. A push rejected after the publish is the
# costly failure, so check again just before it.
git fetch --quiet origin main
if [ "$(git rev-parse origin/main)" != "$start" ]; then
	echo "origin/main moved since the release started. Nothing was published; git reset --hard origin/main drops the release commit, then run the release again."
	exit 1
fi

# Publish before the push and the release, so a refused publish leaves only a local commit. The
# confirmation above stands for hex.publish's own; it still asks for the OTP code.
if ! mix hex.publish --yes; then
	echo "mix hex.publish failed and nothing was pushed. Check https://hex.pm/packages/appcues_agent/$newVersion before anything else."
	echo "If it isn't there: git reset --hard origin/main drops the release commit. If it is: keep commit $release, push it to main"
	echo "and make the GitHub release $newVersion on it, with the commits since the last tag as its notes."
	exit 1
fi

# hex.publish exits 0 when the package went out but its docs didn't, so ask hex.pm. The release
# goes on either way: the package is already public.
if ! curl -sf "https://hex.pm/api/packages/appcues_agent/releases/$newVersion" | grep -q '"has_docs":true'; then
	echo "hex.pm doesn't list docs for $newVersion yet. If https://appcues-agent.hexdocs.pm/$newVersion/ stays missing, run: mix hex.publish docs"
fi

# If main moved, the published commit is tagged as it is and rebased onto main.
if ! git push origin main; then
	echo "$newVersion is on hex.pm, but the push to main failed. Don't publish again. Tag the published commit: git push origin $release:refs/tags/$newVersion."
	echo "Then git pull --rebase origin main && git push origin main, and gh release create $newVersion --verify-tag --title $newVersion, with the commits since the last tag as its notes."
	exit 1
fi

# The changelog since the last tag (or every commit, for the first release).
notes=$(mktemp)
if lastTag=$(git describe --tags --abbrev=0 @^ 2> /dev/null); then
	git log --pretty=format:"- %s (%h)" "$lastTag"..@ > "$notes"
else
	git log --pretty=format:"- %s (%h)" > "$notes"
fi

# Makes the tag, on the release commit even if main has moved since the push, and the release.
if ! gh release create "$newVersion" --target "$release" -F "$notes" -t "$newVersion"; then
	echo "$newVersion is on hex.pm and main is pushed, but the GitHub release failed. Finish it: gh release create $newVersion --target $release -F $notes -t $newVersion"
	exit 1
fi
rm "$notes"
