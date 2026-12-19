# mac-mcp

[![AllenReder/mac-mcp MCP server](https://glama.ai/mcp/servers/AllenReder/mac-mcp/badges/score.svg)](https://glama.ai/mcp/servers/AllenReder/mac-mcp)

[English](README.md) | 简体中文

Swift 原生实现的 macOS 本地 [MCP](https://modelcontextprotocol.io) 服务器，让 AI Agent 操作提醒事项、日历、通讯录、备忘录、邮件、信息、照片、系统通知，并按授权管理本地文件。无第三方依赖。

![mac-mcp 架构](docs/architecture.png)

## 特点

- **统一常驻进程持有权限** — 打包为签名的 `.app` 并注册 LaunchAgent，所有 TCC 授权集中在一个后台进程中，多个 MCP 客户端通过本机 Unix socket（`0600`）共用；常驻进程未运行时自动回退到进程内运行。
- **按权限边界拆分工具** — 10 个领域共 26 个工具，按 `*_read` / `*_write` / `*_delete` / `*_send` 划分（默认启用 9 个），支持严格参数校验和细粒度 action 策略。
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
| 本地文件 | `files` | `files_read`、`files_write`、`files_delete` | Foundation、Darwin、Spotlight |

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

### 只读访问本地文件

先在顶层 `tools` 中加入 `"files"`，然后添加独立的 `[filesystem]` 配置。保留原有工具名与分组。即使已配置 `"all"`，仍需显式开启并授权目录。`[files].roots` 仅控制原有附件和导入导出。所有连接同一个常驻进程的客户端共享这些授权，建议从一个小目录开始。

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

用 `files_read` 的 `roots` 查询目录，再用 `list`、`tree`、`stat` 浏览。路径支持绝对路径和 `~/`。排除模式按授权目录下的每一级文件名匹配，忽略大小写。`build` 与 `**/build/**` 都排除名为 build 的目录和内容。默认隐藏点文件及 Finder 隐藏项。符号链接、多重硬链接文件、特殊文件、当前配置文件和部分敏感名称（如 `.ssh`、`.git`、`.env`、`*.pem`）始终跳过。配置重载失败时暂停文件授权。

- `read` 分页读取 UTF-8 文本，行号从 1 开始。默认 200 行，每页最多 64 KiB。长行可跨页。继续时用 `cursor` 替换 `offset`，文件变更后重新开始。
- `search` 按文件名、扩展名、日期和大小筛选。可指定 `"indexed": true` 优先使用 Spotlight，未命中或不可用时回退到目录遍历。索引可能遗漏文件。
- `grep` 区分大小写，按字面文本匹配，返回行号和上下文。每次最多扫描 16 MiB，每个文件最多 2 MiB，跳过超过 64 KiB 的行。目录遍历上限为 10,000 项，递归搜索最多 32 层。遇到部分结果警告时请缩小范围。
- 列表和搜索使用 `next_cursor` 翻页，保持其余过滤条件不变。可用 `[policy]` 单独禁用操作，如 `"files_read.grep" = "deny"`。

```json
{"action":"search","path":"~/Documents/Shared","query":"meeting","extensions":["md"],"sort":"modified","order":"desc"}
```

### 文件预览与管理

`files_read.preview` 返回图片或 PDF 指定页的 JPEG 预览，部分办公文档使用 Quick Look 临时副本生成缩略图。`extract` 提取 PDF 文字，`ocr` 用 Vision 在设备上识别图片或扫描页。文件上限为 32 MiB。页码 `page` 从 1 开始，提取或识别时 `page_count` 最大为 4，每次最多返回 64 KiB 文本。

要开放修改，请把已有目录加入上方的 `write_roots` 或 `delete_roots`。两者都必须位于 `read_roots` 内。默认每次修改前确认。移入废纸篓和 iCloud 下载始终需要确认。将 `dry_run` 设为 `true` 可先预览。每次实际操作使用唯一的 `request_id`，仅在原参数重试时复用。常驻进程最多保留最近 512 条回执，最长 24 小时。服务重启或回执过期后，请先检查文件状态。

| 工具与操作 | 要求与行为 |
|---|---|
| `files_write.create`、`mkdir` | 在已有目录中新建文本文件或单层目录，遇到同名目标会停止。 |
| `write`、`append`、`edit` | 先从 `stat` 或 `read` 获取 `version`，作为 `if_version` 传入。编辑仅替换唯一匹配的 `old_text`。修改前后均限 1 MiB UTF-8 文本。 |
| `copy`、`move` | `destination` 包含新名称。源需可读，目标需可写，移动还需要源的删除授权并限同一卷。每棵目录树最多 512 项、32 层，复制上限 128 MiB。批量操作传入最多 16 组独立的 `items`。遇错停止，检查逐项结果和 `not_attempted`。 |
| `tag`、`reveal`、`download` | 需要写入授权。用 `tags` 和 `if_version` 设置 Finder 标签，或在 Finder 中显示文件。`stat` 返回本地状态和可用的标签。浏览时仅显示未下载文件的元数据。显式下载最多等待 15 秒，之后用 `stat` 检查。 |
| `files_delete.trash` | 仅在已授权范围内移入同卷废纸篓，遇到受保护子项或废纸篓不可用时停止。 |

从邮件或备忘录导出附件后，只有导出位置同时位于 `read_roots` 下，文件工具才能读取它。向照片或邮件导入文件时，原有 `[files].roots` 仍然生效。云端文件应先确认 `stat` 返回 `local: true`。

例如，预览对一个已授权文件的修改。先把示例中的版本换成读取到的值。

```json
{"action":"edit","path":"~/Documents/Shared/notes.md","if_version":"VERSION","old_text":"Draft","new_text":"Final","dry_run":true}
```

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
