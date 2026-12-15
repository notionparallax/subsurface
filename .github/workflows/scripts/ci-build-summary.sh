#!/usr/bin/env bash
# AI-generated (Claude)
#
# Post one comment per push on a pull request, summarising its test builds:
# download links for the builds that succeeded, and links to the failed jobs
# for the ones that did not. When a newer push gets its summary, the older
# summaries are edited down to one line pointing at it, so stale downloads do
# not stay on the page. Editing a comment sends no notification, so each push
# produces one email.
#
# Run by .github/workflows/artifact-links.yml each time one of the build
# workflows in BUILDS finishes. Whichever commit that run built, it
# summarises the pull request's current head commit, and does nothing until
# all of that commit's builds have finished. So a late result from an older
# push cannot post stale downloads, and it cannot lose the newer commit's
# summary either (GitHub may drop a queued run of this workflow in favour of
# a later one).
#
# Environment:
#   GH_TOKEN     token that can read Actions runs and write PR comments
#   REPO         owner/name of the base repository
#   HEAD_SHA     commit the finished workflow run built (only logged)
#   HEAD_OWNER   owner of the repository the pull request comes from
#   HEAD_BRANCH  branch the pull request comes from
#   DRY_RUN      if 1, print the comment and what would be done, change nothing
#
# HEAD_OWNER and HEAD_BRANCH are set by the pull request's author. They are
# only ever passed to the GitHub API as query parameters, never evaluated.
#
# Local dry run against an existing pull request (needs gh and jq):
#   DRY_RUN=1 REPO=subsurface/subsurface HEAD_SHA=<sha> HEAD_OWNER=<owner> \
#     HEAD_BRANCH=<branch> .github/workflows/scripts/ci-build-summary.sh

set -euo pipefail
# Let a failed API call inside $(...) stop the script, so a half-built
# summary is never posted.
shopt -s inherit_errexit

# Workflows that produce test builds, as "path|label", in the order shown in
# the comment. Keep in step with the workflow names in artifact-links.yml.
BUILDS=(
	".github/workflows/linux-ubuntu-20.04-qt5-appimage.yml|Linux (AppImage)"
	".github/workflows/windows-msvc-qt6.yml|Windows"
	".github/workflows/windows.yml|Windows (legacy Qt 5)"
	".github/workflows/mac.yml|macOS"
	".github/workflows/android.yml|Android"
	".github/workflows/documentation-publish.yml|Documentation"
)

# First line of every summary comment starts with this; the commit follows.
MARKER="<!-- ci-build-summary"

# Only comments by this account are treated as summaries, so a comment that
# merely copies the marker cannot be edited or picked up.
BOT_LOGIN="github-actions[bot]"

# The commit being summarised: the pull request's head, set by main.
SHA=

# jq helper: remove characters that could break the table or forge a link
# when a name set by the pull request's workflow files is shown in markdown.
JQ_CLEAN='def clean: gsub("[\\[\\]|<>`*\\\\\r\n]"; "");'

# Print a message to stderr, so it shows in the workflow log but never ends
# up in captured output.
log() {
	printf '%s\n' "$*" >&2
}

# Print "<number><TAB><head sha>" for the open pull request from
# HEAD_OWNER:HEAD_BRANCH, or nothing if there is none. The pull request is
# looked up by branch because GitHub leaves it out of the workflow_run event
# when it comes from a fork.
find_pr() {
	gh api -X GET "repos/$REPO/pulls" \
		-f state=open -f head="$HEAD_OWNER:$HEAD_BRANCH" -f per_page=1 \
		--jq '.[0] | select(. != null) | "\(.number)\t\(.head.sha)"'
}

# Print a JSON array holding, for each workflow in BUILDS that ran for SHA,
# its most recent pull_request run from this pull request's branch (another
# branch can be at the same commit), with .path stripped of any "@ref". A workflow that was never
# triggered for this commit (for example the documentation workflow, which
# only runs when certain paths change) is simply absent.
fetch_runs() {
	local paths
	paths=$(printf '%s\n' "${BUILDS[@]}" | cut -d'|' -f1 | jq -R . | jq -s .)
	gh api -X GET "repos/$REPO/actions/runs" \
		-f head_sha="$SHA" -f event=pull_request -f per_page=100 |
		jq --argjson paths "$paths" --arg owner "$HEAD_OWNER" --arg branch "$HEAD_BRANCH" '
			[.workflow_runs[]
				| select(.head_branch == $branch and .head_repository.owner.login == $owner)
				| .path |= split("@")[0] | select(.path as $p | $paths | index($p))]
			| group_by(.path) | map(max_by(.created_at))'
}

