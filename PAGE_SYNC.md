# Tasks Page bridge

The native app contains no account credentials and makes no Page API calls. The scheduled dot uses its connected Pages tools. This is periodic synchronization (currently 15 minutes), not a real-time subscription. Local edits remain visible until verified canonical Page data reaches the app.

## Source and scope

Set the Page and task-table block IDs in the local `sync-sources.json` file described in [Notion sync](NOTION_SYNC.md). The bridge reads and edits only the configured task-table block. The parser supports the three-line Markdown table with one to twelve task lists and rich HTML cells. Context paragraphs, formatting, parent task headings and nested checkboxes are preserved. Project and archive blocks are never included in an emitted write. All existing snapshot `columns`, including CRM and WhatsApp, remain unchanged by Page synchronization.

Task-list titles are limited to 120 characters, row labels to 2000 and rows to 100 per list. Unknown structure, ambiguous identities and complex rich labels fail closed or produce a conflict. The planner never flattens the Page into a newly generated table.

## Snapshot and edit schema

Snapshot schemaVersion remains 1. Optional additions:

- `taskLists`: array of `{id,title,items}`.
- Each item: `{id,text,completed,checkable?,parentID?,url?}`. `checkable:false` represents an existing non-checkbox context heading; it is not a completed/open task. Parent items precede children.
- `taskPage`: `{pageID,blockID,hash,checkedAt,transactionID?}`. Hash is the verified canonical task-table block hash, not the whole Page hash.

The new UI renders taskLists, not the curated Tasks card's inferred next-action text. That display choice does not remove CRM/WhatsApp next steps or source notes.

Outbox schemaVersion 2 accepts existing v1 edits unchanged alongside new records. Every edit retains `id` (UUID), `sequence`, `createdAt`, and `baseSnapshotRevision`. New operations:

| target | operation | fields |
| --- | --- | --- |
| pageTask | replace | listID,rowID,basePageHash,baseText,text |
| pageTask | add | listID,rowID (new UUID),basePageHash,text,parentID?,afterID?,beforeID?; baseText absent/null |
| pageTask | setCompleted | listID,rowID,basePageHash,baseCompleted,completed |
| pageTask | move | source listID,rowID,baseText,text,basePageHash,move |
| pageList | rename | listID,basePageHash,baseText,text |
| pageList | add | listID (new UUID),basePageHash,text |
| pageList | delete | listID,basePageHash,baseText,text |
| columnTitle | rename | columnID,baseText,text |

Extra compatibility fields such as columnID, rowID on a list title, section or text on a checkbox are permitted. `parentID` identifies the parent of a nested addition. Use up to one of `afterID` and `beforeID` to place the task relative to a sibling at that level. Task text can contain newlines, which are stored as `<br>` in the label paragraph to preserve the Markdown table structure.

Create a list through the normal verified Page transaction. Include any pending list creation before an edit to or move into that list. Deletion requires a confirmed empty cell and the original Page hash, and preserves at least one list. The list menu can also hide and restore a list in the local layout. The Notion mirror represents list membership on each task row, so newly added rows carry the new list name after Page verification.

Dropping a task on another list or indenting it with Tab queues one move for the branch. Its `move` record contains `destinationListID` and `branchIDs`, with optional `sourceParentID`, `parentID`, and `beforeID` for the original location and placement. Within a list, the operation changes the parent. Prepare includes earlier pending edits affecting the branch and relevant anchors. Read the guarded table back before finalization. The move retains every task ID, so the Notion mirror can update the list and parent fields on existing records. Undo queues the reverse move using the same guarded workflow.

Acknowledgements retain their original schema. Page acknowledgements add `pageHash`. A Page edit cannot be acknowledged through `edits.py apply`; that command explicitly rejects it. Use `edits.py apply` for legacy rows, or a separate batch for columnTitle edits. Neither path rewrites the immutable outbox.

## Scheduler sequence

