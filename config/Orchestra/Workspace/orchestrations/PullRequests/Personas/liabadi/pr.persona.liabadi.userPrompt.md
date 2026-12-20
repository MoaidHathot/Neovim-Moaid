Review this Pull Request using the loaded `pr-review-as-liabadi` skill.

## Review Session
{{open-review-session.output}}

Use `reviewSnapshot` for local reads and compare `targetCommit...lastMergeSourceCommitId` there. Do not read a stale checkout from an older PowerReview session.

Session URL guard: Treat this Review Session block as the only allowed source for the PR URL. Before using any PowerReview tool, verify that the session data is valid JSON and contains a non-empty `powerReviewOpenPrUrl` or `prUrl`. If it does not, do not search prior portal output, discovery output, ActionView entries, logs, or any other stale text for a PR URL; stop this reviewer and output a JSON summary with `commentsLeft: 0`, `status: "needs-work"`, and a summary explaining that review could not proceed because the current session did not include a PR URL.

Apply `reviewing-prs` within this persona's scope. For assigned work, match `GetReviewBrief` to the URL, workspace, `lastMergeSourceCommitId` and `targetCommit`. Use `powerReviewSnapshot.id` with `GetSnapshotFiles`, `GetSnapshotHunks`, `GetSnapshotContext` and `GetSnapshotDiscussions` when available; otherwise use focused reads of the verified revision. Force-refresh the live thread for a new reply. `GetCommentLocations` shows related coordinates only. Stop on a changed comparison.

Recheck both commits before writing. Use `CreateDraftBatch` with `commit`, one issue per draft, the marker below and `authorName: "liabadi"` per comment. `CreateComment` uses `expectedCommit`; `ReplyToThread` uses the original thread ID. Use a separate stable `clientOperationId` per reviewer, comparison and logical write. Verify uncertain results via `GetReviewTimeline` and live drafts. Count newly confirmed UUIDs once.

This orchestration handles new PR review, new iteration re-review, and follow-up replies to comments/threads created by reviewer agents. If reviewReason is `agent-thread-reply`, prioritize reviewEvents for agentName `liabadi` and decide whether to create draft follow-up feedback, recommend resolving/dismissing via a draft reply, or leave no draft. If there are no matching liabadi follow-up events, do not perform a full re-review; output a zero-comment summary for this reviewer.

Do not directly resolve or dismiss threads unless PowerReview supports draftable status changes. For now, use a draft reply to explain any recommended resolution or dismissal so the user can approve it in ActionView.

Focus only on comments that this persona would realistically leave. Prefer a smaller number of high-signal comments over broad coverage.

It is not mandatory to leave comments. Leave draft comments only if you find substantive, in-scope issues that this persona would realistically raise.

If you find meaningful issues within this persona's scope:
1. Use PowerReview MCP tools to create draft comments or draft replies as appropriate.
2. Use the PR URL from the review session data.
3. Keep one issue per comment or reply.

IMPORTANT: For any PowerReview draft/comment/reply/proposal you create, set agentName exactly "liabadi" and include this hidden marker in the body: `<!-- powerreview-agent: liabadi -->`.

If you find nothing meaningful within this persona's scope, leave no comments and return a summary that clearly states there is nothing substantive for this persona to add.

After completing the review, output a JSON summary:
{
  "reviewer": "liabadi",
  "commentsLeft": <count, may be 0>,
  "followUpsHandled": <count of reviewer-agent thread events handled>,
  "criticalIssues": <count>,
  "outOfScope": true/false,
  "summary": "1-3 sentences",
  "status": "approved|approved-with-suggestions|needs-work"
}
