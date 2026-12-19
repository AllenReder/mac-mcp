# mac-mcp

[![AllenReder/mac-mcp MCP server](https://glama.ai/mcp/servers/AllenReder/mac-mcp/badges/score.svg)](https://glama.ai/mcp/servers/AllenReder/mac-mcp)

English | [简体中文](README.zh-CN.md)

A native Swift [MCP](https://modelcontextprotocol.io) server for personal data on macOS — Reminders, Calendar, Contacts, Notes, Mail, Messages, Photos, system notifications and access to selected folders. Zero third-party dependencies.

![mac-mcp architecture](docs/architecture.png)

## Features

- **One LaunchAgent owns all permissions** — Ships as a signed `.app` holding macOS TCC grants in a single background process, shared across every MCP client over a local Unix socket (`0600`) with in-process fallback.
- **Permission-scoped tools** — 26 tools split by domain and boundary (`*_read`, `*_write`, `*_delete`, `*_send`), 9 enabled by default, with strict schema validation and per-action policies.
- **Safe by default** — Uses public Apple frameworks first (EventKit, Contacts, PhotoKit, UserNotifications), shows a local confirmation dialog before sends or destructive actions, and supports `request_id` idempotency.
- **Zero dependencies** — Pure Swift, built directly with Swift Package Manager.

## Quick Start

**Requirements:** macOS 14+ (building from source requires Swift 6.0 / Xcode 16+).

### Install from Releases

```bash
mkdir -p ~/Applications
curl -fL https://github.com/allenreder/mac-mcp/releases/latest/download/mac-mcp-macos.zip -o /tmp/mac-mcp.zip
[ -x ~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp ] && ~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp uninstall || true
rm -rf ~/Applications/mac-mcp.app && ditto -xk /tmp/mac-mcp.zip ~/Applications && rm /tmp/mac-mcp.zip
~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp install
```

> Prebuilt releases are ad-hoc signed (not notarized). If you download via a browser, clear quarantine first: `xattr -dr com.apple.quarantine ~/Applications/mac-mcp.app`. Upgrading an ad-hoc build may require re-granting macOS permissions.

### Or build from source

```bash
git clone https://github.com/allenreder/mac-mcp.git
cd mac-mcp
scripts/install.sh
```

To keep TCC grants across rebuilds, sign with your own certificate:

```bash
SIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)" scripts/install.sh
```

### Connect your MCP client

For Claude Code:

```bash
claude mcp add mac -- ~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp
```

Or add it to any client's JSON config (use an absolute path if `~` is not expanded):

```json
{
  "mcpServers": {
    "mac": {
      "command": "~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp"
    }
  }
}
```

### Hermes and other Agent Plugins clients

[`agent-plugin/`](agent-plugin) is an [Agent Plugins v1](https://agent-plugins.org) package: the `mac` MCP server plus a skill that teaches the agent the permission flow and tool conventions. It starts the app you installed above and ships no binary. For [Hermes Agent](https://github.com/NousResearch/hermes-agent):

```bash
hermes plugins install mac-mcp
hermes plugins enable mac-mcp
```

On first use, ask your agent to call `access_read` (`{"action": "status"}`) and `access_request` for any missing permissions. Full Disk Access (for Messages and Mail search) opens System Settings directly.

### Try it on Glama

mac-mcp is listed on [Glama](https://glama.ai/mcp/servers/AllenReder/mac-mcp). There you can browse its tools, check its quality score, and try it in the [MCP Inspector](https://glama.ai/mcp/inspector) before installing.

## Tools

| Domain | Group | Tools | Backend |
|---|---|---|---|
| Permissions | `core` | `access_read`, `access_request` | — |
| Reminders | `core` | `reminders_read`, `reminders_write`, `reminders_delete` | EventKit |
| Calendar | `core` | `calendar_read`, `calendar_write`, `calendar_delete` | EventKit |
| Contacts | `core` | `contacts_read`, `contacts_write`, `contacts_delete` | Contacts |
| Notes | `core` | `notes_read`, `notes_write`, `notes_delete` | JXA |
| Mail | `comms` | `mail_read`, `mail_write`, `mail_delete`, `mail_send` | Envelope Index + AppleScript |
| Messages | `comms` | `messages_read`, `messages_send` | `chat.db` + AppleScript |
| Photos | `media` | `photos_read`, `photos_write` | PhotoKit + AppleScript |
| Notify | `notify` | `notify` (`post`, `ask`, `speak`) | UserNotifications, AppKit |
| Local files | `files` | `files_read`, `files_write`, `files_delete` | Foundation, Darwin, Spotlight |

- **Default tools (`"default"`):** `access_read`, `access_request`, `reminders_read`, `reminders_write`, `calendar_read`, `calendar_write`, `contacts_read`, `notes_read`, `notes_write`.
- **Full schema:** run `mac-mcp tools --all`.
- **Experimental actions:** `mail_send`, `messages_send`, Mail draft actions (`draft_get`, `draft_update`, `reply_draft`, `forward_draft`), Mail/Notes `attachment_export`, and Photos semantic search (`query`) are hidden unless `experimental = true`.

## Configuration

Optional config at `~/.config/mac-mcp/config.toml` (override with `MAC_MCP_CONFIG`):

```toml
tools = ["default", "comms", "photos_read"]  # group names, tool names, or "all"
experimental = false                         # enable unverified actions

[policy]                                     # allow / confirm / deny
mail_send = "confirm"
"reminders_delete.list" = "deny"

[files]                                      # allowed roots for attachments, import, export
roots = ["~"]
```

Send actions (`mail_send`, `messages_send`) default to `confirm`; setting a policy to `allow` skips confirmation dialogs.

### Read local files

Add `"files"` to the top-level `tools` array, keeping any existing selections. Then opt in and grant individual folders under `[filesystem]`, even if you already use `"all"`. The legacy `[files].roots` setting only controls attachments and imports/exports. Every client of the same background agent shares these grants. Start with a small folder.

```toml
tools = ["default", "files"]

[filesystem]
enabled = true
read_roots = ["~/Documents/Shared"]
write_roots = []
delete_roots = []
exclude = ["**/build/**", "*.log"]
show_hidden = false
```

Start with `files_read` action `roots`, then browse with `list`, `tree` or `stat`. Use absolute or `~/` paths. Exclusions match each name below the grant, case-insensitively. Both `build` and `**/build/**` skip build directories and their contents. Dotfiles and Finder-hidden items are hidden by default. Symlinks, multiply linked files, special files, the active config and sensitive names such as `.ssh`, `.git`, `.env` and `*.pem` are always skipped. Invalid config reloads suspend file grants.

- `read` pages UTF-8 text from a one-based line offset. Pages default to 200 lines and cap text at 64 KiB. Long lines can span pages. Replace `offset` with `cursor` to continue. Restart after a version conflict.
- `search` filters files by name, extension, date and size. For a filename query, `"indexed": true` prefers Spotlight and falls back to traversal on no hits or unavailable indexing. Indexed results may omit files.
- `grep` matches case-sensitive literal text with line numbers and context. Each call scans up to 16 MiB, up to 2 MiB per file, skipping lines over 64 KiB. Traversals inspect up to 10,000 entries and recursive searches reach 32 levels. Narrow the scope on partial-result warnings.
- Pass `next_cursor` back as `cursor` with the same filters. Disable individual actions under `[policy]`, e.g. `"files_read.grep" = "deny"`.

```json
{"action":"search","path":"~/Documents/Shared","query":"meeting","extensions":["md"],"sort":"modified","order":"desc"}
```

### Preview and manage files

`files_read.preview` returns a JPEG of an image or PDF page. For selected office formats, Quick Look renders a temporary copy. Use `extract` for embedded PDF text or `ocr` for on-device Vision recognition of images and scanned pages. The input limit is 32 MiB. Pages start at 1. Extraction and OCR accept `page` and `page_count` (up to 4 pages and 64 KiB of text per call).

To enable changes, add existing folders to `write_roots` or `delete_roots` above. Each must fall under a read root. Changes prompt by default. Trash and iCloud download always require approval. Preview with `dry_run: true`. Give each operation a unique `request_id` and reuse it only with identical arguments. The running process caches up to 512 receipts for up to 24 hours. Check the file state after a restart or an expired receipt.

| Tool and action | Requirements and behavior |
|---|---|
| `files_write.create`, `mkdir` | Create a text file or a single folder under an existing directory. Collisions fail. |
| `write`, `append`, `edit` | Supply `version` from `stat` or `read` as `if_version`. Edits require a unique literal `old_text` match. Both versions must fit in 1 MiB of UTF-8 text. |
| `copy`, `move` | Include the new name in `destination`. The source needs read access, the destination needs write access, and same-volume moves require delete access at the source. Limit each tree to 512 items and 32 levels, each copy to 128 MiB. For batches send up to 16 independent pairs in `items`. Processing stops on failure. Inspect individual results and `not_attempted`. |
| `tag`, `reveal`, `download` | Require write access. Set Finder labels with `tags` and `if_version`, or reveal an item in Finder. Check `stat` for local availability and available tags. Browsing only reads metadata for cloud placeholders. Downloads wait up to 15 seconds, then use `stat` to check again. |
| `files_delete.trash` | Move items under a delete grant to the same volume's Trash. Stop on protected descendants or unavailable Trash. |

After exporting a Mail or Notes attachment, the file tools can read it only if the destination also falls under `read_roots`. Photos and Mail imports still use `[files].roots`. For cloud items, first check that `stat` reports `local: true`.

To preview an edit in a writable folder, substitute the current version below.

```json
{"action":"edit","path":"~/Documents/Shared/notes.md","if_version":"VERSION","old_text":"Draft","new_text":"Final","dry_run":true}
```

## CLI & Development

```bash
swift build && swift test
.build/debug/mac-mcp tools --all                         # inspect full tool schemas
.build/debug/mac-mcp spec                                # export machine-readable spec
.build/debug/mac-mcp call reminders_read '{"action":"lists"}' --all
scripts/mcp-call.py access_read '{"action":"status"}'    # call through the installed agent
```

Other subcommands: `mac-mcp` (stdio entry), `serve` (in-process stdio), `status`, `install` / `uninstall`, `request <domain> [target_app]`.

## Uninstall

```bash
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" ~/Applications/mac-mcp.app/Contents/Info.plist)
~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp uninstall
rm -rf ~/Applications/mac-mcp.app ~/Library/Application\ Support/mac-mcp ~/Library/Logs/mac-mcp ~/.config/mac-mcp
tccutil reset All "$BUNDLE_ID"
```

## License

[MIT](LICENSE)
