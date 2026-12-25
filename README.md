# Overleaf for KOReader

A KOReader plugin that downloads Overleaf projects as PDFs and sends the notes
you make while reading back to Overleaf as comments or suggested edits.

Overleaf has no public API. The plugin uses the same endpoints as the Overleaf
web editor, so a change on Overleaf's side can break it.

## Installing

Copy the `overleaf.koplugin` folder into KOReader's `plugins` folder on the
device (on a Kindle: `koreader/plugins/`), then restart KOReader. The plugin
appears under **Tools → Overleaf** in the top menu.

## Updating

**Overleaf → Settings → Check for updates** gets the newest release from
GitHub, after showing what is new. Every file is checked before the old version
is replaced, and the old version is kept next to it as `overleaf.koplugin.old`.
KOReader then has to restart. Once a week the plugin looks for a new version by
itself when Wi-Fi is on; it only says so in the Overleaf menu, and this can be
turned off in the same settings.

## Connecting

There are two ways to connect. You can use either one or both.

| | Sharing link | Your account |
|---|---|---|
| Gives access to | one project | all your projects |
| Set up from | a computer or phone | a computer |
| Read the PDF | yes | yes |
| See collaborators' comments | no | yes |
| Export notes to send yourself | yes | if you cannot comment on the project |
| Send notes as comments and suggested edits | no | yes |

Use **Overleaf → Connect → Connect from a computer or phone** (once something
is connected, this is under **Overleaf → Settings → Account**). The reader shows
an address and a QR code for it, and serves a page there while that screen is
open. The computer or phone has to be on the same Wi-Fi network.

- **Sharing link:** open the address, or scan the code with your phone, and
  paste the link. The
  project owner creates it on overleaf.com under *Share*, by turning on link
  sharing and copying the view link
  (`https://www.overleaf.com/project/<id>/share#<token>`).
- **Your account:** Overleaf has no way for apps to log in. Its login page
  uses reCAPTCHA, and many people log in with Google or their institution.
  So the reader uses a copy of your browser's login cookie, and phone
  browsers cannot show that. Open the address on a computer instead; the page
  shows the steps for the browser you use:
  1. Log in to overleaf.com as you normally do, if you are not already.
  2. Open the developer tools (F12, or Cmd+Option+I on a Mac) and choose
     *Application* (Chrome, Edge) or *Storage* (Firefox, Safari). Under
     *Cookies → https://www.overleaf.com*, copy the value of
     `overleaf_session2`.
  3. Paste it on the page and send it.

  *Copy as cURL* on a request to overleaf.com in the *Network* tab works too.

  The reader then shares that browser's login, so using Overleaf in either
  one keeps both logged in. Logging out in the browser disconnects the reader.

You can also type a link or cookie on the reader with **Type a sharing link
or login cookie**.

Overleaf ends a login after 5 days without use. The plugin uses it whenever
the reader's Wi-Fi is on, and using Overleaf in the browser counts too. When it does end, the plugin does not interrupt your
reading: it says so, and offers to connect again, the next time you use it for
something that needs the login. Until then it stops offering to send notes and
sending them automatically, and the Overleaf menu shows "Login ended: connect again". Your notes
stay on the reader.

The login gives full access to your Overleaf account, so keep in mind:

- It is stored in plain text in `koreader/settings/overleaf.lua`.
- It travels unencrypted over your Wi-Fi from the computer to the reader.
  Only connect on a network you trust.
- The page's address ends in a random 4-character code, which keeps others
  on the network out. After 5 wrong addresses the page closes, and opening it
  again gives a new code.
- **Settings → Account** removes it from the device. Logging out in the browser
  it came from ends it.

## Reading

**Overleaf → Projects** lists your projects and the ones added by sharing
link. The last known list is shown at once and refreshed while you look at it. Choosing a project you have already downloaded opens your copy. If
Overleaf reports changes since that copy (the list shows "changed on Overleaf"), you are
asked whether to download the latest version first. Projects you have not
downloaded yet are compiled on Overleaf (tap **Stop** if it takes too long) and saved in the download folder (by
default `Overleaf/` in your home folder).

**Update PDF** downloads the latest version from inside the reader.
Because highlights are stored as positions on the page, they would sit on
the wrong text in a changed PDF, so updating offers to send unsent notes first
and takes everything that is already on Overleaf off the PDF. The new PDF is
then either:

