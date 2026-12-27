# Changelog

All notable changes to kktcli. Versions follow `MAJOR.MINOR.PATCH` (see `VERSION`);
breaking changes are marked **BREAKING**.

## 0.3.0 — 2026-12-27

- **BREAKING** Text, image and file sending is on by default, including on upgrades
  without a saved setting. Run `kktcli config set send off` to opt out. Explicit opt-outs
  persist. Invalid settings block sending. MCP tools still default to preview.
- Added `send-file` and `kktcli_send_file` for one local attachment, including ZIP files.
  Preview shows the recipient, file name and size. Sending brings KakaoTalk forward.
- Check the exact focused chat input before paste or Enter. Preserve changed drafts and
  clipboard contents. Verify an appended outgoing row against the prior transcript
  so older matching messages cannot by themselves signal success.

## 0.2.1 — 2026-11-27

### Authors
- Fixed: other people's messages were attributed to `(me)`. A row without a name and without
  a time label was judged by whether its bubble reached the right edge of a transcript frame
  read when the window was found; when the window moved or resized before the rows were read
  (seen live after `--legacy-open --all-history`), other people's continuation bubbles counted
  as right aligned. In one room 38 of 499 messages were attributed to the reader. Each row is
  now measured against its own AXCell frame, read together with its content, and the
  transcript frame is no longer used at all.
- `(me)` now needs positive evidence. The row's geometry and its time label must not disagree,
  and every result is checked against KakaoTalk's grouping (the time label ends a sender's
  group; another person's group after mine, a system line or a date separator starts with
  their profile button). A contradiction gives `side: "unknown"` and `author: null` for the
  rows involved instead of a guess.
