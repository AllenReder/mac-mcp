# mac-mcp for Hermes

Gives Hermes, or any other [Agent Plugins](https://agent-plugins.org) client, your macOS Reminders, Calendar, Contacts, Notes, Mail, Messages, Photos and notifications. It connects to [mac-mcp](https://github.com/AllenReder/mac-mcp), a native Swift MCP server with no third-party dependencies.

![mac-mcp architecture](https://raw.githubusercontent.com/AllenReder/mac-mcp/main/docs/architecture.png)

This package contains:

- `mcp.json`: a stdio MCP server named `mac`.
- `skills/mac-mcp`: a short skill that tells the agent how to set up permissions, which tools are enabled, and how confirmations, IDs and dates work.
- `bin/mac-mcp`: a small launcher script that starts the mac-mcp app you installed.

The package does not include the mac-mcp binary and does not download it. You install the app yourself first.

## Install

Requires macOS 14 or later.

**1. Install mac-mcp.app** (prebuilt universal build from GitHub Releases):

```bash
mkdir -p ~/Applications
curl -fL https://github.com/AllenReder/mac-mcp/releases/latest/download/mac-mcp-macos.zip -o /tmp/mac-mcp.zip
ditto -xk /tmp/mac-mcp.zip ~/Applications
~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp install
```

To upgrade an existing install, follow the [main README](https://github.com/AllenReder/mac-mcp#install-from-releases). Release builds are ad-hoc signed, not notarized. You can also [build from source](https://github.com/AllenReder/mac-mcp#or-build-from-source). The app can live in `~/Applications` or `/Applications`.

**2. Install the plugin:**

```bash
hermes plugins install mac-mcp
hermes plugins enable mac-mcp
```

Hermes installs portable packages disabled, so enable it after installing. Hermes checks that `mac-mcp.app` 0.1.0 or later is installed before it starts the `mac` server.

**3. Grant permissions.** Ask the agent to check mac-mcp permissions. It calls `access_read`, then `access_request` for anything missing, and macOS asks you. Mail and Messages search also need Full Disk Access, which you turn on in System Settings.

## Tools

26 tools, 9 enabled by default:

| Domain | Default | Off until enabled |
|---|---|---|
| Permissions | `access_read`, `access_request` | |
| Reminders | `reminders_read`, `reminders_write` | `reminders_delete` |
| Calendar | `calendar_read`, `calendar_write` | `calendar_delete` |
| Contacts | `contacts_read` | `contacts_write`, `contacts_delete` |
| Notes | `notes_read`, `notes_write` | `notes_delete` |
| Mail | | `mail_read`, `mail_write`, `mail_delete`, `mail_send` |
| Messages | | `messages_read`, `messages_send` |
| Photos | | `photos_read`, `photos_write` |
| Notifications | | `notify` |
| Local files | | `files_read`, `files_write`, `files_delete` |

Enable more in `~/.config/mac-mcp/config.toml`:

```toml
tools = ["default", "comms", "media", "notify"]  # groups, tool names, or "all"

[policy]                                         # allow / confirm / deny per tool or action
mail_send = "confirm"
"reminders_delete.list" = "deny"
```

See the [main README](https://github.com/AllenReder/mac-mcp#configuration) for all options.

## What it accesses

- **Your Apple app data, locally.** Reminders, Calendar, Contacts and Photos go through Apple's frameworks (EventKit, Contacts, PhotoKit). Notes, Mail, Messages and Photos actions go through AppleScript/JXA automation of those apps. Mail and Messages search read the apps' local databases (`~/Library/Mail` Envelope Index, `~/Library/Messages/chat.db`) and need Full Disk Access.
- **A background process.** `mac-mcp install` registers a LaunchAgent (`io.github.allenreder.mac-mcp.agent`) that holds the macOS permissions and serves every MCP client over a local Unix socket (`0600`). The plugin's launcher only starts the app's stdio entry, which connects to that agent.
- **Network.** mac-mcp itself makes no network calls except Apple Maps place lookups (`MKLocalSearch`) when you give a place name for a location-based reminder or a Photos location search. Sending mail or messages goes through Mail and Messages. macOS handles iCloud transfers when explicitly requested. No telemetry.
- **Changes and sends.** Write tools change your data in those apps. Sends and destructive actions show a macOS confirmation dialog by default, and you can set any tool or action to `allow`, `confirm` or `deny`.
- **Files.** To use `files_read`, select the `files` group and set `enabled = true` and `read_roots` under `[filesystem]`. Keep optional `write_roots` and `delete_roots` under read roots. All clients share these grants. Explicit iCloud downloads require approval. Attachment export and Photos import/export only touch paths under `[files].roots` in the config (default: your home folder).

## Uninstall

```bash
hermes plugins uninstall mac-mcp
```

To remove the app, its background agent and its data as well, follow [Uninstall](https://github.com/AllenReder/mac-mcp#uninstall) in the main README.

## License

[MIT](https://github.com/AllenReder/mac-mcp/blob/main/LICENSE)
