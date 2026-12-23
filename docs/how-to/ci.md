# CI 与构建身份

Quick 在 GitHub 托管 Ubuntu runner 上执行；Full 由人工调度或 tag 发行工作流复用，在 GitHub-hosted Ubuntu 或预装授权 SDK 的可信 runner 构建。两者均不签名、不安装设备、不发布到商店或自动合并。Full 完成校验后保存该次 CI 构建的未签名测试包。仓库、应用名称和 bundleName 保持源声明。

## Quick

```bash
npm ci --prefix scripts/ci --ignore-scripts --no-audit --no-fund
bash scripts/ci/quick.sh
```

工具链版本集中声明在 `scripts/ci/toolchain.json`，Actions 按完整 commit 固定。检查受 Git 跟踪的 JSON/JSON5/YAML、ARM64 构建声明、空签名配置、shell 语法、敏感文件/常见密钥模式和来源声明。扫描发现风险只输出文件名，不打印匹配值；模式扫描不能证明所有秘密都已发现，也不能替代完整许可证审查。

宿主回归通过固定 TypeScript 7 CLI 转译真实 `.ets` 中可在宿主执行的逻辑，系统 API 使用既有 mocks。`transpile-arkts.cjs` 用官方命令行接口转译，**这不是 ArkTS 编译或 SDK/API 验证**。Quick 执行 Python 回归、`source-check`、C ABI 契约、全部 `scripts/test-*.cjs`、Go 格式/模块校验、Smart 补丁与 Go 测试；Full 执行 `private-stderr`/`release` 检查与全部 `scripts/test-*.cjs`，并由官方 SDK 编译工程，不改用 mock 结论替代真实编译。

Go 在独立临时模块/构建缓存执行 `go mod download`、`go mod verify` 和 `go test ./...`，强制 `-mod=readonly`、`GOTOOLCHAIN=local`。`test-smart.sh` 在专用缓存通过同一 `prepare-core-patches.py` 应用已审查核心补丁（alpha 兼容、inbound 并发快照、gVisor Fstat 权限错误回退），执行本仓内核与托管渲染回归；Smart 组固定禁用 LightGBM 与联网模型下载，不分发 `Model.bin`。已下载模块的许可证/NOTICE 相对路径及 SHA-256 形成清单，并按 Android 构建标签区分实际链接模块；实际链接模块完全缺少声明时失败，未参与构建的 graph-only 模块与只有子目录声明的模块、未下载的扩展模块图依赖单列待审查；清单不代表 GPL 或数据源分发义务已完成。

Quick 与 Full 的覆盖不同：Go/module/Smart 测试和 Python 脚本回归只在 Quick 运行，真实 SDK 构建与包校验只在 Full 运行；两者合起来才覆盖宿主、内核与 HAP。

## Full 的官方环境

