# Overleaf for KOReader

Read your Overleaf projects on your e-reader, and send the notes you make back
to Overleaf as comments or suggested edits.

- **Read:** your projects as PDFs, compiled by Overleaf.
- **Comment:** highlight text and add a note. It becomes a comment on the same
  words in the LaTeX source, where your co-authors see it.
- **Suggest edits:** they arrive as tracked changes, to accept or reject.
- **Discuss:** read your co-authors' comments on the PDF, reply and resolve.
- **Read without an account:** open a project by its sharing link.

| Comment on the PDF | Discuss | Suggest an edit |
|---|---|---|
| <img src="images/page.png" width="250" alt="A page of a paper with two highlights. One has a line under it: its note is not sent yet."> | <img src="images/thread.png" width="250" alt="A comment thread between two authors, with buttons to reply and resolve."> | <img src="images/suggest.png" width="250" alt="A dialog to change the LaTeX source of a highlighted sentence."> |

(The paper and its authors are invented.)

It works with overleaf.com, not with self-hosted servers. Overleaf has no public
API, so the plugin uses the same endpoints as its web editor, and a change on
Overleaf's side can break it.

## Getting started

1. [Install](#installing) the plugin and restart KOReader.
2. Open the top menu, go to **Tools → Overleaf → Connect → Connect from a
   computer or phone**, and follow the steps on the page it gives you. For your
   account you need a computer; see [Connecting](#connecting).
3. Your projects appear. Choose one; Overleaf compiles it and the PDF opens.
4. Select text and choose **Add comment**, or **Suggest edit** to propose
   a change.
5. With Wi-Fi on, each note is sent to Overleaf when you save it. If any are left
   when you close the PDF, the plugin asks whether to send them.

<img src="images/menu.png" width="250" alt="The Overleaf menu: Projects, Update PDF, Send 1 waiting note, Comments, Main LaTeX file and Settings.">

## Installing

With the [Storefront](https://github.com/ultimatejimmy/storefront.koplugin)
plugin, look for "overleaf". By hand:

1. Download **Source code (zip)** from the
   [latest release](https://github.com/MortenHannemose/overleaf.koplugin/releases/latest)
   and unpack it.
2. Inside is a folder named exactly `overleaf.koplugin`, with `main.lua` in it.
   Copy that one, not the outer folder with the version number, to KOReader's
   `plugins` folder on the device:

   | Device | Folder |
   |---|---|
   | Kindle | `koreader/plugins/` |
   | Kobo | `.adds/koreader/plugins/` (a hidden folder) |
   | PocketBook | `applications/koreader/plugins/` |
   | Android | `koreader/plugins/` |

3. Restart KOReader. The plugin is under **Tools → Overleaf** in the top menu.

Later versions install from the plugin itself: **Overleaf → Settings → Check for
updates**. Once a week it also checks by itself, and mentions an update only in
the Overleaf menu; you can turn that off there too.

## Connecting

There are two ways. You can use either or both.

| | Your account | A sharing link |
|---|---|---|
| Gives access to | all your projects | one project |
| Set up from | a computer | a computer or phone |
| Read the PDF | yes | yes |
| Send comments and suggested edits | yes, where you may comment | no |
| See and answer co-authors' comments | yes | no |

Choose **Overleaf → Connect → Connect from a computer or phone**. The reader
shows an address, and a QR code for it. Open that page on a computer or phone on
the same Wi-Fi network, and keep the reader's screen open meanwhile.

<img src="images/connect.png" width="250" alt="The connect screen on the reader, with an address to type on a computer and a QR code.">

**Your account.** Overleaf has no way for apps to log in, so the reader uses a
copy of the cookie that keeps your browser logged in. The page shows the steps
for your browser. In short: log in to overleaf.com, open the developer tools,
copy the value of the cookie `overleaf_session2`, and paste it on the page. Phone
browsers cannot show cookies, so this needs a computer.

**A sharing link.** Paste it on the page. The project's owner creates it on
overleaf.com under *Share*, by turning on link sharing and copying the view link.

You can also type either one on the reader. Once something is connected, all this
is under **Overleaf → Settings → Account and sharing links**.

### Staying connected

The reader shares your browser's login. Using Overleaf in either one keeps both
logged in; after 5 days without any use, Overleaf ends the login. Logging out in
that browser also disconnects the reader. The plugin does not interrupt your
reading for this: the Overleaf menu then shows **Login ended: connect again**, and
your notes stay on the reader.

### Keeping your account safe

The cookie gives full access to your Overleaf account.

- Connect at home, not on public Wi-Fi: the cookie goes from the computer to the
  reader unencrypted.
- It is stored in plain text on the reader, in `koreader/settings/overleaf.lua`.
  If you lose the reader, log out of Overleaf in the browser it came from.
- The plugin checks that it is really talking to Overleaf before it sends the
  cookie. This needs the right date and time on the reader.
- The page's address has a random code in it, and the page closes after 5 wrong
  attempts.

## Reading

**Projects** lists your projects and those added by sharing link. One you have
downloaded before opens at once, unless it has changed on Overleaf; then you are
asked whether to download the new version. PDFs are saved in the folder `Overleaf`
in your home folder, which you can change in the settings.

**Update PDF** downloads the latest version, and shows how old yours is.
Highlights belong to a place on the page and would be on the wrong text in a new
PDF, so the plugin first offers to send your unsent notes, and the new PDF starts
without the ones that are on Overleaf. Highlights without a note are removed too;
the plugin says so first. To have all open comments put on every new
PDF, yours included, turn on **Settings → Import comments with each download**.

**Main LaTeX file** chooses which `.tex` file is compiled for this reader, for
example a single-column version for a small screen. It changes nothing on Overleaf.

Papers are full of links that are easy to tap by accident, so a tap does not follow
them in Overleaf PDFs. To follow them, turn on **Settings → Follow links in Overleaf
PDFs**.

## Commenting and suggesting edits

- **Comment:** select text and choose **Add comment**. Overleaf has no highlights
  without a note, so the **Highlight** button is hidden in these PDFs.
- **Suggest an edit:** select text, choose **Suggest edit** and change it, or
  save it empty to suggest deleting the text. With Wi-Fi on you edit the LaTeX
  source, so markup and formulas are kept; without it, the text as in the PDF.
- **A single word:** in Overleaf PDFs, a long-press on a word opens this menu
  instead of the dictionary, which is in the menu.

A line under a highlight means that its note is not on Overleaf yet. **Settings →
Send notes** decides when notes are sent:

- **Automatically** (the default): in the background when you save a note, if
  Wi-Fi is on. You are only asked about notes that are still unsent when you
  close the PDF.
- **Ask when I close the PDF:** it also asks once when Wi-Fi comes on while you
  read the PDF.
- **Only when I choose:** with **Send notes** in the Overleaf menu.

The question on closing only comes right after closing, not another day, and you
are never asked while another book is open.

**After sending:** tap your comment to open its thread. Tap the line with your name
above anything you wrote there to change it on Overleaf too, or choose **Resolve**
when the comment is no longer needed. A suggested edit can be changed until it is
sent.

Suggested edits become tracked changes when the project has track changes (a paid
Overleaf feature), you may edit it, and the passage was matched exactly. Otherwise
they become comments saying "Suggested replacement: …". The plugin never changes
the source without track changes.

## Comments from Overleaf

Tap a comment on the PDF to see its thread, reply or resolve it. This works for
your own sent comments and for those of others.

- **Comments → List comments** shows the open comments as they are on Overleaf
  now, and can take you to their pages. Those whose words are not in your PDF are
  at the top, with their file and line. At the end are those on text that has
  been deleted on Overleaf.
- **Comments → Import Overleaf comments to PDF** puts them on the PDF as notes. In
  projects with many comments this can take a while; you can stop it.

Overleaf shows comments only to collaborators, so this needs your account.

## Projects you can only read

PDFs from a sharing link, or of a project you may not comment on, are like any
other book in KOReader: highlights and notes stay on the reader. To pass yours on
to the authors, use what KOReader has for that:

- **Highlights → Write highlights into PDF**, in the menu with the document's
  layout, puts them in the PDF file itself, which you can then copy from the
  folder `Overleaf` and send. Turn it on before you make them.
- **Tools → Export highlights and notes** makes a text of them.

**Update PDF** replaces the file and keeps your highlights where they were on the
page, so copy the file first if the authors need it.

If you connect an account later with which you can comment on the project, notes
you have made on its PDF count as unsent comments, and are sent as such.

## Gestures

Under **Taps and gestures** in KOReader you can assign gestures to: Overleaf
projects, Send notes to Overleaf, Update Overleaf PDF, List Overleaf comments,
and Import Overleaf comments to PDF.

## Known limitations

- You can replace a highlighted passage, but not edit the LaTeX source freely.
- Changing a suggested edit after it was sent does not change it on Overleaf.

## How notes find their place

The PDF and the LaTeX source read differently, so for each note:

1. SyncTeX, which is downloaded with the PDF, tells which file and line the highlight
   came from.
2. The plugin searches the current source for the highlighted words, allowing for
   line breaks, ligatures, hyphenation and LaTeX commands. Citations, references,
   formulas and your own macros may stand for any words. The words around the
   highlight tell repeated passages apart.
3. If the words are not found, the comment is attached to the nearest text or the
   whole line, and says which words it is about. The comment's thread tells you so.

The search uses the source as it is now, so notes also land correctly when others
have changed the file since your PDF was made.

LaTeX lists the files it reads, so the plugin knows which `.tex` files your PDF was
made from. It ignores the others, such as an old copy of a section: your passages are
not looked for there, and comments there are not listed. Files newer than the PDF do
count.

Importing works the other way around: the plugin searches the PDF for the
commented words, and asks Overleaf only about those it does not find. Then the
area Overleaf gives is highlighted, and the thread says so.

## Development

The code is split so that the network and matching code runs outside
KOReader:

- `ol/client.lua`: HTTP endpoints (login check, project list, compile, download, SyncTeX, comments)
- `ol/realtime.lua`: Overleaf's real-time channel (socket.io 0.9 over HTTP long-polling), used to read and change source text
- `ol/anchor.lua`: finds PDF text in the LaTeX source
- `ol/synctex.lua`: which source line a point of the PDF comes from
- `ol/feedback.lua`: turns notes into comments and edits
- `ol/comments.lua`: loads existing comments and finds them in the PDF
- `ol/browser.lua`: how to copy the login cookie in each browser
- `ol/pairing.lua`: the QR code and local web page for connecting
- `ol/notes.lua`: which highlights are notes, and which still have to be sent
- `ol/updater.lua`: finds and installs new releases of the plugin
- `main.lua`: menu, gestures and stored settings; adds the methods from `ol/app/`:
  - `session.lua`: the account and sharing links, and running network jobs
  - `projects.lua`: project list, compiling and downloading
  - `notes.lua`: making and sending notes
  - `comments.lua`: showing comments from Overleaf
  - `update.lua`: updating the plugin
  - `widgets.lua`: small UI helpers

Tests run with the `luajit` that ships with KOReader's Linux build, from
KOReader's directory:

```sh
./luajit /path/to/repo/tests/unit.lua /path/to/repo
./luajit /path/to/repo/tests/flow.lua /path/to/repo
./luajit /path/to/repo/tests/send.lua /path/to/repo
./luajit /path/to/repo/tests/live_read.lua /path/to/repo cookie.txt <project-id>
# Writes to the project. Use a throwaway project:
./luajit /path/to/repo/tests/live_write.lua /path/to/repo cookie.txt <project-id>
```

To release a version, set it in `overleaf.koplugin/ol/version.lua` and `_meta.lua`, commit and push,
then run `gh release create v<version> --notes "<what is new>"`. Readers show the
notes before updating.

## License

Copyright (C) 2026 Morten Hannemose. Licensed under the
[GNU Affero General Public License, version 3](LICENSE), like KOReader.