# Succeed if every run in the JSON array on stdin has finished. A run waiting
# for a maintainer to approve it (first-time contributors) has not.
all_finished() {
	jq -e 'all(.[]; .status == "completed" and .conclusion != "action_required")' >/dev/null
}

# Print the third table cell for a successful run: a link to each artifact
# that has not expired, with its expiry date.
artifact_links() {
	local run_id=$1 run_url=$2
	gh api -X GET "repos/$REPO/actions/runs/$run_id/artifacts" -f per_page=100 |
		jq -r --arg repo "$REPO" --arg run "$run_id" --arg run_url "$run_url" "$JQ_CLEAN"'
			[.artifacts[] | select(.expired | not)
				| "[\(.name | clean)](https://github.com/\($repo)/actions/runs/\($run)/artifacts/\(.id)) (until \(.expires_at[:10]))"]
			| if length == 0 then "no downloads available ([run](\($run_url)))" else join("<br>") end'
}

# Print the third table cell for a run that did not succeed: links to the
# failed or timed-out jobs of attempt $3, if any, and to the run itself.
failed_jobs() {
	local run_id=$1 run_url=$2 attempt=$3
	gh api -X GET "repos/$REPO/actions/runs/$run_id/attempts/$attempt/jobs" -f per_page=100 |
		jq -r --arg run_url "$run_url" "$JQ_CLEAN"'
			[.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out")
				| "[\(.name | clean)](\(.html_url))"]
			| (if length == 0 then "" else "failed: " + join(", ") + "<br>" end)
				+ "[run](\($run_url))"'
}

# Print one table row for the workflow with the given path and label, using
# its run from the JSON array in $1 (if it ran at all).
table_row() {
	local runs=$1 path=$2 label=$3 run id url conclusion details result
	run=$(jq -c --arg p "$path" 'map(select(.path == $p))[0] // empty' <<<"$runs")
	if [[ -z $run ]]; then
		printf '| %s | not built | not triggered by the files this change touches |\n' "$label"
		return
	fi
	id=$(jq -r .id <<<"$run")
	url=$(jq -r .html_url <<<"$run")
	conclusion=$(jq -r .conclusion <<<"$run")
	# Fetch the details on their own line, so that a failed API call stops
	# the script instead of leaving the cell empty.
	case "$conclusion" in
		success)
			details=$(artifact_links "$id" "$url")
			printf '| %s | built | %s |\n' "$label" "$details" ;;
		failure|timed_out)
			details=$(failed_jobs "$id" "$url" "$(jq -r .run_attempt <<<"$run")")
			if [[ $conclusion == failure ]]; then result=failed; else result="timed out"; fi
			printf '| %s | **%s** | %s |\n' "$label" "$result" "$details" ;;
		*)
			printf '| %s | %s | [run](%s) |\n' "$label" "$conclusion" "$url" ;;
	esac
}

# Print the full summary comment for pull request $1, from the runs in $2.
build_body() {
	local pr=$1 runs=$2 entry
	printf '%s sha=%s -->\n' "$MARKER" "$SHA"
	# shellcheck disable=SC2016 # the backticks are markdown, not commands
	printf '### Test builds for [`%s`](https://github.com/%s/pull/%s/commits/%s)\n\n' \
		"${SHA:0:7}" "$REPO" "$pr" "$SHA"
	printf 'These are unmerged test builds of this pull request, for trying out the change. Use them at your own risk. Downloading needs a GitHub login.\n\n'
	printf '| Platform | Result | Downloads or details |\n|---|---|---|\n'
	for entry in "${BUILDS[@]}"; do
		table_row "$runs" "${entry%%|*}" "${entry#*|}"
	done
}

