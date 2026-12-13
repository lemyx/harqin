# 在家里的 Linux 主机监听 Harqin Issues

监听器是可选的用户级 systemd 定时器。启用后，在 GitHub 新建 Issue 和发命令就能协作，Emacs 无需启动。未启用时仍可[手动领取](slash-commands.md)。

## 在 GitHub 上操作

1. 仓库所有者新建 Issue，例如「恢复虚构项目草场的会话春风后光标回到页首」。机器人会自动评审一次。先检查建议和验收条件。
2. 用普通评论补充需求，另发一条 `/plan` 请求整理方案。普通评论不会单独消耗模型额度。只需回答问题时用 `/ask 问题`，或在提问后单独发 `/ask`。
3. 发 `/implement` 允许本机 Codex 在独立工作目录修改。监听器运行 `make test`，通过后提交到本机，回报版本。失败时保留文件，不自动重试。
4. 发 `/pr` 授权推送已验收的提交。机器人创建或更新 PR，CI 通过后转为待审。只要草稿时发 `/pr --draft`，以后再发 `/ready`。由维护者合并。

按[命令协议](slash-commands.md)每次单独发一条命令，等上一条回复。可用 `/help` 检查监听是否在线，`/status` 查看本机任务记录。若在短时间内发了多条命令，沿用最新候选优先、未处理的 `/stop` 优先的规则。

## 成本、触发范围与停止

- 默认上一轮结束约 90 秒后再检查。只读取本仓库所有者创建的开放、未锁定 Issue。跳过 PR、其他账号、Bot 和 App 代发的指令。首次初始化前的历史不补执行。旧 Issue 可以接收初始化后新发的命令。
- 空闲只用 GitHub API。每个新 Issue 的首次评审，以及 `/ask`、`/review`、`/plan`、`/implement`、`/review-pr`、`/fix` 才会启动短期 Codex 进程。`/retry` 依原任务决定。其余操作由程序完成。首版只启用 Codex，指定其他 Agent 时明确报告，不自动换用。
- 同一时间只运行一轮，任务串行执行。模型和本机测试各限时 30 分钟，运行中约每 20 秒检查取消和新指令。Git 操作、CI 和其他 Issue 可能使回复延后。`/stop` 在检查点中断当前任务，不撤销已经推送的提交。`/resume` 只解除暂停。不要同时手动处理同一条指令。
- 自动任务只操作监听器自己的工作目录和最新提交。版本不符、已有未提交改动、未知 PR 或依赖缺失时保留现场。需要人工处理时可停用定时器，再按开发指南接手。对已明确停掉的中断任务，核对远端和本机状态后用 `--finish 任务ID stopped` 收尾。
- 进度由 `harqin-agent[bot]` 回报。消息带事件标识，补发前检查已有回复。已领取任务不会因进程重启而自动重跑。状态和待发送的回复在 `$XDG_STATE_HOME/harqin-agent/`，默认 `~/.local/state/harqin-agent/`。不要上传、跨机器共用或随意删除这些文件。

## 本机部署

使用已信任、检验过的版本。需要 Python 3.9+、SQLite、`PyJWT[crypto]`、Git、Bubblewrap、systemd 用户服务和 Harqin 完整测试依赖。监听器沿用[本机 GitHub App 配置](slash-commands.md)，需要 Issues 和 Pull requests 读写权限，令牌限于 Harqin。推送使用主机已配置的 Git 远端和凭据。先确认用户服务能访问 GitHub。

默认面向 Ubuntu 的独立 Codex CLI 安装，需支持 `exec --ephemeral --ignore-user-config --output-schema`，已有 `~/.codex/auth.json` 登录。模型输入包含公开 Issue、有限的维护者与机器人讨论、必要的差异和评审。监听器通过标准输入传递需求，使用只读或工作目录写入沙箱。Bubblewrap 只提供运行所需的系统目录、测试依赖和单独的 Codex 登录文件，不挂载个人主目录、GitHub App 密钥或 SSH 目录。测试另在断网环境执行。模型回复经基本敏感信息检查后公开，仍须避免在 Issue 中放入私密资料。

以下在已验证的仓库版本下执行。服务从独立的固定版本启动，任务分支的修改不会改变运行中的监听器。

```sh
runtime="$HOME/.local/share/harqin-agent/listener"
mkdir -p "$HOME/.config/systemd/user" "$(dirname "$runtime")"
git worktree add --detach "$runtime" HEAD
cd "$runtime"
python3 -IB scripts/harqin_listener.py --check
python3 -IB scripts/harqin_listener.py --init
install -m 0644 contrib/systemd/harqin-listener.* "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now harqin-listener.timer
systemctl --user start harqin-listener.service
```

`--check` 只读列出符合条件的 Issue 编号。`--init` 只在第一次写入起点。`--once` 是真实执行，定时器每轮调用一次。检查用户会话是否支持退出登录后继续运行，主机需开机、联网且未休眠。

```sh
systemctl --user list-timers harqin-listener.timer
journalctl --user -u harqin-listener.service -n 20
# 先停止后续轮询。需要立即中止当前任务时再执行下一行。
systemctl --user disable --now harqin-listener.timer
systemctl --user stop harqin-listener.service
```

更新时先停止服务，确认运行目录干净，将独立检出切换到新审核的提交，再更新服务文件并重新启用。保留已有状态库。默认工作目录位于状态目录的 `worktrees/编号`。确需接管已有任务时，由本机维护者在 `worktrees/编号.path` 写一行已核实的独立 worktree 绝对路径，分支须为 `类型/编号-描述`。核对干净状态并在该版本运行 `/test` 后才可发布。
