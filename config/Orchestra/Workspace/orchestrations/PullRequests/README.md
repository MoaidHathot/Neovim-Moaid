# PR discovery and ActionView

## Using PowerReview 0.28

The reviewer, comment dispatcher and responder load the shared [PowerReview skills](../../skills/powerreview/reviewing-prs/SKILL.md) and [MCP signatures](../../skills/powerreview/reviewing-prs/references/TOOLS.md). Use compatible 0.28+ CLI and MCP hosts in the same workspace. The unversioned launchers use the machine's configured feeds.

- `pr-code-reviewer` supplies a verified Git path (`reviewSnapshot`) and an optional factual snapshot (`powerReviewSnapshot.id`). The six reviewers can read the same comparison independently. They keep their own markers and IDs. Retries reuse the same `clientOperationId` for the same input only.
- `pr-comment-dispatcher` passes compact session context to triage. `pr-comment-responder` independently verifies its own open result, optionally pins code, and checks live discussions before creating replies or proposals. Zakira cursors follow confirmed handling. PowerReview's unread watermarks are separate.
- Reviews and replies use the original operation UUIDs. A code location is a presentation aid. Named-workspace actions target the originating workspace. Proposal approval must use the inspected tip. The report outbox and workflow lease remain Orchestra's delivery and scheduling records.

Offline checks: `tests/test-pr-snapshot.ps1`, `tests/test-review-context.ps1`, `tests/test-review-delivery.ps1` and `tests/test-pr-cards.ps1` use fixtures and do not require a real PR.

## PowerReview discovery bridge

PowerReview 0.22+ overlaps independent list queries and uses adaptive discussion refresh on scheduled reads. Incoming mail IDs, pending retries, rotating sweep pages, new PRs and changed metadata always trigger verification. The oldest due background discussions are revisited first. An unchanged commit alone never rules out a new mention. Manual and shadow passes continue to request full verification. Earlier versions ignore the adaptive policy flag.

Scheduled watchers, manual batches, delivery repair and authored health use `powerreview discover --cursor-stdin` by default. Install PowerReview 0.21.0 or newer as a .NET global tool. No discovery parameters or environment overrides are required. The bridge finds `powerreview` on PATH or in the user's `.dotnet/tools` directory. `ORCHESTRA_POWERREVIEW_EXE` is an optional override for local testing.

`ORCHESTRA_PR_DISCOVERY` is optional:

* `powerreview` (default): pass the existing repo rules, account guard and notification IDs to PowerReview. Mail stays in Orchestra; PowerReview independently verifies mentions. Scheduled discovery uses the separate `orchestra:reviewer` and `orchestra:authored` cache streams. The first poll imports the previous sweep position. Manual batch, repair and health use preview. Stale items are not dispatched.
* `compare`: return the legacy items and cursor, also run a read-only PowerReview preview and report missing, extra and different IDs in diagnostics. Only the legacy reader queries mail.
* `legacy`: explicitly select the original PowerShell reader for rollback.

`Shared/scripts/pr-powerreview.ps1` projects results onto the watcher-v1 contract. URL casing, token construction, checkout inventory, batch selection and ActionView receipts continue to use the existing Orchestra conventions. To run the cross-repository offline test, set `POWERREVIEW_ORCHESTRA_DISCOVERY_TEST` to the absolute path of `tests/test-pr-discovery.ps1` in this folder and run `dotnet test cli/PowerReview.slnx --filter FullyQualifiedName~MatchesOrchestra` from PowerReview. It passes synthetic engine output into the PowerShell fixtures and verifies candidate IDs, reasons, mentions, checkout routing, stable deduplication keys and authored health.

The two 15-minute watchers in `orchestra.watchers.json` drive `pr-review-dispatcher` and `pr-comment-dispatcher`. They include active drafts. Authorship wins: a PR you wrote goes to the author workflow, even if your repo rule matches every PR or you are also listed as a reviewer. The two legacy batch entrypoints call the same discovery code; their schedulers stay disabled.

`Shared/watchers/fetch-active-prs.ps1` handles watcher, batch and authored-health requests. It uses `Shared/scripts/pr-powerreview.ps1` for Azure DevOps discovery, `pr-repos.ps1` for checkout selection, and `pr-mail.ps1` for resumable notification lookup. Thread requests are bounded to six in flight.