# Print "<comment id><TAB><sha><TAB><sha it points to, if superseded>" for
# each summary comment on pull request $1.
list_summaries() {
	gh api --paginate "repos/$REPO/issues/$1/comments?per_page=100" |
		jq -r --arg bot "$BOT_LOGIN" --arg marker "$MARKER" '
			.[] | select(.user.login == $bot and (.body | startswith($marker)))
			| (.body | split("\n")[0]) as $first
			| [.id, ($first | capture("sha=(?<s>[0-9a-f]+)").s),
				(($first | capture("superseded-by=(?<s>[0-9a-f]+)").s) // "")]
			| @tsv'
}

# Create or replace a comment. With a comment id, replace that comment's
# body; otherwise post a new comment on pull request $2. Print the comment's
# URL. In a dry run, only say what would happen.
write_comment() {
	local id=$1 pr=$2 body=$3
	if [[ ${DRY_RUN:-0} == 1 ]]; then
		if [[ -n $id ]]; then log "dry run: would edit comment $id"; else log "dry run: would post a new comment on #$pr"; fi
		printf 'https://github.com/%s/pull/%s#dry-run\n' "$REPO" "$pr"
		return
	fi
	if [[ -n $id ]]; then
		gh api -X PATCH "repos/$REPO/issues/comments/$id" -f body="$body" --jq .html_url
	else
		gh api -X POST "repos/$REPO/issues/$pr/comments" -f body="$body" --jq .html_url
	fi
}

# Find the pull request, check its head commit's builds have all finished,
# then post or update that commit's summary and supersede the older ones.
main() {
	: "${REPO:?}" "${HEAD_SHA:?}" "${HEAD_OWNER:?}" "${HEAD_BRANCH:?}"
	local pr_line pr_now runs body summaries existing new_url id old_sha points_to

	pr_line=$(find_pr)
	if [[ -z $pr_line ]]; then
		log "No open pull request from $HEAD_OWNER:$HEAD_BRANCH; nothing to do."
		return
	fi
	IFS=$'\t' read -r pr SHA <<<"$pr_line"
	if [[ $SHA != "$HEAD_SHA" ]]; then
		log "Triggered by a run for ${HEAD_SHA:0:7}, but #$pr is at ${SHA:0:7}; summarising that."
	fi

	runs=$(fetch_runs)
	if [[ $(jq length <<<"$runs") == 0 ]]; then
		log "No test builds ran for ${SHA:0:7}; nothing to summarise."
		return
	fi
	if ! all_finished <<<"$runs"; then
		log "Builds for ${SHA:0:7} are still running; the last one to finish will post."
		return
	fi

	body=$(build_body "$pr" "$runs")
	if [[ ${DRY_RUN:-0} == 1 ]]; then
		printf '%s\n' "$body"
	fi

	# Collecting the details takes a few seconds; if the author pushed in that
	# time, leave the summary to the new commit's builds.
	pr_now=$(find_pr)
	if [[ $pr_now != "$pr_line" ]]; then
		log "#$pr moved on while summarising ${SHA:0:7}; not posting."
		return
	fi

	# A rerun of a failed job, or a late result from an older push, finishes
	# here a second time: edit this commit's summary rather than posting
	# again, and skip the edit if nothing changed.
	summaries=$(list_summaries "$pr")
	existing=$(awk -F'\t' -v sha="$SHA" '$2 == sha { print $1; exit }' <<<"$summaries")
	if [[ -n $existing && ${DRY_RUN:-0} != 1 ]] &&
		[[ $(gh api "repos/$REPO/issues/comments/$existing" --jq .body) == "$body" ]]; then
		new_url=$(gh api "repos/$REPO/issues/comments/$existing" --jq .html_url)
		log "Summary for ${SHA:0:7} is already up to date: $new_url"
	elif [[ -n $existing ]]; then
		new_url=$(write_comment "$existing" "$pr" "$body")
		log "Summary for ${SHA:0:7} updated: $new_url"
	else
		new_url=$(write_comment "" "$pr" "$body")
		log "Summary for ${SHA:0:7} posted: $new_url"
	fi

	# Make every other summary a pointer at this one, unless it already is.
	# Usually that means only the previous push's summary changes; after a
	# force-push back to an older commit it can be a newer one.
	while IFS=$'\t' read -r id old_sha points_to; do
		[[ -z $id || $old_sha == "$SHA" || $points_to == "$SHA" ]] && continue
		# shellcheck disable=SC2016 # the backticks are markdown, not commands
		write_comment "$id" "$pr" "$(printf '%s sha=%s superseded-by=%s -->\nThe test builds for `%s` have been replaced by the [builds for `%s`](%s).' \
			"$MARKER" "$old_sha" "$SHA" "${old_sha:0:7}" "${SHA:0:7}" "$new_url")" </dev/null >/dev/null
		log "Summary for ${old_sha:0:7} now points at ${SHA:0:7}."
	done <<<"$summaries"
}

main "$@"
