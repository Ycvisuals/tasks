# Batsad for Mac

Native Hebrew and right-to-left task, property, and news dashboard for Apple Silicon Macs. This source package builds Batsad 0.9.12 (build 50).

## Run the demo

Requires macOS 26 or newer and Apple Command Line Tools. On a new setup, place the checkout at `~/dot-progress`, the app’s local data directory. Build and open it from that directory.

```sh
cd ~/dot-progress
bash scripts/build.sh
test -e status.json || cp initial-snapshot.json status.json
open "build/Batsad.app"
```

The build produces an ad-hoc signed Mac app. The tracked snapshot and test fixtures contain synthetic data.

## The dashboard

- Four task lists with nested checkboxes, drag ordering within and between lists, local pins, keyboard navigation, draft recovery, and search with list and parent context. Drag a task branch before, after, or into another task. Tab nests the selected task and Shift+Tab lifts it one level.
- A right-edge dock with a reversible transition. Optional adjacent-window resizing follows the transition and requires macOS Accessibility permission.
- In-line property editing, sale and rental groups, and queued Notion sync for authorized updates.
- The same ordered AI morning edition as the chat, with available publisher images in the first three slots. The Israel and World tab is separate.
- A timer, representative USD/ILS and spot BTC/USD quotes, and a private task handoff menu.

## Data and sync

The app refreshes local task, property, and news data in the background. Task and property changes appear locally while ordered writes are pending. Its demo runs with the synthetic snapshot. Live synchronization uses separately authorized connectors and depends on the Mac being available.

Configure the [Tasks Page bridge](PAGE_SYNC.md) and [Notion bridge](NOTION_SYNC.md) with your own authorized targets. The public-feed helper can be installed separately with `bash scripts/install-public-feeds.sh`.

The [shared task preferences guide](TASK_PREFERENCES_SYNC.md) covers the dedicated Notion source and the local integration test.

The AI publisher accepts a verified morning edition, and `--enrich-current` adds artwork and display titles while preserving the original stories and order. Use `python3 scripts/cache-news-images.py` to refresh cached public source artwork. The bundled worker can use the image published in the exact article's metadata when artwork is missing in the first three slots.

Keep personal task and property data, synchronized snapshots, local settings, drafts, caches, logs, backups, and credentials outside Git.

## Keyboard editing

Return opens the selected task for editing. While editing, Return saves and opens the next task at the same depth. Shift+Return inserts a newline in the current task. At the start of a task, Backspace lifts a child or moves focus to the previous row. Forward Delete or Command+Backspace on a selected row opens the deletion confirmation.

Command+Z and Command+Shift+Z undo and redo supported board actions. Control+Z is also available when focus is on the board. Text editors retain their own typing history.

## Verify

```sh
python3 -m unittest discover -s tests -v
"build/Batsad.app/Contents/MacOS/dot-progress" --layout-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --edit-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --interaction-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --dock-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --news-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --self-test
```
