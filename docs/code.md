# Where things are

Messages change the state in `app.blood`; `view.blood` draws it. An edit goes from `doc.blood` or `base.blood`
through `push.blood` or `dbpush.blood`, which work out Notion's operations, to `queue.blood` and `sync.blood`,
which send them. What Notion says comes back through `sync.blood` and `live.blood` into `notion.blood`.

| File | What it is |
| --- | --- |
| `src/alter.blood` | Changes to a database's views. |
| `src/app.blood` | What is on screen, and what every message does to it. |
| `src/apply.blood` | Notion's operations, done here. |
| `src/arith.blood` | The few sums formulas need that the language doesn't come with. |
| `src/around.blood` | Everything around a page. |
| `src/around_view.blood` | The part of the view around a page. |
| `src/base.blood` | The databases behind what is open. |
| `src/behind.blood` | The rows behind a bar, a point or a slice of a chart. |
| `src/bench.blood` | Times this app's own steps on your real pages. |
| `src/bin.blood` | The Trash. |
| `src/bin_view.blood` | How the Trash looks. |
| `src/blocks.blood` | What the pointer, keys and menus do to blocks. |
| `src/bring.blood` | Importing: what someone chose is made in Notion a few pages at a time, and goes on after a restart. |
| `src/bring_plan.blood` | Works out which pages and databases files and folders make, before anything is sent. |
| `src/bring_view.blood` | The question before an import, and the card that tells how far it is. |
| `src/buttons.blood` | Buttons in pages and in databases. |
| `src/capture.blood` | Quick capture: what its panel offers, and what is sent where. |
| `src/chart.blood` | What a chart view asks for, and the numbers that answer it. |
| `src/chart_view.blood` | Draws a chart. |
| `src/charted.blood` | A made-up database with charts of every kind, to look at and to test with. |
| `src/clash.blood` | Changes made to the same thing both here and in Notion. |
| `src/cmd.blood` | Everything a menu, shortcut or button can ask for, by number, and the menus that list them. |
| `src/code.blood` | Finds the words, strings, numbers and comments in code, to colour them. |
| `src/columns.blood` | Changes to a database's columns and choices. |
| `src/copy.blood` | The offline copy. |
| `src/csv.blood` | Reads comma separated files, and guesses what each column holds. |
| `src/days.blood` | The calendar a date is picked from. |
| `src/dbpush.blood` | What to tell Notion after a change to a database. |
| `src/dbread.blood` | Reads a database out of Notion's records. |
| `src/desk.blood` | The databases on screen. |
| `src/doc.blood` | The note a person is editing. |
| `src/doc_talk.blood` | Comments in the text. |
| `src/draft.blood` | What a file from elsewhere becomes, before it is a page. |
| `src/drive.blood` | Plays clicks and keys from a script on the sample database or on records from a file, the way a person would make them. |
| `src/emoji.blood` | Which characters people see as little pictures. |
| `src/emojis.blood` | Every emoji the Mac draws, in Unicode's order, with its name to search by. |
| `src/extras.blood` | Draws what a page has beside its words. |
| `src/face.blood` | A database laid out in one of its views. |
| `src/field.blood` | One line of editable text, for table cells and names. |
| `src/figures.blood` | Numbers the way Notion writes them, and what the line under a table works out. |
| `src/formula.blood` | Notion's formula language. |
| `src/grid.blood` | A database on screen. |
| `src/html.blood` | A page as one web page of its own, for sharing outside Notion and for printing to PDF. |
| `src/inside.blood` | Quick find's lines from inside pages. |
| `src/jobs.blood` | A small made-up workspace as Notion's servers would send it. |
| `src/jump.blood` | The way from a search result to its place in the page. |
| `src/keys.blood` | Shortcuts. |
| `src/labels.blood` | What the buttons drawn by hand in a page and its databases are called when the pointer rests on them. |
| `src/layout.blood` | Where every line and run of a note goes, and which character is under a point. |
| `src/letters.blood` | The words of a file, whatever way its letters are written. |
| `src/live.blood` | Hears of changes the moment they are made in Notion, and makes sure a save never overwrites one. |
| `src/mac.blood` | The Mac beyond the toolkit. |
| `src/main.blood` | Starting up, and the loop. |
| `src/md.blood` | Notes on disk and on the clipboard are Markdown. |
| `src/md_typed.blood` | Reads what is typed in the quick capture panel, with the editor's shortcuts. |
| `src/mdfile.blood` | Reads Markdown and text files from elsewhere. |
| `src/menus.blood` | The commands and menus for blocks. |
| `src/merge.blood` | Puts together two people's changes to one piece of text, so that neither's words are lost. |
| `src/moment.blood` | A date the way Notion keeps one. |
| `src/nest.blood` | Edits that change which block is inside which. |
| `src/newpage.blood` | What to tell Notion to make pages, tables and rows with everything in them. |
| `src/notion.blood` | Turns Notion's records into notes. |
| `src/notion_templates.blood` | What Notion's records say about the templates of a database. |
| `src/page.blood` | What the … menu does to a page. |
| `src/page_view.blood` | The card with facts about a page, its old versions, and the line with links to it. |
| `src/pane.blood` | Draws databases in their views, filling the window or inside a page. |
| `src/panel.blood` | A database row's properties, between the name of its page and what is written on it. |
| `src/panelview.blood` | Draws the properties at the top of a row's page. |
| `src/panes.blood` | Several windows on one library, one queue and one connection. |
| `src/past.blood` | Old versions of a page, and the pages that link to one, out of Notion's answers. |
| `src/pattern.blood` | The part of regular expressions people use in formulas. |
| `src/people.blood` | Who is in a workspace, only to be looked at. |
| `src/picker.blood` | The panel that asks for one thing. |
| `src/plot.blood` | Where everything in a chart goes. |
| `src/pop.blood` | The list that opens over a page to pick or set something of a database. |
| `src/poplines.blood` | What each list of the popover has in it. |
| `src/popview.blood` | Draws the lists and the calendar of `pop.blood`. |
| `src/props.blood` | What the values of a database's columns look like, and how Notion writes them. |
| `src/push.blood` | Works out what to tell Notion after an edit. |
| `src/push_capture.blood` | The operations that add something to a page or database without knowing what is in it. |
| `src/push_page.blood` | The operations behind the page menu. |
| `src/push_side.blood` | The operations behind dragging pages in the sidebar, as Notion's own app sends them. |
| `src/push_talk.blood` | The operations behind comments. |
| `src/push_templates.blood` | The operations behind database templates. |
| `src/queue.blood` | What waits to be sent. |
| `src/quick.blood` | Quick find. |
| `src/recipe.blood` | What a formula or a rollup is worked out from, between how Notion keeps it and how it is typed. |
| `src/recipes.blood` | What a Notion button does, worked out before anything is done. |
| `src/reckon.blood` | Works out the columns Notion works out. |
| `src/review.blood` | The panel for choosing between what was changed here and in Notion, and the card on the offline copy. |
| `src/review_view.blood` | The panel for choosing between two versions of a change, and the card on the offline copy. |
| `src/sample.blood` | A made-up database with one column of every type, to look at and to test with. |
| `src/seek.blood` | Find in page. |
| `src/settings.blood` | Settings. |
| `src/settings_view.blood` | How the settings look. |
| `src/shape.blood` | Works out how much room each block of a page has. |
| `src/showcase.blood` | A made-up page in a made-up workspace with every kind of block, for tests and snapshots. |
| `src/side.blood` | The sidebar under the pointer. |
| `src/side_view.blood` | The rows of the sidebar and its edge, hover labels, and the card that shows a page. |
| `src/snap.blood` | Draws one scene to a picture without opening a window, to check how things look. |
| `src/spotlight.blood` | Decides which pages go into macOS Spotlight, keeps the index private, and opens Spotlight and `potion://page/<id>` links. |
| `src/store.blood` | The notes folder. |
| `src/strip.blood` | Tabs along the top, and the pages each has been to. |
| `src/sums.blood` | Equations as pictures. |
| `src/sync.blood` | Keeps this app and Notion the same. |
| `src/table.blood` | Databases. |
| `src/tabs.blood` | The tabs of a database and the menus behind its buttons. |
| `src/talk.blood` | The comments beside a page. |
| `src/talk_view.blood` | The part of the view with the comments beside a page. |
| `src/talks.blood` | Comments as Notion keeps them. |
| `src/templates.blood` | Templates of a database. |
| `src/tex.blood` | Formulas as plain characters, for where they can't be drawn. |
| `src/theme.blood` | Colours, after Notion in light and dark. |
| `src/tips.blood` | Hover labels, and the card that shows a page before it is opened. |
| `src/tour.blood` | A small made-up workspace that looks lived in, for the pictures in the README. |
| `src/tree.blood` | A piece of JSON held whole, so a view's settings can be changed without losing the ones this app doesn't know. |
| `src/update.blood` | Update checks against GitHub Releases, version comparison, and safe installation guards. |
| `src/update_view.blood` | The small notice shown when a newer version is available. |
| `src/uploads.blood` | Sends pictures and files to Notion. |
| `src/values.blood` | Draws one value of a database the way Notion does, for tables, cards and the top of a row's page. |
| `src/view.blood` | Draws the window from the state. |
| `src/views.blood` | A database's views. |
| `src/webpage.blood` | Reads HTML files. |
| `src/welcome.blood` | What someone sees the first time they open Potion. |
| `src/when.blood` | Dates the way Apple Notes writes them. |
| `src/windows.blood` | The windows on the screen, one turn of the loop at a time, and the pictures each holds. |
| `mac/shell.m` | Menus, dialogs, the clipboard, signing in, requests, pictures, reading SQLite. |
| `mac/live.m` | The socket that says what changed. |
| `mac/math.m` | Reads, sets and draws equations. |
| `mac/capture.m` | The quick capture panel, and the keys that open it from any app. |
| `mac/copy.m` | The offline copy's SQLite file and pictures. |
| `mac/pdf.m` | Printing a page to PDF. |
| `mac/spotlight.m` | Core Spotlight indexing and AppKit hooks for Spotlight results and `potion://` links. |
| `mac/update.m` | Asks GitHub which version is newest. |
| `mac/bring.m` | Choosing files to import, their encodings, and unpacking Zip archives. |

Tests are in the `src/*_tests.blood` files. They use made-up pages and never reach the network.

# Drawing without a window

    build/potion --snap tour out.png            # a made-up page
    build/potion --snap "tour board" out.png dark
    build/potion --snap "page:Title" out.png    # one of your own pages
    build/potion --snap "windows tour" out.png  # in two windows, the other as out.png.behind.png

A scene can end in clicks and drags: `board@400,130>700,130`. `scripts/shots.sh DIR SCENE…` builds and then
draws several at once. The other scenes are listed in `src/snap.blood`.

`--snap quiet out.png` reads all your pages and says what saving them untouched would send to Notion. It
should be nothing, and it sends nothing.

# Settings for development

| Variable | What it does |
| --- | --- |
| `POTION_HOME` | Keeps Potion's files in another folder. |
| `POTION_TRACE=1` | Says how long each step of starting up takes. |
| `POTION_BENCH=1` | With the other two, times Potion on your own pages and quits. Nothing is changed. |
