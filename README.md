# dot Progress

Native Hebrew/RTL task, project and news dashboard for Apple Silicon Macs. The regular macOS window supports snapping and tiling. All task lists are shown, with foldable cards, and the app rereads local status and news every five seconds.

## Run the demo

Requires macOS 26 or newer and Apple Command Line Tools. Run from this checkout:

```sh
bash scripts/build.sh
test -e status.json || cp initial-snapshot.json status.json
open "build/dot Progress.app"
```

The top toolbar sits inside the scroll area and can dock the board to the right edge. The green window button offers native tiling. Use the arrow in a card header to fold or expand it.

The tracked sample is synthetic. Personal tasks, status files, backups, layouts, edit queues, logs and credentials do not belong in Git. The app does not contact cloud services. For optional Page import/edit reconciliation using an authorized external connector, see [PAGE_SYNC.md](PAGE_SYNC.md). Local file refresh does not push data from the cloud.

## Verify

```sh
python3 -m unittest discover -s tests -v
"build/dot Progress.app/Contents/MacOS/dot-progress" --layout-tests
"build/dot Progress.app/Contents/MacOS/dot-progress" --edit-tests
"build/dot Progress.app/Contents/MacOS/dot-progress" --self-test
```
