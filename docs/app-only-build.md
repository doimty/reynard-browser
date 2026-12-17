# App-only 快速构建

入口：`.github/workflows/build-app-only.yml` 的 `workflow_dispatch`，选要构建的 app 分支。不会调用 Gecko `mach build`；仍用原有 `tools/release/build-app.sh --no-signing` 和 `create-ipa.sh`，产出普通 IPA 与 TrollStore TIPA。现有 `build.yml`、`build-gecko.yml`、`build-app.yml` 的最终内容均保持原样。

输入：

- `gecko_run_id`：已成功完成、带有 `gecko-app-inputs-standard-…` artifact 的 run ID。
- `gecko_artifact`：上述 artifact 的 ID 或完整名称。不能填 IPA/TIPA 或 checkpoint。
- `variant`：目前仅支持 `standard`。

2026-12-17 已验证的复用来源：

```text
gecko_run_id: 49973412072
gecko_artifact: 17079067520
variant: standard
```

该 artifact 名为 `gecko-app-inputs-standard-374c86fb526b5e1bdb3294e0c4feabc9dcc19b87623601cc3686b76f00c6f87e`，压缩后 160,861,187 字节，保留至 2027-03-17 04:09:33 UTC。归档包含：

- `gecko-dist.tar`：解引用后的完整 app 编译输入 `dist/bin`、`dist/include` 与 default-theme，366,839,808 字节。
- `app-deps.tar`：idevice 静态库、ZIPFoundation 静态库与 Swift 模块，199,720,960 字节。
- `gecko-provenance.json`：来源、兼容键、工具链、两份归档的 SHA-256/大小、运行库 UUID。

这里“完整 dist”指现有 app job 使用的完整 bin/include/default-theme，不包含仍需继续编译的 objdir 或 checkpoint。构建输入放在 runner 临时目录，避免 `build-app.sh` 清空仓库根部 `dist` 时删除复用备份。

兼容键涵盖 Firefox release/真实 gitlink commit、全部补丁路径与 blob、Gecko 构建/补丁应用脚本、生成 mozconfig 的脚本、variant、目标架构、第三方依赖脚本、Xcode/SDK build 和 Rust 完整版本。排除 browser UI 与 app 版本号；本次依旧维持 0.25.0.3。工具链固定 Xcode 27.2（27B52）、iOS SDK 27.2（24B8118）、Rust 1.100.1。兼容信息不匹配时拒绝复用，不自动拿近似缓存顶替。

下载时校验成功 run、仓库、producer commit、GitHub artifact SHA-256，以及两份归档的 SHA-256。只解压指定输入路径，拒绝越界和符号链接。归档校验不是对任意第三方代码的信任背书；来源限定为当前仓库的成功构建。打包后再次验证 app commit、0.25.0.3、无 Nightly、App/Helper 120Hz 标志、Gecko 120Hz 符号、551 条 zh-Hans（539 普通 + 12 复数）、未签名插件配置和状态栏类，并上传包哈希及 provenance。

首次导出使用草稿 PR #1 读取 base 分支的缓存。旧成功 run `49829354401` 没有 Gecko artifact，只有 `gecko-dist-49829354401-standard` cache，属于 `refs/heads/zh-hans/upstream-main`；新功能分支无法直接读取该 cache。PR base 作用域能恢复它和第三方库 cache，匹配源构建日志/Xcode/SDK/Rust，并比较 12 个运行库的 Mach-O UUID 后导出。旧 cache 本身没有生成后的 mozconfig，provenance 明确标为从精确源脚本重建参数证据，不把它描述为原始 objdir 证明。

旧 run 的 IPA/TIPA artifact 当时未过期（到期 2027-03-16）。Cache 属于可逐出缓存，不承诺保留期；新完成输入 artifact 明确保留 90 天，每次成功的 app-only 构建也重新导出一份，可滚动延续复用。90 天到期前应选择新的成功 run/artifact。若全部完成输入过期，需从兼容的成功构建重新导出；不能仅从 TIPA 恢复生成头文件。未加入会悄悄触发 Gecko 长构建的 fallback。

已完成的实测：

| Run | 目的 | 结果 / 墙钟时间 |
| --- | --- | --- |
| [49973412072](https://github.com/doimty/reynard-browser/actions/runs/49973412072) | 首次 PR 缓存导出并构建状态栏原型 | 成功，5分47秒；Xcode archive 3分32秒 |
| [49974602314](https://github.com/doimty/reynard-browser/actions/runs/49974602314) | 手动触发，跨 run artifact 校验/恢复 | 成功，5分09秒；没有重编 Gecko 或第三方库 |

对照源 run 第 8 次尝试：Gecko job 65分02秒，app job 4分09秒，从第一个 job 启动到最后完成 70分30秒。首次 app-only job 5分42秒，约缩短 12.4 倍。源 run 从最初创建到成功约 7小时25分，包含此前重试与排队，不将其作为纯编译提速倍数。

这些验证证明已编译、可打包和输入可复用；尚未真机安装，状态栏观感、滚动功耗/帧率与 120Hz 实际运行仍需 Yahel 装机检查。
