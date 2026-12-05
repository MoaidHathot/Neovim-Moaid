# Teams activity

`teams-activity` is a manual, reusable Orchestra workflow. It returns new incoming 1:1, group and meeting chat messages, including ones you already read. Channels are opt-in. It uses Python 3.11+ (standard library), the signed-in identity helper and the existing local `teams` entry in `orchestra.mcp.json`.

Run these from the Orchestra workspace. If the `orchestra` executable is not on PATH, use `dotnet dnx Orchestra --yes --` in its place.

```powershell
orchestra run teams-activity
orchestra run teams-activity --param 'channelAllowlist=Platform*/General,Platform*/Releases' --param 'excludeChats=Standup*,19:<chat-id>@thread.v2'
orchestra run teams-activity --param 'sinceUtc=2026-12-03T08:00:00Z' --param 'teamAllowlist=Platform*'
```

- **Window:** first run looks back seven days. Later runs start 30 minutes before the last successful scan end, with a seven-day floor. IDs deduplicate the overlap. `sinceUtc` accepts `Z` or an explicit offset; a replay does not consume any messages or move the regular checkpoint. `dryRun=true` previews an incremental delivery.
- **Filters:** comma-separated, case-insensitive names, IDs or globs. `teamAllowlist` alone includes all joined channels in matching teams. `channelAllowlist` accepts a channel name, ID, or `Team/Channel` (spaces around `/` are optional). With both filters supplied, both must match. `excludeChats` matches topic or chat ID; use IDs for untitled chats. Leave both channel filters empty for chats only.
- **Coverage:** reads all pages of chat membership and searches bounded UTC intervals (25 hits/page); busy intervals are subdivided. Search is indexed, so this is not an edit/deletion/reaction feed. Selected channels also get a direct, paginated thread scan. An old root is checked for **new replies** before its chain can be considered inactive.
- **Results:** `messages` is newest first, with `createdDateTime`, `author`, `chatOrChannelName`, `bodyPreview`, `webLink`, and `threadRootId` for a known reply. The result also reports `complete`, `coverage`, `remaining` and `warnings`. An unavailable MCP or incomplete page leaves the checkpoint unchanged; an existing undelivered batch is still available.
- **State:** the ignored `Workspace/.runtime/teams-activity.sqlite` stores separate checkpoints for each account, consumer and filter set. Changing scope starts a new window. A completed scan and its deliveries are saved in one transaction. Acknowledged messages retain deduplication IDs but no preview; old acknowledged IDs are pruned. Unacknowledged items survive restarts.

## Reuse in inbox triage

`inbox-triage` invokes this workflow with `consumer=inbox-triage`, forwards `teamsTeamAllowlist`, `teamsChannelAllowlist` and `teamsExcludeChats`, and classifies up to `teamsBatchSize` (default 50) per tick. Excess messages remain queued; high native importance and older backlog get first delivery. After the ledger write succeeds the parent acknowledges exactly that batch. A manual catch-up, filtered replay or failed classification cannot consume the parent's messages.

The triage card puts P0/P1 messages first. An actionable, evidenced deadline becomes **P1 within 24 hours**, **P0 within 2 hours or overdue**. An explicit urgent request or native high importance also affects ranking. Active deadlines are rechecked on quiet ticks; crossing a threshold can notify once, while handled/dismissed entries stay closed. Optional To Do sync carries the deadline and gives P0/P1 needs-action tasks high importance without the normal aging delay.