按 [构建指南](build.md) 和 [华为入口](https://developer.huawei.com/consumer/cn/download/) 核对工具链许可。托管 Full 使用 `scripts/ci/sdk-download.json` 中已核对的社区发布归档（`ErBWs/ohos-sdk` `26.0.1.450` 的 Linux 分片 tar.gz），固定版本、各分片字节数、合并后字节数和 SHA-256，校验 TAR 路径/链接后解压；来源与摘要依据写入构建身份。摘要取自该 Release 发布的 `.sha256` 资产，**不是独立取得的华为官方摘要，也不证明镜像发布者拥有再分发许可**。仓库不分发 SDK/NDK 或开发者凭据。只在接受供应商许可、获准使用该环境后运行。

默认归档按 Release 版本固定，下载允许 GitHub Release 的 HTTPS 重定向且内容必须匹配锁定摘要。管理员可在 `harmonyos-ci` environment 设置可选 secret `HARMONYOS_CLT_URL`，替换为允许主机上的同版本归档；不得改变摘要来接受未知内容。该 secret 只用于下载，不授予 GitHub/Huawei 账号权限，不应填入 Cookie、密码或访问账号的 Token。更换镜像主机需审查 `setup-clt.py` 主机列表。没有官方无人值守登录接口的验证证据；CI 不自动登录或接受账号协议。

SDK 不进入公开 Actions Cache。公共仓库缓存可被 PR 工作流读取，不能把它当私有 SDK 存储；确认独立分发/缓存授权前，不启用该优化。公开 Go 下载归档和 Zashboard 资源可缓存，每次仍校验模块或完整资源摘要。新内核始终重新编译，NAPI/ArkTS 始终 clean 构建，不缓存 HAP、签名目录、解压/打补丁的模块或 Go 编译缓存。

经审查的组合保存在 `scripts/ci/toolchain.json`，包括 CLT、SDK/NDK、Hvigor/plugin、ohpm、wrapper pnpm、Go、Node、JDK、ruff 与 clang-format，具体版本以该文件为准。Quick 读取该文件的 Go/Node/ruff/clang-format 版本，Full 读取 Go/Node/JDK，Zashboard portability 读取 Node；不同组合只需独立验证并更新该文件。Zashboard 构建使用的 pnpm 跟随其上游 `packageManager` 锁定，wrapper pnpm 跟随 SDK 内置 Hvigor wrapper 的固定版本（记录于 `toolchain.json`）；两者由 Renovate 排除，升级时须连同对应上游声明或 SDK 工具链一起更新。构建前校验声明，构建后校验实际 wrapper pnpm。全新环境用独立 integrity lock 安装固定 wrapper pnpm 至隔离 Hvigor home，不修改官方 SDK；版本不符仍明确失败。

Runner 提供以下环境：

选用自托管 runner 时先核对 Actions Runner 至少为 `v2.327.1`：Full 使用的 setup-java v6、cache v6 和 upload-artifact v7 基于 Node 24。GitHub 托管 runner 由平台维护。

- `HARMONYOS_CLT_ROOT`：官方 CLT 根目录；默认使用忽略的 `command-line-tools/`。
- `JAVA_HOME`/`DEVECO_JDK_HOME` 和 PATH：选择 JDK 27。
- `NODE_HOME`/`DEVECO_NODE_HOME`：若设置，须选择同一固定 Node，不能覆盖 Actions 选择的版本。
- 可选 `CI_HVIGOR_WRAPPER_TOOLS`：受审查的公开 `wrapper/tools` 目录，用于种子化隔离 Hvigor home；不复制账号、配置或签名目录。实际 pnpm 必须符合固定版本。

```bash
npm ci --prefix scripts/ci --ignore-scripts --no-audit --no-fund
bash scripts/ci/full.sh
```

Full 要求干净、已提交的 checkout。Go 解压模块、编译、npm 和 Hvigor 缓存分别写入临时目录，退出时清理；公开 Go 下载归档只作为副本种子，校验后复用，补丁不改共享归档。ohpm 声明目前只有本地 NAPI 类型依赖，没有外部包；提交官方 ohpm 生成的 entry lockfile，安装后确认未改变输入；引入外部依赖时 source-check 会拒绝，届时须增加受审查的锁文件/冻结安装方式。供应商内部依赖保留官方安装内容，未声明实现整个 SDK 的逐字节可复现。

有离线面板源码声明时，Full 校验已有缓存的完整 Zashboard 文件集及摘要；缓存未命中时以提交锁定的 pnpm 和一次性源码目录准备 Zashboard，验证实际 SHA、上游锁、宿主补丁（当前为空占位时要求源码与锁定提交零差异）及已有资源清单。生成的 manifest/Pin 必须与已审查 Git 输入相同，差异立即失败；不自动接受新的资源摘要。

顺序是：模块完整性和许可证清单 → SDK mock 回归 → ohpm → 新编译 native core → 再次模块完整性 → 固定 GeoIP → 每个变体独立 Hvigor clean、未签名 HAP 构建及包内校验 → wrapper 版本。GeoIP 由固定的源码、数据快照和转换脚本生成；构建验证输入与结果摘要，并将身份记录与 HAP 内数据比较。输入、转换或摘要不符时失败，不以旧文件顶替。

内核构建使用 `-trimpath` 和自行创建的临时模块缓存：Go 1.27 禁止 overlay 覆盖模块缓存，因此下载并验证原始依赖后，由 `scripts/ci/prepare-core-patches.py` 读取受跟踪的 `scripts/ci/core-patches.json` 清单，在专用缓存应用固定补丁集合（`mihomo-alpha-compat.patch`、`inbound-policy-race.patch`、`gvisor-fstat-eperm.patch`），不更改共享 Go 缓存，不触碰其他版本。`verify-hap.py` 读取同一清单核对实际补丁、模块身份、目标文件集合与补丁摘要。模块身份从 `core/go.mod` / `core/go.sum` 读取，源文件必须与上游归档一致；补丁或源摘要漂移即失败。构建后核对补丁/文件身份并写入 `core-build.json`（schemaVersion 2），再还原源码执行模块完整性检查。Android stub 每次由所选 NDK 重编译，避免继承旧 clang 产物。

报告生成到忽略的 `cexing/dist/ci/`：

- `build-identity.json`：commit/tree、固定工具组合、应用版本、输入 SHA-256、Go 实际版本/依赖图、两个 HAP 的摘要、共同原生库与默认包每个 ZIP entry 的摘要。
- `module-notices.json`：已下载选定模块的许可证与 NOTICE 摘要，以及模块图中未下载和仅有子目录许可的依赖；发行授权明确标为未批准。

校验 HAP CRC、路径和重复条目、证书形状文件、三个 ARM64 ELF DYN 库、四个生产 C ABI（`mihomoInit`、`mihomoStartTun`、`mihomoStop`、`mihomoFree`）及生成头文件原型、包内 Go metadata 与新编译库一致，且包内核心等于新核心经官方 `llvm-strip --strip-all` 的结果。从受跟踪 rawfile、固定 GeoIP、第三方声明目录（GeoData 与路由规则）与 Zashboard 清单构造期望 rawfile 集合，与 HAP 中 rawfile 条目集合完全相等后再逐项核对摘要；移除 `override.yaml` 门禁，旧说明/分类等额外残留会直接失败；核对固定 GeoIP、包内应用/SDK 版本与每个变体的权限和后台任务模式；两包必须共享来源与同一组原生库字节。strip 不改变内核身份的判断不能仅依赖 `/version`。

这是可重复执行和可审计身份流程，**没有宣称 HAP 每次逐字节相同**。Hvigor ZIP 时间戳和 SDK 内部依赖等仍需单独研究；摘要记录实际产物，构建成功不证明 VPN 转发、后台稳定性、SDK 低版本兼容性或发行许可。

## GitHub 配置

Quick 在 PR、`main` push 和人工调度运行，只授予 `contents: read`，checkout 不保留凭据，只缓存经每次校验的公开 Go 下载归档，不共享解压模块或编译缓存。

Full 提供 `workflow_dispatch` 与仅用于发行编排的 `workflow_call`。默认 `runner=github-hosted` 运行在 `ubuntu-26.04`，自动安装固定 Go、Node、JDK 27 和固定 CLT/SDK。`runner=self-hosted` 仅是可选备用，要求标签 `self-hosted, linux, x64, harmonyos-ci`，不要求用户购买或维护服务器。

调度前审查本次提交，填写 `reviewed_sha`（所选分支完整 40 位 SHA）和 `authorized_sdk=true`。仅允许本仓库分支，须由有调度权限的维护者人工审查明确 SHA；不运行 PR 或 `pull_request_target`，不接受任意 checkout ref。任务仅 `contents: read`，checkout 不保留凭据。仓库管理员应为 `harmonyos-ci` environment 配置受信分支限制与审批；环境名称本身不建立审批规则。人工 SHA 复核也不等于 GitHub 的独立 reviewer 审批。请保护允许的分支和 workflow 写权限。

```bash
sha=$(git rev-parse HEAD)
gh workflow run full.yml --ref main \
  -f runner=github-hosted -f authorized_sdk=true -f reviewed_sha="$sha"
```

`build-timings-<SHA>-<run>-<attempt>` artifact 保存 SDK 准备、Go 下载、Smart 测试/内核编译、Zashboard、ohpm、GeoIP、Hvigor clean、NAPI/ArkTS/HAP 和验证阶段的秒数/退出码，失败也保留已有计时。NAPI 与 ArkTS 分项时间可从同一 Hvigor 日志读取；上传时间在 Actions steps 中读取。SDK 每次冷下载，GeoData 使用固定输入构建；所谓热缓存仅表示公开依赖与面板资源命中，不意味着复用 SDK。没有成功跑两次前，不给出本项目冷/热耗时承诺。来源调查、方案成本和实测见 [调查证据](https://github.com/Starfie1d1272/Cexing/blob/df757138/docs/evidence/2026-10-13-github-hosted-hap.md)。

Full 成功完成所有检查后，将该次 CI 构建的两个未签名 HAP（旧发行 tag 仍单包）、build-identity.json、module-notices.json、GO-NOTICES.txt（已下载模块的声明全文）、项目 GPL 许可、第三方声明、HoKit 说明和 SHA256SUMS 保存为 Actions artifact，7 天后过期。上传前要求报告 commit 与 GITHUB_SHA 相同、signed=false，并核对 HAP 字节摘要与已验证产物一致；上传后在同一次工作流下载 artifact，复核每个文件的 SHA256SUMS、HAP 摘要及 commit。artifact 名包含完整源码 SHA、run ID 和 attempt；没有宣称与其他构建逐字节相同。

下载方式：进入该次 Full run，在 Artifacts 下载 `cexing-unsigned-hap-<reviewed_sha>-<run_id>-<run_attempt>` 包并解压，核对 SHA256SUMS，然后用用户本地 HoKit 一键签名安装。HAP 包内包含所需原生库；不单独上传 SDK、工具、签名材料或用户配置。Quick 不生成 HAP。若 Full 排队等待 runner 或 environment 授权，尚无测试包，不能把 Quick 成功当成包已生成。GeoIP 数据源 notices 和分发义务仍需发行负责人核查。若镜像下载、版本、摘要或构建校验失败，Full 明确失败且不上传 HAP；Quick 可独立运行。签名仍遵循 [设备指南](device.md)，不属于 CI。

机制参考：[Go overlay/trimpath](https://pkg.go.dev/cmd/go)、[GitHub Actions runner 与依赖固定](https://docs.github.com/en/actions/security-for-github-actions/security-guides/security-hardening-for-github-actions)。

## 最新稳定版与定期升级

优先选用最新稳定版。主 CI 使用已验证的版本组合，bot 定期开升级 PR，在合并前验证新版本；不因一次上游发布直接更换 main 的编译器，也不把版本锁永久保留当目标。GeoData 输入按固定快照和摘要构建；更新快照时须审查来源、许可和规则覆盖变化。

Renovate 通过仓库根目录的共享预设跟踪依赖和 Actions。`toolchain-updates.yml` 同时查询 Go 官方稳定版、Node 26 LTS、Adoptium JDK、ErBWs SDK 镜像、npm pnpm 与 PyPI ruff/clang-format，仅在有更高的 Go/Node/JDK/ruff/clang-format 版本时更新 `scripts/ci/toolchain.json` 并开出升级 PR；SDK/pnpm 候选记录在 workflow summary（及升级 PR 正文）供配套兼容验证，镜像落后时不降级。pnpm 涉及供应商 wrapper 与 Zashboard 资源清单，不能由通用 npm bot 单独替换。SDK/Hvigor/ohpm 的配套版本由下载归档验证后一起更新，不能凭 SDK Release tag 猜测。

升级 PR 必须执行 Quick（以及与 Node 相关的 Zashboard portability）和经审查 SHA 的人工 Full；自建 bot 显式调度 Quick 与 Zashboard portability，Full 不自动调度。升级失败不自动合并，main 继续使用已经验证的组合。没有自动合并配置。自建更新 workflow 使用仅本仓库 `contents: write`、`pull-requests: write` 和 `actions: write`（显式通过 `workflow_dispatch` 调度 Quick 与 Zashboard portability，因为内置 `GITHUB_TOKEN` 创建或更新 PR 所触发的工作流可能需要具备写权限的用户批准）的内置 `GITHUB_TOKEN`，仓库还需允许 Actions 创建 PR。未获此设置权限时清理本次临时分支并如实失败，不要求个人 PAT。API 故障也会失败，不伪造“已升级”。

## Tag 发行与失败重试

`Release unsigned HAP` 接受本仓库 `vMAJOR.MINOR.PATCH` tag push；tag 指向的提交必须已包含在 main 历史中。创建发行 tag 即请求在既有 `harmonyos-ci` 环境按已接受的工具链许可运行构建；工作流不更改 environment、分支保护或其他安全设置。tag 必须与 `AppScope/app.json5` 的 versionName 相等，versionCode 为正 int32、buildVersion 与其一致，并高于祖先发行 tag 的 versionCode。版本文件在此门禁要求保留当前严格 JSON 子集，解析失败直接拒绝。

发行调用同一个 Full 工作流，检出精确 tag commit，重跑完整构建与 HAP 校验；自 1.0 起两个变体同一 Release 发布，旧 tag 保留原单包契约。Full 的手动测试包入口继续保留。构建任务只有 `contents: read`；独立 publish job 才授予 `contents: write`，用于普通 Release 正文、状态与资产写入。全部使用本次 Actions 内置短期 GITHUB_TOKEN，不需要 PAT、新 secret 或账号设置变更。SDK 仍使用已有可选镜像配置，不缓存 SDK。

仅发布 Full 在同一次 run 成功上传并下载复核的精确 artifact ID。publish job 不执行 HAP、应用代码或 artifact 内脚本；独立检查文件集合、SHA256SUMS、commit/tree、版本、构建 run/attempt 与发行控制源码身份。HAP、原 build-identity.json 和 notices 不改写；release-provenance.json 单列控制工作流 commit。源码包包含 tag 的项目源码、构建脚本/补丁、实际链接的 Go 依赖精确 ZIP/模块元数据、锁定 Zashboard 源码和发行控制脚本；各 Go Sum 必须匹配构建记录。额外提供 GeoIP、Go/LLVM/native 运行库与补充声明。原 CI 的发行批准标志不等同于许可授权，保持原值。

publish 先读取现有 Release：API 错误不当成“不存在”；同名资产必须逐个名称、大小、SHA-256 完全相同，差异或未知资产直接失败，不使用 `--clobber`，不删除资产或修改 tag。允许继续上传同一构建剩余资产，全部匹配后才公开普通 Release。公开后匿名重新下载每个资产，核对字节摘要、latest API 与实时 tag commit；下载或授权失败仍使任务失败，不能宣称完成。

失败后优先使用 GitHub **Re-run failed jobs**：保留已成功构建的 artifact 与原 build attempt，不重建相同包。重新调度整个 workflow 会重新构建；如果已有资产字节不同，将拒绝替换。artifact 过期或旧字节不能恢复时，保持原发行待人工核查，不能靠删除资产或移动 tag 绕过。

旧 tag 中没有发行工作流时，在合并并独审通过的 main 上手动调度 `release.yml`，输入现有 tag 与审查过的完整 expected_sha。它仍构建原 tag 的干净 checkout，控制脚本从本次 main 的固定 workflow commit 读取；不会往旧源码写入新脚本。为兼容旧版校验器，只在 Full 子进程中把 GITHUB_SHA 显式设置为实际检出的源码 SHA；原工作流 commit 在 release-provenance 中另列，不冒充从 main 或其他分支源码构建。若旧源码与当前工具链/资源声明不兼容，则如实失败，不改 tag。此入口只允许 main，不接受分支、任意 shell 命令、任意 artifact/run ID 或任意源码 URL。

Quick 与 Full 共用按 OS/架构、go.mod、go.sum、工具链声明分键的公开 Go 下载归档缓存。每次复制到隔离模块缓存并执行完整性检查，Smart 补丁仍在另一个隔离缓存中处理。Quick 也在两阶段之间复用原始下载归档，避免重复联网下载；不共享已解压/打补丁模块、Go 编译缓存或 HAP。Zashboard 缓存键包含来源/manifest/补丁、准备脚本与工具链，每次仍验证完整资源集合。缓存命中不是跳过测试或产物验证的理由。