## Private settings

The live policy and clone paths are in **`$env:ONEDRIVE/Orchestra/Orchestrations/PullRequests/repos.json`**, outside this public repo. A v1 entry with no `scope` means `personal`. Example (fictional values):

```json
{
  "version": 2,
  "organization": "example",
  "project": "Engineering",
  "searchRoot": "P:/Work/Example",
  "autoPrepareLocalClones": true,
  "mentionSweepPageSize": 40,
  "mentionMail": { "senders": ["notifications@example.com"] },
  "repositories": [
    { "repository": "service", "scope": "all", "repoPath": "P:/Work/Example/service-worktrees" },
    { "repository": "shared", "scope": "personal", "repoPath": "P:/Work/Example/shared-worktrees" },
    { "repository": "handbook", "scope": "paths-or-topics", "paths": ["/Team/Guides"], "topics": ["onboarding"], "repoPath": "P:/Work/Example/handbook-worktrees" }
  ]
}
```

* The **project-wide personal rules** use `connectionData.authenticatedUser.id` with the paged [creator/reviewer search](https://learn.microsoft.com/en-us/rest/api/azure/devops/git/pull-requests/get-pull-requests-by-project?view=azure-devops-rest-7.1). The configured UPN guards against a different signed-in account. Group membership, another person's comment and plain display-name text do not count as personal requests.
* **`all`** includes every non-authored active PR in that repo in the normal six-reviewer workflow. **`personal`** adds no blanket reviews. **`paths-or-topics`** adds matching PRs: current/original paths, full title/description, or added/removed documentation lines. It compares the current iteration to the merge base, pages all changes, and caches results by source/target commit, text and policy. Directory matches respect segment boundaries; topic phrases are case-insensitive and accept common separator/camel-case variants. Set `enabled: false` to exclude a repository.
* **Mentions:** the watcher inspects human comments and replies for the user's ADO identity markup. Every enabled named repo is checked directly. For other repos, Mail MCP notifications are pointers; the PR thread is always verified. MailTools reads a bounded page of projected mailbox metadata, fetching an individual notification only when the link/PR number is missing. Live and 30-day backfill positions resume independently. For missing or slow mail, `mentionSweepPageSize` checks up to that many additional active PR candidates in the project per poll. This fallback is **eventual**, not a promise to sweep the whole project in 15 minutes. Confirmed outside mentions continue to be monitored while active.
* **Local clones:** verify the actual Git `origin` (org/project/repo). Outside the list, use an unambiguous `*-worktrees` clone or prepare one from a matching working checkout. For review, `open-pr-review.ps1` uses a detached, clean snapshot of the exact ADO SHA in `%LOCALAPPDATA%/Orchestra/review-checkouts` (`ORCHESTRA_PR_CHECKOUT_ROOT` overrides it). The source checkout remains in place. A missing clone blocks the review until one is available.

## One active card per PR

Reviewer-side discovery does **not** create a card. The first publication is a real six-expert report with findings and pending draft actions. Subsequent reviews update the same active card. A legacy “reviewed” state or having opened a session does not count as delivery. WorkIQ is not required for publication. The watcher admits up to `reviewBatchSize` outstanding offers/claims, prioritizes all-PR repos, and retries failed or expired offers. Completed evidence is keyed by org/PR/source SHA under `%LOCALAPPDATA%/Orchestra/pr-review-reports` (`ORCHESTRA_PR_REPORT_STORE` for isolated tests). `repair-review-delivery.ps1` previews recoverable historical six-expert results for the exact active revision; `-Apply` submits them through the normal publisher. Legacy tracking-only cards are tagged `review-pending` until a review promotes the same card back to `code-review`.

`publish-pr-card.ps1` passes UTF-8 JSON to **`Shared/scripts/PrCards.cs`**, a [.NET file-based app](https://learn.microsoft.com/en-us/dotnet/core/sdk/file-based-apps) targeting .NET 10. Its `#:package` directive pins the SQLite dependency. The first publisher builds the app under a lock in the per-user temporary directory; later publishers launch the cached DLL. There is no `.csproj`. You can also run `dotnet run --file PrCards.cs` directly with a JSON request on stdin.

Cards key by Azure DevOps organization and PR number (the identity of the [get-by-ID API](https://learn.microsoft.com/en-us/rest/api/azure/devops/git/pull-requests/get-pull-request-by-id?view=azure-devops-rest-7.1)). Host aliases, PR URL parameters, workflow names and run IDs do not create separate cards. The card shows why the PR was selected and links directly to mentioned threads.

The **Pull Request** block names the author, PR status, branches and assigned Azure DevOps reviewers. The dated vote snapshot distinguishes no assignment, no vote, approval, waiting for author, rejection and a declined review. The **Review Summary** table is the six automated assessments. **Changed files** links to the PR iteration; a file comment shows a bounded diff around its line, or the numbered source at the reviewed commit when that line is outside a changed hunk. File-level comments and replies link to their file or discussion. The report never reads a developer's working copy for code excerpts.

`pr-card-redelivery` checks the assigned reviewers and their votes on active review cards every 15 minutes, without starting another expert review. While ActionView is offline it waits for the next tick. For a manual preview, use `refresh-review-context.ps1` (`-PrId 42` selects one card; `-Apply` writes the update). It starts from the existing card so drafts, edits and other card sections survive. `-VotesOnly` updates the ADO snapshot on enriched cards. Repeated snapshots with the same data do not create extra revisions.

Publishing adopts an existing active report by its stable identity tag or legacy PR link, then updates components in place. If multiple legacy reports for a PR are still active, their contents and controls are carried into the winning card before the extras are archived. Changes to one component preserve the others, including their actions and draft UUIDs. Dismissal/archival is respected: unchanged polls, retries and results observed before dismissal do not reopen it. Later qualifying activity gets a new active entry while the old one stays in history. Author health is per PR; the daily Zakira rollup is still produced for the morning digest.

Deliveries are recorded in `%LOCALAPPDATA%/Orchestra/pr-cards/delivery.sqlite3`. Per-PR OS locks serialize local publishers. If the dashboard is offline, `pr-card-redelivery` drains the outbox when it returns. Input report validation happens before review state is marked complete; permanently invalid queued reports are retained in `rejected` for inspection. `ORCHESTRA_PR_CARD_STATE` and `ORCHESTRA_PR_ACTIONVIEW_URL` can select an isolated queue and loopback server for testing.

## Verification

From the repository root: PowerShell 7.5+, Git, Azure CLI and the .NET 10+ SDK with the .NET 10 runtime. The assigned watcher uses its `fetch.managedMcp: mail` binding for `SearchMessagesQueryParameters` and `GetMessage`. Sign-in and tool approval happen through the Orchestra authentication inbox. Without that binding (older hosts or a manual batch), mail hints are deferred and Azure DevOps discovery continues. The PR tests run in PowerShell; the wiring check uses the `powershell-yaml` module. The card suite starts a temporary ActionView API and SQLite queue. It locates ActionView in your NuGet cache, or you can supply `-ActionViewDll <path>`.

```powershell
$pr = 'config/Orchestra/workspace/orchestrations/PullRequests'
pwsh -NoProfile -File "$pr/tests/test-pr-discovery.ps1"
pwsh -NoProfile -File "$pr/tests/test-pr-default-reader.ps1"
pwsh -NoProfile -File "$pr/tests/test-pr-managed-mail.ps1"
pwsh -NoProfile -File "$pr/tests/test-pr-cards.ps1"
pwsh -NoProfile -File "$pr/tests/test-review-delivery.ps1"
pwsh -NoProfile -File "$pr/tests/test-review-context.ps1"

# Live, read-only preview: no PowerReview sessions, ActionView writes or updated watcher state.
$request = @{protocolVersion='1'; config=@{mode='assigned'}; cursor=$null}
$preview = ($request | ConvertTo-Json -Compress | pwsh -NoProfile -File "$pr/../Shared/watchers/fetch-active-prs.ps1") | ConvertFrom-Json -DateKind String
$preview.diagnostics.message
$preview.items | Group-Object repository | Select-Object Name, Count
```

The host owns watcher cursors. To verify repeat polling without touching the scheduler, pass `$preview.cursor` in the next preview request (`ConvertTo-Json -Depth 100`). Diagnostics identify mailbox timeouts or partial PR reads. Normal production startup uses your existing Orchestra profile and schedule.
