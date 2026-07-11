#!/usr/bin/env bash
# Thin wrappers over `glab`. Sourced by review-mr.sh.
#
# All functions assume:
#   GITLAB_TOKEN is exported
#   GITLAB_HOST  is exported (defaulted in the caller)
#   glab and jq are on PATH

# Fetch MR JSON. Stdout: raw JSON from `glab mr view --output json`.
# Exits non-zero if the MR can't be fetched.
gitlab::mr_view() {
  local project="$1" iid="$2"
  glab mr view "$iid" --repo "$project" --output json
}

# Fetch the unified diff for an MR. Stdout: diff text.
gitlab::mr_diff() {
  local project="$1" iid="$2"
  glab mr diff "$iid" --repo "$project"
}

# List open, non-draft MRs targeting $target_branch. Stdout: newline-separated IIDs.
gitlab::list_open_mrs() {
  local project="$1" target_branch="$2"
  glab mr list \
    --repo "$project" \
    --target-branch "$target_branch" \
    --not-draft \
    --output json \
    | jq -r '.[].iid'
}

# Post a comment on an MR. Reads body from stdin.
gitlab::mr_note() {
  local project="$1" iid="$2"
  local body
  body="$(cat)"
  # `glab mr note` reads --message from arg, so pass it explicitly.
  glab mr note "$iid" --repo "$project" --message "$body" >/dev/null
}

# The marker the summary note carries so a later run can recognise a revision
# it has already reviewed. An HTML comment, so GitLab renders nothing.
gitlab::review_marker() {
  local sha="$1"
  printf '<!-- gitlab-mr-reviewer:sha=%s -->' "$sha"
}

# Succeeds (0) when some note on the MR already carries the marker for $sha.
# Returns 1 when no such note exists, and 2 when the notes cannot be fetched —
# callers must distinguish the two, since "unknown" is not "not reviewed".
gitlab::mr_has_review_marker() {
  local project="$1" iid="$2" sha="$3"
  local encoded notes

  encoded="$(jq -rn --arg p "$project" '$p | @uri')"
  # Newest first: if this revision was reviewed, its notes are the recent ones.
  notes="$(glab api "projects/$encoded/merge_requests/$iid/notes?per_page=100&sort=desc")" \
    || return 2

  printf '%s' "$notes" \
    | jq -e --arg m "$(gitlab::review_marker "$sha")" \
        'any(.[]; .body // "" | contains($m))' >/dev/null
}

# Merge an MR. Squashes, removes source branch on success.
gitlab::mr_merge() {
  local project="$1" iid="$2"
  local output rc=0
  output="$(glab mr merge "$iid" \
    --repo "$project" \
    --yes \
    --squash \
    --remove-source-branch 2>&1)" || rc=$?
  printf '%s\n' "$output" >&2
  # glab exits 0 even on API errors; detect failure via output text too
  if [[ $rc -ne 0 ]] || printf '%s\n' "$output" | grep -qi 'error\|all attempts fail'; then
    return 1
  fi
}

# Extract a single field from the MR JSON blob on stdin.
# Usage:  echo "$mr_json" | gitlab::field state
gitlab::field() {
  local key="$1"
  jq -r --arg k "$key" '.[$k] // empty'
}

# Nested pipeline status. Returns "success", "failed", "running", "canceled",
# "skipped", "manual", or empty string if no head pipeline exists.
gitlab::pipeline_status() {
  jq -r '.head_pipeline.status // empty'
}
