---
name: reviewing-prs
description: Reviews pull requests using the PowerReview MCP server. Reads PR metadata, diffs, and comment threads, then creates draft review comments. Use when asked to review a pull request, provide code review feedback, or analyze PR changes.
compatibility: Requires the PowerReview MCP server connected via stdio. Requires .NET 10 SDK and a review session opened beforehand.
---

# Reviewing Pull Requests with PowerReview

## Prerequisites

A review session must already be open for the PR. If `GetReviewBrief` reports a missing session, ask the user to open it first:

```
powerreview open --pr-url <url> --repo-path <path>
```

All tools require `prUrl` -- the full pull request URL (Azure DevOps or GitHub format).

## Tool invocation

This skill assumes the AI agent is connected to the **PowerReview MCP server** (`powerreview mcp` via stdio). Tools are called by their MCP tool name (e.g., `GetReviewSession`, `CreateComment`).

If using the CLI instead of MCP, each tool has an equivalent CLI command. See [references/TOOLS.md](references/TOOLS.md) for the full API reference.

## PR review workflow

Follow these steps in order. Copy this checklist and track progress:

```
Review Progress:
- [ ] Step 1: Load session and understand the PR
- [ ] Step 2: List changed files and discover project structure
- [ ] Step 3: Review each file's diff (with context from surrounding code)
- [ ] Step 4: Sync and check existing comment threads
- [ ] Step 5: Create draft comments for findings
- [ ] Step 6: Summarize the review
```

### Step 1: Load the session

Call `GetReviewBrief(prUrl)` first. Pin `iteration.source_commit` to the dispatched revision and stop on a mismatch. Use `GetReviewDelta`, paged `GetDiffHunks`, `GetCodeContext` and `FindRelatedComments` to load relevant context. Only request `GetReviewSession` for necessary details the brief and focused tools do not cover. The full session includes:

- PR title, description, author, branches
- Current vote status
- Draft and file counts
- Reviewer list and work items
- Derived `metadata` summaries for reviewers, files, threads, drafts, work items, review progress, iteration state, PR state, and timestamps
- Iteration metadata (current iteration ID and commit SHAs)
- Review state (which files have been reviewed, which changed since last review)

Read the PR description carefully. Understand the intent of the change before reviewing code.

Use metadata when relevant:

- Check `metadata.reviewers.required_pending`, `metadata.reviewers.rejected`, and `metadata.reviewers.waiting_for_author` to understand review pressure before deciding whether to recommend approval.
- Check `metadata.files` to understand PR size and change mix; large edit-heavy PRs need broader context sampling than small config/test-only changes.
- Check `metadata.threads.active` and `metadata.threads.pending` before adding new feedback, because unresolved discussions may already cover an issue.
- Check `metadata.work_items.by_type` and `metadata.work_items.by_state` to infer the business intent and whether linked work items look incomplete or mismatched.
- Check `metadata.state.has_merge_conflicts`, `metadata.state.is_draft`, and `metadata.state.merge_status` before summarizing readiness.
- Check `metadata.iteration.source_commit`, `metadata.iteration.target_commit`, and reviewed baseline fields when doing incremental reviews.
- Check `metadata.timestamps.threads_synced_at` and `metadata.timestamps.updated_at` if the session may be stale.

Also call `GetWorkingDirectory` to get the filesystem path where the repository code is checked out. This tells you the working directory path, git strategy, and repo path -- useful for reading files later.

### Step 2: List changed files and discover project structure

Call `ListChangedFiles` with the PR URL. Returns each file's:

- `path` -- relative file path
- `change_type` -- `add`, `edit`, `delete`, or `rename`
- `original_path` -- previous path for renames

Plan the review order. Prioritize:

1. Core logic files over config/test files
2. Files with `add` or `edit` changes over `delete`
3. Files that relate to active/pending comment threads
4. Smaller focused files before large ones

Use `ListRepositoryFiles` to understand the project structure around changed files. For example, if a file in `src/Services/` was changed, list that directory to see what other services exist and understand the architecture.

### Step 3: Review each file's diff

For each file, call `GetFileDiff` with `prUrl` and `filePath`.

Returns a unified diff showing all changes. If no local git repo is available, only file metadata is returned.

**Reading context beyond the diff:** Use `ReadFile` to read files that are not part of the PR diff but are relevant to the review. This is critical for thorough reviews:

- Read interfaces or base classes that changed code implements
- Read callers of modified functions to check for breaking changes
- Read test files to verify adequate test coverage
- Read configuration files that might be affected by the changes
- Read related files in the same module to understand conventions

Use `offset` and `limit` parameters to read specific sections of large files instead of loading entire files.

When reviewing a diff, look for:
- Bugs, logic errors, edge cases
- Security issues (injection, auth bypass, secrets)
- Performance problems (N+1 queries, unnecessary allocations)
- Readability and maintainability concerns
- Missing error handling or validation
- Naming and convention violations
- Missing or inadequate tests for the changes

### Step 4: Sync and check existing threads

If the current review supplies `powerReviewSnapshot.id`, use `GetSnapshotFiles`, `GetSnapshotHunks`, `GetSnapshotContext` and `GetSnapshotDiscussions` when available to read that pinned comparison. `reviewSnapshot` remains the verified local Git path. Each reviewer can also use focused tools independently. For hosted reviews, use `SyncThreads` with `freshness: "prefer-cached"` and `maxAge: 30` for an ordinary discussion check when supported. For a notification or a required fresh observation, request `force-refresh`. Treat missing timestamps or warnings as incomplete data. A cache hit gives no new classification batch; read persistent unread replies. Recheck `GetReviewBrief` against the dispatched source and target before drafting.

