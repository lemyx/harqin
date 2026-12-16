# Harqin 兼容性检查

[兼容性工作流](workflows/compatibility.yml) 在推送、拉取请求和手动运行时以只读权限执行。三组都使用 Emacs 31.1，启动前检查 Ghostel 原生模块的 SHA-256、实际版本和 Lisp 要求的最低版本。

| 组合 | Ghostel | Herdrel | 用途 |
| --- | --- | --- | --- |
| pinned | 0.68.0 | 0.2.1 | [推荐安装组合](scripts/terminal-pins.sh) |
| legacy | 0.68.0 | 0.2.0 后的弹窗修复 | 验证旧接口回退 |
| upstream | 默认分支 HEAD | 默认分支 HEAD | 发现上游兼容性问题 |

在 Linux x86-64 上，可从仓库根目录运行同样的检查。需要 Bash、Git、curl、sha256sum、GNU Make、Python 3 和支持原生模块的 Emacs。

```sh
bash .github/scripts/compatibility.sh pinned
bash .github/scripts/compatibility.sh legacy
bash .github/scripts/compatibility.sh upstream
```

脚本将依赖检出到临时目录，记录实际提交，并在加载 Harqin 前[检查终端接口及参数数量](scripts/check-terminal-api.el)。后续 `make test` 会核对 Active 和 Sidebar 状态与 Herdrel 原生分组的语义，并模拟断线、进程退出和地址复用。可通过 `GHOSTEL_HEAD` 和 `HERDREL_HEAD` 指定 upstream 组的完整 SHA 来复现某次检查。测试使用模拟终端，不连接真实的 Herdr Core。可选的 Markdown 语法和图形显示由本机的 `make test-gui` 另外验证。

如果只有跟踪组失败，先确认实际提交和失败阶段。区分下载错误、原生模块加载错误与上游 API 变更。需要新模块时单独核对发布来源和校验值，禁止自动切换二进制文件。调整推荐版本时同步更新 [固定提交](scripts/terminal-pins.sh)、[安装说明](../README.md#安装) 和必要的 [模块版本及校验值](scripts/compatibility.sh)，重跑三组检查。

## 上游追踪

[上游工作流](workflows/upstream-watch.yml) 每周一北京时间 09:17、追踪脚本合入 main 后或在 main 手动运行时，先记录两个默认分支的 SHA，再以只读权限测试这对提交。独立任务只更新 [#36](https://github.com/lemyx/harqin/issues/36) 中 GitHub Actions 自己的状态评论。失败时也会链接到对应日志。工作流不修改版本、不发起合并，也不执行 Issue 中的指令。

每轮评估从 #36 上次审阅的 SHA 开始，核对新特性、兼容性和未合并的上游 PR。把采用、观察和暂缓的理由写进正文。通过 PR 交付已确认的更改，使用 `Refs #36`，合入后更新推荐版本、验证记录和下一轮起点。
