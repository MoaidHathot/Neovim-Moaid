---
name: responding-to-comments
description: Triage and respond to incoming Azure DevOps PR comments with PowerReview. Use for new replies, targeted review events, draft responses, status or reaction proposals, isolated fix branches and code-fix revisions. Preserves human approval and per-thread cursors.
compatibility: PowerReview 0.28+ MCP over stdio (.NET 10). Requires an opened hosted review in the selected workspace. Code fixes require an eligible local checkout and Git.
---

# Respond to review feedback with PowerReview

Work on the caller's exact PR, workspace and events. If the request is triage only, report proposed actions without creating drafts, committing fixes, acknowledging replies or advancing a consumer cursor. For reviewing someone else's code, use [reviewing-prs](../reviewing-prs/SKILL.md).

See [the MCP tool reference](../reviewing-prs/references/TOOLS.md) for the complete wire signatures and examples. The host may prefix tool names. Use `tools/list` as the contract; `ReplyToThread` is `reply_to_thread`, for example.

## 1. Bind to the current review

1. Use the URL from the user or current validated session (`powerReviewOpenPrUrl` or `prUrl`). Do not look up a missing URL in old logs, cards or other runs. Check `GetReviewBrief(prUrl)` for the matching URL, workspace, source and target commits, iteration, capabilities and warnings. Stop on a mismatch. Report a missing session so the owner can run `powerreview open --pr-url <url> --workspace <name>` with the intended checkout.
2. The MCP server selects a workspace at launch. Human and agent drafts, progress and unread watermarks can be shared there. A display name is not a separate workspace. Retain the caller's exact `agentName`, body markers and logical response identity. `local://` reviews do not have Azure discussions or hosted proposal publication.
3. Use `GetPullRequestDescription` for description, reviewer IDs, votes and work items when needed. Reserve `GetReviewSession` for otherwise unavailable details, such as `local_identity`. Without reliable identity do not infer authorship from display names alone. Ask the user to run `powerreview identity refresh --pr-url <url>` if attribution is unclear.

## 2. Refresh once and identify the exact target

| Situation | Read policy |
|---|---|
| Explicit notification, targeted incoming event, final live check | `SyncThreads(prUrl, freshness="force-refresh")`, then inspect this thread and later replies. A new comment does not require a new commit. |
| Routine polling with a permitted age | `SyncThreads(prUrl, freshness="prefer-cached", maxAge=30)`. Check `cached`, `observed_at` and `warning`. |
| Offline inspection | `SyncThreads(prUrl, freshness="cached")` or direct cached reads. Label the observation time; do not claim current remote status. |
| Prior comparison or pinned code | Use `powerReviewSnapshot.id` or `PrepareReviewSnapshot` with expected commits. Read `GetSnapshotDiscussions`, `GetSnapshotHunks`, `GetSnapshotContext` and `GetSnapshotChanges` as historical facts. Check the live thread before responding. |

After synchronization, compare `GetReviewBrief` to the dispatched source **and** target. A changed comparison needs fresh analysis. If `warning` reports a failed iteration check, resolve it before proposing code. An unavailable live check is a retryable gap in coverage, never proof that the PR has no feedback.

- Read `GetNewReplies` even if `deltas` is empty. The unread queue persists across syncs. Use `to_ai` for AI-participated discussions, `to_me` for human and AI participation, `to_others` for other discussions, or `all` for a full author-side scan. `self_echo` is diagnostic. A fresh installation or `silent_priming` may require inspecting `ListUnresolvedThreads` directly.
- For targeted work, restrict processing to the supplied `commentEvents` or thread IDs. If the caller asks for all feedback, page through unresolved discussions and check for new top-level reviewer threads as well as replies. A general PR thread can have no file or line.
- Read the full comment and surrounding conversation before acting. Use `ListCommentThreads` unfiltered for PR-level comments and non-comment actions; use `GetCommentLocations` plus `GetDiscussionContext` for focused code. Match the **thread ID and comment ID**, then compare the latest edit timestamp, later author responses, existing local drafts and proposals. Ignore deleted/system comments and self-echoes. Do not assume the last comment is the target.
- `draft_operations` is an array of `{id, operation}` in `ListCommentThreads`. Match `operation.thread_id`, `operation.comment_id` where applicable, `operation_type`, `status`, `author_name` and existing response IDs. `ListProposals` returns `{id, proposal}` rows; a proposal can link `reply_draft_id`. A human draft is not permission to replace it.
- When the caller provides cursors, compare by PR, thread, latest comment ID and edit/creation time. An old processed thread ID must not hide a newer reply. Do not overwrite a more recent cursor. Consumer tracking, PowerReview unread watermarks and a visible reaction are three distinct operations.

## 3. Choose and record an action per event

