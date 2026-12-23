# Potion

A native Mac client for Notion that reads and writes your pages live, written in
[Blood](https://blood-lang.org). It is a from-scratch take on the idea of
[Runtion](https://github.com/lassejlv/runtion); none of Runtion's code or artwork is used.

## Build

Needs Blood 0.0.19, the Xcode command line tools, and macOS 14 or later.

    sh scripts/bundle.sh      # makes build/Potion.app
    sh scripts/t.sh           # checks and runs every test

    build/potion --snap "page:Title" out.png [dark]          # draws one of your Notion pages
    POTION_HOME=/tmp/r POTION_TRACE=1 POTION_BENCH=1 build/potion   # times it on your pages, changing nothing

## Your notes

Notes live in `~/Library/Application Support/Potion`. A note is a Markdown file, a database is a
JSON file, and deleted ones wait in `Recently Deleted`. Set `POTION_HOME` to use another folder.

## Notion

Potion reads and writes your Notion pages in place; nothing is imported. The list is filled from the
Notion app's records in `~/Library/Application Support/Notion/notion.db`, which is only opened
read-only, and from Notion's servers.

**File > Sign In to Notion…** gives Potion a session of its own, for Notion's private web API. The
Notion app's own login is never read. Edits are sent as small changes to single blocks, rows and
columns, and wait in `.notion.json` in the notes folder when there is no connection. The open page is
read again every ten seconds.

Every kind of property can be read, and all but files, places and buttons can be edited, in the table
and at the top of a row's page. Not editable here: files in a property, places, buttons, and formulas that
use Notion's newer pieces. They are shown or left alone, and
**Open in Notion** in the … menu takes you there. Emptying the Trash has to be done in Notion.

**Without a connection.** Potion slowly saves every page and database row you can open in `.offline` in the
notes folder, readable only by you: text and records up to 700 MB, and pictures of up to 1 MB each, up to
300 MB. It is a cache, not a second set of notes: Notion stays the truth. It stops while less than 2 GB is
free, and leaves out new pictures under 5 GB. **File > Offline Copy…** shows how far it is, and pauses or clears it. With it every page opens and
can be edited offline, and quick find (⌘K) looks inside all of them.

Edits and files wait on disk, in `.notion.json` and `.uploads`, and go to Notion in order when there is a
connection, also after a quit or a crash. Changes to different words of a line are put together. When
the same words, or the same choice in a column, were changed in both places, Notion keeps its version,
yours is kept here, and **Review changes** in the toolbar lets you keep yours, Notion's or both. What Notion
refuses for good is put in a `.refused-….json` file rather than thrown away.

Notion has no way to say "only if nobody changed it since", so a change made elsewhere in the tenth of a
second between Potion's check and its save can still be written over. The settings of views and columns
aren't compared: there the later change wins.

Neither the file nor the private API is documented by Notion, so an update could break this.

## Where things are

| File | What it does |
| --- | --- |
| `src/doc.blood`, `src/md.blood` | The text being edited; reading and writing Markdown |
| `src/table.blood`, `src/grid.blood` | Databases; the table and board on screen |
| `src/store.blood` | The notes folder |
| `src/notion.blood` | Reading Notion's records |
| `src/shape.blood`, `src/emoji.blood` | Columns, callouts, toggles and tables in a page; finding emoji |
| `src/props.blood`, `src/moment.blood`, `src/figures.blood` | What each kind of property is; dates; numbers and calculations |
| `src/columns.blood`, `src/base.blood` | Changing columns and choices; changing any database, open or not, with Undo |
| `src/reckon.blood`, `src/formula.blood`, `src/arith.blood`, `src/pattern.blood`, `src/recipe.blood` | Working out rollups and formulas, and how they are written down |
| `src/dbread.blood`, `src/dbpush.blood` | Reading a database's properties; turning edits to them into Notion's operations |
| `src/values.blood` | Drawing a property's value |
| `src/pop.blood`, `src/poplines.blood`, `src/days.blood`, `src/popview.blood` | The lists and calendar that edit a property |
| `src/panel.blood`, `src/panelview.blood` | The properties at the top of a row's page |
| `src/drive.blood`, `src/sample.blood` | Playing clicks and keys from a script; the sample database for tests and pictures |
| `src/bench.blood` | Timing |
| `src/push.blood` | Turning an edit into Notion's operations |
| `src/sync.blood` | Talking to Notion's servers |
| `src/copy.blood`, `src/apply.blood`, `mac/copy.m` | The offline copy; showing edits that wait as if they had arrived; its SQLite file |
| `src/queue.blood`, `src/uploads.blood` | What waits to be sent, kept on disk; files on their way |
| `src/clash.blood`, `src/merge.blood`, `src/review.blood` | Changes made in two places: putting them together, or choosing |
| `src/quick.blood`, `src/inside.blood`, `src/jump.blood` | Quick find; words inside pages; going to the line |
| `src/app.blood`, `src/view.blood` | What each click and key does; drawing |
| `mac/shell.m` | Menus, dialogs, clipboard and reading SQLite |

`scripts/shots.sh DIR note board:dark "rich@306,160>430,175"` draws scenes to PNGs without opening a
window, making any clicks or drags after the `@` first.
