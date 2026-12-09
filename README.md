# Batsad for Mac

Native Hebrew and right-to-left task, property, and news dashboard for Apple Silicon Macs. This source package builds Batsad 0.9.26 (build 64).

## Run the demo

Requires macOS 26 or newer and Apple Command Line Tools. On a new setup, place the checkout at `~/dot-progress`, the app’s local data directory. Build and open it from that directory.

```sh
cd ~/dot-progress
bash scripts/build.sh
test -e status.json || cp initial-snapshot.json status.json
open "build/Batsad.app"
```

The build produces an ad-hoc signed Mac app. The tracked snapshot and test fixtures contain synthetic data.

Run `bash scripts/package.sh` after the build to create the test installation ZIP. On its first launch, the app creates its local data directory and opens as a side panel. Login behavior is controlled by the “הפעלה בכניסה למק” setting, backed by macOS Login Items.

Extract the ZIP and copy the app into Applications for a new installation. For an upgrade, replace the app bundle at its existing location after quitting it. Keep the data directory in place. A clean installation can be verified with synthetic data in a temporary directory using the installed binary's `--install-test /path/to/synthetic-status.json` command.

## The dashboard

- Four task lists with nested checkboxes, drag ordering within and between lists, local pins, keyboard navigation, draft recovery, and search with list and parent context. Drag a task branch before, after, or into another task. Tab nests the selected task and Shift+Tab lifts it one level.
- A small translucent arrow button opens the right-edge dock. The panel slides horizontally in both directions and follows the macOS Reduce Motion setting. Optional adjacent-window resizing requires macOS Accessibility permission.
- The board uses the macOS sidebar material and system accent color, with an opaque surface when Reduce Transparency is enabled.
- In-line property editing, sale and rental groups, and queued Notion sync for authorized updates.
- The same ordered AI morning edition as the chat, with available publisher images in the first three slots. The Israel and World tab is separate.
- Stars on AI and general news save articles to the reading list in Settings. The private Notion bridge confirms each queued change from a readback.
- A timer and a moving Bank of Israel and Coinbase quote strip. The strip pauses on hover or when Reduce Motion is enabled.

## Data and sync

The app refreshes local task, property, and news data in the background. Task and property changes appear locally while ordered writes are pending. Its demo runs with the synthetic snapshot. Live synchronization uses separately authorized connectors and depends on the Mac being available.

Configure the [Tasks Page bridge](PAGE_SYNC.md) and [Notion bridge](NOTION_SYNC.md) with your own authorized targets. The public-feed helper can be installed separately with `bash scripts/install-public-feeds.sh`.

The [shared task preferences guide](TASK_PREFERENCES_SYNC.md) covers the dedicated Notion source and the local integration test.

The AI publisher accepts a verified morning edition, and `--enrich-current` adds artwork and display titles while preserving the original stories and order. Use `python3 scripts/cache-news-images.py` to refresh cached public source artwork. The bundled worker can use the image published in the exact article's metadata when artwork is missing in the first three slots.

Keep personal task and property data, synchronized snapshots, local settings, drafts, caches, logs, backups, and credentials outside Git.

The “גודל הטקסט” setting scales task text, property summaries, news, search, and editing. The four body text sizes are 12, 14, 16, and 18 points. The regular size is 14 points, with 16-point section headings and 12-point supporting labels.

## Keyboard editing

Double-click the bottom of an open list to add a task there. Return opens the selected task for editing. While editing, Return saves in place and opens the next task at the same depth. Clearing an existing task title and pressing Return removes that row and lifts its immediate children one level. Shift+Return inserts a newline in the current task. At the start of a task, Backspace lifts a child or moves focus to the previous row. Forward Delete or Command+Backspace on a selected row opens the deletion confirmation.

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
