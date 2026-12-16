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

脚本将依赖检出到临时目录，记录实际提交，验证终端接口，然后运行 `make test`。可通过 `GHOSTEL_HEAD` 和 `HERDREL_HEAD` 指定 upstream 组的完整 SHA 来复现某次检查。测试使用模拟终端，不连接真实的 Herdr Core。可选的 Markdown 语法和图形显示由本机的 `make test-gui` 另外验证。

如果只有跟踪组失败，先确认实际提交和失败阶段。区分下载错误、原生模块加载错误与上游 API 变更。需要新模块时单独核对发布来源和校验值，禁止自动切换二进制文件。调整推荐版本时同步更新 [固定提交](scripts/terminal-pins.sh)、[安装说明](../README.md#安装) 和必要的 [模块版本及校验值](scripts/compatibility.sh)，重跑三组检查。
