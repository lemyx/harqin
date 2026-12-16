# 在家里的 Linux 主机监听 Harqin Issues

监听器是可选的用户级 systemd 定时器。启用后，在 GitHub 新建 Issue 和发命令就能协作，Emacs 无需启动。未启用时仍可[手动领取](slash-commands.md)。

## 在 GitHub 上操作

1. 仓库所有者新建 Issue，例如「恢复虚构项目草场的会话春风后光标回到页首」。机器人会自动评审一次。先检查建议和验收条件。
2. 在同一条新评论中写 `/review` 或 `/plan`，换行补充需求，分别请求评审或整理方案。也可以只发命令，让机器人参考已有讨论。普通评论不会单独消耗模型额度。只需回答问题时用 `/ask 问题`，或在提问后单独发 `/ask`。
3. 发 `/implement` 允许本机 Codex 在独立工作目录修改。监听器运行 `make test`，通过后提交到本机，回报版本。已有改动时保留文件，等待核对。已有任务目录时，`/review` 和 `/plan` 在该目录只读查看代码。
4. 发 `/pr` 授权推送已验收的提交。机器人创建或更新 PR，CI 通过后转为待审。只要草稿时发 `/pr --draft`，以后再发 `/ready`。由维护者合并。

按[命令协议](slash-commands.md)每次单独发一条命令，等上一条回复。可用 `/help` 检查监听是否在线，`/status` 查看本机任务记录。若在短时间内发了多条命令，沿用最新候选优先、未处理的 `/stop` 优先的规则。

## 远程诊断与重试

- 在开放的 Issue 中单独发 `/doctor`，检查 CLI、登录、GitHub App 读取、沙箱、定时器和当前任务目录。登录和隔离检查通过后，在空的只读目录发一次固定的最小模型请求，最多等待 60 秒，不自动重试。会消耗少量额度，不包含 Issue 内容，不改写原任务的重试记录。只想确认监听器在线可发 `/help`。
- 在监听器目录运行 `python3 -IB scripts/harqin_listener.py --doctor` 可在本机执行同样的在线检查，检查监听器目录，不领取或发布任务。离线自检仍用 `--check-sandbox`。近 24 小时统计从升级起算，按最终结果记录模型任务，包含自动评审和开发测试结果，不含健康检查、发布或单次重试。
- 第一次模型执行失败后，若最终错误明确指向临时网络故障、工作区路由发现失败、HTTP 502/503/504 或短期限流，分别等待 15、45、120 秒，最多再试三次。数字形式的限流等待提示优先作为下限，超过 5 分钟或剩余时间不足则停止。所有尝试共享 30 分钟时限，等待期间每隔至多 15 秒重新检查指令。最终错误为登录失效、403、额度耗尽、沙箱故障和未知错误时直接停止。刷新模型列表时的 403 警告仅作为路由故障的附加线索。
- 仅重新发送同一模型请求。`/implement` 和 `/fix` 在等待前后复核路径、分支、提交和文件摘要，已暂存、发生变化或发现忽略文件时停止，保留工作现场。测试、提交、推送和 PR 操作不自动重试。新 Issue 首次评审失败可以另发 `/review`，问答失败请重发 `/ask`。
- 在主机运行 `journalctl --user -u harqin-listener.service --since today | grep 'codex='` 查看失败类别、退出状态、尝试次数、耗时和恢复情况。只分析失败进程的最终错误，原始输出放在匿名临时文件中，关闭后释放。日志和公开诊断均不复制模型输出、命令输出、路径或凭据。

## 测试失败后继续

如果监听器报告已保留改动并提示可以重试，另发 `/retry` 可在原任务上继续修复。也可以重新发送原开发命令。没有关联 PR 时不要发 `/fix`，它用于处理 PR 评审意见。只读评审会成为最近一次任务，评审之后请用 `/implement` 继续开发。

监听器仅在开发任务的测试失败、测试前后改动一致时记录工作目录、分支、提交和未暂存文件的摘要。续作前重新比较，包括新增文件、删除和权限变化。已有暂存、来源不明、内容不符或旧版没有记录的改动仍需人工核对。不要在任务执行期间同时修改该目录。测试通过只提交到本机，发布仍需单独授权。

## 成本、触发范围与停止

