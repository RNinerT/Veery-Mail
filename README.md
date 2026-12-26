# Veery Mail

Veery Mail is an independent native macOS email client for Fastmail accounts. It connects directly to Fastmail using the standard JMAP protocol.

Veery Mail is developed independently and has no affiliation with or endorsement from Fastmail. Fastmail is a trademark and service mark of Fastmail Pty Ltd.

- SwiftUI with small AppKit/WebKit pieces. One third-party dependency: [Sparkle](https://sparkle-project.org), the standard updater for Mac apps, used only by the signed download.
- macOS 14 (Sonoma) or later. Builds with Swift 5.10 (Xcode 15.3 or later).

## Why JMAP makes it fast

| What | How |
| --- | --- |
| One round trip per action | Method calls are batched and chained with back-references. For example, `Email/query` and `Email/get` go in one request, and so do `Thread/get` and `Email/get` with the bodies. |
| Instant push | JMAP EventSource (server-sent events). There is no IMAP IDLE connection per folder and no polling. Bursts of events are combined into one sync. |
| Delta sync | `Email/changes` updates only the rows that changed. If the server can't compute changes, it falls back to a full re-query. |
| Instant launch | Mailboxes and list headers are cached as JSON in `~/Library/Application Support/Veery Mail`. The window draws from the cache before the network answers. |
| Small payloads | The list fetches only header properties. Bodies load when you open a conversation. The next two conversations are prefetched so J/K feels instant. Up to 40 threads are kept in memory. |
| Optimistic UI | Archive, delete, read and flag change the UI first, then sync in the background. If the server call fails, the change is rolled back. |

## Features

These come from looking at what Apple Mail, Mimestream, Spark, Airmail, MailMate and Superhuman do well. Each is adapted to Fastmail.

**Design** (tokens in `Sources/VeeryMail/Views/Theme.swift`; review mockups in `docs/design/`)
- Two color schemes (Settings → General → Appearance). **Mac**, the default, uses the standard macOS window, list and selection colors with your system accent color, a white reading page and orange flags, like Mail. **Veery** is an editorial look: ink-blue navigation, a warm paper reader and a copper accent. Both follow your Mac's light or dark setting by default (or choose one). In dark mode the reading page is dark, so it isn't the brightest thing on screen at night; Settings can switch it to a light page.
- Mail is set in a serif font (New York) by default, in the reader and the message list. Settings → General → Reading font switches to sans-serif (San Francisco).
- **Top row**: the sidebar button, Settings and a **Compose** button on the left, the Mail / Contacts / Calendar switch in the centre, and Reply, Forward, Archive, Trash and the search field on the right. Snooze, Flag / Unflag, Reply All and the rest are in the Message menu, the right-click menu and on single keys (S flags or unflags; unflagging clears every flag in the conversation). Click the flag on a message in the reader to unflag it. With several rows selected the list header shows "N selected".
- **Sidebar**, borrowing ideas from weather apps such as Acme Weather and Dark Sky:
  - **Inbox summary card** (hide it under Settings → Summary Card): the unread count as a large numeral, the number of new messages in the last 7 days with the change from the 7 days before ("▲ 12%"), and a bar for each day this week beside the same weekday last week, with today in the accent color. Hover a day for exact numbers. Counts come from one request of server totals, so no mail is downloaded for them.
  - A visible switch for new-mail alerts.
  - **Up to three extra stats** of your choice (Settings → Summary Card):
    - Oldest unread
    - Streak (days the Inbox reached your target)
    - Waiting on replies
    - Reply debt (read but not answered)
    - Typical response time (this week vs last)
    - Trackers blocked this week
    - Busiest hours
    - Scheduled and snoozed
    - Top senders today, with one-click Archive or Unsubscribe
    - Mail load by folder

    Only the stats you choose are fetched. The streak and tracker counts are kept on your Mac and count only while Veery Mail is running.
  - Favorites, then Archive / Spam / Trash, then a collapsible Folders section in alphabetical order ("_" names first, then numbers by value, then letters). Fastmail's Scheduled folder appears there only while it holds scheduled mail.
  - Folders holding unread mail get a thin intensity bar in the accent color, scaled to the busiest folder.
  - Counts sit on the trailing edge, and long names truncate with the full name on hover.
  - An "Updated just now" status sits at the bottom.
- **Inbox**: every row uses one grid. The first line has the sender and the time, the second the subject with reserved slots for the attachment and flag icons, and then one preview line by default.
  - Unread mail has a dot and heavier text. A tinted background for unread rows is available under Settings → Message List.
  - The open conversation has an accent-colored tint and edge.
  - Multi-selected rows, the keyboard cursor and hover each look different.
  - Day labels scroll with the rows, so keyboard navigation always brings the whole row into view.
- **Reader**: one continuous sheet.
  - The subject is set in New York and wraps naturally. Sender, recipients and time share its left edge.
  - Plain text keeps a comfortable line length.
  - Simple HTML mail blends into the sheet. Designed mail keeps its own page and is scaled down to fit when it is wider than the reader.
  - Attachments wrap inside the reader.
- **Clean sender names**: relays such as SimpleLogin rewrite senders as "Jane Doe - jane at example.com". Veery Mail shows "Jane Doe", and the real addresses appear on hover. Sent and Drafts show who the message is to.
- **Accessibility**: default colors meet WCAG 2.2 AA contrast. Surfaces are solid, so nothing depends on transparency. Dividers and muted text strengthen under Increase Contrast, the reader transition respects Reduce Motion, and rows and controls carry VoiceOver labels.

**Demo mode** shows fictional mail with no network, for screenshots and design review:

```bash
open "build/Veery Mail.app" --args -demo YES
```

**Reading**
- Three panes: mailboxes, conversation list, reader. Messages are grouped into conversations (Fastmail threads). The newest message and any unread ones are expanded.
- Privacy-first HTML rendering:
  - JavaScript is off.
  - Remote images and tracking pixels are blocked until you click **Load**.
  - Inline `cid:` images are served from Fastmail.
  - Links open in your browser.
  - Web data is kept in memory only.
- Plain-text messages show clickable links.
- If the remote-content blocking rule can't be installed, the message is shown as plain text instead (the reader fails closed). A Content-Security-Policy on every message page is a second barrier.
- **Unsubscribe** for mailing lists. One-click (RFC 8058) is offered only when the List-Unsubscribe-Post header is covered by a DKIM signature that Fastmail verified; it asks first, then sends one POST with no cookies, credentials or redirects. Otherwise it opens the list's page in your browser or starts an unsubscribe email.
- Attachments: click to open, or right-click and choose **Save As…**.

**Message list formatting** (Settings → Message List, with a live preview)
- Sender, Subject, Preview and Date each have their own style:
  - Font: the system font (Default, Serif, Rounded or Monospaced) or any installed font family.
  - Size: 9–24 pt.
  - Separate weights for read and unread messages: Ultralight to Black.
  - Italic and underline.
  - Color: primary, gray, dim gray, silver, or any custom color.
  - Letter case (UPPERCASE or lowercase) and letter spacing.
  - Each element has its own reset button.
- Layout: the first line shows the sender or the subject; 0–3 preview lines; compact, standard or roomy spacing; three date formats; optional sender avatars and unread dot.
- ⌘= and ⌘− resize all list text together. ⌘0 restores the default sizes and keeps your other choices.

**Sidebar**
- Folders that have subfolders collapse and expand with the arrow, and Veery Mail remembers which ones you collapsed.
- A collapsed folder's badge adds the unread count of its subfolders, shown in silver.
- Right-click the sidebar for Expand All Folders or Collapse All Folders.

**Triage**
- Single-key shortcuts in the style of Gmail and Superhuman (see below).
- Swipe actions with the trackpad: archive or trash on one side, read/unread on the other.
- Drag conversations onto a mailbox in the sidebar.
- **Undo** for archive, trash, spam and move. Changes are applied per message: if some fail, the toast says so ("2 of 3 conversations archived") and Undo reverts only what actually changed, without touching labels you added elsewhere.
- **Delete Permanently…** (⌥⌘⌫, or right-click in Trash) is a separate, confirmed action. Delete and # in Trash never destroy mail. If a message in Trash is also filed in another mailbox, you choose whether to delete only the Trash copy.
- Mailboxes light up while you drag conversations over them.
- **Snooze**: Later Today, Tomorrow, This Weekend, Next Week. Each snooze is recorded on disk before anything moves, so a quit, crash or failed wake-up is picked up at the next launch and retried.
- Smart views: **Unread** and **Flagged**.
- **⌘K command palette**: fuzzy-match any action, mailbox or "Move to…", or start a search.

**Search** (runs on Fastmail's servers)
- The search field is at the right of the toolbar: ⌘F or `/` puts the cursor there. Results update as you type; Return also saves the search to Recent Searches; Esc goes back to where you were.
- Searches all mail except Trash and Spam by default. Above the results: the query as removable chips, an **All Mail / this mailbox** switch, a **Trash & Spam** checkbox and Search Tips.
- Suggestions as you type: recent searches, people from your contacts and mail (From, To, or either), folders, and filters such as Has attachment, Unread, Last 7 days and Larger than 5 MB.
- Results highlight the matching words in the subject and in an excerpt from wherever they appear in the message (Fastmail's SearchSnippet), and show which folders each result is in. Fastmail also searches inside attachments.

```
from:alice to:bob cc:carol subject:"q3 plan" body:invoice
has:attachment is:unread is:read is:flagged in:archive
after:2026-01-01 before:today newer_than:7d older_than:1y
larger:5M smaller:100K is:answered bcc:me@example.com in:anywhere
-word -from:news@example.com     from:ann OR from:bob     "exact phrase"
```

**Writing**
- **Reply box** at the bottom of every conversation: type a reply without opening a window and press ⌘↩ to send (Undo Send applies). It adds your signature and the quoted message, offers Reply All when there are other people, and **Open in Window** moves the text into a full compose window. Text in the box survives switching conversations and is saved to Drafts if you quit or sign out.
- Each message opens in **its own window**, which you can move anywhere and keep beside the inbox. A new message starts with the cursor in To; a reply starts in the body above the quoted message.
- **Pasting** formatted text keeps bold, italic, links and real colors but takes the message's own font and text color, so text copied from a web page is never black on the dark compose window.
- **Formatting**: bold, italic, underline, strikethrough, size, color, bulleted and numbered lists, quotes and links. Messages are sent as HTML with a plain-text alternative by default; Settings → General → Sending can switch to plain text only.
- **Emoji**: a searchable picker with every emoji category, country flags and recents, plus the full system Character Viewer.
- **Signatures** per sending address (Settings → Signatures), for new messages and/or replies. Changing the From address swaps the signature.
- **Save Draft** (⌘S) saves to Fastmail and closes the window. If the save fails, the window stays open with your text and the error. Closing a window with unsaved edits saves first. Drafts also autosave every 20 seconds, including recipient-only or attachment-only drafts.
- **Recipients** are checked as you type: names with commas, quoted names, pasted lists across several lines and Bcc-only messages all work, and Send is disabled while any entry isn't a valid address.
- **Contacts** shows your Fastmail address books and recent correspondence. Search by name, email, phone, or company. Sort by name or company, filter by address book or contact details, and add or edit names, email addresses, phone numbers, companies, and notes in writable address books.
- **Calendar** uses the same Fastmail account as Mail. Choose List for the agenda and the next seven days, 1 Day or 3 Days for an hourly schedule, Month for a dated grid, or 90 Days for a rolling overview. Click a date in the Month or 90 Days grid to open its daily schedule. Choose **Allow Fastmail Calendar Access** if prompted, then approve access once in the browser. Create events directly or from a message. Links back to mail are kept on this Mac.

- **Autocomplete** from your Fastmail contacts (JMAP Contacts) and people you've exchanged mail with.
- **Undo Send** (5–30 seconds). Each message has its own countdown, so sending two messages close together keeps both undoable. Messages wait in an on-disk outbox, so quitting or crashing never loses one: at the next launch it is held for you to send or edit, and a send that was in progress is checked against your Sent mailbox before anything is sent again (no duplicates).
- **Send Later**: Fastmail's scheduled send, using JMAP `HOLDUNTIL`.
- Multiple sending identities. Forwards keep the original message's formatting: it goes out as HTML below your text, with its inline images, and the compose window shows it as the recipient will see it. They include the original attachments without downloading them again. Drafts reopened from Drafts keep their formatting (bold, italics, sizes, colors, links, quotes), and a saved forward shows its original message again. Handles `mailto:` links.

**Optional AI** (off by default; Settings → AI)
- Summarize a conversation (⌥⌘Y), draft a reply from a short instruction, or rewrite selected text (shorter, friendlier, more formal, fix grammar).
- Uses your own key with Anthropic (default model Claude Opus 5.5) or OpenAI, or a local OpenAI-compatible server such as Ollama. Nothing is sent until you click an AI action, and each action shows exactly what will be sent the first time.
- A monthly spending limit, mailboxes and senders that are never sent, and keys stored in the Keychain.

**Optional Fastmail account feature**
- **Masked Email manager** (⇧⌘M): search, create, copy, block or unblock masked addresses when available to the account and authorized by the user. Standard mail features work without this permission.

**Mac integration**
- Notifications for new Inbox mail, shown only when the app is in the background. Clicking one opens that conversation; its buttons Archive, Mark as Read or Reply.
- Unread count on the Dock icon.
- Native menus and standard shortcuts.
- Sign-in tokens are stored in the Keychain, available only on this Mac.

## Keyboard shortcuts

| Key | Action | Key | Action |
| --- | --- | --- | --- |
| `J` / `K` | Next / previous | `C` / ⌘N | Compose |
| `E` or `Y` | Archive | `R` / `A` / `F` | Reply / Reply all / Forward |
| `#` or ⌫ | Trash | `S` | Flag / Unflag |
| `!` | Spam | `U` | Toggle read |
| `H` | Snooze until tomorrow | `I` | Move to Inbox |
| ⌘F or `/` | Search mail | ⌘K | Command palette |
| Esc | Clear search or selection | | |
| ⌘↩ | Send | ⌘Z | Undo (after an action or send) |
| ⌘S | Save draft and close | ⌥⌘⌫ | Delete permanently (asks first) |
| ⌥⌘Y | Summarize with AI | ⌥⌘D | Draft reply with AI (compose) |

## Download and install

Support: <SUPPORT_EMAIL_PLACEHOLDER>

1. Download `Veery-Mail.zip` from the latest release and double-click it to unzip.
2. Drag **Veery Mail** into your **Applications** folder.
3. Open it from Applications. Signed and notarized releases open normally. If you were given an unsigned test build, right-click the app, choose **Open**, then **Open** again (needed only the first time).
4. Choose **Sign in with Fastmail**. Your browser opens Fastmail's own sign-in page; approve access there, then return to Veery Mail. Veery Mail never sees your password.
5. To remove Veery Mail's access later: Fastmail **Settings → Privacy & Security → Connected apps & API tokens**, then remove Veery Mail. Signing out in Veery Mail (Settings → General) also revokes its sign-in and deletes its cached mail from your Mac.

Requires macOS 14 (Sonoma) or later, on an Apple silicon or Intel Mac. The signed download updates itself: it checks daily and installs updates when you quit (Settings → General → Software Update, or Veery Mail → Check for Updates…). Privacy policy: [docs/PRIVACY.md](docs/PRIVACY.md). User agreement: [docs/TERMS.md](docs/TERMS.md).

## Development setup

```bash
./scripts/build-app.sh      # produces "build/Veery Mail.app" (ad-hoc signed; universal when Xcode is installed)
open "build/Veery Mail.app"
swift test                  # core library tests
```

**Apple silicon and Intel.** With the full Xcode app installed, `build-app.sh` makes a universal app that runs on both kinds of Mac, so one build can be copied to any Mac on macOS 14 or later. With only the Command Line Tools (`xcode-select --install`) it builds for the Mac it runs on. Force either with `VEERY_ARCH=universal` or `VEERY_ARCH=native`; the script prints which it built.

For development you can also use `swift run VeeryMail`, or open `Package.swift` in Xcode and press ⌘R. When run outside an app bundle, notifications are turned off. Signed, notarized releases: see [docs/RELEASING.md](docs/RELEASING.md). CI (`.github/workflows/ci.yml`) builds, tests and bundles on macOS runners for every push.

**Sign in with an API token (development alternative).** The sign-in screen has a "Use an API token instead" section with these steps. Fastmail's Basic plans do not include API tokens.
1. In Fastmail go to [Settings → Privacy & Security](https://app.fastmail.com/settings/security), find **Connected apps & API tokens** and click **Manage API tokens**.
2. Click **New API token**, name it (for example "Veery Mail on my Mac"), and under **Type** choose **JMAP**.
3. Under **Scopes**, turn on **Email**, **Email submission**, **Contacts** (for autocomplete) and, if you use it, **Masked Email**. Leave **Read-only access** off.
4. Click **Generate API token**, copy it (it starts with `fmu1-` and is shown once), paste it into Veery Mail and choose **Sign In with Token**. Keep it out of source control, screenshots and issue reports.

Masked Email is only offered when the account grants it (API-token sign-in). Fastmail's public OAuth scopes don't include it.

## App icon

<img src="Resources/Icon/AppIcon-512.png" width="128" alt="Veery Mail icon">

The source is `Resources/Icon/AppIcon.svg`: a brushed-silver veery, a North American woodland thrush, perched upright on a branch on a black tile. It has the veery's long legs, long tail, pale eye-ring and faint spots on the upper breast. `Resources/AppIcon.icns` is rendered from it at 16–1024 px, and `scripts/build-app.sh` copies it into the app bundle. If Finder or the Dock still shows the old icon after a rebuild, run `killall Dock`.

## Layout

```
Sources/VeeryMailCore/     No UI. Tested on its own with a mock transport, a controllable clock and temporary storage.
  JMAPClient.swift       Session, batching, query/get/set/changes, submission, blobs, EventSource, contacts
  Outbox.swift           Durable outbox: undo windows, submission, reconciliation after a quit or timeout
  DraftSaving.swift      Serialized draft saves that never lose edits made during a save
  Mutations.swift        Per-message moves with exact Undo, permanent-delete plans, snooze records
  Recipients.swift       Address parsing and validation
  Privacy.swift          One-click unsubscribe policy and request, fail-closed HTML rendering
  OAuth.swift            Fastmail OAuth (discovery, registration, PKCE, refresh rotation, revoke)
  AI.swift               Providers, prompt building, streaming parsers, spending ledger
  Models.swift, SearchQuery.swift, LocalStore.swift
Sources/VeeryMail/
  App/                   MailStore (+Actions, +Compose), AI service, app entry point and quit handling
  Views/                 Sidebar/list, reader, compose window, rich text editor, emoji picker, settings
```

## Known limitations

- **Snooze** moves the conversation to a `Later` mailbox and back again. That happens while Veery Mail is running or at the next launch on this Mac; Fastmail's server-side snooze uses a vendor extension that isn't public.
- One Fastmail account at a time. Message bodies are not cached for offline reading.
- Calendar uses Fastmail OAuth. If Mail uses an API token, approve Calendar access for the same Fastmail account to keep Mail and features such as Masked Email working with the existing token.
