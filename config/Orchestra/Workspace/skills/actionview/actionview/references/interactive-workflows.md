# Interactive producer contract

Use a **question** to collect a typed answer, or a **reviewList** for several decisions inside one entry. Use a classic action for a command that the dashboard itself should run. `Archive`, opening the entry, saving a draft, and staging a row are **not** submitted answers.

## Authoring

Give the entry a stable ID. A workflow block needs an entry-unique `id`; each review item needs an `id` unique within its list. Use letters, digits, hyphens or underscores (max 128). Use source IDs, not display order, and do not recycle completed item IDs to request another external effect. No top-level `metadata` bag is required.

```json
{
  "type": "question", "id": "route", "label": "How should we handle this?",
  "effect": "Send this routing decision to the incident producer.",
  "fields": [
    {"name":"choice","label":"Next step","type":"select","options":["Investigate","Create ticket"],"required":true},
    {"name":"owner","label":"Ticket owner","required":true,"when":{"field":"choice","equalsValue":"Create ticket"}}
  ]
}
```

Field types: `text` (default), `multiline`, `number`, `boolean`, `select`, `multiSelect`. A condition refers to an **earlier** field. Hidden fields are omitted from the submitted answer. Numbers, booleans and arrays remain typed JSON. A draft can be incomplete.

```json
{
  "type":"reviewList", "id":"drafts", "label":"Comment drafts", "submitLabel":"Post {count} comments",
  "effect":"Publish only the checked comments to the PR.",
  "items":[{"id":"draft-42","title":"Retry.cs:82","body":"Please bound this loop.",
    "detail":"The caller currently supplies no limit.","diff":"@@ -1 +1 @@\n-Run();\n+Retry();"}]
}
```

Each item can override `effect`. Supply `evidence` on blocks, review items, or actions when the observation time matters:

```json
{"source":"Inbox tracker","observedAt":"2026-12-05T08:30:00Z","freshForSeconds":7200,"requireFresh":true,"url":"https://example.org/report/1847"}
```

Use the **source observation timestamp**, not the digest build time. Without `requireFresh` a stale source is informational. With it, stale evidence blocks the relevant handoff on the server, including at claim time. A stale item may still be inspected or sent back for clarification. Describe effects in plain language: “Updates this tracker only”, “Posts to the PR”, “Affects future runs for this recipient”. A color or a shell command is not an effect description.

## Publish and confirm delivery

- `actionview add -f entry.json --wait --strict` validates and queues; it does not wait for a server.
- For an ingestion acknowledgement, use `actionview add -f entry.json --submission-id <uuid> --wait-for-ingest 15 --strict`. Output is JSON. Timeout exits **2**; use `actionview receipt <uuid>` to check later. Without `--wait-for-ingest`, `--submission-id` still records the queued submission.
- REST equivalent: `PUT /api/submissions/{uuid}` with entry JSON; `GET /api/submissions/{uuid}` reads the receipt. MCP: `get_delivery_receipt`.
- Retrying the **same bytes** under the same submission ID returns its original receipt, including `entryId` and accepted `revision`, even after subsequent edits. A different payload requires a new submission ID. Keep the UUID with the producer's run record. `queued`/`committing` are not acknowledgement; handle `rejected` and reconcile `unknown` before publishing again. Keep the existing synchronous `POST /api/entries` for producers that don't need retry correlation.

## Resume from a human response

Read `GET /api/entries/{id}/workflow`, `actionview workflow <id>`, or MCP `get_workflow`. These reads do not mark the entry viewed. The same state is readable in History with `?archived=true` / `--archived`. Producer republication preserves reviewer drafts and receipts. Changed source rows require re-review; a queued obsolete handoff is not a new authorization. The current producer definition is not the previously submitted payload.

Use `actionview workflow <id> --instance <receivedAt> --wait-for-response 30` for bounded waiting (exit 2 on timeout). Queue inspection also supports `actionview list --lane waiting` and `list_entries(lane="waiting")`.

1. Inspect `responses[]`. A `clarification` carries the reviewer's question; an `answer` carries the visible typed `answers`; each selected `review` has its own `itemId`, exact edited `body`, and effect. Nothing in an unselected row authorizes an external action.
2. Before doing work, `POST /api/entries/{id}/workflow/responses/{responseId}` with `{"status":"claimed"}` or use MCP `report_workflow_response`. **Only the successful claimant executes.** A second claim returns conflict. Use the returned immutable payload, not a later draft. Use the response UUID as the external idempotency key where supported.
3. If dispatch returns a child ID but work is still running, report `{"status":"launched","externalRef":"run/456"}`. Later report `succeeded` with a receipt. For clarification, `succeeded` requires a nonblank `message`: the reply is attached to the original item and sends it back for review. Republish new evidence using the same stable IDs.
4. Report `failed` with `retrySafe:true` **only** when the destination confirms no effect or guarantees an idempotent retry. If the destination may have applied the action, report `unknown`; reconcile via the external reference, then report a definitive outcome. Do not reclaim abandoned claims or repeat an external post because a result acknowledgement was lost.

`workflow` on a stored entry is server-owned. Do not emit it in producer JSON. Human writes use current `instance` (the entry's `receivedAt`), content `revision`, and workflow `sequence`; a stale write returns 409 and must be reviewed. Use **Needs my input**, **Waiting on producer**, **Ready to submit**, and **Needs attention** in the dashboard, or `GET /api/entries?lane=input|waiting|ready|attention|done`. An entry may have rows in multiple lanes.

Save `instance` with the producer's delivery record. Include `?instance=<URL-encoded receivedAt>` when reading/reporting responses, or `--instance` on the CLI. This still resolves the correct workflow when another generation with the same entry ID has been archived. A deliberate prior submission can be claimed after archive; archiving by itself never creates a submission.

Legacy shared command actions also return `batchId` and per-entry `items`. Pass a client-generated `batchId` to `POST /api/entries/batch/action`; replaying the same request returns the saved receipt. `GET /api/batches/{batchId}` retrieves it after disconnect. An unconfirmed dispatch is recorded **before** the external call and is never automatically repeated.

See `samples/workflows/` for the PR and diagnosis pilots. Keep PowerReview and Orchestra as their respective systems of record. Never turn a list of selected drafts into unscoped `powerreview submit`: that command submits **all pending** drafts in the session.