| Evidence | Action |
|---|---|
| Question or clarification | Draft a direct, evidence-backed answer with `ReplyToThread`. Ask a focused question if the intent is unclear. |
| Change warranted and authorized | Follow the isolated proposal workflow below. Link the draft reply and proposal to the original thread. |
| Intentional behavior or outside scope | Explain the reason in a draft reply. If asked, propose `wontfix` or `bydesign` separately with `DraftThreadStatusChange`. |
| Fix is verifiably present | Cite the revision and relevant code. If requested, draft `fixed`. A proposal that is only staged is not an applied fix. |
| Lightweight visible acknowledgement | `DraftCommentReaction` with the exact `threadId`, `commentId` and `reaction="like"`. This requires approval and later submission. |
| Already handled, ambiguous, missing or superseded | Record the evidence or blocker. Do not create a redundant reply or mark unverified work complete. |

Allowed status values: `active`, `fixed`, `wontfix`, `closed`, `bydesign`, `pending`. Status and reaction tools create separate local draft operations. Never issue a direct remote status update. A location group indicates proximity only. Consider every comment individually, even when several share a line or hunk.

Example `reply_to_thread` arguments:

```json
{
  "prUrl": "<current URL>",
  "threadId": 123,
  "body": "The proposed change returns the save failure instead of reporting success. I added a regression case for that path.",
  "agentName": "<assigned identity>",
  "clientOperationId": "<scope>:<reviewer>:<comparison>:123:789:<event-version>:reply"
}
```

Use different operation IDs for the reply, reaction and status. Keep each key at most 256 characters and reuse it only for identical input and the same logical action. For an edited event use its new event version. On timeout, inspect `GetReviewTimeline`, the current operations and `ListProposals` before retrying. Retrying a confirmed key can return the existing ID. Count it once. `CreateDraftBatch` is for new top-level findings, never thread replies. `CreateProposal`, Git operations and remote submission do not accept these retry keys.

## 4. Prepare a proposed code fix

1. Check `capabilities.proposals`, `repository_access` within `capabilities`, the pinned comparison and the current thread. If the checkout is unavailable, the source is a fork without proposal support, or the request is unclear, return a reason or draft a clarification. Do not edit the user's working directory.
2. Check `ListProposals` and `GetProposalContext(proposalId=…)` for existing revisions, requested updates, linked replies, validation and conflicts. Do not create another proposal just because delivery failed. Coordinate use of the single fix worktree in this workspace; finish one branch before switching to another.
3. Call `PrepareFixWorktree` and `CreateFixBranch(prUrl, threadId)`. Use the exact returned **`branch`** and **`worktree_path`**. Never construct a branch name. Verify checkout path, current branch, clean state and base commit before changing anything. Stop on unexpected changes or a conflicting branch. Never reset or discard another client's work.
4. Read the pinned PR source with `ReadFile` or `GetSnapshotContext`. Inspect actual branch contents in the returned fix worktree for edits; pinned reads do not show uncommitted changes. Check relevant callers and tests. Make only the requested changes. Review the diff, stage explicit files with `git add -- <paths>`, check the staged diff and commit in that worktree. Record the commit and verified file list. Do not push.
5. Recheck the comparison and thread. Draft a reply describing the **proposed** change, what was verified and any tests not run. Capture `ReplyToThread`'s returned `id` as `replyDraftId`. If coordinating with a parent agent, agree on a single writer for that reply.
6. Call `CreateProposal` with `prUrl`, `threadId`, `branchName` from `branch`, `description`, optional `filesChanged` as a **comma-separated string**, the linked `replyDraftId` and `agentName`. Capture the returned `id` as `proposalId`. If registration fails, preserve the commit and reply ID, report the partial result and do not issue a second reply.
7. Inspect `GetProposalContext` or `GetProposalDiff` and verify the stored base/tip, branch and linked UUIDs. A proposal approval may also stage its linked reply, which cannot be submitted until the proposal is applied. Approval, applying to the integration branch, pushing and submitting feedback are separate human actions. Never claim a proposed fix has reached the PR.

## 5. Acknowledgement and handoff

Only advance a PowerReview unread watermark if the caller explicitly delegates it. With shared workspaces and external cursors, leave acknowledgement to the designated consumer. `AcknowledgeReplies(prUrl, acks="123:789,456:1011", ackedBy="ai")` suppresses **all** comments through each supplied ID in that thread. Never advance past an unhandled comment. This does not react, resolve, publish, acknowledge discovery notifications or update an external tracker.

For each event return the original PR, thread and comment identifiers, observed event version, disposition, `replyDraftId`, `draftOperationId` and `proposalId` where applicable, summary and errors. Preserve the caller's exact output schema. Use `null` for absent IDs. Only report a processed cursor for verified handling. Keep failures eligible for retry; do not mark an entire thread handled based on one successful action.

Confirm recorded objects by ID. Use `GetDraftCounts` only for workspace totals. Preserve prior pending items when rebuilding a delivery card. Do not edit or delete other people's or agents' drafts. An AI edit of an approved AI draft can revoke approval; return it to human review. Never approve, apply, reject, vote, submit, merge or publish on the user's behalf.
