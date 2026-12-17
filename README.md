# Harqin · 喀喇沁

在 Emacs 里按项目整理 Codex、Claude Code、Kiro 和 Antigravity 的对话，随时回到正在运行的终端。

还记得上周和某个 Agent 讨论过「离线阅读」，却忘了用的是哪个工具、在哪个目录？在 History 按 `/` 搜索正文，按 `v` 阅读原文，再回到列表按 `RET` 继续工作。想知道哪个任务正等你回复，按 `TAB` 切到 Active 即可。

![Harqin 的 History 面板，左侧按项目筛选，右侧列出四种 Agent 的会话、状态、修改时间和 Fork](docs/images/history.png)

[快速开始](#快速开始) · [历史会话](#历史会话) · [项目管理](#项目管理) · [实时任务](#实时任务) · [常驻侧栏](#常驻侧栏) · [配置参考](#配置参考) · [数据与删除](#数据与删除)

## 主要功能

- **统一检索** 在本地索引中搜索标题、正文、项目和修改日期。关掉终端后仍可阅读历史。
- **按工作主题归类** 一个项目可以关联前端、后端和文档仓库，也可以像图中的「旅行计划」一样不关联任何目录。
- **继续或分支** 重连现有终端，恢复原生会话，或从旧对话创建 Fork。换用另一个 Agent 时可以携带历史上下文。
- **跟进实时任务** 按优先级、项目或机器查看终端，找到等待输入的任务，选择接管或只读旁观。
- **在编辑器里切换** 用跳转标签选中项目或会话，在 Home 和终端间来回切换，或把项目树常驻在代码旁边。

Harqin 是 [Herdrel](https://github.com/ChyuWei/herdrel) 的 Emacs 扩展。底层由 [Herdr Core](https://github.com/herdrdev/herdr-core) 保持终端进程运行，Herdrel 负责连接和交互，终端由 [Ghostel](https://github.com/dakra/ghostel) 渲染。Harqin 在此基础上管理本地历史、项目和阅读页。名字取自内蒙古喀喇沁旗，呼应 Herdr 的牧人意象。

## 快速开始

> [!WARNING]
> **Harqin 默认给四种 Agent 启用完整 YOLO 权限。** 未配置此项的升级用户也会受影响。工具调用可能跳过审批，Codex 和 Antigravity 还可能关闭沙箱，影响项目目录之外的文件。
>
> 下方示例将 `harqin-yolo-agents` 设为 `nil` 以沿用 CLI 自身的权限设置。请在首次启动 Agent 前完成配置。只有在可信且另有隔离的环境中才考虑开启 [YOLO](#启动权限) 模式。

> [!NOTE]
> **Linux PGTK 用户请留意输入法设置。** 启用 Harqin 后，整个图形版 Emacs 默认停用 GTK 系统输入法，包括普通编辑缓冲区。Emacs-Rime 等内部输入法仍可使用。要保留系统输入法，请参阅 [Linux 输入法](#linux-输入法) 设置。

### 运行条件

| 用途 | 需要准备 |
| --- | --- |
| 浏览本地历史 | Emacs 30.1 或更高版本、Python 3.9 或更高版本及其 `sqlite3` 模块。无需启动 Core |
| 读取压缩的 Codex 记录 | 命令行工具 `zstd` 或 Python 3.14 起提供的 `compression.zstd` 模块 |
| 使用实时终端 | 支持动态模块的 Emacs、Herdr Core 的 `hc` 命令、匹配的 Ghostel 原生模块和要使用的 Agent CLI |
| 渲染 Markdown | Emacs 31.1 或更高版本、Tree-sitter 和 [阅读页依赖](#阅读对话) |

当前推荐组合为 Linux、Emacs 31.1、Herdrel 0.2.1 和 Ghostel 0.68.0。仍兼容 Herdrel 0.2.0。上游变化和验证结果见 [#36](https://github.com/lemyx/harqin/issues/36)。Emacs 包还依赖 Avy 0.5.0 及 Transient 0.7.0 或更高版本。

### 安装

先配置包含 MELPA 的包源，执行 `M-x package-refresh-contents` 刷新索引。用 `package-vc` 按顺序安装三个包，保留 Harqin 仓库中的 `scripts/` 和 `icons/` 目录。

```elisp
(require 'package-vc)

(unless (package-installed-p 'ghostel)
  (package-vc-install '(ghostel :url "https://github.com/dakra/ghostel.git"
                                :lisp-dir "lisp")
                      "v0.68.0"))

(unless (package-installed-p 'herdrel)
  (package-vc-install '(herdrel :url "https://github.com/ChyuWei/herdrel.git")
                      "v0.2.1"))

(unless (package-installed-p 'harqin)
  (package-vc-install "https://github.com/lemyx/harqin.git"))
```

这段代码会跳过已安装的包。从 0.1 升级时，请先更新 Herdrel 和 Ghostel，换用匹配的原生模块后完整重启 Emacs。索引和项目设置沿用原目录。开发时请只加载一份 Harqin，避免同时启用旧版首页和安装版。

要使用实时终端，请按 [Herdr Core 安装指南](https://github.com/herdrdev/herdr-core#install) 安装 `hc` 命令。执行 `C-u M-x ghostel-download-module` 可选择与 Ghostel 匹配的发布版本，也可用 `M-x ghostel-module-compile` 本地编译。确认 Emacs 的 `exec-path` 能找到 `hc` 和所需的 CLI 命令。

### 启用

将这段配置放入初始化文件。两个快捷键都是示例，Harqin 本身不绑定全局按键。

```elisp
(use-package harqin
  :ensure nil
  :demand t
  :init
  (setq harqin-yolo-agents nil
        harqin-open-at-startup t
        harqin-default-tab 'history)
  :bind (("C-c j" . harqin-toggle-home)
         ("C-c H" . herdrel-menu))
  :config
  (harqin-global-mode 1))
```

1. 执行 `M-x harqin` 打开 Home。首次索引完成后，已有会话会出现在 History 中。列表为空时，按 `g` 重新扫描，或按 `n` 启动一个新会话。
2. 按 `/` 输入关键词并回车，用 `j` 和 `k` 选择结果。按 `v` 只读查看，按 `q` 返回列表。
3. 按 `RET` 继续会话。使用上面的绑定时，按 `C-c j` 返回面板，再按一次切回终端。

如果只想手动打开，可以将 `harqin-open-at-startup` 设为 `nil` 并保留全局模式。直接执行 `M-x harqin` 也会按需启用全局模式。关闭该模式会移除集成，已连接的终端继续运行。

## 历史会话

History 列出本机已索引的对话和已匹配的实时终端。Codex 的子 Agent 和自动审核记录会被过滤，用户创建的 Fork 会保留。还没有原生会话 ID 的终端可以临时出现在列表中。

| 在 History 中 | 按键 |
| --- | --- |
| 上下移动，或显示可见项目和会话的跳转标签 | `k` / `j` 或 `f` |
| 按名称筛选项目，或进入左侧项目栏 | `p` 或 `h` |
| 把已标记的会话（无标记时为当前会话）移到已有项目或新建项目 | `P` |
| 搜索与退出 | `/` 搜索，按 `q` 清除，再按一次退出 |
| 继续会话、换 Agent、新建会话 | `RET` / `c` / `n` |
| 阅读原文、查看状态与来源 | `v` / `i` |
| 创建原生 Fork、定位父会话 | `F` / `^` |
| 设置本地别名、切换归档状态 | `R` / `a` |
| 备份、恢复、刷新并重绘 | `b` / `r` / `g` |
| 切换到 Active、打开 Herdrel 终端列表、查看帮助 | `TAB` / `l` / `?` |

**提前命名。** 尚未索引的本地终端有稳定身份时，也可以按 `R` 设置别名，留空可重置。刷新时，Harqin 会把临时别名转给唯一匹配的会话，保留已有的历史别名。若终端在匹配前关闭，Harqin 无法仅凭目录或时间找回对应会话。

**按日期查找。** 按 `/` 后输入 `2026-08-11` 并回车，可筛选 MODIFIED 列中本地日期为当天的会话。输入 `2026-08-11 12:30` 可精确到分钟。日期格式的查询只匹配修改时间，正文中提到这一天不会误命中。

**快速跳转。** 按 `f` 后，项目标签使用 `q w e r …` 这排键，会话标签使用 `a s d f …` 这排键。按屏幕上的完整标签选中会话，再按 `RET` 打开。按 `Esc` 或 `C-g` 取消。宽窗口中也可以按 `h` 进入项目栏，用 `j` 和 `k` 预览，按 `RET` 或 `l` 确认。

### 继续、分支与切换 Agent

| 目标 | 操作 | 结果 |
| --- | --- | --- |
| 回到原来的任务 | `RET` | 优先重连匹配的终端，或通过原生 ID 恢复会话 |
| 保留原对话，试另一种方案 | `F` | 由支持原生 Fork 的 CLI 创建独立会话 |
| 用另一种 Agent 接手 | `c` | 选择目标并查看菜单提示的恢复或迁移方式 |
| 只查阅对话 | `v` | 在本机打开阅读页，不提交提示词 |

History、项目视图和搜索结果中，已知来源的 Fork 以 `↳` 标记。每组按可见成员最近的修改时间从新到旧排列。组内先显示父会话，再按创建时间从早到晚列出分支，每个分支后紧跟其后代。创建时间缺失的分支排在同级末尾，缺失或相同时沿用修改时间和 ID 的顺序。筛选隐藏父会话时，同父分支仍连续显示。

Harqin 识别 Codex 原生 Fork，并从此版本起记录通过 Harqin 创建且返回新 ID 的 Antigravity CLI 和 Kiro 分支。Claude、Antigravity Desktop 及其他来源不明的会话按各自的修改时间排列。按 `i` 查看父会话标题和 ID，按 `^` 定位父会话。定位只解除挡住目标的筛选，不启动 Agent。

切换到 Codex 或 Claude Code 时，Harqin 优先尝试结构化导入。导入的历史可能只出现在模型上下文中。其他目标或导入不可用时可能自动注入上下文。带星号的 Antigravity Desktop 会话默认转交给 Antigravity CLI。

使用 Herdrel 0.2.1 时，可设置 `(setq harqin-review-context t)`，在转交文本上下文时先打开草稿。确认目标和内容后按 `C-c C-c` 发送，或按 `C-c C-k` 放弃草稿。放弃后新终端仍保留。已有草稿不会被覆盖。旧版缺少草稿接口时会在创建终端前提示升级。这个选项默认关闭，不影响原生恢复或结构化导入。

发送前会重新核对连接、Core 和目标终端身份。断线重连、进程退出、地址被复用或缺少身份信息时，Harqin 会保留草稿并阻止发送。确认新目标后按 `C-c C-t` 重新选择，再按 `C-c C-c` 发送。普通 Herdrel 草稿的行为保持不变。

> **自动注入会把历史内容发送给目标 Agent，可能产生费用或触发工具调用。** 只想重读原文时请按 `v` 查看。

在本机 Herdrel 终端中，Harqin 会让 Ghostel 合并 Antigravity CLI 分段发来的提示行更新，减少输入时先清空再重画造成的闪烁。按键和终端协议回复仍然即时发送。其他 Agent 沿用原来的重绘设置。

### 阅读对话

`*Harqin Transcript*` 用不同底色区分用户与 Agent。对包含提问记录的 Codex 会话，阅读页可展示当时的问题、可用选项和用户回答。用关键词搜索后按 `v` 会定位到正文中的首个匹配处。

完整渲染需要 `markdown-ts-mode` 以及 `markdown` 和 `markdown-inline` 两个 Tree-sitter 语法。安装 `markdown-ts-appear` 可增强标题、代码与表格的显示效果。图形界面支持混合字体表格的像素对齐。依赖不足时自动回退到纯文本。

## 项目管理

Harqin 的项目代表一个工作主题。例如「Atlas 2.0」可以同时关联 Web、API 和文档目录。你也可以直接建一个「旅行计划」项目，手动收纳对话。

执行 `M-x harqin-project-menu` 打开项目菜单。使用上面的示例绑定时，按 `C-c H p` 也能进入。

| 项目菜单内的按键 | 操作 |
| --- | --- |
| `c` / `r` / `p` | 创建、重命名、置顶或取消置顶 |
| `A` / `U` | 归档、恢复项目 |
| `a` / `d` | 关联、解除关联目录 |
| `s` / `i` | 设置默认目录、查看目录列表 |
| `m` / `u` / `x` | 移动当前会话、固定在 Inbox、恢复自动匹配 |

会话按以下顺序归类。移动归属只改变 Harqin 的分类，原始工作目录和文件保持不变。

1. 优先采用手动分配或启动时指定的项目，包括明确固定到 Inbox 的会话。
2. 没有单独指定项目的 Codex Fork 默认继承父会话归属，已有 Fork 同样适用。
3. 根据工作目录选择匹配路径最长的项目。无法匹配的会话进入 Inbox。

## 实时任务

![Active 面板按优先级列出三个终端，Codex 等待输入，Claude Code 正在工作，Kiro 空闲](docs/images/active.png)

Active 显示 Core 中仍在运行的 Agent，包括空闲终端。置顶任务排在前面，选择 **Needs you** 可聚焦等待输入或报错的任务。按 `TAB` 在 History 和 Active 之间切换时，Harqin 会尝试按终端地址定位同一项。

- **DURATION** 显示任务处于当前状态的时长。
- **ID** 是 Core 分配的终端地址，例如图中的 `t1` 对应登录任务。
- **TASK** 匹配到历史会话时与 History 的 **Session** 同名，优先显示本地别名，清除别名后显示历史标题。尚未索引的终端也会显示为它设置的临时别名。无法匹配且没有临时别名时，依次使用手动任务名、终端标题或 Agent 和工作目录。
- 本机终端按 Harqin 项目归类，远程终端沿用 Core 分组。悬停可查看原始标题、完整地址和工作目录。

| 在 Active 中 | 按键 |
| --- | --- |
| 进入终端、只读旁观 | `RET` / `o` |
| 开关当前行下方的屏幕预览 | `v` 或 `? v` |
| 选择任务、跳转到可见项目或任务 | `j` / `k` 或 `f` |
| 搜索标题、别名、Agent、项目、地址、路径或状态 | `/` 搜索，按 `q` 清除 |
| 按优先级、项目、机器循环切换视图 | `s` |
| 选择项目或远程分组，折叠分组或子 Agent | `p` 或 `G` 选择，按 `z` 折叠 |
| 新建 Agent、复用机器和工作目录另起命令 | `n` / `N` |
| 重命名当前任务，输入空名称恢复自动命名 | `R` 或 `r` |
| 显示或隐藏普通终端、已结束终端 | `a` / `? f` |
| 置顶、取消置顶、标为未读 | `? p` / `? P` / `? u` |
| 设置当前 Core 组、打开 Herdrel 菜单、刷新或重连 | `? m` / `? H` / `g` |

**屏幕预览。** 在 Active 按 `v` 开启预览，用 `j` / `k` 或 `f` 选择任务。光标停稳后，Harqin 通过 Core 的 `terminal.read` 异步读取当前屏幕，最多显示末尾 8 行。切换任务、回合结束或状态变化时更新，按 `g` 可手动刷新。预览不会接管终端、发送按键或写入历史索引。屏幕可能包含敏感内容，预览默认关闭，再按 `v` 可隐藏。需要持续观察时可按 `o` 进入只读旁观。

**连接状态。** Home 和 Sidebar 只在 Core 已连接时显示 Active 数量。断线时，`Retrying` 表示 Herdrel 正在自动重连，`Offline` 表示连接不可用，`Paused` 表示你主动断开了连接。切换面板不会打断自动重试或撤销主动断开。在 Active 按 `g` 可立即尝试连接。重连沿用 Herdrel 保存的目标和退避设置，历史记录仍可离线阅读。

**重命名。** 在 Active 按 `R` 或 `r` 会更新当前终端的 `herdrel.name` 标签，连接同一 Core 的其他客户端也能看到。能准确匹配本地历史会话时，还会同步设置 History 别名，留空则清除标签和别名，恢复历史标题。未匹配时只更新终端标签。在 History 按 `R` 只修改本地别名，保留共享标签。

### 批量操作

两个面板都用 `m` 标记，用 `u` 取消单项标记。按 `*` 全选，按 `U` 清空标记。没有标记时，操作针对光标所在项。

| 面板 | 全选范围 | 可批量执行的操作 |
| --- | --- | --- |
| History | 当前项目和搜索条件下的已保存会话，包括屏幕外的结果 | `P` 移到项目，`a` 归档，按 `C-u a` 取消归档，按 `D` 进入 [删除流程](#永久删除) |
| Active | 当前筛选下已展开的运行中终端 | `? p` 置顶，按 `? P` 取消置顶，按 `? u` 标为未读 |

在 History 中，按 `P` 只需选择一次目标项目。成功移动的会话自动取消标记，取消选择或移动失败时保留未完成项的标记。执行批量操作前请核对顶部的标记总数，必要时先按 `U` 清空。Active 会取消因筛选、折叠或终端结束而隐藏的标记，其他终端命令只操作当前行。

## 常驻侧栏

![左侧 Harqin Sidebar 展开 Atlas 2.0 项目，右侧 Transcript 显示离线阅读方案的对话与表格](docs/images/sidebar.png)

想保留编辑区时，执行 `M-x harqin-sidebar` 打开侧栏。上方 ACTIVE 列出实时任务，用 `!` 标出需要处理的任务。下方 PROJECTS 按 History 的项目归属展示会话。侧栏共用首页索引，搜索与折叠状态独立保存。

| 在侧栏中 | 操作 |
| --- | --- |
| `j` / `k` 或 `f` | 移动选择，或用标签跳转 |
| `RET` | 展开或折叠项目，在普通窗口打开选中的任务或会话 |
| `TAB` | 切换项目展开状态，在会话行折叠父项目 |
| `/` / `g` | 搜索并展开匹配项目，或刷新索引 |
| `l` | 保留侧栏，回到主窗口 |
| `q` | 有搜索时先清除搜索，否则隐藏侧栏 |

从其他窗口再次调用 `harqin-sidebar` 会选中侧栏，焦点已在侧栏时再次调用会隐藏它。默认情况下，按 `C-x 1` 保留侧栏，按 `C-x o` 跳过侧栏。隐藏侧栏不会关闭终端。

偏好完整面板时，执行 `M-x harqin-toggle-home` 在最近的 History 或 Active 面板与最近连接的终端之间切换。已有可见窗口会被复用，筛选、标记和终端输入都会保留。

## 配置参考

执行 `M-x customize-group RET harqin RET` 查看全部选项。下表列出包的默认值。修改启动行为、Meow 集成或表格对齐后，重新启用 `harqin-global-mode` 以应用设置。

### 首页与侧栏

| 选项 | 默认值 | 作用 |
| --- | --- | --- |
| `harqin-open-at-startup` | `nil` | 空白启动时自动打开 Harqin，指定文件启动时优先显示文件 |
| `harqin-layout` | `'dashboard` | 自动启动时显示完整面板，设为 `'sidebar` 则显示侧栏 |
| `harqin-default-tab` | `'history` | 打开 Home 时显示历史，设为 `'active` 则显示实时任务 |
| `harqin-sidebar-position` | `'left` | 设置侧栏位置，可选 `'right` |
| `harqin-sidebar-width` | `42` | 侧栏期望宽度，单位为列 |
| `harqin-sidebar-show-active` | `t` | 显示实时任务区 |
| `harqin-sidebar-show-projects` | `t` | 显示项目树 |

例如，想在空白启动时把侧栏放到右边，可以把以下设置放在前面 `use-package` 的 `:init` 部分。

```elisp
(setq harqin-open-at-startup t
      harqin-layout 'sidebar
      harqin-sidebar-position 'right
      harqin-sidebar-width 48)
```

### Agent 与阅读体验

| 选项 | 默认值 | 作用 |
| --- | --- | --- |
| `harqin-agents` | `'(agy codex kiro claude)` | 设置启动和继续菜单的内容与顺序，已有历史仍全部可见 |
| `harqin-yolo-agents` | `t` | 全部启用 YOLO。设为 `nil` 沿用 CLI 设置，也可指定 Agent 列表 |
| `harqin-python-command` | `"python3"` | 运行本地索引工具的解释器路径或命令名 |
| `harqin-transcript-renderer` | `'auto` | 缺少 Markdown 依赖时回退到纯文本。可选 `'markdown-ts` 或 `'plain` |
| `harqin-enable-table-alignment` | `t` | 在图形界面按像素对齐表格。已有同类配置时可关闭 |
| `harqin-enable-icons` | `t` | 显示本地 SVG 图标，不支持时使用文字 |
| `harqin-enable-jump` | `t` | 用 Avy 为项目、会话和终端生成跳转标签 |
| `harqin-enable-meow` | `nil` | 为已启用 Meow 的终端增加普通模式导航 |
| `harqin-disable-system-input-method` | `t` | 在 Linux PGTK 的所有图形窗口中停用系统输入法，保留 Emacs 内部输入法 |

### Emacs-Rime 候选词

Harqin 沿用你的 Emacs-Rime 候选词设置。若希望在 minibuffer 显示候选词，可在自己的 Emacs 配置中加入 `(setq rime-show-candidate 'minibuffer)`。

### Linux 输入法

执行 `M-: window-system RET` 查看当前图形后端。是否支持动态切换取决于 Emacs 的构建方式，同一台 X11 桌面可以运行不同的 Emacs 后端。

- **PGTK** 返回值为 `pgtk` 时，Wayland 和 X11 都支持动态切换。启用 `harqin-global-mode` 会停用现有及后续图形连接的 GTK 输入上下文。直接执行 `M-x harqin` 也会启用全局模式。关闭 Home 窗口不会关闭该模式。
- **原生 X11** 返回值为 `x` 时，Harqin 不改动输入法。如需停用 XIM，可用 `emacs -xrm 'Emacs.useXIM: false'` 启动新进程，并保持 `x-gtk-use-native-input` 的默认设置（值为 `nil` 即可）。去掉启动参数并重启可恢复。已运行的 daemon 需要重启，单独新建客户端窗口无效。
- **终端版、其他系统和其他应用** 保持原有行为。Harqin 不修改桌面输入法服务、环境变量或 X 资源文件。

要让 PGTK 继续使用系统输入法，在初始化文件中加入以下设置。已有会话中直接求值也会生效。将值改回 `t` 可再次停用 GTK 输入。

```elisp
(setq harqin-disable-system-input-method nil)
```

关闭选项或全局模式时，Harqin 根据 `pgtk-use-im-context-on-new-connection` 的配置恢复输入。它会保留启用期间通过 `pgtk-use-im-context` 手动指定的状态。Emacs 没有提供查询单个连接原状态的接口。如果你在加载 Harqin 前已单独关闭某个连接的输入法，请将上述选项设为 `nil` 以继续自行管理。

在普通编辑缓冲区按 `C-\` 切换已配置的 Emacs 内部输入法。可用 `M-x set-input-method` 选择已安装的 Rime 或其他输入法。

### 启动权限

`harqin-yolo-agents` 与菜单顺序相互独立。设置为 `nil` 时，Harqin 不追加权限参数，CLI 自身配置仍然生效。列表值如 `'(codex kiro)` 只对列出的 Agent 请求完整权限。

| Agent | 配置符号 | 菜单键 | 启动命令 | 启用 YOLO 时追加 |
| --- | --- | --- | --- | --- |
| Antigravity CLI | `agy` | `g` | `agy` | `--dangerously-skip-permissions` |
| Codex | `codex` | `o` | `codex` | `--yolo` |
| Kiro CLI | `kiro` | `k` | `kiro-cli chat` | `--trust-all-tools` |
| Claude Code | `claude` | `a` | `claude` | `--dangerously-skip-permissions` |

配置在新建、恢复、Fork 或跨 Agent 继续时按目标 Agent 生效。Herdrel 原生命令与 ACP Fork 辅助进程不追加这些参数。CLI 仍可能要求登录或确认工作区信任。

**重连不会改变已有进程的权限。** 要撤销已启动会话的 YOLO 权限，请先修改配置，再退出相关进程并重新启动。

### 菜单与终端

执行 `M-x herdrel-menu` 打开菜单。下列按键都在菜单内使用。例如，菜单中的 `D` 复制终端环境，History 中的 `D` 用于删除会话。

| 按键 | 操作 |
| --- | --- |
| `H` / `h` / `p` | 打开 Home、切换侧栏、管理项目 |
| `a` / `K` | 选择 Agent，或用 `herdrel-agent-command` 在当前 Emacs 项目根目录启动默认 Agent |
| `v` | 阅读当前本机终端对应的会话，也可执行 `M-x harqin-view-terminal` |
| `D` / `e` | 复用选中终端的运行环境，或查看 RPC 事件日志 |

要让终端缓冲区名包含项目、任务、程序和地址，在加载 Harqin 后加入以下配置。缓冲区名会类似 `*herdrel: Atlas 2.0 · 登录回调 · Codex (t1)*` 这样的形式，手动命名的缓冲区保留原名。

```elisp
(setq herdrel-vt-buffer-name-fields '(group name program address)
      herdrel-vt-buffer-name-function #'harqin-terminal-buffer-name)
```

### Meow 导航

如果已启用 `meow-global-mode` 并希望用空格键进入菜单，在启用 Harqin 全局模式前加入以下配置。这个示例会占用 Meow 的 `SPC h` 前缀。

```elisp
(setq harqin-enable-meow t)
(with-eval-after-load 'meow
  (setf (alist-get ?h meow-keypad-start-keys nil t) nil)
  (meow-leader-define-key '("h" . herdrel-menu)))
```

按 `SPC h H` 打开 Home，按 `SPC h h` 切换侧栏，按 `SPC h p c` 创建项目。PROJECTS 表头会按实际绑定提示项目菜单入口。

| Herdrel 终端的普通模式 | 按键 |
| --- | --- |
| 进入输入模式、返回普通模式 | `i` / `Esc` |
| 上一行、下一行 | `k` 或 `C-p` / `j` 或 `C-n` |
| 上一页、下一页 | `M-v` / `C-v` |
| 最早输出、返回输入区 | `M-<` / `M->` |

普通模式下用鼠标或键盘选中文本时，终端暂停显示刷新，后台会话继续运行。按 `M-w` 复制或取消选区后，终端恢复显示并补上期间的输出。手动进入的复制模式不会因取消选区而退出。

全屏 Codex 开启鼠标跟踪时，可在对话正文上用滚轮浏览。普通模式下的 `j` 和 `k` 会避开 Codex 自带的 Command Center。焦点在 Harqin 侧栏时，先按 `l` 回到主窗口。选中文本时保留本地选择，只读旁观时不会发送滚动事件。

## 数据与删除

Harqin 把索引和备份放在 `$XDG_DATA_HOME/herdrel-home/` 目录下，默认使用 `~/.local/share/herdrel-home/` 目录。索引文件 `history.sqlite3` 包含对话原文。History 的重命名和归档只修改本地索引。

- **备份** 在 History 按 `b` 将对话文本、项目设置和会话归属写入 `backups/` 子目录。备份未经加密，请勿把数据库、备份、会话正文或日志上传到公开 Issue。
- **恢复** 按 `r` 选择本地备份。Harqin 先备份当前资料库，再合并记录。恢复可以找回历史文本，无法重建厂商的完整原生状态。

### 如何判断会话被占用

History 的 STATUS 列显示占用状态。归档标志可以和运行或锁定图标同时出现。

| 状态 | 含义 | 建议操作 |
| --- | --- | --- |
| Running | 已匹配到 Herdr 终端 | 按 `RET` 重连，避免重复启动 |
| Locked | 检测到写入进程，但无法确认由哪个 Herdr 终端持有。字符终端显示 `L` | 按 `i` 查看 PID，或按 `v` 只读查看 |
| Archived | 会话已在 Harqin 归档 | 按 `a` 取消单项归档 |

Linux 支持本机写入进程检测，其他系统暂不提供同等检查。关闭其他客户端中的会话后，按 `g` 刷新状态。

### 永久删除

> [!WARNING]
> **在 History 按 `D` 并确认后，会永久删除原始会话，包括选中的已归档会话。** 如果只想整理列表，请使用归档。Antigravity Desktop 还会移除会话目录中的所有文件，包括上传副本和 scratch 文件。请先移出需要保留的内容。

全部空闲时直接进入数量确认。若有占用，Harqin 会先打开菜单，不会自动结束进程或强制解锁。

| 占用菜单 | 操作 |
| --- | --- |
| `s` / `i` | 切到对应终端（无匹配时只读查看历史）、检查占用进程详情 |
| `n` / `p` | 查看下一条或上一条被占用的会话 |
| `D` | 混合选择时仅对空闲项继续确认，占用项保留标记 |
| `q` | 取消并保留标记 |

确认后会再次核对占用状态。以下是当前支持永久删除的 Linux 本地来源。

| 来源 | 删除范围与限制 |
| --- | --- |
| Codex | 需要支持 `codex delete` 的 CLI。核对线程索引、ID 和原文件后由 CLI 获取写锁，支持归档和压缩记录。独立的 `history.jsonl` 输入历史可能仍保留文本 |
| Antigravity CLI | 优先使用 ACP 的 `session/delete` 接口。未声明该能力时，仅当原生清理预览精确匹配一条空闲会话才执行。确认删除后清理残留的 `transcript.jsonl` 和 `transcript_full.jsonl` 及数字分片，保留附件和工作文件 |
| Antigravity Desktop | 需要打开支持 ConversationService 的本机桌面应用。确认框会列出 Desktop 会话数。核对服务、ID、索引版本与锁后调用 `DeleteConversation` 删除整个会话目录 |
| Kiro | 仅支持 v3 独立目录会话。核对原文件和 ACP 删除能力。使用租约的版本（已验证 3.9.0 和 3.10.2）会在不信任工作区的模式下通过 ACP 加载会话，确认租约属于本次 CLI 后再请求删除。旧版保留独占锁检查。遇到残留租约请先在 Kiro 中核对 |
| Claude Code | 按 [Claude Agent SDK 单会话删除范围](https://github.com/anthropics/claude-agent-sdk-python/blob/main/src/claude_agent_sdk/_internal/session_mutations.py) 清理本机主对话和同 ID 目录中的子会话、工具结果。遵循 `CLAUDE_CONFIG_DIR`，保留共享输入历史、任务、文件恢复历史及备份。遇到未知目录内容、重复 ID 或无法获取 Linux 独占文件租约时跳过 |

其他来源、仍被占用或无法确认安全的会话会跳过。确认原始记录与相应元数据已移除后，Harqin 才清理索引和归属。用 `C-h e` 查看逐项结果。若只有部分删除成功，先在原 Agent 中核对，再刷新 Home。已有备份仍会保留，恢复旧备份可能重新导入已删除的文本。

## 开发与许可

- [贡献指南](CONTRIBUTING.md) 介绍开发环境和测试流程。安装依赖与 Ghostel 原生模块后运行 `make test` 进行本地验证，有图形环境时再运行 `make test-gui` 检查界面。
- [兼容性检查](.github/COMPATIBILITY.md) 说明 CI 如何分别验证固定版本与最新上游 Herdrel。
- 维护者可选用 [本机 Issue 监听器](docs/issue-listener.md) 接收任务。临时网络故障会触发有限重试。单独发 `/doctor` 可用一次最小模型请求检查连接，发 `/help` 可免费确认监听器是否在线。提问、评审、实现和发布的授权范围见 [Issue 命令协议](docs/slash-commands.md) 文档。

Harqin 代码采用 [GPL-3.0-or-later](LICENSE) 许可。四个 Agent 图标来自 [Lobe Icons](https://github.com/lobehub/lobe-icons) 的 `@lobehub/icons-static-svg` 1.107.0 版本，单独保留 [MIT 许可](icons/LICENSE) 声明。
