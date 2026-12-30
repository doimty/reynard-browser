# ReynardPlus 上游同步规矩

- `zh-hans/upstream-main` 是发布主线；`main` 是默认分支。`main` 发布后必须及时同步，不能长期落后。
- 上游 `minh-ton` 的提交只允许合进 `zh-hans/upstream-main`，且必须经主人批准后才能合并。
- 合并后自动执行构建、验证、发布并更新源。
- 版本号使用“上游版本 + 后缀”，不得自行创制版本号。
- 功能分支使用 `feat/*` 命名，修复分支使用 `fix/*` 命名；合并后删除对应分支。
- 有未合并 PR 或仍在活跃使用的分支不得删除。
- 删除分叉分支前先创建 `archive/<分支名>-<日期>` tag 留档。
- 禁止 `force-push`。
- CI 的 `runs-on: xcode-27` 不得修改。
- OTA `minOS` 必须与 deployment target 保持一致。
- 未进行真机验证时，必须明确标注“未真机验证”。

## 分支清理记录（2026-12-27）

已删除 8 个分支，保留 5 个：

- `main`
- `zh-hans/upstream-main`
- `feat/statusbar-immersive`
- `fix/viewport-min-scale`
- `fix/nightly-gecko-artifact`