- 默认上一轮结束约 90 秒后再检查。只读取本仓库所有者创建的开放、未锁定 Issue。跳过 PR、其他账号、Bot 和 App 代发的指令。首次初始化前的历史不补执行。旧 Issue 可以接收初始化后新发的命令。
- 空闲只用 GitHub API。除显式发起的健康检查外，每个新 Issue 的首次评审，以及 `/ask`、`/review`、`/plan`、`/implement`、`/review-pr`、`/fix` 才会启动短期 Codex 进程。`/retry` 依原任务决定。其余操作由程序完成。首版只启用 Codex，指定其他 Agent 时明确报告，不自动换用。
- 同一时间只运行一轮，任务串行执行。模型和本机测试各限时 30 分钟，运行中约每 20 秒检查取消和新指令。Git 操作、CI 和其他 Issue 可能使回复延后。`/stop` 在检查点中断当前任务，不撤销已经推送的提交。`/resume` 只解除暂停。不要同时手动处理同一条指令。
- 自动任务只操作监听器自己的工作目录和最新提交。版本不符、未提交改动无法核对、未知 PR 或依赖缺失时保留现场。需要人工处理时可停用定时器，再按开发指南接手。对已明确停掉的中断任务，核对远端和本机状态后用 `--finish 任务ID stopped` 收尾。
- 进度由 `harqin-agent[bot]` 回报。消息带事件标识，补发前检查已有回复。已领取任务不会因进程重启而自动重跑。状态和待发送的回复在 `$XDG_STATE_HOME/harqin-agent/`，默认 `~/.local/state/harqin-agent/`。不要上传、跨机器共用或随意删除这些文件。

## 本机部署

使用已信任、检验过的版本。需要 Python 3.9+、SQLite、`PyJWT[crypto]`、Git、Bubblewrap、systemd 用户服务和 Harqin 完整测试依赖。监听器沿用[本机 GitHub App 配置](slash-commands.md)，需要 Issues 和 Pull requests 读写权限，令牌限于 Harqin。推送使用主机已配置的 Git 远端和凭据。先确认用户服务能访问 GitHub。

默认面向 Ubuntu 的独立 Codex CLI 安装，需支持 `exec --ephemeral --ignore-user-config --output-schema`、`codex sandbox` 和[命名权限配置](https://developers.openai.com/codex/permissions)，已有 `~/.codex/auth.json` 登录。本机验证版本为 Codex CLI 0.177.4。模型输入包含公开 Issue、有限的维护者与机器人讨论、必要的差异和评审。模型回复经基本敏感信息检查后公开，仍须避免在 Issue 中放入私密资料。

### 命令隔离和自检

- 监听器直接运行受信任的 Codex CLI 控制进程，避免在 Bubblewrap 内再次创建 Linux 沙箱。控制进程以服务用户身份运行，需要联网调用模型。每次使用独立的临时 HOME、最小环境变量和权限为 0600 的登录文件副本，正常结束后清理。不要使用不可信的 CLI 或在任务分支上启动监听器。
- 模型命令由 Codex 原生沙箱执行。只允许读取最小系统工具集、CLI 和当前工作目录，禁止访问 Git 元数据和直接联网。评审、规划、问答只读，开发和修复可以写任务目录。关闭交互提权、插件、应用和联网搜索。测试由监听器另起断网 Bubblewrap 执行，只读挂载代码和测试依赖，不提供 Codex 登录文件。
- 每次模型任务前用同一权限配置执行本地探针，检查工作目录权限、Git 元数据、私有文件以及网络隔离。失败时停止任务，不降级为无限制模式。升级 CLI 后，先在监听器目录执行下面的 `--check-sandbox`。它使用临时工作目录检查两种权限，不读取登录文件，不调用模型或 GitHub。若失败，请检查服务用户能否找到兼容的 Codex CLI 及系统沙箱支持，无需关闭 AppArmor。

### 首次启动

以下在已验证的仓库版本下执行。服务从独立的固定版本启动，任务分支的修改不会改变运行中的监听器。

```sh
runtime="$HOME/.local/share/harqin-agent/listener"
mkdir -p "$HOME/.config/systemd/user" "$(dirname "$runtime")"
git worktree add --detach "$runtime" HEAD
cd "$runtime"
/usr/bin/python3 -IB scripts/harqin_listener.py --check-sandbox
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
