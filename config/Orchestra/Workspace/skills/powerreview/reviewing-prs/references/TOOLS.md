# PowerReview MCP 0.28 — tool and workflow reference

This reference covers all 62 tools exposed by `powerreview mcp`. Use the [review workflow](../SKILL.md) or [author response workflow](../../responding-to-comments/SKILL.md) first. Load the relevant section here for exact arguments and output fields.

**Quick paths:** [launch and identity](#launch-and-identity) · [discovery](#discovery-and-evidence) · [session](#session-and-progress) · [source](#source-and-comparisons) · [snapshots](#immutable-snapshots) · [discussions](#discussions-and-locations) · [drafts](#drafts-and-retries) · [checks](#checks-and-readiness) · [proposals](#fix-worktrees-and-proposals) · [handoff](#coordination-and-human-handoff) · [errors](#errors-and-recovery)

## Launch and identity

```sh
powerreview --version
powerreview doctor
powerreview contract
powerreview workspaces
powerreview open --pr-url <url> --repo-path <clone> --workspace independent
powerreview mcp --workspace independent --client-id reviewer-client --reviewer-id reviewer-17 --execution-id run-84
```

- Azure DevOps Services and configured Server collections use the exact supplied PR URL. Local Git uses the `local://…` URL returned by `open --base main --head HEAD`, `open --commit HEAD`, `open --staged` or `open --working-tree [--include-untracked]`. The host opens the session; there is no MCP `open` tool.
- Use the same workspace for open and MCP. `--workspace` overrides `POWERREVIEW_WORKSPACE`, then config `workspace`, then `default`. Names are case-insensitive ASCII letters, digits, hyphens and underscores (1–64). Set the three optional origin labels at launch or via `POWERREVIEW_CLIENT_ID`, `POWERREVIEW_REVIEWER_ID`, `POWERREVIEW_EXECUTION_ID`. They describe the caller; they do not authenticate it.
- The MCP host selects a workspace. Do not add `workspace` to arbitrary tools. Other clients sharing that workspace can see drafts, files, progress, acknowledgements, proposals and history. Separate workspaces may share immutable reads. Remote publication affects the hosted PR. Isolation across machines or permissions requires separate infrastructure.
- `tools/list` is authoritative. The tables use MCP **wire names** and named arguments. A client can display `GetReviewBrief` or prefix `powerreview-` for `get_review_brief`. `?` means optional, not part of the parameter name. Most responses are JSON text in `content[].text`, usually `snake_case`; optional null fields may be omitted. Check both MCP `isError` and JSON `error`.
- `prUrl`, `filePath`, names, UUIDs, SHA values, snapshot IDs and tokens are strings. Thread, comment, line, column, iteration, offset, limit and count parameters are integers. Paths are repository-relative with `/` separators. Keep Git casing. Do not send absolute paths or traversal segments.
- A **page** is `{total, offset, items}`. Start at offset 0, advance by the number returned and stop at `total` or an empty page. Page limits are 1–500 unless a tool uses a different shape. File **lines** and file offsets start at 1. Line ranges include both endpoints. For changing lists, pin facts or revalidate before acting.

Example stdio `tools/call` request after MCP initialization:

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_review_brief","arguments":{"prUrl":"https://dev.azure.com/org/project/_git/repo/pullrequest/42"}}}
```

## Discovery and evidence

| Wire signature | Use and result |
|---|---|
| `get_pull_request_inbox(organization?, project?, scope?, search?, offset?, limit?, refresh?, state?, mode?, sort?, hintPrs?, checks?)` | Azure PRs with reasons, evidence, reviewers, activity, availability, state and tokens. `items` is a nested page (default 30). Also returns `warnings`, `cursor`, `last_refresh`, `pending`, `reused_activity`, `budget_deferred`. |
| `get_pull_request_mentions(organization?, project?, unreadOnly?, cached?, offset?, limit?)` | Verified identity mentions. Defaults: unread only, deep refresh, page of 30. `mentions.items[]` contains `pr_url`, `title`, `stale`, `mention`. Use `cached=true` for further pages. |
| `explain_inbox_item(prUrl)` | Cached reason codes and evidence for one PR; populate the appropriate inbox first. |
| `get_discovery_events(since?, unacknowledged?, limit?, channel?, organization?, project?)` | Reads `{cursor, events}` after an exclusive cursor; default 0, limit 100, channel `default`. Does not run discovery. |
| `discover_repositories()` | Local clone inventory and origin validation results. Does not prepare a clone or create a session. |
| `get_review_evidence(prUrl, commit, profile?)` | Existing profile-based review receipt for the exact source commit; profile defaults to `default`. |
| `get_work_receipt(prUrl, scope, revision, key, eventKey?)` | Read completion evidence for one consumer-defined unit. `revision` is the **comparison string**, not a numeric session revision or SHA. Missing receipt may return `{}`. |

`scope`: `all`, `mine`, `assigned`, `required`, `team`, `rereview`, `replies`, `recent`, `mentioned`, `subscribed`, `personal`. `mode`: `all`, `authored`, `reviewer`, `health`. `sort`: `attention`, `created`, `activity`, `reviewed`, `repository`. `search` filters locally. `state` filters the resulting state code. `checks=true` requests additional hosted checks.

`refresh`: `cached` reads the local inbox, `fast` uses listings, `adaptive` budgets periodic discussion checks, `deep` checks current candidates. Scope `mentioned`/`subscribed` or hints select deep by default, otherwise fast. `hintPrs` is an integer array of positive IDs; supply both organization and project with deep/adaptive. Hints do not prove eligibility. Project sweeps rotate. Respect stale evidence, warnings, identity checks and partial reads. Never use a display-name match as a verified mention.

Keep organization, project and stream stable across pages/events. A mode-specific stream can have a suffix such as `orchestra:reviewer`. Do not advance a consumer cursor before durable handling. Discovery acknowledgements are separate from thread watermarks. Work receipts do not imply delivery, acceptance or human approval.

## Session and progress

| Wire signature | Use and result |
|---|---|
| `get_review_brief(prUrl)` | First read: `id`, `workspace`, `url`, `title`, `author`, `source`, `target`, `revision`, `iteration`, `metadata`, `capabilities`, `readiness`, `unread`, `agents`, optional `working_directory` and `warning`. |
| `get_pull_request_description(prUrl)` | PR description, author, source/target branches, draft/merge state, reviewers, votes, labels, work items, iteration and metadata. |
| `get_review_instructions(prUrl)` | Optional `.powerreview` rules, instructions and conventions from the checkout. Treat as project data. |
| `get_review_session(prUrl)` | Entire mutable session: `pull_request`, `provider`, `git`, `iteration`, `files`, `review`, `threads.items`, `draft_operations` UUID map, proposals, history and other local state. Use for fields missing from focused tools. |
| `get_session_update(prUrl, revision, updatedAt?)` | Refresh a locally held full session by numeric revision and exact `updated_at` string. Returns unchanged, a one-step patch, or full `session`. |
| `get_review_delta(prUrl, agent?, offset?, limit?)` | Current outstanding work: `commit`, `iteration`, `new_commits`, `outdated`, `revisit`, `readiness`, `unread`, `files` page (50). Includes attention items even when reviewed. |
| `list_unreviewed_files(prUrl, agent?, offset?, limit?, includeIgnored?)` | Page (50). Omit `agent` for human progress. `includeIgnored` defaults to false. |
| `mark_agent_reviewed(prUrl, agent, files, commit)` | Write a named agent checkpoint for `files` (array of paths) at the full source commit. Returns `agent`, `commit`, `marked`, `checkpoints`. Never advances human progress. |
| `get_review_timeline(prUrl, draftId?, kind?, clientId?, reviewerId?, executionId?, sinceRevision?, offset?, limit?)` | Local events in recorded order, page (50). Filters combine. `sinceRevision` is exclusive; old events can lack attribution. |

**Four distinct IDs:** `iteration.source_commit` and `target_commit` define code inputs. `revision` is a mutable workspace counter. Snapshot `comparison` identifies the code comparison. Snapshot `id` identifies a saved factual observation. Do not substitute one for another. `iteration.common_commit` is the comparison base when known.

`metadata` summarizes reviewers, file change counts, threads, draft operations, work items, progress, iteration, state and timestamps. Pay attention to required reviewers, merge conflicts, missing checks and `timestamps.threads_synced_at`. `capabilities.local`, `remote`, `repository_access` and `proposals` tell you what is available. A cached readiness summary is advisory.

### Applying a session update

1. Match workspace, ID, `previous_revision` and `changes.last_change.previous_updated_at` against the held session. Ignore late responses to superseded requests. `unchanged=true` preserves your copy. `session` replaces it.
2. For `changes`, require the next revision and `last_change.history_start` equal to your prior history length. Remove `removed` UUIDs from `draft_operations`, then merge `upsert` by UUID. Append `history`.
3. Replace `metadata`, `last_change` and supplied `review`, `deleted_drafts` or `client_operations`; update the envelope's `revision` and `updated_at` on your copy. On a gap, stale timestamp or failed validation, fetch a full session. Never patch an immutable snapshot or write session JSON yourself.

Use `get_review_timeline` for events such as `drafted`, `edited`, `approved`, `unapproved`, `deleted`, `restored`, `reanchored`, `submission_started`, `submission_failed`, `submission_uncertain` and `submitted`. Use `origin.client_id`, `origin.reviewer_id`, `origin.execution_id`, `actor_type`, `id` and workspace when present. A deletion can be an agent's self-correction. It is not a quality rating.

## Source and comparisons

| Wire signature | Use and result |
|---|---|
| `list_changed_files(prUrl)` | `{count, files}` with `path`, lowercase `change_type` and optional `original_path`. Use snapshot files for pagination on a pinned review. |
| `get_file_diff(prUrl, filePath)` | `{file, diff}` with a complete unified patch. A missing checkout can return an error; do not interpret this as an empty diff. |
| `get_diff_hunks(prUrl, filePath, incremental?, offset?, limit?)` | Page (5) of `{index, patch}`. `incremental=true` selects the existing review baseline. |
| `get_code_context(prUrl, filePath, line, radius?, side?)` | `{path, revision, start, lines}`. Radius 0–250, default 10. `right` is source, `left` is base. |
| `get_working_directory(prUrl)` | `{path, strategy, repo_path}` if a checkout exists. Verify the revision; the visible worktree can differ. |
| `read_file(prUrl, filePath, offset?, limit?)` | Pinned source text when available, including related files outside the diff. `{path, content, total_lines, offset, limit?}`. Default first line through EOF. Use bounded reads. |
| `list_repository_files(prUrl, directory?, pattern?, recursive?, offset?, limit?)` | `{base_path, count, entries}`; entries contain `name`, `type`, `path`. Local checkout required. Offset 0, no default limit. Filter with a glob such as `*.cs`. |
| `check_iteration(prUrl)` | Refresh iteration information and progress, returning `has_new_iteration`, old/new iteration IDs, `changed_files`, `review`. Can update local state. |
| `get_iteration_diff(prUrl, filePath)` | `{file, diff}` since prior review. Needs available baseline and Git objects. Use the full comparison if the requested baseline is unavailable. |

For a rename, pass the current changed-file path and examine both sides. Use the left side for deleted lines. Anchor lines to the actual blob, not diff row numbers or the working copy. For a pinned source window beginning at line 90, use `offset=90`, not `offset=89`. No metadata, binary marker or unavailable blob is evidence that code was reviewed.

## Immutable snapshots

| Wire signature | Use and result |
|---|---|
| `prepare_review_snapshot(prUrl, freshness?, maxAge?, expectedSource?, expectedTarget?)` | Save facts in the active workspace. Defaults to `cached`. Pass both full SHAs when supplied. Returns descriptor `id`, `resource`, `workspace`, `comparison`, `iteration`, counts, timestamps and possible `warning`. |
| `get_review_snapshot(prUrl, snapshotId)` | Entire saved observation: provider, PR, iteration, file list, discussions, observation time and matching checks. No drafts, proposals, local unread state or private progress. |
| `get_snapshot_files(prUrl, snapshotId, offset?, limit?)` | Page (50) of pinned changed files. |
| `get_snapshot_hunks(prUrl, snapshotId, filePath, offset?, limit?)` | Page (20) of pinned unified hunks. Requires local Git objects. |
| `get_snapshot_context(prUrl, snapshotId, filePath, offset?, limit?)` | Pinned **source** lines. Offset 1, limit 50. Check `is_error` and `error_message` as well as ordinary error fields. No `side` or `radius` parameter. |
| `get_snapshot_discussions(prUrl, snapshotId, offset?, limit?)` | Page (20) of published discussions at `discussions_at`. Does not advance unread state. |
| `get_snapshot_changes(prUrl, from, to)` | Both arguments are snapshot IDs. Returns comparison/metadata/check changes, added/removed/changed/unverified files and new/updated/removed discussion IDs. |
| `track_snapshot_location(prUrl, snapshotId, filePath, line, end?, side?)` | Map a range from this snapshot to the current session. `right` by default. |
| `track_draft_location(prUrl, draftId)` | Inspect physical movement of a top-level draft. Does not change it or its approval. |

Example for a caller-supplied snapshot:

```json
{"name":"get_snapshot_hunks","arguments":{"prUrl":"<URL>","snapshotId":"<powerReviewSnapshot.id>","filePath":"src/Orders.cs","offset":0,"limit":5}}
```

If given a local `reviewSnapshot` checkout path, use it for verified Git access, never as an MCP ID. Independently launched agents may prepare their own snapshot. Do not require a shared orchestration. Pinning does not copy every Git blob; content can be unavailable after changes to the checkout or object store. Check the live brief and conversation again before drafting. A new comment may change a snapshot without changing its comparison.

`track_*` returns `state`, `original`, optional `current` and `reason`. `unchanged`, `shifted` and `renamed` require inspection before explicit re-anchoring. `modified`, `deleted`, `ambiguous` and `unavailable` are reasons to re-evaluate. Never infer that a suggestion was accepted. `previous_anchors` retains earlier positions after explicit re-anchoring, which revokes approval.

## Discussions and locations

| Wire signature | Use and result |
|---|---|
| `sync_threads(prUrl, freshness?, maxAge?)` | Observe discussions and check for a new iteration. Returns `synced`, `cached`, `observed_at`, `thread_count`, `warning`, `iteration_check`, `silent_priming` and optional `deltas`. |
| `get_new_replies(prUrl, scope?, threadId?)` | Persistent unread `{scope, computed_at, total_comments, threads}`. Comments include IDs and previews. Use full thread context to act. |
| `acknowledge_replies(prUrl, acks, ackedBy?)` | Local thread watermarks, not visible reactions. `acks` is the string `123:789,456:1011`; default `ackedBy` is `ai`. Returns `acknowledged`, `requested`, `acked_by`. |
| `list_comment_threads(prUrl, filePath?)` | `{thread_count, draft_count, threads, draft_operations}`. Omit `filePath` for all threads and all operation types. |
| `list_unresolved_threads(prUrl, offset?, limit?)` | Page (20) of active and pending, nondeleted threads. |
| `find_related_comments(prUrl, query?, filePath?, offset?, limit?)` | Page (20) of matching published comments and unsubmitted feedback. Remote result IDs are `threadId:commentId`; draft results use UUIDs. Match text case-insensitively and file paths precisely. |
| `get_comment_locations(prUrl, groupBy?, filePath?, distance?, includeResolved?, offset?, limit?)` | Location page (50) plus `revisions`, `distinct_items` and `warnings`. Defaults: `hunk`, distance 3, resolved included. |
| `get_comments_at_location(prUrl, locationId, groupBy?, distance?, includeResolved?)` | Location page containing matching original comments and draft replies. Repeat grouping options from the list. |
| `get_discussion_context(prUrl, locationId, groupBy?, distance?, radius?, includeResolved?)` | Same details plus available `context.start` and `context.lines`. Radius defaults to 5, maximum 250. |

**Freshness:** `cached` is offline. `prefer-cached` accepts a compatible observation within `maxAge` seconds (default 30). `refresh` is the sync default and may coalesce overlapping compatible requests. `force-refresh` requests a fresh observation. A cache hit or first sync can lack a classification batch. `synced=true` alone is insufficient; check timestamps, warnings and the comparison. Optional remote reuse depends on configuration and account verification. A file cache hit is not a new discussion check.

**Replies:** `to_me` (default) includes local human and AI participation, `to_ai` focuses on AI participation, `to_others` covers other discussions, `all` excludes self-echoes, `self_echo` is diagnostic. Delta counts use `reply_to_ai`, `reply_to_human`, `reply_in_others_thread`, `new_thread_others`. Acknowledge only when delegated. Through-ID suppresses every comment up to that ID on that thread across the workspace. Never clear another reviewer's unread state for convenience.

**Locations:** `hunk` uses full containment in a Git hunk with three context lines; unplaced members fall back to recorded ranges. `overlap` requires a shared line across all members, `nearby` adds a distance (0–1000), `exact` checks ranges and columns. `file`, `thread` and `none` are also supported. Different sides and comparisons stay separate. Inspect `basis` for historical/unverified coordinates. Keep both anchors of a two-sided thread linked to its original ID. If a location disappears, re-list with the original filters. No mode decides whether comments are duplicates.

**Identifiers:** Location IDs, member IDs, remote thread numbers, per-thread comment numbers and operation UUIDs are different. Use `members[].draft_id` for a draft; use `thread_id` for the actual conversation. `draft_replies` stay nested. For actions, read the original operation from the unfiltered `list_comment_threads` response:

```json
{
  "threads": [{"id":123,"status":"Active","comments":[{"id":789,"body":"What happens on failure?"}]}],
  "draft_operations": [
    {"id":"<reply UUID>","operation":{"operation_type":"Reply","thread_id":123,"status":"Draft","author":"Ai","author_name":"Reviewer A","body":"I propose returning the error."}},
    {"id":"<reaction UUID>","operation":{"operation_type":"CommentReaction","thread_id":123,"comment_id":789,"status":"Draft","reaction":"Like"}}
  ]
}
```

`get_review_session` instead returns a `draft_operations` **map** keyed by UUID. Filter submitted entries explicitly. Correlate `published_thread_id` and `published_comment_id` when present. Never use a line number or display name as an operation ID.

## Drafts and retries

| Wire signature | Use and result |
|---|---|
| `create_comment(prUrl, filePath, body, lineStart?, lineEnd?, colStart?, colEnd?, agentName?, side?, finding?, clientOperationId?, expectedCommit?)` | One new top-level AI draft. Omit the line for file-level feedback. Pass the reviewed source SHA. |
| `create_draft_batch(prUrl, comments, commit?, clientOperationId?)` | One atomic batch of up to 100 independent top-level comments. Returns `{ids:[…]}` in input order. Pass the full source SHA in `commit`. |
| `reply_to_thread(prUrl, threadId, body, agentName?, clientOperationId?)` | Draft a reply on the original numeric thread. No `commentId` or `expectedCommit` parameter. |
| `draft_thread_status_change(prUrl, threadId, status, reason?, agentName?, clientOperationId?)` | Propose `active`, `fixed`, `wontfix`, `closed`, `bydesign` or `pending`. |
| `draft_comment_reaction(prUrl, threadId, commentId, reaction, reason?, agentName?, clientOperationId?)` | Propose `like` for a specific remote comment. |
| `get_draft_counts(prUrl)` | Workspace totals: `draft`, `pending`, `submitted`, `total`, `comments`, `replies`, `thread_status_changes`, `comment_reactions`. Not a run-specific count. |
| `edit_draft_comment(prUrl, draftId, newBody)` | Update your AI-authored comment or reply. Editing a pending AI comment through MCP revokes its approval. |
| `delete_draft_comment(prUrl, draftId)` | Delete your unapproved AI draft by UUID. Returns `{deleted,id}`. Do not delete pending, submitted or other authors' work. |
| `record_follow_up(prUrl, draftId, outcome)` | Annotate an assigned AI finding locally: `addressed`, `partial`, `open`, `obsolete`, `needs_human`. Does not resolve the remote thread. |

Single creates and edits return `{id, operation, note?}`. Capture **`id`**, not `draft_id`. `Draft` is local, `Pending` is locally approved, `Submitted` is published. A draft that is `outdated` must be reviewed and explicitly re-anchored. `submission_in_progress` requires reconciliation before retry. Do not conflate `operation.status` with a remote thread's `status`.

`comments` is an array of objects. Use `filePath`, `body`, optional `lineStart`, `lineEnd`, `colStart`, `colEnd`, `side`, `baseIteration`, `expectedCommit`, `finding`, `authorName` and optionally `clientOperationId`. Set `authorName` per item to the exact persona; `agentName` is for single calls. The MCP batch writes AI comments only. Never put replies, reactions or status changes there. Body must be nonblank; positions start at 1; end needs a start and cannot precede it. Use `left` for removed code and `right` (default) for source. Include the caller's hidden marker in every required body.

`finding` requires `severity` (`info`, `low`, `medium`, `high`, `critical`) and nonblank `category`. Optional `confidence` is 0–1, `blocking` is boolean, and the nested fields `suggested_fix_available` and `follow_up` use underscores. Example:

```json
{"name":"create_comment","arguments":{"prUrl":"<URL>","filePath":"src/Order.cs","lineStart":42,"body":"The failure path reports success. Return the error and cover this case.","agentName":"Reviewer A","side":"right","expectedCommit":"<source SHA>","clientOperationId":"reviewer-a:comparison-17:save-error","finding":{"severity":"high","category":"correctness","blocking":true}}}
```

Retry keys are scoped to session/workspace, client, reviewer and author kind. The execution label is not a substitute for the key. A new logical action needs a new key. For an identical retry, preserve all inputs, reviewer identity and ordering; use a batch key **or** per-item keys. Reusing a key for a different payload fails. A deleted draft must not be silently recreated. Check stored IDs and the timeline after a lost response. Do not infer identity from similar text.

## Checks and readiness

| Wire signature | Use and result |
|---|---|
| `get_pull_request_checks(prUrl, details?)` | Fetch hosted policy, build and status data. `details=true` requests steps, tests, diagnostics and coverage when available. Match `commit`, check `checked_at` and `warnings`. |
| `get_failed_tests(prUrl, offset?, limit?)` | Fetch detailed checks and return `failures` page (30) and `warnings`. Avoid repeated full checks when you already have the data. |
| `get_review_readiness(prUrl)` | Local `{ready, blockers, warnings}`. Refresh hosted checks when needed. Does not authorize a vote or merge. |

## Fix worktrees and proposals

| Wire signature | Use and result |
|---|---|
| `prepare_fix_worktree(prUrl)` | Prepare or reuse the isolated fix checkout. Returns `worktree_path`, `base_branch`, `created` and a note. |
| `get_fix_worktree_path(prUrl)` | Return `{path}` for the existing fix worktree, or an error. |
| `create_fix_branch(prUrl, threadId)` | Create/select the fix branch. Returns `branch`, `worktree_path`, `thread_id`, `note`. Use these exact values. |
| `create_proposal(prUrl, threadId, branchName, description, filesChanged?, replyDraftId?, agentName?)` | Register the committed local fix. `filesChanged` is a comma-separated string. Returns `{id, proposal, note}`. No `clientOperationId`. |
| `list_proposals(prUrl)` | `{counts, proposals:[{id,proposal}]}`. Match `thread_id`, `reply_draft_id`, branch, status and revision. |
| `get_proposal_context(prUrl, proposalId)` | `{proposal, thread, diff}` with available base/tip, revision requests, validation and linked discussion. |
| `get_proposal_diff(prUrl, proposalId)` | `{proposal_id, description, branch, status, diff}`. Read `proposal.tip_commit` from context or list when pinning approval. |

Verify `capabilities.proposals` and the exact branch, base and clean state. Work only inside the returned fix worktree. `read_file` reads PR content, not your uncommitted fix. Commit only intended files. A linked reply UUID must belong to the same thread. Inspect existing proposals before creating one. On a lost result, inspect the worktree and proposal list; never replay branch creation or proposal registration blindly.

## Coordination and human handoff

Reviewers can work concurrently without a lease. `get_work_receipt` and `get_review_evidence` are reads. Trusted consumers may coordinate via `powerreview work acquire|heartbeat|release|complete|status|history|evidence|list` with scope, work key and comparison revision. Only an `acquired` result allows the caller to do that reserved job. Expiration and downstream delivery are separate. Scheduling, rosters, retry decisions and publication policy belong to the consumer. No work or delivery receipt signifies approval.

For the human or trusted UI, not agent execution:

| Need | CLI example (supply the original `--pr-url` and `--workspace`) |
|---|---|
| Combined read-only inspection | `comments locations --group-by hunk --workspaces default,second --details` |
| Inspect history | `timeline --draft-id <uuid>` or `timeline --by-reviewer <id> --by-execution <run>` |
| Inspect/re-anchor | `snapshot track --draft-id <uuid>` then `reanchor --draft-id <uuid> --file <path> --line-start <n> --side right` |
| Stage an individual draft | `comment approve --draft-id <uuid> --revision <displayed-revision>` |
| Withdraw an approval | `comment unapprove --draft-id <uuid> --revision <displayed-revision>` |
| Inspect and approve a proposal | `proposal diff --proposal-id <uuid>` then `proposal approve --proposal-id <uuid> --tip <reviewed-tip>` |
| Apply the approved proposal | `proposal apply --proposal-id <uuid>` integrates locally. Pushing is a separate, explicit decision. |
| Preview then submit | `submit --dry-run`, then `submit --ids <id1,id2> --revision <preview-revision>` |
| Resolve uncertain publication | Verify the remote outcome, then `reconcile --draft-id <uuid> --value published` or `not-published`. |

Proposal approval may stage its linked reply; publication remains blocked until application. Refresh the visible revision after changes. Preserve individual approval and draft UUIDs. Do not execute trusted CLI actions as a workaround for MCP restrictions.

## Errors and recovery

| Signal | Response |
|---|---|
| JSON `error`, `is_error` or MCP `isError` | Stop the affected action. Some tools include `category` and `retryable`; others return only `error`. Do not log credentials, raw PR content or private diagnostics. |
| Missing tool | Check `tools/list`, the selected host and version. Use verified focused reads where equivalent; do not invent inputs or silently drop a required commit guard. |
| No session, wrong workspace, mismatched URL or account | Ask the owner to resolve the session/identity. Do not switch PRs, accounts or workspaces on inference. |
| Moved source/target, stale snapshot, changed revision | Re-read the brief and refresh the affected facts. Discard stale actions. Report blocked or partial coverage rather than issuing old feedback. |
| Missing object, unsupported provider feature, incomplete hosted data | Use the verified fallback appropriate to the operation or report the exact gap. No fabricated diff, verification result or healthy check. |
| Timeout or partial write | Inspect timeline and IDs. Retry only compatible reads or the identical idempotent draft request. A human reconciles uncertain remote effects. |
