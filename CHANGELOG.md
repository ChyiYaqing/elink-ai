# Changelog

All notable changes to elink-ai are documented in this file.
The sections should follow the order `Packaging`, `Added`, `Changed`, `Fixed`,
and `Removed`.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## 0.2.1

### Packaging

- The Mac app includes a background service for workflows and the SwiftTerm
  terminal library. Both Apple silicon and Intel Macs use the same installer.

### Added

- Open the [Workflows preview](https://github.com/ChyiYaqing/elink-ai/blob/v0.2.1/docs/workflow-architecture.md)
  with ⌘8. Enable the service, choose a Git repository, and describe your
  goal and which files can change. The service is off by default.
- Assign one agent in Board or run up to four agents in Legion, each in a
  separate Git worktree. They use your local Claude Code, Codex, Antigravity
  (`agy`), or Grok CLI. Model calls can send repository contents to the
  selected provider and may incur charges.
- The planner proposes checks for your goal. Your Mac runs them against the
  starting commit and the candidates, then a separate agent reviews passing
  changes. Inspect saved diffs and logs before approving a local fast-forward
  or creating a GitHub pull request. Automatic PR merging is disabled.
- Search saved conversations across Claude, Codex, Gemini, and Grok, then
  continue a conversation in read-only mode. To share history between Macs,
  enable **Sync conversation history** on each Mac.
- Monitor Linux and macOS servers over SSH and open a terminal inside the
  app. With an Elink account, **Sync SSH servers** is on by default. It
  includes saved passwords and key passphrases, encrypted before upload.
  Private key files stay on the Mac.

### Changed

- Recent sessions now show live activity, usage, the saved conversation, and
  the input box together. Tool calls appear under the matching message, and
  new replies stay visible while the conversation is being saved.
- The menu bar shows usage by account, quota reset times, and recent token
  output speed. Grok usage and live sessions are now included.
- By default, only this Mac and the configured e-paper device can read status
  on port 8765. To keep using a remote TUI or MCP client,
  [allow its IP address](https://github.com/ChyiYaqing/elink-ai#apis-and-security).

### Fixed

- Live conversations keep your reading position while new output arrives.
  History search scrolls to the matching line, including inside code blocks.
- Conversations downloaded from another Mac stay on this Mac when you sign
  out or turn off history sync. Update every Mac before disabling history
  sync on any of them.

### Removed

- The Mac app no longer pairs or syncs directly over the LAN. Sign in to
  the same Elink account on each Mac to sync usage. Direct sync between
  Linux TUI hosts is still available.

## 0.2.1-rc28

### Changed

- Agent sessions and History in the Mac app are now one page. Recent sessions
  are at the top and all other saved conversations are below, with one search,
  one set of filters, and one total. A recent session that is saved can switch
  between live activity and its conversation.
- Searching or filtering no longer closes the conversation you have open.
- Searches and filters also find subagents, and open the session they belong to.

### Fixed

- Gemini CLI sessions from your other Macs, and sessions with very long file
  paths, are matched to their saved conversation instead of being listed twice.
  Update both Macs for this to work.

## 0.2.1-rc27

### Added

- The Agent history sidebar can be hidden and shown with a button in the title
  bar, and it shows how many conversations are saved on this Mac.

### Changed

- Only this Mac and the configured e-paper device can read the status on port
  8765, and only this Mac can post events. To let another machine read it, such
  as a remote `elink-tui` or MCP server, allow its IP address once, as described
  in the README. A new or moved e-paper device is accepted after a few minutes.

### Fixed

- Websites open in a browser can no longer send events to the Mac app or
  `elink-tui`, change the e-paper page, or read the status. Use an IP address or
  a local name such as `mac.local` to reach these services; other domain names
  are refused.
- When the same server is saved twice, the list shows how each one signs in.

### Removed

- LAN pairing and direct sync in the Mac app. Macs sync through the Elink
  account; a Mac can no longer sync directly with an `elink-tui` host. Usage
  history from an old LAN cluster is kept and added to your account when you
  sign in.

## 0.2.1-rc26

### Changed

- Conversations downloaded from your other Macs now stay on this Mac. Signing
  out, switching accounts, turning off history sync on either Mac, or a cloud
  reset no longer deletes them. Update every Mac before turning off history sync
  on any of them: rc25 and earlier still delete their downloaded copies.

### Fixed

- An older cloud copy no longer replaces a newer conversation saved on this Mac.

## 0.2.1-rc25

### Changed

- The CPU bar on Linux server cards shows time spent waiting for disk as a light
  orange part, which explains a high load next to low CPU usage. Hover to see
  both numbers.
- On the Sessions page, the arrow that expands subagents is now a row below the
  card and shows how many there are.

### Fixed

- The confirmation for quitting with open terminals no longer appears behind the
  menu bar panel.
- Live transcripts on the Sessions page no longer lose earlier messages after
  large records such as screenshots.
- Session cards all have the same width, with or without subagents.

## 0.2.1-rc24

### Packaging

- The app now includes the SwiftTerm terminal library (MIT license), which makes
  it about 12 MB larger. Building from source needs Swift 6.2 or later.

### Added

- The menu bar panel shows the recent token output speed (TPS) of the latest
  Claude, Codex and Gemini sessions on this Mac.

### Changed

- The terminal button on SSH server cards opens a terminal inside the app
  instead of launching Terminal. Terminals keep running when you leave the page
  or close the window, keep their last screen after a disconnect, and can be
  reconnected. Copy with Command-C and paste with Command-V. Text copied in
  programs such as tmux and vim can go straight to the Mac clipboard; servers
  cannot read it.
- Quitting or relaunching for an update asks first while terminals are open.

### Fixed

- CPU usage on Linux server cards is the average between two readings instead of
  a one-second sample, so short spikes no longer distort it.

## 0.2.1-rc23

### Changed

- The terminal button on SSH server cards logs in with the saved password or key
  passphrase instead of asking for it. If that login fails, the terminal asks as
  before.
- SSH server cards refresh every 5 seconds instead of 10 while the Servers page
  is open.

### Fixed

- Usage bars on server cards have equal length with their values left-aligned,
  and long values no longer wrap or overlap the bar.

## 0.2.1-rc22

### Added

- The bottom-left corner of the main window shows your account with its sync
  status. Click it to sync now, manage your account and devices, check for
  updates or sign out. When you are signed out, it offers to sign you in.

### Changed

- Settings moved from the sidebar into the account menu. ⌘, and the menu bar
  panel still open it.

## 0.2.1-rc21

### Added

- SSH servers follow your Elink account: add one on a Mac and it appears on your
  other Macs, and edits and deletions sync too. Passwords and key passphrases
  are included and encrypted before upload. Private key files are never
  uploaded, so a Mac without the key asks you to choose one. Sync is on by
  default; turn it off with Sync SSH servers in Settings. Adding the same server
  on several Macs leaves one entry.
- A server's verified host key syncs with it, and a synced password is sent only
  to a server whose key matches. Until a key is verified, the card explains why
  it did not connect.
- A terminal button on each SSH server card logs in with your default terminal
  app.

### Changed

- Conversation history syncs within seconds instead of minutes, including
  conversations still in progress, and uploads only what changed. The format is
  not compatible with v0.2.1-rc20 and earlier, so update every Mac. The first
  launch uploads and downloads the full history once.
- SSH server cards stack network and disk rates vertically, and keep the 1, 5
  and 15 minute load values next to their labels.

## 0.2.1-rc20

### Added

- The Servers page can add servers over SSH, using a password, a private key or
  your existing SSH setup. Each card shows load, CPU, memory, disk, network and
  uptime for Linux and macOS servers while the page is open. Passwords and
  passphrases stay on this Mac, unencrypted in Elink's local database.
- Agent Sessions and the menu bar panel list Grok sessions that are open in a
  terminal, with project, model, conversation, subagents and token totals. On
  Macs that still run an older version, they appear as Gemini CLI.

### Changed

- The Statement page is a table that follows the app's theme, with tokens and
  cost for each model. Copy, Save and Share produce a ticket-style image with
  the usage trend, peak, cache savings and most-used model.

### Fixed

- `codex-auto-review` usage is no longer reported as unpriced. It is priced at
  GPT-5.6 Luna rates and marked as an estimate. Models that still have no price
  are named, with their share of tokens.
- The project filter in History no longer draws its text over the search icon,
  and MacBooks no longer show a desktop icon there.

## 0.2.1-rc19

### Fixed

- Opening a search result in History, or moving to the next match, now stops at
  the matched line instead of the start of the message. Wide code blocks and
  tables scroll sideways to it, and expanding a long message goes to it too.
- Live conversations in Agent Sessions no longer pull you back to the bottom
  while you read earlier messages. They follow new content only while you are at
  the bottom, and start again when you return there.
- What you are reading in a live conversation stays in place when older messages
  drop off the top.
- The latest message in a live conversation is no longer cut off after an
  update, when the window gets smaller, or when the context bar appears.

## 0.2.1-rc18

### Changed

- History makes it easy to tell your messages from replies: yours are tinted
  bubbles on the right, and each reply is a card on the left with the agent's
  icon and name. Your messages in Agent Sessions use the same bubble.
- Links in History replies are now underlined and use the normal text color, so
  they stay readable in every theme.

## 0.2.1-rc17

### Fixed

- Grok quota shows again after signing in to Grok 2, which uses a Cursor
  account. Elink no longer reports an expired sign-in while Grok itself works.
- The 7 and 30 day comparison on the Usage page no longer disappears when
  another device's clock runs ahead.
- Status icons on narrow Overview cards are easier to see in the light Violet
  theme.

## 0.2.1-rc16

### Added

- The Usage page shows how the last 7 or 30 days compare with the period before.
  It appears once every device in use has records from that earlier period.

### Changed

- The macOS app has a refreshed layout: consistent spacing, one large number per
  usage card, simpler charts, and matching cards for sessions, History, servers
  and Nebula devices.
- The sidebar groups Receipt under Usage and History under Agent Sessions, with
  one set of icons and a neutral highlight for the current page.
- The History filter panel is redesigned. It shows how many conversations each
  choice has and lets you search projects.

### Fixed

- Small and grey text in the macOS app is larger and easier to read in every
  theme, in light and dark mode.

## 0.2.1-rc15

### Added

- History shows which device a conversation came from: always in the open
  conversation, and in the list once it holds conversations from more than one
  device.

### Fixed

- Conversation titles in History no longer show shell prompts, leading skill
  names or unreadable prompt icons in most cases. Only the displayed title
  changes; the saved conversation stays as it was.

## 0.2.1-rc14

### Added

- Sync conversation history between Macs signed in to the same Elink AI account,
  then browse, search and continue any conversation on either Mac. It is off by
  default: turn on **Sync conversation history** (`同步对话历史`) in Settings on
  each Mac. A conversation uploads once it has been unchanged for 5 minutes.
- Conversation text is end-to-end encrypted before it is uploaded, including any
  keys you pasted into it. Turning the setting off deletes this Mac's cloud
  copies and the history downloaded from other Macs, and keeps this Mac's own
  history.

## 0.2.1-rc13

### Added

- **History** (`历史`) in the macOS app keeps your past conversations with
  Claude, Codex, Gemini and Grok. Browse them, filter by tool or project, and
  search the full text. Only your messages and the replies are saved, on this
  Mac, and they stay after the original log is deleted. Automated runs and
  subagents are left out.
- Continue a past conversation from the app and choose the model. Replies come
  from the matching command-line tool in read-only mode, so they cannot change
  your files. If the original session is open in a terminal or no longer exists,
  the app starts a new one with the earlier messages. Old Gemini CLI
  conversations continue in Antigravity.

### Fixed

- Grok usage now includes sessions from Grok 2, which stores them in a new
  place. Grok 2 does not record cost, so its tokens are shown as unpriced.

## 0.2.1-rc12

### Changed

- The macOS app uses much less CPU and memory to read agent logs. In a test with
  a year of logs, the history scan at launch took 6.5 seconds of CPU time
  instead of 52, and its peak memory fell from 890 MB to 52 MB. An open Claude
  session page now reads only new log lines.
- The Grok icon is now near-black in light mode and near-white in dark mode, so
  it no longer looks disabled.

## 0.2.1-rc11

### Added

- Grok usage in the macOS menu bar and on the Overview page, once the Grok CLI
  is signed in: weekly quota, reset time and plan. Overview also shows Grok
  tokens and API-equivalent cost for today and the last 30 days. The menu bar
  percentage now includes Grok.
- Grok usage syncs between Macs signed in to the same Elink AI account. Each Mac
  needs this version. The e-ink screen and `elink-tui` do not show Grok.
- Click a tool call in the live transcript to see its input and output, up to
  2,000 characters each.

### Changed

- Your own messages in the live transcript are now aligned to the right.
- The session page now says **Model Requests** (`模型请求`) instead of Call Steps
  (`Token 步骤`), with a tooltip that explains it.

### Fixed

- The live transcript of Codex sessions shows the conversation text again.

## 0.2.1-rc10

### Added

- Claude sessions that are waiting for your approval are marked **Needs you**
  (`等你`) in the macOS app and listed first.
- **Show Terminal** (`回到终端`) on the session detail page for Claude and Codex.
  In herdr it focuses the session's pane and brings its window to the front.
  In other terminals it only brings the terminal app to the front.
- Published API prices for `claude-opus-5-6`, `claude-sonnet-5-6`,
  `claude-fable-5-2`, `gpt-6.1-sol`, `gpt-6-luna`, `gpt-5.6-terra`, `gpt-5.5`
  and `gpt-5.4` in the macOS app and `elink-tui`. Their usage was missing from
  cost totals.

### Changed

- The macOS Sessions page groups sessions under Needs you, Working, Idle and
  Recent. In Chinese, its live filter is now `在线` instead of `运行中`.
- Updated two prices, which also changes past cost totals: `gpt-5.6-sol` in the
  macOS app to 5/30 USD per million input/output tokens, and
  `claude-sonnet-5` in `elink-tui` to 2/10.
- The tooltip on the weekly quota bar in the menu bar explains the tick mark.
- The Overview page no longer shows an "Antigravity" caption under Gemini
  accounts.

### Fixed

- Claude and Codex sessions in the macOS app no longer show as idle during long
  silent steps. Their status now comes from what each tool records about its
  current turn.
- The Nebula page and `elink-tui` no longer claim to show the last known device
  list when none was ever received.

## 0.2.1-rc9

### Fixed

- Three-state Antigravity login verification (`signedIn` / `signedOut` /
  `unknown`): prevents transient `agy login --status` timeouts or non-zero
  exits from splitting a verified macOS account into a duplicate unidentified
  (`账号未识别`) row. One-sided unknown checks retry once in temporal order,
  double-unknown checks preserve valid verified snapshots as cached and
  schedule a targeted 15-second Antigravity-only retry (generation-guarded
  against concurrent refreshes), explicit sign-outs clear publishable state
  immediately, and unexpected non-zero CLI exits log only the subcommand and
  exit code.
- Owner-bound Antigravity subscription plan persistence in `UsageStore`
  (30-day TTL keyed by a per-database random-salt HMAC with no plaintext email
  stored), newest-`observedAt` plan resolution across statusLine cache,
  SQLite, and memory, and stricter `keepLastGood` plan carry-over boundaries
  (preserving named `AccountPoller` plans on 429 fallbacks without leaking
  plans across workspaces, anonymous statusLine snapshots, or past Gemini
  CLI's 1-hour `loadCodeAssist` TTL).

## 0.2.1-rc8

### Added

- Official published API pricing for 7 new models (`claude-sonnet-5-5`,
  `claude-haiku-5-5`, `gpt-6.2-astra`, `gpt-6.2-sol`, `gemini-4-carbon`,
  `gemini-4-hydrogen`, and `gemini-helium`) in both the macOS app and
  `elink-tui`, along with a Gemini-only `-tiered` lookup fallback that keeps
  persisted database model keys intact.

### Changed

- Redesigned the macOS Settings page and main sidebar navigation: moved
  **Settings** (`设置`) out of the bottom-left footer into the regular left
  sidebar under a **System** (`系统`) group, replaced the top horizontal
  Settings tab bar with a two-column vertical left sub-navigation column
  (`196pt`) and scrollable detail pane with section headers, refined Settings
  cards into native macOS inline action rows with semantic `StateBadge`
  indicators and monospaced truncated paths, and added responsive
  narrow-width handling across all 3 themes (Graphite, Washi, Violet) in
  Light/Dark modes and Chinese/English.
- Updated the macOS `ProviderCard` unpriced-model warning tooltip (and
  VoiceOver accessibility label) to list the specific unpriced model names
  instead of a generic notice.

### Fixed

- Compact menu-bar Gemini account labels now omit the `"Antigravity"` prefix
  so Gemini emails and subscription plan badges (`Pro`, `Ultra`, etc.)
  display without truncation.

## 0.2.1-rc7

### Added

- Account subscription plan badges (`Plus`, `Pro`, `Pro Lite`, `Max`, `Max 5x`,
  `Max 20x`, `Ultra`, `Team`, `Enterprise`, `Standard`, `Free`, etc.) are now
  detected from Claude, Codex, and Gemini sources, synced across encrypted
  Elink Cloud Sync, paired LAN cluster sync, and Linux `elink-tui` relays, and
  displayed as fixed-width capsule badges in the macOS menu-bar popover and
  main workspace cards.
- Built-in pixel mascot customization: Claude, Codex, and Gemini each include 4
  pixel-art mascots (preserving Clawd, Froge, and Star as defaults) selectable
  under **Settings → General → Appearance & Language**, updating the menu-bar
  popover, main workspace overview and detail headers, Agent session rows, and
  exported usage receipts live.

### Changed

- Antigravity Gemini primary quota rows now display as `5h` / `5 小时` in the
  menu-bar popover and main workspace cards, while Gemini CLI daily quota
  windows and unknown-source legacy device rows keep `主额度` / `Primary`.
- Known local Antigravity and Claude login emails now resolve matching remote
  account IDs per provider as soon as login status is observed, improving email
  attribution when older cluster peers omit `email`.

## 0.2.1-rc6

### Changed

- Redesigned the macOS menu-bar popover (`CompactPopoverView`) with a
  minimalist header showing today's total tokens across Claude, Codex, and
  Gemini (falling back to the last updated time when zero) and a
  rounded-square refresh button.
- All Claude, Codex, and Gemini accounts now render as uniform,
  divider-separated account blocks with left-aligned account headings instead
  of folding additional accounts into a single summary line.
- Quota rows in the menu-bar popover now display the window label, progress
  bar (with a leading origin dot at `0%` and a vertical time-pace tick on
  weekly bars including Claude, Codex, and Gemini weekly scoped limits), and
  reset countdown, moving exact percentages (with `<1%` and `>99%` boundary
  markers) to hover tooltips and VoiceOver accessibility labels.

### Fixed

- `StatusService.readCodex` now validates the aggregation date and time zone
  on `codexCache`, preventing previous-day Codex token totals from appearing
  in today's summary after midnight or a time-zone change.
- Extra usage amounts in the menu-bar popover now preserve cent precision
  (e.g. `$123.76`) to match hover tooltips and the main window.

## 0.2.1-rc5

### Added

- Synced Claude, Codex, and Gemini (Antigravity and Gemini CLI) quota accounts
  now carry their normalized account email inside encrypted Elink-account and
  paired-cluster sync payloads so macOS displays real account emails across
  your devices. Unauthenticated LAN `/v1/status` JSON continues to emit opaque
  labels.
- Antigravity subagent sessions now fold under their parent session with their
  role or agent name as the label, and no longer consume root live-session
  fallback slots.
- Session rows in the macOS Sessions sidebar, Overview card, and menu-bar
  popover now display provider pixel icons to distinguish Claude Code, Codex,
  and Antigravity sessions sharing the same repository directory.

### Fixed

- Gemini CLI now extracts Google `id_token` emails (excluding addresses marked
  unverified) for account attribution without hiding a separate Antigravity
  local login heading when both products use the same Google account.
- Terminated Antigravity subagents (`manage_subagents` `kill` and `kill_all`)
  stay marked offline instead of inheriting a live indicator from their parent.

## 0.2.1-rc4

### Added

- The macOS menu bar lists every Gemini account that any of your devices
  reports, one row per account. The same account on several devices appears
  once. Antigravity and Gemini CLI accounts are labeled by product.
- Agent sessions, including recent conversation, can sync between your Macs
  through your cloud account with end-to-end encryption. Each session shows
  the device it runs on. Turn on "Sync Agent sessions to other devices" in
  Settings on each Mac; it is off by default and needs the updated cloud
  service.

### Fixed

- Gemini quota is attributed to the account currently signed in to
  Antigravity. Macs that are not signed in no longer report an old account
  from cached data.
- Gemini CLI accounts without a Code Assist quota are hidden instead of
  showing stale windows, and a Gemini CLI rate limit no longer pauses other
  Gemini sources.

## 0.2.1-rc3

### Added

- The macOS Sessions sidebar shows the project name and working directory
  when available. Hover over the path to see it in full, or right-click the
  session to copy the path or open the folder in Finder.

### Fixed

- Antigravity sessions now have a distinct label from Gemini CLI. Their
  previews skip generated log entries and prioritize user requests.
- When the cloud service is unavailable, the macOS app now records transport
  error domains and codes or HTTP 5xx status codes in the system log.

## 0.2.1-rc2

### Changed

- The macOS Sessions sidebar now previews the latest prompt or summary.
  Compact metrics leave more room for the conversation and token steps.

### Fixed

- Restored live conversations in the macOS Sessions workspace. Switch between
  the live transcript and up to 80 recent token steps. You can select and copy
  message text and see tool calls alongside replies.
- Active conversations follow new output. Idle conversations keep your reading
  position when context usage appears. Summaries no longer appear as replies.

## 0.2.1-rc1

### Added

- New default **Graphite** macOS desktop theme with restrained light and dark
  surfaces, crisp 1px hairlines, and high-contrast selection and control
  accents.

### Changed

- Unified the macOS app into a single Main Workspace window with embedded
  Settings: opening **Settings** or pressing `⌘,` now switches to the
  Settings section inside the main window using a top 5-tab bar and inset
  grouped forms, instead of popping up a separate Settings window.
- Redesigned the menu bar popover into a compact 372pt vertical overview with
  horizontal quota bars, tabular figures, inline live sessions, e-paper quick
  controls, and a streamlined footer (**Open Main Window**, **Settings**,
  **Quit**).
- Refined **Washi** and **Violet** themes, sidebar navigation, overview cards,
  and shared controls to remove loud gradient sidebar blocks, idle badges,
  repeated clock icons, and stretched empty card space.

### Fixed

- Separated unattributed anonymous quota from local login emails in both the
  compact popover and overview cards, and preserved cached freshness age,
  extra-usage or credit-only snapshots, exhausted 5h or model limits, and
  duplicate-name account disambiguation across multi-account views.
- Refreshed external settings state (bridge LAN address, launch-at-login, and
  Claude credential state) when entering embedded Settings from an already-open
  main window without overwriting unsaved drafts.

## 0.2.0

### Added

- Native macOS desktop window workspace: open one or more independent Main
  Workspace windows (`Overview`, `Usage`, `Sessions`, `Mesh`, `VPS`,
  `Screen`, `Receipt`) with wide-screen layouts, a dedicated 5-section
  Settings window (`General`, `Accounts`, `Network`, `Services`, `Advanced`),
  and standard macOS menu bar shortcuts (`⌘,`, `⌘N`, `⌘R`, `⌘W`, `⌘Q`).
- Configurable desktop residency and global shortcut: choose whether closing
  the last window keeps Elink AI running in the menu bar or quits, configure
  Dock icon visibility (`Show while windows are open` or `Always`), and use or
  customize the global hotkey (`⌥⌘E` by default, no Accessibility permission
  required) to open or focus the main window.
- Scoped async status banners with live progress, cancellation, and one-click
  retry recovery for usage refresh, device pairing and screen actions, Claude
  token and KiwiVM credential validation, cloud sync, and in-app updates
  (including live download progress and safe cancellation before verification).
- End-to-end encrypted Elink Cloud Sync and device management on macOS
  (promoted from `0.1.32-rc1`/`rc2`): sign in or register with a Gmail account
  in a dedicated two-column window to sync encrypted usage history across Macs
  and manage signed-in devices.

### Changed

- The menu bar popover is now a compact, glanceable overview with quick
  e-paper actions; clicking any detail card or **Pop Out** hands off smoothly
  to the corresponding section in the Main Workspace window.
- Settings cards and inline editors (including Nebula Lighthouse and KiwiVM
  servers) moved from the menu bar popover into the dedicated Settings window.
- **Upgrading from 0.1.31 or earlier?** Signing in to Elink on a Mac stops
  direct sync and uploads encrypted usage history, including snapshots from
  the previous cluster. Sign in to the same account on each Mac to keep
  syncing. The Linux TUI still uses direct sync.

### Fixed

- Merged Gemini quota across devices when reported by the same verified
  Antigravity account with consistent login identity, and stopped repeating
  device names that truncated narrow Gemini quota window labels.
- When a quota snapshot omits the account, the macOS panel shows the local
  Claude Code profile or Antigravity login separately when available, while
  keeping email addresses local to that Mac.
- Automatically refreshed the signed-in device list after a successful cloud
  sync, added a 60-second countdown before resending registration codes, and
  avoided redundant downloads when cloud storage reaches its limit.
- Separated post-install relaunch failures from update download and install
  errors so retrying relaunches the installed version instead of downloading
  it again.

## 0.1.32-rc2

### Changed

- When a quota snapshot omits the account, the macOS panel now shows
  the local Claude Code profile or Antigravity login separately when
  available. The email stays on this Mac. Quotas with an unconfirmed
  owner remain grouped by device.
- After Elink sends a registration code, the sign-up window shows a
  60-second countdown before you can request another code.
- **Upgrading from 0.1.31 or earlier?** Signing in to Elink on a Mac
  stops direct sync and uploads encrypted usage history, including
  snapshots from the previous cluster. Sign in to the same account on
  each Mac to keep syncing. The Linux TUI still uses direct sync.

### Fixed

- The signed-in device list now refreshes after a successful sync, so
  you can see newly connected Macs without reopening settings.

## 0.1.32-rc1

### Added

- Macs can now sync usage through an Elink account with end-to-end
  encryption. Open **Settings → Multi-Host Sync → Sign In or Register**
  to create an account with a Gmail address or sign in on another Mac.
- Manage signed-in devices from the menu bar. Removing a device revokes
  its session and leaves its downloaded history on that device.

### Changed

- **Before signing in**, note that the first sign-in on a Mac stops direct
  sync and uploads its encrypted usage history, including snapshots from
  the previous cluster. Sign in to the same account on each Mac that
  should continue sharing usage.
- Cloud sign-in is available on macOS only in this release candidate. The
  Linux TUI still uses direct sync and cannot join an Elink cloud account.
  Cross-network testing with two isolated Macs is still pending.

### Fixed

- When the cloud storage limit is reached, a Mac keeps rejected snapshots
  for retry and can still upload smaller batches. Once it has fetched all
  available changes, it skips redundant downloads in the same sync cycle.

## 0.1.31

### Changed

- The macOS panel shows the signed-in email address on Claude, Codex, and
  Antigravity quota cards instead of a label such as `Account 9E718F`. The
  email appears only when it matches the account that owns the quota, and it
  stays on that Mac: the LAN JSON and Multi-Host Sync keep the opaque label.
- Quota rows no longer repeat the account label when the card heading already
  shows the email, so window names stay readable on narrow cards.

## 0.1.30

### Changed

- Recognized quota accounts show their account label without the source
  device name. Unidentified rows continue to show the reporting device.

### Fixed

- When Antigravity's standalone quota command omits identity, Elink can
  use a recent status-line snapshot that contains its own signed-in
  identity and quota. It shows that snapshot as cached and does not
  combine it with unrelated live quota. Hosts without a recent
  account-bearing snapshot still show their live quota by device.

## 0.1.29

### Added

- Multi-Host Sync automatically groups Claude, Codex, and Gemini quota by
  account where the local login can be verified. No named cloud profiles are
  required. The same account on multiple Macs uses the freshest usable
  observation; different accounts stay separate. When identity is unavailable,
  quota remains attributed to its source device.

### Changed

- Linux TUI relays preserve account quota rows when forwarding cluster status.
  Upgrade any Linux relay in the sync path as well as the reporting Macs.
  Token counts and API-equivalent costs remain provider-wide.

### Fixed

- A current observation with a missing quota window no longer fills it with
  another login's historical data. After a restart, a rate-limited refresh may
  restore unexpired quota only for the verified matching login and scope.
- Narrow quota cards keep unknown-account and activity labels readable.
  Reported usage with no reset timestamp now says the reset time is unknown.

## 0.1.28

### Added

- Configure multiple named Claude, Codex (GPT), and Gemini accounts under
  Cloud accounts in the Mac app. Each account shows its own quota windows,
  reset times, and freshness. The e-paper dashboard, remote TUI, and MCP
  also show the separate accounts. Credentials and profile paths stay
  on the Mac; the bridge sends only display aliases, IDs, and quota data.
- Daily API-equivalent estimates include GPT-6.3 Astra at OpenAI's Standard
  short-context rates. The estimate is not a bill or a subscription quota.

### Changed

- Paired Macs choose the freshest quota observation per provider and account
  ID without adding percentages across accounts. Token counts and cost
  estimates remain provider-wide. Legacy single-account clients still work.
- Gemini shows a primary window without assuming every profile uses a
  five-hour window.

### Fixed

- A rate-limited account may show its own cached quota but cannot borrow
  another account's data. Paired Macs do not restore removed local accounts
  from older echoed snapshots.

## 0.1.27

### Fixed

- Switching to another Gemini account in the Mac app now immediately refreshes
  quota for the new account instead of continuing to reuse the previous
  account's cached OAuth token and project ID.
- When switching to an unused Antigravity account whose `agy usage --json`
  windows report 100% remaining with an unset reset time, the Gemini card now
  resets to 0% used rather than retaining the previous account's quota.

## 0.1.26

### Added

- When Antigravity (`agy`) is installed, the Mac app reads Gemini and
  Claude/GPT quota from `agy usage --json`, so the Gemini card shows live
  limits without a statusLine hook and without the Code Assist `HTTP 403`
  on personal Google accounts. It falls back to the statusLine cache and the
  Code Assist API when `agy` is missing or fails.

### Fixed

- The Agent Sessions card lists sessions newest first by their last
  conversation, matching the time shown on each row and in the card subtitle.
  Previously a background write to an old session could move it to the top.
- Gemini CLI and Antigravity sessions in the Agent Sessions card can now be
  expanded to read their messages and tool calls. Context injected by Gemini
  CLI hooks is no longer shown as your message or hides it.
- An expanded agent session keeps scrolling to its newest entry while it is
  working, also after the transcript reaches its 40-entry window.
- The Antigravity statusLine hook now also protects the 5-hour Gemini and
  Claude/GPT quota windows from stale sessions, and leaves `antigravity.json`
  untouched when quota has not changed, so its freshness badge stays accurate.
  The Mac app picks up a newer statusLine cache immediately instead of after
  up to two minutes.

## 0.1.25

### Added

- The Gemini card in the Mac app now shows Antigravity's separate Claude/GPT
  5-hour and 7-day quota limits (`3p-5h` and `3p-weekly`) alongside Gemini's
  own windows, retaining them when Code Assist API results win and showing idle
  5-hour windows as 0% with no active window.

### Fixed

- The Antigravity statusLine hook (`hooks/antigravity-statusline.sh`) now
  prevents stale sessions from overwriting newer `gemini-weekly` and
  `3p-weekly` quota usage within the same reset window or after a window resets.
- Both the Mac app and Linux TUI now suppress persistent `HTTP 403` error
  notices when falling back to cached Antigravity statusLine quota on personal
  Google AI accounts, keeping only the cached freshness badge while preserving
  uncached 403 and non-403 errors.

## 0.1.24

### Fixed

- The Mac app now shows 100% used when Gemini's 7-day quota is exhausted and
  0% used when it is untouched, with the reset time preserved.

## 0.1.23

### Changed

- The e-paper `dashboard` layout now displays Claude, Codex, and Gemini
  together as three equal horizontal telemetry strips, with fixed status badges
  and session/event rows on the left, primary and weekly quota bars in the
  center, and today's tokens with a fixed 4-row model breakdown on the right.
  Gemini labels its primary quota as `PRIMARY WINDOW` rather than hardcoding
  5 hours, and single-provider modes keep their full-card layout.
- The e-paper `dashboard` mode now includes Gemini in active-provider wakeups,
  approval attention interrupts, and refresh signatures; the Mac app's mode
  selector and device summary rename `Dual` to `Overview` while preserving
  `dashboard` on the wire.

### Fixed

- Switching between single-provider e-paper modes with identical idle status
  now refreshes immediately instead of waiting out the throttle interval,
  transitions between `ERROR` and cached `STALE` states are detected in the
  refresh signature, and session age suffixes are preserved when long project
  or model names are truncated on the strip.

## 0.1.22

### Added

- Agent Sessions in the Mac app now displays per-session live metrics (latest
  context tokens, context window utilization, cache hit rate, and estimated API
  cost) for Claude Code, Codex, Gemini CLI, and Antigravity sessions, and opens
  an interactive Session Detail inspector with a 2×2 metric matrix, context
  progress bar, and scrollable latest-80 By Step call table with anomaly badges
  (`Low Cache`, `Slow`, and `Compaction`).
- Usage Statistics in the Mac app now shows host-filtered cache hit rate and
  net API cache savings (deducting cache-write premiums), plus a 366-day
  calendar heatmap in the Year view.
- Added `mcp/elink-mcp.py`, a zero-dependency stdio MCP server exposing the
  `get_usage_limits` tool so Claude Code, Codex, and the Antigravity CLI can
  query current provider quotas, reset times, scoped limits, and extra usage
  from the elink-ai bridge.

### Fixed

- Cluster aggregation in the Mac app now recomputes reset countdowns for remote
  nodes' model-scoped quota limits and drops expired entries instead of keeping
  stale minutes from the previous sync.

## 0.1.21

### Added

- Agent Sessions now shows recent output speed (`tok/s`) for Gemini CLI and
  Antigravity (`agy`) sessions alongside Claude Code and Codex. Gemini CLI
  counts both output and thinking tokens across tool-call turns, and
  Antigravity retains per-turn completion timestamps so multi-turn text
  conversations keep showing output speed.
- First stable release promoting the `0.1.21-rc1` through `0.1.21-rc19`
  milestones, including Gemini CLI and Antigravity provider tracking across the
  Mac app, Linux TUI, e-paper display, and cluster sync, signed in-app macOS
  updates, self-updating Raspberry Pi agent packages, and editable VPS server
  monitoring.

## 0.1.21-rc19

### Added

- Gemini is now a third provider next to Claude and Codex. The Mac app shows
  today's Gemini tokens and API cost, and lists running Gemini CLI and
  Antigravity (`agy`) sessions. It also shows Gemini's 5-hour and weekly
  limits when a source provides them: either the quota API, using your
  Gemini CLI login, or the Antigravity CLI's statusLine cache, written by
  `hooks/antigravity-statusline.sh`. Use the cache if the quota API rejects
  your account, as it can for personal accounts. Each refresh uses one
  source, so a window it does not report stays empty rather than being
  filled from the other. The menu bar's weekly figure includes Gemini.
- The Linux TUI gains a Gemini card, shown only when there is Gemini
  activity, so 80×24 terminals keep the two-column layout otherwise.
- The e-paper device has a new `gemini` display mode.
- Cluster sync carries Gemini usage between nodes on this version. Older nodes
  keep syncing Claude and Codex as before.

### Changed

- The e-paper device only wakes for approvals and activity from the providers
  its current mode shows: Claude and Codex on the dashboard, or the one
  provider in a single-provider mode. A waiting approval it cannot display no
  longer pulls the panel off the monitor page.

## 0.1.21-rc18

### Packaging

- Each release now includes the device agent package
  `elink-agent-vX.Y.Z.tar.gz` and its Ed25519 signature
  `elink-agent-vX.Y.Z.tar.gz.sig`. The agent version now follows the release
  version, so the e-paper footer shows the same version as the Mac app.

### Added

- The Raspberry Pi agent can update itself: `elink-agent-update.timer` checks
  GitHub Releases 10 minutes after boot and every 6 hours, installs a newer
  signed agent, restarts it, and rolls back if the new version does not come
  up. A rolled-back version is not retried automatically, and no update runs
  while the agent is stopped. To enable it, re-run
  `sudo sh install/install-pi.sh` from this version once, then
  `sudo systemctl restart elink-agent`. While the repository is private, put
  `GITHUB_TOKEN=<read-only token>` in `/etc/elink-ai/update.env`, owned by
  root with mode 0600.

## 0.1.21-rc17

### Packaging

- Each release now includes `elink-ai-vX.Y.Z.zip` and its Ed25519 signature
  `elink-ai-vX.Y.Z.zip.sig` for in-app updates. The DMG is still provided
  for manual installation, and `elink-ai-vX.Y.Z.dmg.sig` is no longer
  published.

### Fixed

- “Update and Relaunch” no longer fails with a permission error on the
  `mount` folder. macOS does not let the app read a mounted disk image, so
  updates are now installed from the signed zip. In-app updates did not work
  in 0.1.21-rc16: install this version manually once, and later versions can
  update from within the app.

## 0.1.21-rc16

### Packaging

- Each release now includes `elink-ai-vX.Y.Z.dmg.sig`, an Ed25519 signature
  of the DMG used by in-app updates.

### Added

- Software Update can now install a new version in place: click
  “Update to vX and Relaunch” and Elink AI downloads the release, verifies its
  signature, replaces the app and reopens it. If the update cannot be installed
  automatically, the reason is shown and the DMG download remains available.
  This version must be installed manually once; later versions can update
  from within the app.

## 0.1.21-rc15

### Fixed

- In single-provider mode, the e-paper dashboard's large five-hour usage
  percentage now stays fully above its progress bar instead of having its
  lower edge covered by the bar.

## 0.1.21-rc14

### Fixed

- Codex quota windows that have not started now show “No active window”
  instead of a reset countdown that returns to nearly seven days on every
  refresh. Active windows still show their reset time when usage rounds to 0%.
- Reset countdowns from cached usage and other hosts now decrease with time,
  even between quota refreshes.

## 0.1.21-rc13

### Added

- Servers can be edited after they are added. Rename a server from the pencil
  next to its name on the Servers page or in VPS Monitoring settings, and
  replace its API key in settings; a new key is validated with KiwiVM before
  it is saved. Renaming never calls KiwiVM.

### Changed

- The receipt's top edge now tears like real paper, with an irregular edge
  that matches the stub left in the printer. A torn-off receipt stays inside
  the panel while you hold it and when you let go.

### Fixed

- Printing a receipt is smooth instead of feeding out in jerky steps, and
  dragging to tear it no longer stutters.

## 0.1.21-rc12

### Added

- After tearing off a usage receipt, a share page shows the receipt image
  with buttons to share it through the system share sheet, copy it again,
  show it in Finder, or print another.

### Changed

- Tearing the receipt now looks like tearing real paper: pull down and to one
  side and the tear runs along the cutter from the opposite edge, leaving a
  jagged stub in the printer. Once it comes loose the receipt follows the
  pointer and flies off when released, and it is no longer clipped while it
  tilts.

## 0.1.21-rc11

### Added

- The menu-bar panel can print a combined Claude and Codex usage receipt for
  today, the last 7 or 30 days, or the last 12 months. It lists the
  API-equivalent cost per client and model, token totals, cache hit rate and
  session count. The receipt feeds out of a printer slot; pull it down to tear
  it off, and it is copied to the clipboard and saved to Downloads as an image.

### Fixed

- Usage costs now price Claude Opus 5.5, GPT-6 Sol, GPT-6 Astra and GPT-5.6
  Luna, which were previously left out of the totals, and use the current
  published rates for Claude Sonnet 5 and GPT-5.6 Sol.

## 0.1.21-rc10

### Added

- Each agent session and subagent row in the menu-bar panel shows the output
  rate of its recent model responses (for example `62 tok/s`), so slow models
  are easy to spot.
- The e-paper device can show an instant feedback toast in its top-right
  corner through `POST /v1/display/toast`, so input no longer looks ignored
  while a multi-second full refresh is pending.

### Fixed

- The menu-bar app no longer uses sustained CPU in the background. Session
  scans skip transcripts that are too old to show and reuse parsed results
  for files that have not changed, and Codex usage rereads only the log files
  that actually changed instead of every file written that day.
- Status requests and hook events no longer stall behind usage-log parsing.

## 0.1.21-rc8

### Changed

- The e-paper AI dashboard and device-monitor page now share a PocketJS-inspired
  mission-control design, with stronger numeric hierarchy, compact telemetry
  modules, pill-shaped status and progress treatments, and solid 1-bit depth.
  Every dynamic element remains inside its existing fixed refresh region.

### Fixed

- The device-monitor address line wraps whole interface/address pairs onto its
  reserved second line instead of clipping the final interface when a device
  has several LAN, overlay, or container-network addresses.

## 0.1.21-rc7

### Added

- The device-monitor page lists every network interface the device has an
  address on, so a machine that is also on an overlay network shows both its
  LAN and overlay addresses instead of only the one its default route uses.
  The device API reports the same list.
- The monitor page's timestamp carries seconds, so a page that updates every
  few seconds no longer looks frozen between minute boundaries.
- The menu-bar panel says which page the e-paper is actually showing. While
  the panel sits on the device monitor the card reports that instead of the
  usage layout, which is what the picture beside it was already showing.

### Changed

- Once the monitor page reaches the panel it stays for a minimum dwell, so
  intermittent AI activity no longer flips the screen back and forth, at two
  full refreshes a time. A pending permission request still switches back
  immediately.
- An optional `[display] keep_awake_s` lets the panel stay initialised between
  dense refreshes, taking a region refresh from about 1.25s to about 0.47s.
  It defaults to off, and the window is bounded so the panel is never left
  powered indefinitely.

### Fixed

- A monitor update repainted the whole screen once a minute. The change was
  2.6% of the pixels; the frame differ collapsed every scattered edit into one
  bounding box and crossed its escalation threshold. Nearby edits now merge
  pairwise, and when that would still cross the threshold the update spends a
  few more windows rather than repainting everything.
- Only one region of a partial refresh ever reached the panel: each window
  overwrote the previous one's coordinates before a single refresh command.
  Every window now gets its own refresh cycle, which is what made the seconds
  on the monitor page stand still until a full refresh.
- The monitor page no longer waits out a coalescing window meant for pages
  that repaint on data changes, and the main loop wakes often enough for the
  configured cadence to mean what it says.

## 0.1.21-rc6

### Added

- When AI usage goes idle, the e-paper panel now flips to a device-monitor
  page and flips back the moment a session starts. It leads with CPU load,
  usage, and a trend of the last 30 samples, then memory, disk, temperature,
  and network rates, and closes with the panel's own refresh health, the
  hostname, and the device's IP address.
- The device API reports the device's IPv4 address on its default route in
  `ip_address`, so a client can find the panel without reading the screen.

### Changed

- The monitor page is grouped by hairlines drawn between its boxes instead of
  a border around each card, which keeps a steady-state tick to a region
  refresh of well under 1% of the screen rather than repainting a whole card.
- The CPU trend scales to its own peak, so an idle device shows a readable
  chart instead of a flat line at the bottom of the axis.

## 0.1.21-rc5

### Added

- The macOS panel can monitor Bandwagon VPS instances through KiwiVM. The main
  page shows state, memory, disk, and monthly traffic at a glance, while a
  read-only detail page includes load, addresses, SSH port, OS, and the traffic
  reset date. API credentials are validated before being stored locally.
- An optional LaunchAgent helper can anchor Claude's rolling five-hour window
  to chosen workday boundaries by sending a minimal Haiku message only when no
  window is active.

### Fixed

- Expired Claude credentials are now renewed by delegating to the installed
  Claude CLI, avoiding stale usage data while an otherwise idle Claude session
  is open and leaving refresh-token rotation to its owner.
- Copy, cut, paste, and select-all keyboard shortcuts work again in the
  menu-bar panel's token, pairing, cluster, and lighthouse text fields.

## 0.1.21-rc4

### Packaging

- The installer is built with `hdiutil create` instead of a makehybrid and
  convert pair, and extended attributes are stripped before imaging. The
  previous route produced a disk image whose signature no longer verified.

### Added

- The Claude and Codex cards show the pay-as-you-go pool that sits on top of
  the subscription: a bar, the month's spend against the cap, and the percent
  used. Codex spend limits are counted in credits and are never shown with a
  currency symbol, and the Codex credit balance appears when the account has
  one.
- Limits that apply to a single model now get their own bar under the
  account-wide weekly one — Claude's per-model weekly allowances and Codex's
  additional rate limits such as Codex Spark. A model can be exhausted while
  the account total still has room, and that is now visible at a glance.
- Each card carries a cost line for today and the trailing 30 days. This is
  what the same usage would have cost at list API rates, not a bill: the usage
  runs on a subscription. Models with no published price are flagged rather
  than counted as zero.
- The bridge publishes the new figures, so the terminal dashboard and the
  e-paper agent read the same numbers. All fields are additive and older
  clients are unaffected.

### Fixed

- An expired Codex login is now recognised from the credential itself instead
  of being spent on a request that can only fail. The card falls back to the
  windows recorded in session logs and says the login expired, rather than
  reporting a usage endpoint error every two minutes.
- Claude usage requests identify themselves as Claude Code, which is the
  client that endpoint serves.
- Claude's extra-usage amounts are scaled by the precision the API reports.
  Read verbatim, a $100 cap would have been displayed as $10000.

## 0.1.21-rc3

### Added

- Elink can validate and store a dedicated long-lived token generated by
  `claude setup-token` in the macOS login Keychain. The settings panel uses a
  secure field and can replace, repair, or remove only Elink's own credential.

### Fixed

- Claude usage updates no longer depend on credentials inherited by a terminal
  process. Elink's credential takes priority while the existing Claude Code
  file, Keychain, environment, and login-shell discovery remain as fallbacks.
- Replacing a credential validates it against the Claude usage endpoint before
  overwriting the old Keychain item, rebuilds the item's access control, and
  can recover from a malformed stored value.
- A forced refresh requested while an older credential request is in flight
  now schedules a second fetch before completing, so stale 401 or 429 results
  cannot overwrite a newly validated credential.

## 0.1.21-rc2

### Fixed

- The Claude usage card now skips expired or malformed file credentials and
  falls through to the refreshed Keychain or login-shell token. If every
  source is exhausted, it reports the confirmed expiry instead of hiding it
  behind a Keychain error or repeatedly triggering API rate limits.

## 0.1.21-rc1

### Added

- The panel now has a theme you can switch in settings. The new default,
  `washi`, is a warm paper-and-ink palette; the previous purple scheme is kept
  as `violet` and reproduces its old colours exactly. The choice is remembered
  across restarts.

### Changed

- The mesh detail page draws latency and reachability as a single chart instead
  of a strip above a line. Each five-minute bucket gets its own min–max bar, so
  a one-off spike stays inside the five minutes it happened in instead of
  smearing into a hill across neighbouring buckets.
- The latency axis is logarithmic. A single 481ms spike used to squash the
  everyday 10–35ms range into the bottom twentieth of the plot, which is
  precisely where the jitter you are looking for lives.
- Packet loss is drawn along the baseline at a height that follows how much was
  lost, so a node that drops one probe every five minutes no longer looks as
  serious as one that is genuinely down.
- The lighthouse-side latency is collapsed by default behind a toggle. The
  local view answers "can I reach it and how fast", which is the question you
  ask first; the far side is a follow-up and used to cost a second full-height
  chart per node.

### Fixed

- Warning and error colours in light mode sat at 2.2:1 against the panel
  background, below any readable threshold. Every status colour now clears
  4.2:1 in both light and dark mode.
- Buttons drew white text on hover regardless of the hover fill, so a light
  theme produced light-on-light text.
- The segmented control kept the system blue and stayed visually detached from
  the rest of the panel.
- The 7-day progress bars on the Claude and Codex cards were misaligned by
  10pt whenever one provider had no active 5-hour window.

## 0.1.20

### Changed

- The e-paper screen now marks usage as `STALE` rather than `ERROR` when the
  quota API is unreachable but the cached percentages are still trustworthy, and
  reserves the inverted badge for things that actually need attention. An error
  with no usable figures behind it still reads `ERROR`.
- The Raspberry Pi agent versions independently of the macOS app, starting at
  0.1.13, so the version shown on screen and by `/v1/device` identifies the code
  actually deployed.

### Fixed

- The menu bar stopped responding after a couple of hours while the HTTP service
  kept answering normally. Each timed-out `ps`/`lsof` probe stranded a dispatch
  thread for good; once 64 were gone, everything scheduled on a global queue
  starved and the app could not recover without a restart.
- Update checks could hang permanently. The GitHub CLI fallback waited for the
  process to exit before reading its output, so enough output on either pipe
  deadlocked both sides — and because the in-flight guard never cleared,
  every later check was refused for the life of the process.
- Claude usage could stay rate limited indefinitely. The response headers were
  discarded, so a `Retry-After` of 414 seconds went unseen and the fixed backoff
  retried every 360 seconds — always inside the window the server had asked us
  to wait out. Backoff now follows what the server asks for.

## 0.1.20-rc4

### Added

- E-ink dashboard updates now support bounded dynamic session and event rows,
  region refresh telemetry, and Linux TUI release artifacts for arm64 and
  amd64.

### Changed

- The display agent exposes refresh duration, BUSY wait, refresh counters, and
  planned area to support hardware soak validation.

### Fixed

- Dynamic provider status and session content stays inside fixed dashboard
  regions, preserving the full-frame fallback and privacy bounds.

## 0.1.20-rc3

### Fixed

- Codex showed no cost in any range, despite months of recorded usage. The
  history backfill wrote only this Mac's own table, while a paired Mac reads the
  cluster one — so a provider that happened to be idle today never landed there
  at all. The backfill now fills both, and databases from the previous build are
  rebuilt once on launch to pick up what they are missing.

## 0.1.20-rc2

### Fixed

- The week, month, and year cost no longer stops at today. The breakdown behind
  it was only recorded going forward while token totals were backfilled, so a
  wider range showed the same figure as Day — reported from a build where both
  read $41.97 against token counts that differed ninefold. History is now
  backfilled from the session logs alongside the totals.
- In a cluster the cost covered only this Mac while the tokens above it covered
  every host. Both now read the same set of machines.
- The cost says how much of the range it actually covers whenever some usage has
  no breakdown behind it — a host still on an older build sends none, and its
  usage would otherwise go missing from the total without a word.

## 0.1.20-rc1

### Added

- Usage now shows what it would have cost at list API prices, both in the
  macOS stats panel and in the terminal dashboard. The figure is a conversion,
  not a bill — subscription usage is not charged per token — and models with no
  published price are named rather than counted as zero.
- Prices are built in for the current Claude and Codex models and can be
  overridden with a `pricing.json` next to the usage database, so a rate change
  or a new model does not have to wait for a release.

### Changed

- Daily usage is now also recorded per model *and* category, which is what makes
  a cost possible: the rate depends on both, and output runs five times input
  while a cache read costs a tenth of it.
- Cluster snapshots carry that breakdown so each host can price the others'
  usage. Amounts never cross the network — every node converts with its own
  price table — and snapshots from older hosts no longer look like empty ones.

## 0.1.19

### Fixed

- The app no longer crashes after a few minutes of running. The NAT probe
  contacted each STUN server twice per round and aborted the whole app when
  the second attempt lost a packet, which it eventually always did.

## 0.1.18

### Added

- Each host in a sync cluster now has its own colour in the usage device
  share, kept consistent across ranges and across machines

### Changed

- The usage statistics `Day` range now splits by host like the other ranges:
  snapshots carry the day's hour-by-hour distribution between hosts. A host
  still on an older version keeps syncing and simply contributes no hourly
  detail, reported as unknown rather than as zero
- The device share now appears whenever the cluster has more than one host,
  even when a single machine did all the work, instead of disappearing and
  leaving the host filter above it unexplained

### Fixed

- The bridge no longer re-reads the whole day's Claude transcripts every five
  seconds. It used around 14% of a CPU core continuously with nothing to
  report, climbing through the day as transcripts grew; a pass now costs
  whatever was appended since the last one
- A host that upgrades and then stays idle now still publishes the hourly
  distribution it had already collected that day

## 0.1.17-rc9

### Added

- The Nebula overlay page opens with a summary of what broke and when, sorts
  nodes by severity so a down host is never buried below healthy ones, and
  prints outage spans as clock times next to each node
- The usage statistics `Day` range now shows the host filter and the per-device
  share, matching the other ranges

### Changed

- Nebula overlay nodes collapse to a summary row by default; expanding one
  shows its latency charts, which now label their own axis range
- Occasional single-packet loss is drawn as a thin mark instead of filling its
  cell, so a real outage stands out against normal background loss

### Fixed

- A lighthouse serving implausible values can no longer crash the app: roster
  and history documents are now bounded where they are parsed
- The Raspberry Pi agent no longer accepts an arbitrary bridge address from the
  network, rejects redirects to other hosts, applies the minimum refresh
  interval to manual refreshes, and bounds concurrent connections
- A lighthouse with no configured listen address now binds its own overlay
  address instead of every interface; the roster names every node and its WAN
  mapping and is served without authentication
- The example LaunchAgent writes its log under `~/Library/Logs` instead of a
  fixed name in the shared `/tmp`

## 0.1.17-rc7

### Changed

- Nebula overlay history now includes a one-hour range and opens with that
  range selected by default

### Fixed

- Nebula overlay history now refreshes while its page remains open
- The two Agent Sessions summary cards now keep matching heights when
  collapsed

## 0.1.17-rc6

### Packaging

- Linux releases now include an `amd64` `elink-tui` archive alongside the
  existing `arm64` archive

### Changed

- Nebula overlay history now opens inside the menu-bar panel instead of a
  separate window

## 0.1.17-rc5

### Added

- macOS now opens a dedicated Nebula history window with 6-hour, 24-hour, and
  7-day views of latency, packet loss, and missing probe intervals
- `elink-tui --headless` now retains five-minute lighthouse probe history so
  macOS can compare local and lighthouse views of past tunnel outages

## 0.1.17-rc4

### Added

- macOS and `elink-tui` now show the Nebula overlay with per-host reachability,
  latency history, outage markers, and lighthouse-assisted tunnel diagnosis
- STUN checks now report the current external endpoint and whether NAT preserves
  or rewrites the local source port
- `elink-tui --headless` can expose Nebula lighthouse observations so clients
  can compare remote activity with their own overlay reachability

## 0.1.17-rc3

### Added

- Multi-Host Sync nodes in the macOS settings can now be expanded to show
  their connection address, node ID, and recent connection timestamps

### Changed

- Multi-Host Sync and related documentation now consistently use host
  terminology for both macOS and Linux machines

## 0.1.17-rc2

### Fixed

- macOS launch-at-login now follows the currently installed application after
  upgrades, preventing an older copy from starting after reboot
- Agent Sessions now recognizes running Claude Code processes for project
  paths containing dots, underscores, or other punctuation, so their pet and
  live state display correctly

## 0.1.17-rc1

### Changed

- The macOS Agent Sessions card now starts collapsed and can be expanded or
  collapsed from its header

### Fixed

- The menu-bar panel now stays anchored below its status item and keeps its
  header and footer visible when dashboard content exceeds the screen height
- Usage-statistics range controls now remain inside the card at narrow widths
  and with English labels

## 0.1.16

### Added

- The macOS panel now lists live Claude Code and Codex terminal sessions with
  working, idle, and finished states plus collapsible subagents
- Usage statistics now include an hourly day view and token category breakdown
- The macOS interface can switch between Chinese and English
- The macOS cluster panel can copy a generated pairing code with one click

### Changed

- Cluster UI text now refers to hosts instead of Macs so Linux TUI peers are
  represented accurately

### Fixed

- `elink-tui` cluster JSON now uses the Swift protocol's `ID` field spelling,
  restoring pairing and synchronization with the macOS app while accepting
  the previous TUI spelling when reading data

## 0.1.16-rc2

### Added

- The macOS panel now lists live Claude Code and Codex terminal sessions with
  working, idle, and finished states plus collapsible subagents

## 0.1.16-rc1

### Added

- The macOS cluster panel can copy a generated pairing code with one click

### Changed

- Cluster UI text now refers to hosts instead of Macs so Linux TUI peers are
  represented accurately

### Fixed

- `elink-tui` cluster JSON now uses the Swift protocol's `ID` field spelling,
  restoring pairing and synchronization with the macOS app while accepting
  the previous TUI spelling when reading data

## 0.1.15

### Packaging

- GitHub Releases now include an `elink-tui` Linux binary for `arm64`

### Added

- `elink-tui`: a keyboard-driven Linux terminal dashboard (Rust) mirroring the
  macOS cards — working/idle/offline state, today's per-model tokens, and
  5-hour/weekly quota bars with reset countdowns. It reads `~/.claude` and
  `~/.codex` locally (with statusline-cache and session-log quota fallbacks)
  or polls a mac-app bridge remotely, switchable at runtime
- `elink-tui` local mode accepts the bridge's `POST /v1/event` hook requests,
  enabling live working/idle transitions and permission-request alerts from
  the existing hook scripts
- `elink-tui` caches the last fetched quota in its private SQLite usage store
  so usage bars appear immediately after
  a restart, and quota fetches run off the poll loop so the dashboard stays
  live during slow networks
- `elink-tui` usage-history page (`s`): daily token charts and per-model
  totals over week/month/year ranges, backfilled from existing session logs
  and persisted to `~/.local/state/elink-ai/usage.db`
- `elink-tui` serves its local snapshot on `GET /v1/status` in the bridge
  wire format, so a Raspberry Pi agent can use a Linux machine as its data
  bridge
- `elink-tui` device page (`d`): live e-paper preview rendered in the
  terminal, display-mode switching, smart/full refresh, and one-key
  "use this machine as the data bridge"
- `elink-tui` update check (`u`) against GitHub Releases with a `gh` CLI
  fallback for private repositories, a `--compact` one-line output for
  tmux/waybar status bars, and a terminal title showing the worse weekly
  quota percentage
- `elink-tui` cluster statistics can cycle between all nodes and a single
  node, with per-node token shares in the aggregate view
- `elink-tui` advertises and discovers same-cluster mac-app/TUI peers over the
  shared `_elink-ai._tcp` mDNS service when its bridge listens on the LAN

### Changed

- `elink-tui` quota, history, timezone metadata, and encrypted cluster state
  now share `~/.local/state/elink-ai/usage.db`; previous JSON stores are
  imported once without deleting the recoverable source files
- Usage-history timezone changes now rebucket data and advance the timezone
  marker atomically while conserving usage no longer reconstructable from logs

### Fixed

- macOS cluster discovery now ignores co-located bridges to prevent the same
  machine's usage from being counted twice

## 0.1.15-rc1

### Packaging

- Release candidates are published through GitHub's prerelease channel while stable tags remain regular releases

### Fixed

- Codex subagent token counts logged before model metadata were attributed to `unknown`; existing usage history is rebuilt once to correct the model attribution

## 0.1.14

### Changed

- Multi-Mac pairing now uses high-entropy 16-character codes and authenticated key exchange, with explicit errors for clients using the retired pairing protocol

### Fixed

- Raspberry Pi refresh failures stopping polling, dropping queued refreshes, or reporting successful panel updates as failed when only preview or state persistence failed
- Multi-Mac synchronization races leaving stale credentials or usage data, recording failed pulls as successful, and requiring the statistics view to be reopened before changes appeared
- Usage history and cluster snapshot writes partially committing or crashing the app on database errors, plus time-zone migrations mishandling equivalent zone aliases and deleted-log residue
- Claude Code hook settings being written with permissions that were broader than owner-only access
- Claude and Codex provider cards having uneven heights in the usage panel

## 0.1.13

### Added

- Per-Mac token shares and model usage in cluster statistics, including breakdowns for the hovered day or month

## 0.1.12

### Packaging

- macOS app and Raspberry Pi agent versions are aligned at 0.1.12 for clearer deployment identification

### Added

- Running Raspberry Pi agent version in the e-paper footer and macOS device status

## 0.1.11

### Fixed

- E-paper refreshes staying unchanged indefinitely, blocking local APIs while the panel was busy, or dropping refresh and display-mode requests that arrived during an in-progress update
- Multi-Mac daily usage and chart labels drifting across time zones, and statistics remaining filtered to a Mac after that node left the cluster
- Transient empty log or quota responses clearing previously recorded usage, along with cluster synchronization races and acceptance of remote snapshots claiming the local Mac's identity
- Malformed or slow HTTP clients crashing or holding bridge and agent connections open indefinitely
- Claude Code hooks missing permission and elicitation events, and hook installation failing on empty, null, malformed, or non-object settings and event payloads

## 0.1.10

### Packaging

- CI and Universal macOS releases now run on the project's self-hosted Mac mini, with explicit `arm64` and `x86_64` architecture verification

### Fixed

- Menu-bar weekly usage not reflecting the combined usage from paired Macs
- Claude HTTP 429 responses appearing as a persistent update failure instead of showing cached status or the quota reset time
- E-paper usage percentages above 100% being capped at 100% even though the macOS app showed the exact value

## 0.1.9

### Changed

- Settings cards now left-align consistently, with expand chevrons moved to the trailing edge of the header row

### Fixed

- Claude usage never updating when Claude Code authenticates via the CLAUDE_CODE_OAUTH_TOKEN environment variable instead of a credentials file or the Keychain
- The bridge silently running without its HTTP server when port 8765 was still held by an old instance during a restart; the listener now logs the failure and retries

## 0.1.8

### Added

- Setting to disable the e-paper device connection entirely

### Fixed

- Multi-Mac Sync feedback keeping a stale "sync failed" message after the underlying error had actually recovered

## 0.1.7

### Fixed

- Single-node Multi-Mac Sync settings hiding the address and pairing-code fields needed to join an existing cluster

## 0.1.6

### Packaging

- Distribute the macOS app as a Universal Binary for Apple Silicon and Intel Macs

### Fixed

- Application failing to launch on Intel Macs because the release binary only supported `arm64`

## 0.1.5

### Added

- Encrypted peer-to-peer usage aggregation across paired Macs on the same LAN or VPN

### Fixed

- Multi-Mac pairing and persisted sync state handling
- Software update card only responding to clicks on part of its surface
