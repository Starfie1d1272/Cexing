# 构建与回归

所有命令从仓库根目录在 Bash 执行。需要 Go、Node.js、JDK、Python 3，以及官方 HarmonyOS Command Line Tools（hvigor、ohpm、SDK/NDK）。SDK 目标以 `cexing/build-profile.json5` 为准，Go 约束以 `core/go.mod` 为准；具体工具组合的通过记录放在对应 PR/Issue 或本地忽略目录，避免把一次测试版本当成永久下限。

## 工具链

工具链默认位于忽略的 `command-line-tools/`。放在其他目录时设置 `HARMONYOS_CLT_ROOT`，再初始化：

```bash
source scripts/env.sh
node --version
go version
java -version
command -v hvigorw
"$CLT_ROOT/ohpm/bin/ohpm" --version
```

复用 DevEco 安装时核对 bin/sdk/ohpm 的目录布局；不要假设 macOS 安装路径在 Linux 存在。云环境自身的激活命令放在环境配置中，不提交机器绝对路径、账号设置或 SDK 压缩包。下载及授权入口见 [华为官方下载](https://developer.huawei.com/consumer/cn/download/)。

## 构建

```bash
source scripts/env.sh
(cd cexing && "$CLT_ROOT/ohpm/bin/ohpm" install)
bash scripts/build-core.sh
bash scripts/build-hap.sh
```

内核生成到 `cexing/entry/libs/arm64-v8a/`；默认含 ACL 的未签名包位于 `cexing/entry/build/default/outputs/default/entry-default-unsigned.hap`。无受限 ACL 兼容包可在复制出默认包后运行 `VARIANT=no-acl bash scripts/build-hap.sh`，产物为同目录的 `entry-no-acl-unsigned.hap`；不要并行构建两个变体。Full 使用同一内核依次构建、校验并收集两包。这些文件不入 Git。只改 ArkTS 时可复用同一模块图的内核；依赖变化须重建内核并核对模块元数据。`build-hap.sh` 在资源准备完成后、Hvigor clean 之前每次清空并用固定规则的来源与许可重建生成的 `rawfile/geodata-notices/`；直接构建与 Full 共用此入口，避免打包旧缓存或旧 GeoData 通知残留。

`build-core.sh` 使用 OHOS clang，以 `GOOS=android GOARCH=arm64` 和 `netgo ohos cmfa with_gvisor` 构建 c-shared。脚本每次重建 Android 日志 stub，并读取受跟踪的 `scripts/ci/core-patches.json` 清单；`prepare-core-patches.py` 与 `verify-hap.py` 共同使用清单中的补丁、模块与目标文件声明。构建脚本在专用临时模块缓存中验证原始模块后应用已审查的 alpha 兼容、inbound 并发快照与 gVisor Fstat 权限错误回退补丁，记录实际补丁/源文件身份到 `core-build.json`，构建后还原源码复验模块完整性；不修改开发者共享缓存。原理与升级检查见 [平台参考](../reference/platform.md)。

当前构建用锁定的 Mihomo 转换器复算并核对离线域名与 CN IPv4/IPv6 MRS（`core/rulecatalog`）；不打包旧 GeoIP 或 GeoSite 数据库。来源与许可见 `third_party/routing-rules/NOTICE.md`。

仅在审查并更新固定规则输入后，从仓库根目录执行：

```sh
(cd core && go run ./rulecatalog/cmd/buildmrs .. --generate)
(cd core && go run ./rulecatalog/cmd/buildmrs .. --verify)
```

一并审查源版本、许可、规则优先顺序和生成的 MRS 清单，再提交固定源与产物。日常构建会使用已锁定的 Go/Mihomo 重新核验，不自动从公网同步规则。旧 `scripts/prepare-geodata.sh` 仅保留给历史版本与旧发行复建。

## 回归与产物检查

```bash
npm ci --prefix scripts/ci --ignore-scripts --no-audit --no-fund
bash scripts/ci/quick.sh
```

完整 Quick 入口包含 Python 脚本回归、`source-check`、C ABI 契约、全部 `scripts/test-*.cjs`、Go 格式/模块校验、Smart 补丁与 Go 测试；单项调试可运行对应的 `node scripts/test-*.cjs` 或 `python3 scripts/test-*.py`，交付前仍需执行整体检查和 `git diff --check`。

用 ZIP 工具检查 HAP CRC，确认包含 `libmihomo.so`、`libentry.so`、`libc++_shared.so` 和离线规则摘要、源记录及许可，且 rawfile 文件集等于受跟踪 rawfile、固定规则声明与 Zashboard 清单的并集（不会打包 `override.yaml`、旧 GeoData 说明或其它残留）；读取包内库的 ELF 架构及摘要。跨编译与 mock 测试只证明各自覆盖的构建/状态机行为，网络与后台运行用 [设备指南](device.md) 验收。

内核脚本在临时缓存中验证原始模块、应用固定补丁集合并记录身份，构建后临时还原再执行完整性检查。旧手动补丁曾改写开发者缓存的环境仍须核对历史差异，或用新隔离缓存验证；不忽略其他依赖完整性失败。固定工具组合、Quick/Full 入口与包内版本/ABI/资源检查见 [CI 指南](ci.md)。
