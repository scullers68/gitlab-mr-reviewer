# Project Improvements Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Fix two bugs that would cause production failures, add CI, and track the missing `.claude/` config files in git.

**Architecture:** All changes are in shell scripts and GitHub Actions YAML. No new dependencies are introduced. Tests use bats (Bash Automated Testing System) — stubs replace `glab` and `claude` so tests run without network or credentials.

**Tech Stack:** bash, bats (tests), glab CLI, jq, GitHub Actions

---

## Background: Issues Found

### Bug 1 — `--output-format json` wraps Claude output in an envelope
`lib/review.sh:27-35` — `review::invoke_claude` calls `claude -p --output-format json`.  
The Claude CLI with `--output-format json` wraps the model response in an envelope:
```json
{"type":"result","subtype":"success","is_error":false,"result":"<model text here>"}
```
The code then passes this envelope directly to `review::validate_verdict`, which expects the bare verdict JSON (`approved`, `blocking`, `suggestions`, `summary`). Validation fails every time in production, but the bats tests don't catch this because the stub emits plain JSON, bypassing the envelope entirely.

**Fix:** Change `--output-format json` → `--output-format text`. With `-p --output-format text`, the Claude CLI emits the model's raw text response, which is already the JSON verdict (the prompt instructs the model to output nothing else).

### Bug 2 — awk `gsub` doesn't escape replacement strings
`lib/review.sh:13-21` — `review::render_prompt` uses awk `gsub` to replace `{{MR_TITLE}}`, `{{MR_DESCRIPTION}}`, and `{{MR_DIFF}}` in the template. In awk's `gsub`, the replacement string is not literal: `&` expands to the matched text, and `\` acts as an escape character. Any `&` or `\` in the diff or description produces incorrect output (or silently garbled prompts).

