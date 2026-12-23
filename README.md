<img src="docs/icon.png" width="96" alt="">

# Potion

A native Mac client for Notion. It reads and writes your real pages live, and is written in
[Blood](https://blood-lang.org).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/page-dark.png">
  <img alt="A page in Potion with a callout, two columns, a to-do list and a database" src="docs/page-light.png" width="860">
</picture>

Potion is not made by, endorsed by or connected to Notion. It uses the private web API that Notion's own
apps use, which isn't documented and can change without notice. **It edits your real pages**, so try it on
one that doesn't matter first.

## Next to Notion

<img alt="Launch until the page is filled in: Potion 0.27 s, Notion 2.0 s. Memory: 271 MB and 1,411 MB. App size: 7 MB and 489 MB." src="docs/benchmark.svg" width="860">

Shorter is better. Measured on one Mac, an M5 Pro, on December 23, 2026, against Notion 7.48.0.

- **Launch** is the median time until the page is filled in, read from screen recordings: five launches of
  each app, taking turns, on a quiet machine. Each app reopened its last page, and the pages weren't the same.
- **Memory** is the physical footprint of every process of each app, ten minutes after a launch.
- Neither app uses much of the processor when idle.

## What it does

- **Pages:** text and its styles, headings, lists, to-dos, toggles, callouts, columns, code, equations,
  simple tables, pictures, files, embeds and bookmarks. `/` and `@` menus, and blocks you can drag.
- **Databases:** table, board, gallery, list, calendar and timeline, with filters, sorting, groups,
  calculations, templates, rollups and formulas. Charts made in Notion are drawn too, but are made and set up
  there.
- **Around them:** tabs and windows, quick find (⌘K) that looks inside pages, macOS Spotlight indexing (with a
  switch in Settings) and `potion://page/<id>` links, find in page, comments, page history, backlinks, the Trash, and
  export to HTML, Markdown and PDF.
- **Quick capture:** ⌃⌥⌘N opens a small panel over any app while Potion runs. What you write goes to the end of
  a page, or into a database as a new row. **Settings > Preferences** changes the keys and where it goes.
- **Import:** Markdown, text, CSV and HTML files, folders of them, and Zip archives, such as Notion's own
  Markdown & CSV export. **File > Import…**, or drop them on a page in the sidebar.
- **Offline:** pages you can open are saved slowly in the background, and can be read and edited without a
  connection. Edits wait on disk and are sent in order later. Databases with more than 10,000 rows are only
  partly saved, and saving stops at 700 MB or when the disk is nearly full.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/board-dark.png">
  <img alt="A database in Potion shown as a board" src="docs/board-light.png" width="860">
</picture>

Some things aren't there: Notion AI, Notion's Home, making new buttons, and moving a page's cover. An
equation with a command Potion doesn't know, or in a table's cell, is shown as plain characters. Potion
shows or leaves alone what it can't edit, and **Open in Notion** in the `…` menu takes you there.

## Build

You need macOS 14 or later, the Xcode command line tools and [Blood](https://blood-lang.org) 0.0.19.

    sh scripts/bundle.sh          # makes build/Potion.app
    sh scripts/t.sh               # checks the code and runs every test

Open `build/Potion.app`, then choose **File > Sign In to Notion…**.

`sh scripts/release.sh` makes a zip to publish. Potion asks GitHub once a day whether a newer version has been
released, and shows where to download it. **Settings > Preferences** turns that off.

## Your account and your data

- **Signing in** happens on Notion's own page, in a window of Potion's. The session stays in this app's web
  data on your Mac. The Notion app's login is never read. Potion has no server and collects nothing.
- **The Notion app's records**, if you have it, are read so that pages show at once. They are only opened
  read-only, and Potion works without them.
- **What Potion keeps** is in `~/Library/Application Support/Potion`: pages made only on this Mac, edits that
  wait to be sent, and the offline copy. **File > Offline Copy…** shows, pauses or clears the copy.
- **Edits** go out as small changes to single blocks, rows and columns. When the same words were changed here
  and in Notion, Notion's version stays, yours is kept, and **Review changes** lets you choose.

Notion has no way to say "only if nobody changed it since", so a change made elsewhere in the instant between
Potion's check and its save can be written over. For the settings of views and columns, the later change wins.

## More

[docs/code.md](docs/code.md) says where things are, how to draw the app without opening it, and how to time it.

Potion began from the idea of [Runtion](https://github.com/lassejlv/runtion). None of its code or artwork is
used here.

## Licence

[MIT](LICENSE). The emoji names come from Unicode; see [NOTICES.md](NOTICES.md).
