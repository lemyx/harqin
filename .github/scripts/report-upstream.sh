#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run in a fresh job. Never execute upstream code with the issue token.
set -euo pipefail
source .github/scripts/terminal-pins.sh
repo=lemyx/harqin
marker='<!-- harqin:upstream-watch:36 -->'
run="https://github.com/$repo/actions/runs/$GITHUB_RUN_ID"
status='检查未通过，请查看失败阶段'
if [[ $RESULT == success ]]; then
  status='兼容性检查通过'
fi

row() {
  local repo=$1 pin=$2 head=$3 url="https://github.com/$1" change
  if [[ ! $head =~ ^[0-9a-f]{40}$ ]]; then
    echo "| $repo | 未取得提交 | 待重试 |"
    return
  fi
  change="与推荐版本一致"
  if [[ $pin != "$head" ]]; then
    change="[查看差异]($url/compare/$pin...$head)"
  fi
  echo "| $repo | [\`$head\`]($url/commit/$head) | $change |"
}

body=$(cat <<END
$marker
### 双上游自动检查 · $(date -u +%F)

[$status]($run) · Harqin [\`${GITHUB_SHA:0:7}\`](https://github.com/$repo/commit/$GITHUB_SHA)

| 项目 | 默认分支快照 | 相对推荐安装版本 |
| --- | --- | --- |
$(row dakra/ghostel "$ghostel_pin" "$GHOSTEL_HEAD")
$(row ChyuWei/herdrel "$herdrel_pin" "$HERDREL_HEAD")

仅验证原生模块和模拟终端测试。功能取舍、实机验证和合入进度见 Issue 正文。
END
)
endpoint="repos/$repo/issues"
id=$(gh api --paginate "$endpoint/36/comments?per_page=100" |
  jq -sr --arg marker "$marker" '[.[][] | select(.user.login == "github-actions[bot]" and
    (.body | startswith($marker)))][0].id // empty')
if [[ -n $id ]]; then
  gh api --silent -X PATCH "$endpoint/comments/$id" -f body="$body"
else
  gh api --silent -X POST "$endpoint/36/comments" -f body="$body"
fi