Use `GetCommentLocations` to inspect nearby comments. A shared line or hunk does not establish agreement or duplication. When retrying creation, use a stable reviewer- and revision-specific `clientOperationId` for that same operation only. A separate finding or an independent execution needs a separate ID.

The response includes both an `iteration_check` (new commits by the author) **and** a `deltas` summary (counts of new/edited reviewer comments classified by recipient: `reply_to_ai`, `reply_to_human`, `reply_in_others_thread`, `new_thread_others`). When doing an **incremental re-review** on a new iteration, read reviewer deltas before adding new comments — this avoids duplicating feedback that just arrived from another reviewer. If `deltas.reply_in_others_thread > 0` or `deltas.new_thread_others > 0`, call `GetNewReplies(prUrl, scope="to_others")` to inspect them; this is a pure cache read with no remote call. If `silent_priming` is `true`, the deltas were intentionally suppressed (first sync after upgrade) — fall back to scanning `ListCommentThreads`.

If the sync result indicates a new iteration (`iteration_check.has_new_iteration` is `true`), the PR author has pushed new commits since the last review. The changed files are listed in `iteration_check.changed_files` -- you may want to focus on those files.

Then call `ListCommentThreads` to see existing remote comments and local drafts. Use the optional `filePath` parameter to filter by file.

Avoid duplicating feedback that already exists in threads. Read existing threads to understand ongoing discussions.

### Step 5: Create draft comments

Prefer `CreateDraftBatch(prUrl, comments, commit)` for multiple new findings, at most 100 per batch. Supply the reviewed source commit and the exact agent name in each comment's `authorName`; preserve all required body markers. Keep one issue per draft. Count returned `ids`, not tool calls. Check saved drafts before retrying an uncertain operation. Replies still use `ReplyToThread`. Never submit or approve.

For an isolated finding, call `CreateComment` with:

| Parameter | Required | Description |
|-----------|----------|-------------|
| `prUrl` | Yes | The pull request URL |
| `filePath` | Yes | Relative file path to comment on |
| `body` | Yes | Comment body in markdown |
| `lineStart` | No | Line number (1-indexed). Omit for file-level comments |
| `lineEnd` | No | End line for range comments (1-indexed) |
| `colStart` | No | Starting column offset for highlighting a specific expression |
| `colEnd` | No | Ending column offset |
| `agentName` | No | Name identifying this agent (e.g. "SecurityReviewer") |

To reply to an existing thread instead, call `ReplyToThread` with `prUrl`, `threadId`, `body`, and optionally `agentName`.

#### Agent identification

When multiple AI agents review the same PR, use the `agentName` parameter to identify which agent created each comment. This helps users distinguish between different agents' feedback. The name is stored on the draft as `author_name`.

#### Writing effective comments

- Be specific: reference the exact code and explain the issue
- Be actionable: suggest a fix or alternative
- Use markdown: code blocks, bold, lists
- Categorize severity: prefix with `nit:`, `suggestion:`, `bug:`, or `critical:` when appropriate
- Be concise: one issue per comment

### Step 6: Summarize

After reviewing all files, check your draft counts with `GetDraftCounts` to confirm all comments were created. Then provide a summary to the user covering:

- Overall assessment of the PR
- Key findings (bugs, security, performance)
- Number of comments left
- Whether the PR is ready to approve or needs changes
- Relevant metadata signals, such as required reviewers pending, unresolved thread count, draft/WIP state, merge conflicts, and linked work item status

## Iteration tracking

PowerReview tracks PR iterations (each push by the PR author creates a new iteration). This allows incremental re-reviews after the author pushes changes.

### Checking for new iterations

Call `CheckIteration` to detect if the PR author pushed new commits since the last review. If a new iteration is found, the tool:

1. Identifies which files changed between iterations using `git diff --name-only`
2. Removes those files from the "reviewed" list (smart reset)
3. Updates the review baseline to the new iteration
4. Returns the list of changed files

Files that were not modified between iterations retain their "reviewed" status.

### Viewing iteration diffs

Call `GetIterationDiff` with `prUrl` and `filePath` to see only what changed since the last review, rather than the full PR diff. This is useful for incremental re-reviews -- you only need to check what the author changed, not re-review the entire file.

Requires that a review baseline exists (files must have been marked as reviewed in a previous iteration).

## Safety rules

These constraints are enforced by the server and cannot be bypassed:

1. **All comments start as drafts.** The user must approve each draft before it can be submitted to the remote provider.
2. **AI can only modify AI-authored drafts.** User-authored drafts cannot be edited or deleted by AI.
3. **Only `Draft` status comments can be edited/deleted.** Once a draft is approved to `Pending`, editing it resets it back to `Draft` (requires re-approval).
4. **Submitted comments are immutable.** No changes after submission.

The draft lifecycle is: `Draft` -> `Pending` -> `Submitted`.

## Managing drafts

If you need to revise a comment you already created:

- **Edit**: Call `EditDraftComment` with `prUrl`, `draftId`, and `newBody`
- **Delete**: Call `DeleteDraftComment` with `prUrl` and `draftId`

Both only work on AI-authored drafts in `Draft` status.

## File access tools

These tools allow you to read any file in the repository, not just the files changed in the PR:

- **`GetWorkingDirectory`** -- Get the filesystem path to the working directory
- **`ReadFile`** -- Read file contents (supports offset/limit for large files)
- **`ListRepositoryFiles`** -- List directory contents (supports recursive listing and glob patterns)

All file access tools enforce path security -- you cannot read files outside the working directory.

## Tool reference

See [references/TOOLS.md](references/TOOLS.md) for complete tool API documentation including all parameters, return types, and error handling.