**Fix:** Escape `\` → `\\` and `&` → `\&` in each variable before passing to awk. Do two `sed` passes: first escape backslashes, then escape ampersands.

### Missing: GitHub Actions CI
Tests exist in `tests/review-mr.bats` but nothing runs them automatically on push or PR. Add `.github/workflows/test.yml`.

### Missing: `.claude/` files not committed
`README.md` describes symlinking `.claude/agents/gitlab-mr-reviewer.md` and `.claude/skills/gitlab-review-mr/SKILL.md` but these files are not tracked by git. Add them to the repo and update the agent definition to reflect the `--output-format text` fix.

---

## Task 1: Fix `--output-format json` bug in `review::invoke_claude`

**Files:**
- Modify: `lib/review.sh:27-35`
- Modify: `.claude/agents/gitlab-mr-reviewer.md` (update stale reference)

**Context:** The only change is one flag. The bats tests will continue to pass because the stubs already emit plain JSON, which is exactly what `--output-format text` produces in production.

---

**Step 1: Write a failing test that detects the envelope bug**

Open `tests/review-mr.bats` and add this test at the bottom of the file (before the last `}`-free line — this file has no outer braces, just append):

```bash
@test "review::invoke_claude is called without --output-format json" {
  setup_jq
  local fx="$TMPDIR_T/fx"; mkdir -p "$fx"
  cat >"$fx/view.json" <<'JSON'
{"state":"opened","draft":false,"has_conflicts":false,"target_branch":"main","title":"x","description":"","head_pipeline":{"status":"success"}}
JSON
  echo "diff" >"$fx/diff.patch"
  echo "[]" >"$fx/list.json"
  make_glab_stub "$fx"

  # This stub records its own argv. If --output-format json is passed,
  # the stub will record it. We assert it is NOT present.
  cat >"$FAKE_BIN/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude $*" >>"$CALL_LOG"
cat >/dev/null
cat <<VERDICT
{"approved":true,"blocking":[],"suggestions":[],"summary":"ok"}
VERDICT
EOF
  chmod +x "$FAKE_BIN/claude"

  run "$PROJECT_ROOT/bin/review-mr.sh" acme/widgets 7
  [ "$status" -eq 0 ]
  # The call log must NOT contain --output-format json.
  ! grep -q -- '--output-format json' "$CALL_LOG"
}
```

**Step 2: Run the test to confirm it fails**

```bash
cd /Users/russellgrocott/Projects/gitlab-mr-reviewer
bats tests/review-mr.bats --filter "review::invoke_claude is called without"
```

Expected: FAIL — the log currently contains `--output-format json`.

**Step 3: Fix `review::invoke_claude` in `lib/review.sh`**

Current lines 27-35:
```bash
review::invoke_claude() {
  local prompt_path="$1"
  local claude_bin="${CLAUDE_BIN:-claude}"
  "$claude_bin" \
    -p \
    --agent gitlab-mr-reviewer \
    --output-format json \
    --max-turns 1 \
    < "$prompt_path"
}
```

Replace with:
```bash
review::invoke_claude() {
  local prompt_path="$1"
  local claude_bin="${CLAUDE_BIN:-claude}"
  "$claude_bin" \
    -p \
    --agent gitlab-mr-reviewer \
    --output-format text \
    --max-turns 1 \
    < "$prompt_path"
}
```

**Step 4: Update the stale reference in `.claude/agents/gitlab-mr-reviewer.md`**

Find the line:
```
You are invoked by an automated script via `claude -p --output-format json`,
```

Replace with:
```
You are invoked by an automated script via `claude -p --output-format text`,
```

**Step 5: Run all tests to confirm they pass**

```bash
bats tests/
```

Expected: all tests PASS.

**Step 6: Commit**

```bash
git add lib/review.sh .claude/agents/gitlab-mr-reviewer.md tests/review-mr.bats
git commit -m "fix: use --output-format text to get bare verdict JSON from Claude"
```

---

## Task 2: Fix awk `gsub` special-character escaping in `review::render_prompt`

**Files:**
- Modify: `lib/review.sh:8-21`
- Modify: `tests/review-mr.bats` (add edge-case test)

**Context:** The awk `gsub` replacement string treats `&` as "the matched text" and `\` as an escape. If any of title, description, or diff contain these characters, the rendered prompt is silently wrong. Fix by running two `sed` passes on each value before passing to awk.

---

**Step 1: Write a failing test for `&` in the diff**

Append to `tests/review-mr.bats`:

```bash
@test "renders prompt correctly when diff contains & and backslash" {
  setup_jq
  local fx="$TMPDIR_T/fx"; mkdir -p "$fx"
  cat >"$fx/view.json" <<'JSON'
{"state":"opened","draft":false,"has_conflicts":false,"target_branch":"main","title":"A & B","description":"use \\n","head_pipeline":{"status":"success"}}
JSON
  # Diff that contains & and backslash — both are awk gsub special chars.
  cat >"$fx/diff.patch" <<'PATCH'
-old && stuff
+new \\ value & replacement
PATCH
  echo "[]" >"$fx/list.json"
  make_glab_stub "$fx"

  # Record the prompt that was actually sent to claude.
  cat >"$FAKE_BIN/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude $*" >>"$CALL_LOG"
# Save stdin (the rendered prompt) for inspection.
cat >"$TMPDIR_T/rendered_prompt"
cat <<VERDICT
{"approved":true,"blocking":[],"suggestions":[],"summary":"ok"}
VERDICT
EOF
  chmod +x "$FAKE_BIN/claude"

  run "$PROJECT_ROOT/bin/review-mr.sh" --dry-run acme/widgets 7
  [ "$status" -eq 0 ]

  # The rendered prompt must contain the literal strings, not awk-mangled expansions.
  grep -q 'A & B'              "$TMPDIR_T/rendered_prompt"
  grep -q 'use \\n'            "$TMPDIR_T/rendered_prompt"
  grep -q '&& stuff'           "$TMPDIR_T/rendered_prompt"
  grep -q '\\ value & replacement' "$TMPDIR_T/rendered_prompt"
}
```

**Step 2: Run the test to confirm it fails**

```bash
bats tests/review-mr.bats --filter "renders prompt correctly when diff contains"
```

Expected: FAIL — the rendered prompt will contain mangled awk expansions instead of the literal strings.

**Step 3: Fix `review::render_prompt` in `lib/review.sh`**

Current `review::render_prompt` (lines 8-21):
```bash
review::render_prompt() {
  local template="$1" title="$2" description="$3" diff_path="$4"
  local diff
  diff="$(<"$diff_path")"
  # Use awk to substitute, so newlines in $diff/$description survive intact.
  awk -v title="$title" -v description="$description" -v diff="$diff" '
    {
      gsub(/\{\{MR_TITLE\}\}/, title)
      gsub(/\{\{MR_DESCRIPTION\}\}/, description)
      gsub(/\{\{MR_DIFF\}\}/, diff)
      print
    }
  ' "$template"
}
```

Replace with:
```bash
review::render_prompt() {
  local template="$1" title="$2" description="$3" diff_path="$4"
  local diff esc_title esc_description esc_diff
  diff="$(<"$diff_path")"
  # Escape \ then & — both are special in awk gsub replacement strings.
  esc_title=$(      printf '%s' "$title"       | sed 's/\\/\\\\/g; s/&/\\&/g')
  esc_description=$(printf '%s' "$description" | sed 's/\\/\\\\/g; s/&/\\&/g')
  esc_diff=$(       printf '%s' "$diff"        | sed 's/\\/\\\\/g; s/&/\\&/g')
  awk -v title="$esc_title" -v description="$esc_description" -v diff="$esc_diff" '
    {
      gsub(/\{\{MR_TITLE\}\}/, title)
      gsub(/\{\{MR_DESCRIPTION\}\}/, description)
      gsub(/\{\{MR_DIFF\}\}/, diff)
      print
    }
  ' "$template"
}
```

**Step 4: Run all tests**

```bash
bats tests/
```

Expected: all tests PASS including the new edge-case test.

**Step 5: Commit**

```bash
git add lib/review.sh tests/review-mr.bats
git commit -m "fix: escape & and \\ in awk gsub replacement strings in render_prompt"
```

---

## Task 3: Add GitHub Actions CI workflow

**Files:**
- Create: `.github/workflows/test.yml`

**Context:** The bats test suite exists and stubs out all external dependencies, so it can run in CI without credentials. Ubuntu 22.04 ships `bats` via apt.

---

**Step 1: Create the workflow file**

Create `.github/workflows/test.yml`:

```yaml
name: Tests

