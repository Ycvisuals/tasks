# Batsad for Mac

Native Hebrew and right-to-left task, property, and news dashboard for Apple Silicon Macs. This source package builds Batsad 0.9.9 (build 47).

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

- Four task lists with nested checkboxes, drag ordering within and between lists, local pins, keyboard navigation, draft recovery, and search with list and parent context. Press Tab in a task row to nest it under the preceding task.
- A right-edge dock that can collapse to a strip. Optional adjacent-window resizing requires macOS Accessibility permission.
- In-line property editing, sale and rental groups, and queued Notion sync for authorized updates.
- The same ordered AI morning edition as the chat, with available publisher images in the first three slots. The Israel and World tab is separate.
- A timer, representative USD/ILS and spot BTC/USD quotes, and a private task handoff menu.

## Data and sync

The app rereads local task, property, and news files about every five seconds. Its demo runs with the synthetic snapshot. Live synchronization uses separately authorized connectors and depends on the Mac being available.

Configure the [Tasks Page bridge](PAGE_SYNC.md) and [Notion bridge](NOTION_SYNC.md) with your own authorized targets. The public-feed helper can be installed separately with `bash scripts/install-public-feeds.sh`.

The AI publisher accepts a verified morning edition, and `--enrich-current` adds artwork and display titles while preserving the original stories and order. Use `python3 scripts/cache-news-images.py` to cache the approved public source images.

Keep personal task and property data, synchronized snapshots, local settings, drafts, caches, logs, backups, and credentials outside Git.

## Verify

```sh
python3 -m unittest discover -s tests -v
"build/Batsad.app/Contents/MacOS/dot-progress" --layout-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --edit-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --dock-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --news-tests
"build/Batsad.app/Contents/MacOS/dot-progress" --self-test
```
