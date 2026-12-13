# Harqin 兼容性检查

GitHub Actions 在推送、拉取请求或手动运行时执行 [兼容性工作流](workflows/compatibility.yml)。工作流以只读权限运行，不会定时轮询、创建 Issue 或发表评论。

两组检查使用 Emacs 31.1、Ghostel 0.68.0 和校验过 SHA-256 的原生模块。固定组使用 Herdrel 的已验证提交，跟踪组在运行时读取 Herdrel 默认分支的 HEAD。依赖版本号和源码提交会写到日志开头。

在 Linux x86-64 上，可从仓库根目录运行同样的检查。需要 Bash、Git、curl、sha256sum、GNU Make、Python 3 和支持原生模块的 Emacs。

```sh
bash .github/scripts/compatibility.sh pinned
bash .github/scripts/compatibility.sh upstream
```

脚本将依赖检出到临时目录，验证终端接口，然后运行 `make test`。这些检查使用模拟终端，不会连接真实的 Herdr Core。可选的 Markdown 语法和图形显示由本机的 `make test-gui` 另外验证。

如果只有跟踪组失败，先确认日志中的实际提交和失败阶段。区分下载错误、原生模块加载错误与上游 API 变更，再用最小复现提交 Issue。升级固定版本时，同步更新 [脚本](scripts/compatibility.sh) 内的提交、模块版本和校验值，并重跑两组检查。