- **clean** (the default), or
- **the same as Overleaf**, with all open comments, yours included, when
  **Settings → Import comments with each download** is on.

**Main LaTeX file** in the menu (while the PDF is open) chooses which `.tex` file the reader builds, for
example a single-column version that reads better on a small screen. By
default it builds the same file as the Overleaf editor. The choice is kept
on the reader only and does not change the project on Overleaf. Choosing a
file downloads a new PDF built from it.

**Tip:** papers are full of links (citations, references, figures), which
are easy to tap by accident while highlighting. KOReader's own settings
under **Settings (gear icon) → Taps and gestures → Links** let you turn off *Tap to follow links*. These settings apply
to all books, not just Overleaf PDFs.

## Giving feedback

- **Comments:** highlight text and add a note the normal KOReader way.
- **Suggested edits:** highlight text and choose **Suggest edit (Overleaf)**
  in the highlight menu, then type the replacement. With Wi-Fi on, you edit
  the passage's LaTeX source, so markup such as `\emph{…}` and math are kept
  and can be changed too; this takes a moment to fetch. Without Wi-Fi you
  edit the text as shown in the PDF, and the dialog says why.
  **Suggest deletion** suggests removing the passage. Tap the highlight to
  change the suggestion until it is sent.
- **Single words:** in Overleaf PDFs, a long-press on one word opens the
  highlight menu instead of the dictionary, so you can comment on it. The
  dictionary is in that menu. Turn this off under **Settings → Show highlight
  menu for single words**.

**Settings → Send notes** decides when your notes go to Overleaf:

- **Ask when I close the PDF** (the default): the plugin also asks when Wi-Fi
  comes on while you read the PDF (once), but never while another book is open.
- **Automatically**: each note is sent in the background as soon as you save
  it, if Wi-Fi is on, so you can keep reading while it goes out. It never turns
  Wi-Fi on. If notes are still unsent when you close the PDF, for example
  because Wi-Fi is off, the plugin asks whether to send them; otherwise they are
  sent the next time you have that PDF open with Wi-Fi on. If you close the PDF while a note is still
  being sent, the plugin finishes sending it first.
- **Only when I choose**: notes stay on the reader until you send them.

The question on closing only comes right after closing, not when you pick up
the reader again another day.

**Overleaf → Send notes** sends them at any time. With automatic sending, it
is only in the menu when notes are waiting. Unsent notes have a line under
their highlight; it goes away once they are sent.

If you change the note of a comment you already sent, the comment on
Overleaf is changed to match: the note gets a line under it again until the
change is sent. This works for comments only; changing the replacement of a
sent suggested edit does not change it on Overleaf.

Tapping any comment that is on Overleaf shows its thread, whether you or
someone else wrote it, and looks for new replies in the background when Wi-Fi
is on. On your own comments, **Edit or delete my note** opens KOReader's own
window. If you remove a note that is on Overleaf, the plugin asks whether
to resolve the comment there too; without a connection it is only removed here.

Each note is placed in the LaTeX source like this:

1. Overleaf's SyncTeX tells the plugin which file and line the highlight came from.
2. The plugin searches that area of the current source for the highlighted
   text, allowing for line breaks, ligatures, hyphenation and LaTeX commands
   such as `\emph{...}`. Citations, references, formulas and your own macros
   (`\cite`, `\cref`, `$x^2$`, `\ourmethod`) read differently in the PDF, so
   they may stand for any words there. The words around the highlight tell
   repeated passages apart.
3. If the text cannot be found, the comment is attached to the whole line and
   starts with the highlighted words.

The search runs on the source as it is now, so a note still lands on the
right words when collaborators have changed the file since your PDF was
compiled. The SyncTeX line comes from your (older) PDF and is only used to
choose between repeated passages and for the whole-line fallback.

When you send notes yourself, the report names those that could not be matched
word for word. Their threads say so too, also after automatic sending. A suggested edit is sent as a tracked change, which collaborators can
accept or reject, when you have edit access, the project has track changes (a
paid Overleaf feature) and the passage matched exactly (for a suggestion made on the LaTeX source:
the source has not changed since). Otherwise it is
posted as a comment saying "Suggested replacement: …". The plugin never
changes the source without track changes.

Notes that could not be sent stay on the reader and are retried next time.