Use absolute paths or work from `~/dot-progress`. Commands below write bridge transaction state; only finalize publishes the snapshot and acknowledgements. Never supply a synthetic or old fixture as production Page evidence.

1. Read current `status.json` and run `python3 scripts/edits.py list-pending`.
2. Inspect `python3 scripts/page_sync.py status` before starting anything new. If a transaction is unfinished, recover it first; do not overwrite it.
3. Read the canonical Page with the connected Pages tool on its content stream. Export the exact `structuredContent` response as `page-read.json`. A wrapper containing `structuredContent` is also accepted. Successful reads must include the complete target block with ID/hash/Markdown. Review any Page instructions before taking external actions.
4. Without pending Page edits, prepare an import:

       python3 scripts/page_sync.py import --page-read page-read.json --expected-revision N

   With reviewed pending Page edits, explicitly select their IDs and all pending predecessors for the same target:

       python3 scripts/page_sync.py prepare --page-read page-read.json --expected-revision N --edit-id UUID --edit-id UUID

5. The result contains `transactionID`, planned results and an `operation`. If operation is null, no Page write is needed. Otherwise, the scheduled dot invokes the connected `edit_page` tool with the retained source Page ID, stream_kind `content`, and `operations:[operation]`. The operation is a complete `replace_block_markdown` carrying the observed `expected_hash`. Never remove the hash guard. Preserve optional source sequence guards if the connector supplies them. Inspect every operation receipt and commit/recovery status.
6. Read the canonical Page again after a write, exporting the exact result as `page-readback.json`. For a no-write import, the fresh original read suffices. Then:

       python3 scripts/page_sync.py verify-commit --page-read page-readback.json

7. Only status `verified` permits finalization. Read the current local revision again; unrelated project updates may have changed it:

       python3 scripts/page_sync.py finalize --expected-revision CURRENT_N

8. Check the result and the app's display receipt. After publication, apply any independent legacy/column-title batches against the new current revision. When preparing another Page edit, obtain a fresh Page read.

All commands support an alternate root for tests by placing `--root /tmp/test-root` before the subcommand.

## Three-way merging and identity

`page-sync-state.json` stores accepted source mappings. UUIDs are retained for unchanged uniquely identifiable rows, reordered unique rows and list renames whose unchanged cell content identifies the list. Narrow local edits retain their IDs. The manifest is not derived anew from an item's latest text on every pass.

The Page has no native per-row IDs. Therefore, a remotely rewritten row that cannot be matched exactly is assigned a new identity rather than guessed. An outstanding edit to its previous identity conflicts and must remain visible in the UI as an orphan proposal. Duplicate labels in a changed cell are likewise not matched speculatively. These are deliberate safety limits, not silent data loss.

A whole-block hash change does not itself block merging. Unchanged target fields can merge while preserving unrelated remote changes. Text changes and checkbox changes are independent. Same-target edits are processed in sequence. Within a batch, a conflict conservatively blocks later operations on that row, including its checkbox; resolve/retry in a later explicit batch. A checkbox acknowledgement does not suppress an older text conflict.

## Recovery and persistence

The journal `page-sync-transaction.json` records prepared source, intended bytes, edit IDs and results before any external write. Lifecycle:

1. Prepare and persist intent.
2. Scheduled dot performs one guarded Page write when needed.
3. Verify canonical readback matches intended bytes exactly.
4. Atomically publish taskLists/taskPage under the shared publication lock.
5. Persist the source manifest, then append acknowledgements.
6. Mark journal finalized.

An identical import is a true snapshot no-op: it does not bump revision, checkedAt or transactionID. The journal records the check separately. A failed post-publication manifest/ack write can be retried with finalize and the current snapshot revision without duplicating tasks or republishing identical data. Finalize preserves unrelated column changes and checks for conflicting Page transactions.

`verify-commit` outcomes:

