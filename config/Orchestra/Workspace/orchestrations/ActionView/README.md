# Publishing scheduled reports

`actionview-submit.yaml` validates, queues an entry and returns to the producer. Keep scheduled reporting independent of review: opening an entry or clicking its existing buttons is optional. No producer in this presentation pass requires a question, a worklist submission, or a human-response wait.

| Producer family | Presentation contract |
| --- | --- |
| Inbox, meeting follow-up, waiting-on | Keep the template's top-level count grids. Use stable IDs on the individual sections and put the existing ledger actions beside that item. Describe the difference between dismissing one item and suppressing future matches. |
| Daily digest | Keep the focus and full-brief injection tokens intact. Stamp each available tracker section with its **source** time when known; an old fallback is still usable and an absent snapshot is not a zero count. |
| PRs, incident and pipeline reports | Link supplied source records, keep blockers/errors visible, and collapse routine history. Distinguish a local draft approval, a session-wide submit, a PR vote and a detached dispatch. Preserve command payloads and editable draft IDs. |
| Meeting prep and extraction | Keep the summary table and all the verbatim brief/report placeholders. Make long tables searchable without introducing another decision. |
| Raindrop | Preserve the full analysis/recipe and the existing Open/Reprocess actions. Use captioned galleries for supporting media. Republish the same active ID without deleting its previous edition. Routine tracker counts belong in the scheduler log; an incomplete dead-letter delivery is a distinct error notification. |
| Diagnosis | Bind each failure section to its ledger signature. Make signatures copyable and explain the effects of the existing fix, verification, revert and suppression actions. |

For new block examples consult `workspace/skills/ActionView/actionview/SKILL.md`. Keep required template block labels and keys at the expected level. Use `--wait --strict` for validation; this does not wait for a reviewer.

## Verify without running the workflows

`tests/test-report-presentations.py --cli <ActionView.Cli.dll> --templates <template-directory>` runs actual PowerShell rendering steps with fixtures, validates the outputs strictly, and checks that a skipped-only Raindrop tick does not publish. The Raindrop suite also has separate article/gallery and dead-letter delivery checks. These tests use private data directories.
