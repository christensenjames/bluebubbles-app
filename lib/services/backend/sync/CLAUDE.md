# services/backend/sync/ — Data Synchronization

## Managers

| File | Role |
|------|------|
| `sync_service.dart` | Entry point — `startFullSync()` / `startIncrementalSync()`; tracks `lastIncrementalSync` timestamp |
| `full_sync_manager.dart` | Bulk fetch all chats + messages (initial setup or full resync); batches 25–100 msgs/chat |
| `incremental_sync_manager.dart` | Delta sync since last run; paginated by timestamp/rowId; saves resume markers |
| `handle_sync_manager.dart` | Syncs phone/email handles; requires server v1.5.2+; supports rollback |
| `message_sync_deduplicator.dart` | Skips message snapshots already written by an overlapping sync page; a changed snapshot is still applied |
| `sync_manager_impl.dart` | Abstract base: `SyncStatus` enum, progress `double`, log output `RxList` |

V2 incremental sync fetches new messages by ROWID (or creation date without a ROWID marker), then
queries `dateField: updated`, `edited`, and `retracted` over the previous timestamp marker through
the sync start. `updated` covers delivered/read dates; the server does not accept `played`.
All passes must succeed before saving markers. Overlapping pages/queries are deduplicated per chat
and message snapshot, and older changed messages cannot move the ROWID or latest-message markers backwards.
Only the new-message pass advances the ROWID marker: the receipt/edit/unsend passes can return rows created after that
pass counted its total (phone clock ahead of the server's), and moving the marker there would skip lower ROWIDs for good.
The latest group-name change per chat is kept for the whole run, not per page. Only the new-message pass applies group
names and photos: the change passes and the GUID backfill can return old rename or photo rows that would overwrite the
server's current name or force icon refetches.

`server_v2_migrations.dart` runs versioned v2 backfills automatically and from Troubleshoot.
Version 5 adds a replay of every local message to recover missed historical receipts, edits, unsends,
and the formatting/effect attributes older clients discarded. It uses the normal incremental-sync default of 1,000 messages per page, leaves
the normal sync markers alone, and only advances the migration version after all passes succeed.

The historical changes-only replay updates existing local message GUIDs only; it never imports unsynced history.
It queries batches of up to 1,000 locally stored GUIDs using `message.guid IN (:guids)` with no `dateField`: date
modes skip rows whose date is zero (never delivered, read, edited, or unsent). `Message.merge` applies each change.
Missing server messages naturally return no rows; missing local ROWIDs do not require a separate repair pass.
Counts report local GUIDs checked, including GUIDs with no changes.
`ServerV2Migrations.progress` exposes four numbered steps, per-step progress, and processed/total counts to the chat-list banner.
Incomplete migrations retry after reconnect; concurrent calls join the active pass.
It is cleared on success or failure. Normal V2 query progress counts raw paginated rows; the GUID backfill
counts local GUIDs checked. Overlapping results do not prevent a step reaching completion, and the regular sync's read/delivery,
edit, and unsend passes have distinct labels.

## Status Lifecycle
```
IDLE → IN_PROGRESS → COMPLETED_SUCCESS
                   → COMPLETED_ERROR
              ↑
           STOPPING (user-cancelled)
```

## What Every Manager Exposes
- `status` — `Rx<SyncStatus>`
- `progress` — `double` (0.0 → 1.0)
- `output` — `RxList<SyncLogEntry>`

## Platform Notes
- Desktop (Windows): `full_sync_manager.dart` updates the taskbar progress bar during sync
- Incremental sync is not resumable: markers are saved only in `complete()`, after every page has synced. A sync
  that fails or is killed partway restarts from the same markers.
  `SyncInterface.performIncrementalSync` sends with no task timeout. Only `SyncService.startIncrementalSync`
  bounds it, and only on `IncrementalSyncIsolate`: a sync that sends no progress event for 5 minutes has that isolate
  stopped and counts as failed. Progress events are the per-page event, also sent with empty maps after each chat's
  bulk sync, each participant fetch and each `complete()` step. A single page download that takes 5 minutes sends
  none, so it is stopped (the old 5-minute task timeout killed it too). A `useGlobalIsolate` sync (app resume) has no
  bound, because stopping the global isolate would fail every other pending request. Dio's receive timeout only
  limits the gap between bytes, not the whole sync.

## Triggering a Sync
Call through `SyncService`, not individual managers directly.
`SyncService.startFullSync()` or `startIncrementalSync()` — the caller picks which.