- Fixed: a static text inside a shared card (a song title) was taken for the sender's name,
  turning the reader's own card into a message from someone named after the song. A sender
  name now exists only in a row with a profile button (described "프로필", or an untitled
  36 pt square at the row's top left corner).
- Removed the unused kmsg-era `KakaoTalkTranscriptReader`, which defaulted a missing author to
  `(me)`.

### Chat list
- Fixed: `read` failed with `CHAT_LIST_UNAVAILABLE` when a query left in the search field
  filtered the chat list to a few rooms, one of them without messages; list recovery, which
  would have cleared the query, never ran. A group room without messages (title and member
  count only) now counts as a chat row, and on the 채팅 tab with a query in its search field a
  filtered (even empty) table counts as the chat list.
- `chats`, `send`, `send-image` and `watch` clear a query left in the search field before using
  the list (same two presses as list recovery), so `chats` no longer lists only the matching
  rooms and `send` never checks same-name rooms on a filtered list; otherwise they fail with
  the new `CHAT_LIST_FILTERED` and do nothing.

### Other
- `inspect` no longer brings KakaoTalk to the front when it shows no window on this desktop;
  pass `--allow-activate` for that, as with the other commands.

## 0.2.0 — 2026-11-26

### Chat IDs
- **BREAKING** Same-name rooms are never paired by list position any more. A chat_id is
  kept only on an exact preview match or by one-to-one elimination; otherwise the old IDs are
  retired and the rows get new ones. A retired ID fails with `CHAT_ID_STALE` (exit 5) instead
  of reaching another room; a chat_id that cannot be told apart from same-name rooms fails
  with `CHAT_AMBIGUOUS` (exit 6) and lists the candidates. Fixes chat_ids swapping between
  same-name rooms, which could make `send --chat-id` reach the wrong person.
- Same-name groups are matched by more than the preview, in this order: exact title, then
  preview + time text + member count, then preview, then one-to-one elimination (each key
  only when unique among both rows and records). Fixes rooms whose titles differ only in
  punctuation, or that share a name and have empty previews, getting new IDs on every
  `chats` and then failing with `CHAT_AMBIGUOUS`. Rooms identical in every feature get
  `chat_id: null`; their existing IDs are kept as a set and answer `CHAT_AMBIGUOUS` instead
  of being retired and reissued on every scan. `read --chat-id` uses the same matching, so an
  ID from `chats` resolves right away.
- The registry (`~/.kktcli/chat-registry.json`) moves to schema 3 (time text and member
  count per record); existing IDs are kept.
- Fixed: chat-registry updates were lost between concurrent kktcli processes. Each process
  kept its own copy of the registry and wrote it back whole, so a long-running `watch`, MCP
  server or batch read overwrote chat_ids another process had just given out (a fresh ID from
  `chats` then failed with `UNKNOWN_CHAT_ID`). Every change now re-reads the file under an
  exclusive lock (`~/.kktcli/chat-registry.lock`), applies to that copy and replaces the file
  atomically (0600); a scan that changed nothing but timestamps writes nothing. A file of a
  newer schema is never overwritten, and an unreadable one is kept aside
  (`chat-registry.json.unreadable-<time>`) instead. `~/.kktcli/ax-cache.json` (AX paths) is
  written the same way, and the main window's element id moved to its own file
  (`main-window-id.json`) instead of sharing `ax-cache.json`. Processes of earlier builds
  still write the old way: stop them before running this one.

### Reading, keeping and exporting
- Read messages are kept in `~/.kktcli/messages/<chat_id>.jsonl` (plain text, directory
  0700, files 0600); `read --no-save` skips it, `kktcli store clear` deletes it.
- New `kktcli search` over the kept messages.
- New `kktcli export` (Markdown by default, `--format json|csv`; CSV has a BOM for Excel on
  the Mac) with `--chat-id`, `--since`, `--until`, `--author`, `--grep`, `--out`.
- New `templates/방-요약.md`, a one-page room digest frame teams can copy and edit.
- New `read --all-history`: scrolls up until the top of KakaoTalk's local history or until no
  more rows load (120 s budget, `--scrollback-timeout`), without a message limit. New
  `meta.history` (`complete`, `stopped`, `earliest_date`). Older messages need the user's own
  "지난 대화 보기" authentication in KakaoTalk; kktcli never presses it.

### Main window on any desktop
- **BREAKING** The main window is found wherever it is, without bringing KakaoTalk to the
  front: on another desktop or full-screen Space by its Accessibility element id (read in
  place, `meta.main_window: "other_desktop"`; id cached in `~/.kktcli/main-window-id.json`; private
  function looked up at run time, skipped where missing, off with
  `KKTCLI_NO_ELEMENT_ID_SCAN=1`); a closed one is opened with 창 > 채팅 (⌘2), which does not
  activate KakaoTalk (`opened_via_window_menu`). 카카오톡 열기 now needs `--allow-activate`
  even when KakaoTalk is in front. Used by `read`, `chats`, `watch`, `send --preview` and list
  recovery; `watch --all` only reads (status `main_window` with `location`). `send` and
  `send-image` do not send to a room window on another desktop (`SEND_TARGET_UNCERTAIN`).
- `meta.main_window` can list several values, joined with a comma.
- `chats --keep-window` has no effect any more.

### Chat list
- Only an AXTable can be the chat list (the 친구 tab's list is an AXOutline); the scanner no
  longer accepts outlines or lists. The tab is switched with 창 > 채팅, or the `chatrooms`
  tab button only when that menu item is missing.
- Fixed: `chats` could read the 친구 tab as the chat list and write friends into the chat_id
  registry. The main window's table is now checked to be the chat list before `chats`,
  `read`, `send`, `watch --all` or any registry write uses it. On another tab kktcli presses
  KakaoTalk's 창 > 채팅 (⌘2) menu item once (through the activity guard; never 친구 or
  더보기) and reports `meta.main_window: "switched_to_chat_tab"`; otherwise it fails with
  `CHAT_LIST_UNAVAILABLE` and records nothing. List recovery never presses anything on a
  table that is not the chat list. A registry already polluted this way is not cleaned
  automatically: delete `~/.kktcli/chat-registry.json` to start over.
- Fixed: `watch --all` reported `main_window_not_visible` with `kakao_frontmost: false` when
  the main window was visible but showed another tab; it now reports `not_chat_tab` (and
  `chat_list_visible` once the list is back) and the real frontmost state.

### Watching
- **BREAKING** `watch <chat>` opens the room like `read` (activity guard, main-window policy,
  chat-list menu) instead of search and Enter, and never activates KakaoTalk by itself;
  `--poll-interval` now defaults to 1 s.
- New `watch --all`: polls the top chat-list rows (30, every 3 s) without clicking or
  scrolling and prints one JSON line per change (`new_message`, `unread_changed`,
  `new_room`); `--read` reads the changed rooms; `--duration`, `--count`.

### Sending
- **BREAKING** `send` and `send-image` go through the same activity guard, main-window policy
  and chat-list menu as `read` (no unconditional activate, no search/Enter, no blind-typing
  fallback). `send --preview` (`--dry-run` is an alias) sends nothing and shows the target,
  the last messages, a same-name warning and the exact text. Same-name rooms need a chat_id
  that resolves to exactly one row.
- **BREAKING** Sending is off by default. New `kktcli config get send` / `kktcli config set
  send on|off` (`~/.config/kktcli/config.json`); while off, `send` and `send-image` (except
  `--preview`) fail with `SEND_DISABLED` (exit 9) before touching KakaoTalk.
- A real send puts the text into the room's input box, re-checks right before the press that
  the same window still shows the same room, presses the room's own 전송 button once and
  verifies the new bubble. A draft already in the input box is never overwritten. There is
  no confirmation dialog.
- send-image restores the clipboard and the previously frontmost app.

### MCP
- **BREAKING** `kktcli_send` / `kktcli_send_image` are listed only while sending is on (a
  call while it is off returns `SEND_DISABLED`); `confirm` is removed; `mode` is `preview`
  (default, sends nothing) or `send`; results report `sent`, `cancelled` and
  `bubble_verified`.

### Install
- `install.sh` installs a release tarball after checking its SHA-256 (arm64), or builds from
  source; without `--version` (or `KKTCLI_VERSION`, or a checkout's `VERSION`) it installs
  the latest GitHub release. `make dist` builds `kktcli-<version>-macos-arm64.tar.gz` and its
  `.sha256`.

### Exit statuses
- New: 5 `CHAT_ID_STALE`, 6 `CHAT_AMBIGUOUS`, 8 send failures, 9 `SEND_DISABLED`.
  Unchanged: 3 refused (`--skip-unread`), 4 `OPEN_CHAT_LIST`, 64 usage, 75
  `KAKAOTALK_IN_USE`, 130 interrupted.

## 0.1.0 — 2026-11-25

First kktcli release, forked from kmsg 1.260921.0: rooms opened through the chat-list menu
without keystrokes, structured transcript parsing, unread rooms opened by default with
`--skip-unread`, long-message detection and experimental `--full-text`, batch reads, the
user-activity guard (`KAKAOTALK_IN_USE`), the main-window policy (`MAIN_WINDOW_NOT_VISIBLE`),
open-chat list detection (`OPEN_CHAT_LIST`), its own data directories and no network code.
