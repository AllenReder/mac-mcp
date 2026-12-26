# mac-mcp

[![AllenReder/mac-mcp MCP server](https://glama.ai/mcp/servers/AllenReder/mac-mcp/badges/score.svg)](https://glama.ai/mcp/servers/AllenReder/mac-mcp)

[English](README.md) | 简体中文

Swift 原生实现的 macOS 本地 [MCP](https://modelcontextprotocol.io) 服务器，让 AI Agent 操作提醒事项、日历、通讯录、备忘录、邮件、信息、照片与系统通知。无第三方依赖。

![mac-mcp 架构](docs/architecture.png)

## 特点

- **stdio 客户端共享授权** — 打包为签名的 `.app` 并注册 LaunchAgent，多个 stdio 客户端通过本机 Unix socket（`0600`）共用；常驻进程未运行时自动回退到进程内运行。
- **按权限边界拆分工具** — 9 个领域共 23 个工具，按 `*_read` / `*_write` / `*_delete` / `*_send` 划分（默认启用 9 个），支持严格参数校验和细粒度 action 策略。
- **默认安全** — 优先使用公开系统框架（EventKit、Contacts、PhotoKit、UserNotifications），发送和破坏性操作前弹本地确认框，创建类操作支持 `request_id` 幂等。
- **零外部依赖** — 纯 Swift 实现，直接使用 Swift Package Manager 构建。

## 快速开始

**环境要求：** macOS 14 及以上（从源码构建需 Swift 6.0 / Xcode 16+）。

### 从 Release 安装

```bash
mkdir -p ~/Applications
curl -fL https://github.com/allenreder/mac-mcp/releases/latest/download/mac-mcp-macos.zip -o /tmp/mac-mcp.zip
[ -x ~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp ] && ~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp uninstall || true
rm -rf ~/Applications/mac-mcp.app && ditto -xk /tmp/mac-mcp.zip ~/Applications && rm /tmp/mac-mcp.zip
~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp install
```

> 预编译包为临时签名（未公证）。若通过浏览器下载，请先清除隔离属性：`xattr -dr com.apple.quarantine ~/Applications/mac-mcp.app`。升级临时签名版本后，系统可能需要重新授权。

### 或从源码构建

```bash
git clone https://github.com/allenreder/mac-mcp.git
cd mac-mcp
scripts/install.sh
```

传入自己的签名证书可在重装后保留系统授权：

```bash
SIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)" scripts/install.sh
```

### 接入 MCP 客户端

以 Claude Code 为例：

```bash
claude mcp add mac -- ~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp
```

或写入任意客户端的 JSON 配置（若客户端不展开 `~`，请写绝对路径）：

```json
{
  "mcpServers": {
    "mac": {
      "command": "~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp"
    }
  }
}
```

### 通过 Streamable HTTP 连接（可选）

默认入口和 `serve` 仍然使用 stdio。需要 HTTP 时，在登录 Mac 的用户会话中单独启动以下命令，保持进程运行：

```bash
export MAC_MCP_HTTP_TOKEN="$(openssl rand -hex 32)"
~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp serve-http
```

在客户端选择 Streamable HTTP，地址填 `http://127.0.0.1:8765/mcp`，请求头填 `Authorization: Bearer <令牌>`。上面的命令每次生成新令牌。启动服务前，在同一个终端执行 `printf %s "$MAC_MCP_HTTP_TOKEN" | pbcopy` 复制令牌。长期使用时请将令牌保存在密码管理器中，重启时复用。服务要求至少 32 个不含空格的可打印 ASCII 字符。

要让另一台 Tailscale 设备连接，在启动命令后追加 `--host "$(tailscale ip -4)" --port 8765`，把客户端地址中的 `127.0.0.1` 替换成 Mac 的 Tailscale IPv4。仅允许可信设备访问该端口。服务本身提供明文 HTTP，请仅在回环地址或加密的私有网络上使用，也可以在本机用 HTTPS 反向代理转发。不要直接暴露到公网。

HTTP 和 `serve` 一样在当前进程内执行工具，独立于 stdio 的 LaunchAgent。持有令牌的客户端可以使用配置中启用的所有工具。可通过 `MAC_MCP_CONFIG` 指定单独的配置文件来缩小权限范围。指定的文件缺失或无效时，HTTP 请求返回 503，恢复文件后自动生效。需要确认的操作在 Mac 上弹窗。

此模式使用无状态 JSON 响应。每次 POST 发送一条带 `Content-Length` 的 JSON-RPC 消息（最大 4 MiB）。通知返回 202。无 SSE、进度推送或客户端确认请求，GET 和 DELETE 返回 405。非浏览器客户端应省略 `Origin`，服务仅接受与监听地址匹配的来源。

### Hermes 及其他 Agent Plugins 客户端

[`agent-plugin/`](agent-plugin) 是一个 [Agent Plugins v1](https://agent-plugins.org) 插件包：包含 `mac` MCP server，以及一份教 Agent 处理权限流程和工具约定的 skill。它启动的是上面安装好的 app，包内不含二进制。在 [Hermes Agent](https://github.com/NousResearch/hermes-agent) 中：

```bash
hermes plugins install mac-mcp
hermes plugins enable mac-mcp
```

首次使用时，让 Agent 调用 `access_read`（`{"action": "status"}`）检查权限，缺少的调用 `access_request` 申请；完全磁盘访问（用于信息和邮件搜索）会自动打开对应系统设置页。

### 在 Glama 上试用

mac-mcp 已收录在 [Glama](https://glama.ai/mcp/servers/AllenReder/mac-mcp)。安装前可以在那里浏览工具列表、查看质量评分，并用 [MCP Inspector](https://glama.ai/mcp/inspector) 在线试用。

## 工具

| 领域 | 分组 | 工具 | 后端 |
|---|---|---|---|
| 权限 | `core` | `access_read`、`access_request` | — |
| 提醒事项 | `core` | `reminders_read`、`reminders_write`、`reminders_delete` | EventKit |
| 日历 | `core` | `calendar_read`、`calendar_write`、`calendar_delete` | EventKit |
| 通讯录 | `core` | `contacts_read`、`contacts_write`、`contacts_delete` | Contacts |
| 备忘录 | `core` | `notes_read`、`notes_write`、`notes_delete` | JXA |
| 邮件 | `comms` | `mail_read`、`mail_write`、`mail_delete`、`mail_send` | Envelope Index + AppleScript |
| 信息 | `comms` | `messages_read`、`messages_send` | `chat.db` + AppleScript |
| 照片 | `media` | `photos_read`、`photos_write` | PhotoKit + AppleScript |
| 通知 | `notify` | `notify`（`post`、`ask`、`speak`） | UserNotifications、AppKit |

- **默认启用（`"default"`）：** `access_read`、`access_request`、`reminders_read`、`reminders_write`、`calendar_read`、`calendar_write`、`contacts_read`、`notes_read`、`notes_write`。
- **完整 schema：** 运行 `mac-mcp tools --all` 查看全部工具和 action 定义。
- **实验性功能：** `mail_send`、`messages_send`、邮件草稿操作（`draft_get`、`draft_update`、`reply_draft`、`forward_draft`）、邮件/备忘录 `attachment_export` 以及照片语义搜索（`query`）默认隐藏，需配置 `experimental = true` 开启。

## 配置

可选配置文件路径为 `~/.config/mac-mcp/config.toml`（可用 `MAC_MCP_CONFIG` 覆盖）：

```toml
tools = ["default", "comms", "photos_read"]  # 分组名、工具名或 "all"
experimental = false                         # 开启实验性 action

[policy]                                     # allow / confirm / deny
mail_send = "confirm"
"reminders_delete.list" = "deny"

[files]                                      # 附件及导入导出允许访问的根目录
roots = ["~"]
```

发送类工具（`mail_send`、`messages_send`）默认策略为 `confirm`；显式设为 `allow` 时跳过本地确认框。

## 命令行与开发

```bash
swift build && swift test
.build/debug/mac-mcp tools --all                         # 查看完整工具 schema
.build/debug/mac-mcp spec                                # 导出机器可读接口规格
.build/debug/mac-mcp call reminders_read '{"action":"lists"}' --all
scripts/mcp-call.py access_read '{"action":"status"}'    # 通过已安装的常驻进程调用
```

其他子命令：`mac-mcp`（stdio 入口）、`serve`（进程内 stdio）、`status`、`install` / `uninstall`、`request <domain> [target_app]`。

## 卸载

```bash
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" ~/Applications/mac-mcp.app/Contents/Info.plist)
~/Applications/mac-mcp.app/Contents/MacOS/mac-mcp uninstall
rm -rf ~/Applications/mac-mcp.app ~/Library/Application\ Support/mac-mcp ~/Library/Logs/mac-mcp ~/.config/mac-mcp
tccutil reset All "$BUNDLE_ID"
```

## 许可证

[MIT](LICENSE)