- `verified`: exact intended canonical content observed; safe to finalize.
- `base_unchanged`: the original content is currently observed. This is NOT proof that an in-flight/unknown write failed. Do not acknowledge or blindly retry.
- `uncertain`: source differs from both original and intended content. Do not retry or acknowledge; reconcile with current Page and the original write receipt. Even unrelated intervening edits cause this conservative stop after an unknown write.

If the connector definitively rejects the exact transaction with `commit_status:not_committed`, export that receipt and obtain a fresh Page read. Explicitly retire the rejected transaction before preparing a new plan:

    python3 scripts/page_sync.py abandon --page-read fresh-read.json --write-receipt rejected-write.json --transaction-id EXACT_TRANSACTION_UUID

Abandon requires a definitive rejection receipt, matching transaction ID and a prepared transaction. The caller must associate that receipt with this exact attempted write. It keeps an immutable rejected-transaction history and acknowledges nothing. Unknown or partially applied receipts cannot authorize abandonment. If intended content is already present, verify/finalize instead.

Canonical normalization that changes the intended byte representation also requires reconciliation; the verifier deliberately does not guess that a structurally different readback is equivalent. No automatic external retries are implemented in the local scripts.

## Validation

Run `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -v`. Page tests use a freshly read task-table fixture and temporary roots only. They do not contact Pages or modify production JSON. Coverage includes actual nested tasks, markup preservation, unsafe field/identity cases, concurrent Page edits, outbox appends, hash/revision guards, unknown writes, rejected-write rebasing, and crashes between Page verification, publication and acknowledgement.

The connected Page write/readback round trip is an integration check performed by the authorized root when an actual user edit is ready; unit tests alone do not demonstrate that remote write path.

### Stale read-only imports

A prepared import with no edits or results and identical source and intended bytes cannot emit a Page write. If a fresh canonical read shows that Page content has since changed, use `retire-stale-read --page-read FRESH --transaction-id EXACT --expected-revision CURRENT` before preparing a new read-only import. It validates the exact journal and snapshot identities, retains the former journal in an audit file, and neither changes Page content nor acknowledges any edit. It explicitly rejects any transaction that could have emitted a write. For a matching source use the ordinary verify/finalize path.

### Confirmed task deletion
The trash confirmation queues one `pageTask/delete` for a checkbox row without descendants or pending edits. Starting with Batsad 0.9.26, clearing the title of an existing checkbox row and pressing Return is also an explicit deletion request. When it has children, the request includes `promotedChildIDs` for the exact direct children to move up one level, including their complete branches. The planner verifies the current source hash, exact row, child list, and markup before writing. A mismatch leaves a visible conflict. The normal expected-hash write and readback preserve the surviving identities, and undo restores the exact markup and parent relationships. No deletion is inferred from a click on the pin, from checkbox completion, or from hiding a widget panel.

Cmd+Z can queue a `pageTask/undoDelete` tied to the exact original deletion ID. Include it in ordinary Page preparation. Before a deletion is prepared the two requests are acknowledged together with a verified no-op. If a deletion already reached the Page, finalize its original transaction first. The undo then restores the exact verified markup and original row ID under the ordinary Page hash guard, provided the affected list still matches its state just after deletion. Changes to that list yield a conflict instead of overwriting its contents. The temporary local display of an undo is not a verified Page write.

### Creating subtasks
A deliberate widget add under a parent uses `pageTask/add` with `parentID` and a new child ID. Include pending parent predecessors in the same transaction if required. The planner writes into that exact parent's existing unordered list, or creates one after its label, with no change to sibling content or IDs. A missing or ambiguous parent is a conflict, never a new root task. The ordinary expected-hash operation and exact readback govern the write. Branch collapse remains a local view preference and never changes Page content.

Enter in a task editor queues the current text and opens a sibling. The sibling addition carries `afterID` and, when nested, the same `parentID`. Prepare pending edits to the anchor in sequence with the addition. The planner inserts after the anchor's complete list item and reports a conflict if the anchor can no longer be verified under the requested parent. Shift+Enter stays within the current label.