on:
  push:
    branches: [main]
  pull_request:
    branches: [main]

jobs:
  test:
    runs-on: ubuntu-22.04
    steps:
      - uses: actions/checkout@v4

      - name: Install dependencies
        run: |
          sudo apt-get update -q
          sudo apt-get install -y bats jq

      - name: Run bats tests
        run: bats tests/
```

**Step 2: Verify the YAML is valid**

```bash
python3 -c "import yaml, sys; yaml.safe_load(open('.github/workflows/test.yml'))" && echo "YAML OK"
```

Expected: `YAML OK`

**Step 3: Commit**

```bash
git add .github/workflows/test.yml
git commit -m "ci: add GitHub Actions workflow to run bats tests on push and PR"
```

---

## Task 4: Track `.claude/` files in git and update README install instructions

**Files:**
- Add to git: `.claude/agents/gitlab-mr-reviewer.md`
- Add to git: `.claude/skills/gitlab-review-mr/SKILL.md`
- Modify: `README.md` (fix clone URL placeholder)

**Context:** These files are the agent definition and the Claude Code slash-command skill. They were excluded from the initial commit but are essential to the project and are already referenced in `README.md`. Adding them lets anyone who clones the repo get the full setup.

Also, `README.md` line 1 references `<this-repo>` as the clone URL — update it to the real GitHub URL.

---

**Step 1: Stage the .claude/ files**

```bash
git add .claude/agents/gitlab-mr-reviewer.md .claude/skills/gitlab-review-mr/SKILL.md
```

**Step 2: Update the README clone URL**

In `README.md`, find:
```
git clone <this-repo> ~/projects/gitlab-mr-reviewer
```

Replace with:
```
git clone https://github.com/scullers68/gitlab-mr-reviewer ~/projects/gitlab-mr-reviewer
```

Also update the layout section at the bottom of `README.md` to include the `.claude/` tree (it's already there — just verify it matches the committed structure).

**Step 3: Stage and verify**

```bash
git add README.md
git status
```

Expected: two new files in `.claude/` and the modified `README.md` are staged.

**Step 4: Commit**

```bash
git add .claude/ README.md
git commit -m "chore: track agent, skill, and CI files; fix README clone URL"
```

---

## Final Verification

After all four tasks are complete:

```bash
# All tests pass
bats tests/

# Confirm the four commits landed cleanly
git log --oneline -5

# Push to GitHub
git push
```

Expected output from `git log`:
```
<sha> chore: track agent, skill, and CI files; fix README clone URL
<sha> ci: add GitHub Actions workflow to run bats tests on push and PR
<sha> fix: escape & and \\ in awk gsub replacement strings in render_prompt
<sha> fix: use --output-format text to get bare verdict JSON from Claude
<sha> Initial commit: GitLab MR reviewer CLI tool
```
