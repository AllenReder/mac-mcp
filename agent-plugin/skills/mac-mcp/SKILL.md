---
name: mac-mcp
description: Use the mac-mcp MCP server for the user's macOS Reminders, Calendar, Contacts, Notes, Mail, Messages, Photos and notifications. Covers first-run permission setup, which tools are enabled, and how confirmations, IDs, dates and idempotency work.
license: MIT
compatibility: macOS 14+ with mac-mcp.app installed in ~/Applications or /Applications.
---

# mac-mcp

mac-mcp exposes the user's own Apple app data through native frameworks (EventKit, Contacts, PhotoKit) and app scripting. Tools are named `<domain>_<boundary>`: `*_read`, `*_write`, `*_delete`, `*_send`. Most tools take an `action` plus action-specific fields; the tool descriptions list the exact signatures.

## First use and permission errors

1. Call `access_read` with `{"action": "status"}`. It returns each macOS privacy permission with a `fix` hint, plus `mode`.
2. For a domain whose status is `not_determined`, call `access_request` with the `domain` (and `target_app` for automation domains) that the hint names. macOS shows its own permission prompt to the user.
3. Full Disk Access (needed for Mail and Messages search) cannot be requested by prompt: `access_request` opens System Settings, and the user has to switch it on there.
4. If `mode` is `in_process`, the background agent is not running and macOS may deny permissions silently. Tell the user to run `~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp install`.

Call `access_read` again after any `PERMISSION_DENIED` error before retrying.

## Enabled tools

Only 9 tools are on by default: `access_read`, `access_request`, `reminders_read`, `reminders_write`, `calendar_read`, `calendar_write`, `contacts_read`, `notes_read`, `notes_write`. Deleting data, Mail, Messages, Photos and notifications are off until the user enables them in `~/.config/mac-mcp/config.toml`, for example:

```toml
tools = ["default", "comms", "media", "notify"]   # or "all", or single tool names
```

If a request needs a tool you do not have, tell the user which group to enable instead of trying another route. mac-mcp reloads the file when it changes; the agent may need a new session to see the new tools.

## Working rules

- **Confirmations are local.** Sends and destructive actions show a macOS dialog to the user. Do not ask again in chat. If the result is `PERMISSION_DENIED` because the user declined, do not retry.
- **IDs are opaque.** Pass IDs returned by a tool back verbatim; never build or edit them.
- **Dates are ISO 8601.** `YYYY-MM-DD` is all-day; `YYYY-MM-DDTHH:MM` is the user's local time zone; explicit offsets are kept.
- **Retries are safe with `request_id`.** Add a unique `request_id` to writes you might repeat; the same id within 24 hours returns the first result instead of writing twice.
- **Avoid lost updates with `if_version`.** Pass the `version` you read; a `CONFLICT` error means the item changed, so read it again.
- **Paginate with `cursor`.** Pass `next_cursor` from the previous page.
- **Omit optional filters you do not need.** Unknown fields are rejected.
