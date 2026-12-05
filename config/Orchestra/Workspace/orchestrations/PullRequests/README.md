# PR discovery and ActionView

The two 15-minute watchers in `orchestra.watchers.json` drive `pr-review-dispatcher` and `pr-comment-dispatcher`. They include active drafts. Authorship wins: a PR you wrote goes to the author workflow, even if your repo rule matches every PR or you are also listed as a reviewer. The two legacy batch entrypoints call the same discovery code; their schedulers stay disabled.

`Shared/watchers/fetch-active-prs.ps1` handles watcher, batch and authored-health requests. It uses `Shared/scripts/pr-discovery.ps1` for Azure DevOps, `pr-repos.ps1` for checkout selection, and `pr-mail.ps1` for resumable notification lookup. Discovery uses one authenticated HTTP client with at most six thread requests in flight.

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
  "mentionMail": { "profile": "agent365", "senders": ["notifications@example.com"] },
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
* **Local clones:** verify the actual Git `origin` (org/project/repo), not the directory name alone. Prefer explicitly mapped dedicated clones. Outside the list, use an unambiguous matching `*-worktrees` clone under `searchRoot`. With `autoPrepareLocalClones`, a unique matching working clone can seed an independent sibling `-worktrees` clone on demand. Candidate discovery itself never clones. Without a usable checkout the card says so; adding a mapping/checkout allows the dispatcher to resume on the next poll. The worktree pruner also inventories discovered dedicated clones.

## One active card per PR

`publish-pr-card.ps1` passes UTF-8 JSON to **`Shared/scripts/PrCards.cs`**, a [.NET file-based app](https://learn.microsoft.com/en-us/dotnet/core/sdk/file-based-apps) targeting .NET 10. Its `#:package` directive pins the SQLite dependency. The first publisher builds the app under a lock in the per-user temporary directory; later publishers launch the cached DLL. There is no `.csproj`. You can also run `dotnet run --file PrCards.cs` directly with a JSON request on stdin.

Cards key by Azure DevOps organization and PR number (the identity of the [get-by-ID API](https://learn.microsoft.com/en-us/rest/api/azure/devops/git/pull-requests/get-pull-request-by-id?view=azure-devops-rest-7.1)). Host aliases, PR URL parameters, workflow names and run IDs do not create separate cards. The card shows why the PR was selected and links directly to mentioned threads.

Publishing adopts an existing active report by its stable identity tag or legacy PR link, then updates components in place. If multiple legacy reports for a PR are still active, their contents and controls are carried into the winning card before the extras are archived. Changes to one component preserve the others, including their actions and draft UUIDs. Dismissal/archival is respected: unchanged polls, retries and results observed before dismissal do not reopen it. Later qualifying activity gets a new active entry while the old one stays in history. Author health is per PR; the daily Zakira rollup is still produced for the morning digest.

Deliveries are recorded in `%LOCALAPPDATA%/Orchestra/pr-cards/delivery.sqlite3`. Per-PR OS locks serialize local publishers. If the dashboard is offline, `pr-card-redelivery` drains the outbox when it returns. Input report validation happens before review state is marked complete; permanently invalid queued reports are retained in `rejected` for inspection. `ORCHESTRA_PR_CARD_STATE` and `ORCHESTRA_PR_ACTIONVIEW_URL` can select an isolated queue and loopback server for testing.

## Verification

From the repository root: PowerShell 7.5+, Git, Azure CLI and the .NET 10+ SDK with the .NET 10 runtime. Mail lookup uses the configured McpLense profile. The PR tests run in PowerShell; the wiring check uses the `powershell-yaml` module. The card suite starts a temporary ActionView API and SQLite queue. It locates ActionView in your NuGet cache, or you can supply `-ActionViewDll <path>`.

```powershell
$pr = 'config/Orchestra/workspace/orchestrations/PullRequests'
pwsh -NoProfile -File "$pr/tests/test-pr-discovery.ps1"
pwsh -NoProfile -File "$pr/tests/test-pr-cards.ps1"

# Live, read-only preview: no PowerReview sessions, ActionView writes or updated watcher state.
$request = @{protocolVersion='1'; config=@{mode='assigned'}; cursor=$null}
$preview = ($request | ConvertTo-Json -Compress | pwsh -NoProfile -File "$pr/../Shared/watchers/fetch-active-prs.ps1") | ConvertFrom-Json -DateKind String
$preview.diagnostics.message
$preview.items | Group-Object repository | Select-Object Name, Count
```

The host owns watcher cursors. To verify repeat polling without touching the scheduler, pass `$preview.cursor` in the next preview request (`ConvertTo-Json -Depth 100`). Diagnostics identify mailbox timeouts or partial PR reads. Normal production startup uses your existing Orchestra profile and schedule.