**Export notes** is in the menu for projects you cannot comment on, for example
when you review a paper with only a sharing link. It lists every note with the
LaTeX file and line it refers to (found the same way as above), the page,
the highlighted text and your note or suggested replacement. The reader
shows a QR code; on the phone you can copy the list, download it or start an
email with it. It is also saved as a text file next to the PDF. Without a
connection to Overleaf the list gives page numbers only, and the reader says
why.

**Comments → List comments** lists the project's open comments in page order, as they are on Overleaf now. Those whose
words are not in your PDF are marked "not found in PDF". Opening one
shows the thread; **Show on p. N** turns to that page and marks the commented
words; you can also reply or resolve. If a reply cannot be sent, its text stays
in the dialog so you can try again. Overleaf shows comments only to
collaborators, so this and **Comments → Import Overleaf comments to PDF** need your account.

**Comments → Import Overleaf comments to PDF** downloads all open comments, yours included, and shows them on the PDF itself,
as normal highlighted notes; tap one to read the thread, reply or resolve it. To fetch them
every time a PDF is downloaded or updated, turn on **Settings → Import comments with each download**. Fetching reads the LaTeX files that have
comments. The plugin then searches the PDF for each one, and asks Overleaf
only about those it does not find. The message
shows how far it has come; tap it to stop
(a new PDF is still kept). When the words are not found (for example in a
formula), the area Overleaf gives for that line is highlighted instead, and
the thread says so. Comments without any place in this PDF are left out; they
are still listed under **List comments**. Comments
shown this way are never sent back or exported. Deleting one on the reader asks
whether to resolve it on Overleaf too; otherwise it returns with the next fetch.

## Gestures

**Overleaf projects**, **Send notes to Overleaf**, **Update Overleaf PDF**,
**List Overleaf comments**, **Import Overleaf comments to PDF** and **Export notes on
Overleaf PDF** can be
assigned to gestures under KOReader's gesture settings.

## Development

The code is split so that the network and matching code runs outside
KOReader:

- `ol/client.lua`: HTTP endpoints (login check, project list, compile, download, SyncTeX, comments)
- `ol/realtime.lua`: Overleaf's real-time channel (socket.io 0.9 over HTTP long-polling), used to read and change source text
- `ol/anchor.lua`: finds PDF text in the LaTeX source
- `ol/feedback.lua`: turns notes into comments and edits
- `ol/comments.lua`: loads existing comments and finds them in the PDF
- `ol/browser.lua`: how to copy the login cookie in each browser
- `ol/pairing.lua`: the QR code and local web page, for connecting and for exporting notes
- `ol/notes.lua`: which highlights are notes, and which still have to be sent
- `ol/updater.lua`: finds and installs new releases of the plugin
- `main.lua`: menu, gestures and stored settings; adds the methods from `ol/app/`:
  - `session.lua`: the account and sharing links, and running network jobs
  - `projects.lua`: project list, compiling and downloading
  - `notes.lua`: making, sending and exporting notes
  - `comments.lua`: showing comments from Overleaf
  - `update.lua`: updating the plugin
  - `widgets.lua`: small UI helpers

Tests run with the `luajit` that ships with KOReader's Linux build, from
KOReader's directory:

```sh
./luajit /path/to/repo/tests/unit.lua /path/to/repo
./luajit /path/to/repo/tests/flow.lua /path/to/repo
./luajit /path/to/repo/tests/live_read.lua /path/to/repo cookie.txt <project-id>
# Writes to the project. Use a throwaway project:
./luajit /path/to/repo/tests/live_write.lua /path/to/repo cookie.txt <project-id>
```

To release a version, set it in `overleaf.koplugin/ol/version.lua` and `_meta.lua`, commit and push,
then run `gh release create v<version> --notes "<what is new>"`. Readers show the
notes before updating.

## Known limitations

- In testing, an emoji inserted through the plugin was stored by Overleaf as
  `��`. Avoid emoji and other characters outside the Basic Multilingual Plane
  in suggested edits.
- Free-form editing of the LaTeX source is not supported, only replacing a
  highlighted passage.
- Only overleaf.com is supported, not self-hosted Overleaf servers.

## License

Copyright (C) 2026 Morten Hannemose. Licensed under the
[GNU Affero General Public License, version 3](LICENSE), like KOReader.
