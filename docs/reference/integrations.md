# Zashboard 与 Smart 接入契约

这是现有生产接入的技术契约；构建、宿主回归和真机验收分别记录。历史源码调查和试编译身份见 [来源快照](https://github.com/Starfie1d1272/Cexing/blob/df757138/docs/evidence/2026-10-12-sources.md)。

## Zashboard

离线面板源码由 [third_party/zashboard/source.json](../../third_party/zashboard/source.json) 锁定在 `Starfie1d1272/zashboard` 的 `cexing-host` 分支固定提交 SHA，使用对应 `pnpm-lock.yaml` 冻结安装构建。资源包含本地 Fira Sans 字体、JS/CSS、图标与必要 PWA 文件；记录来源、许可及逐文件摘要，并由跨平台 `Zashboard portability` 工作流验证 Ubuntu 与 macOS 产物一致。

资源铺到私有版本目录：临时写入、禁止路径穿越、完整校验后切换；损坏时保留上一版并显示可恢复错误。现有单 Controller 的宿主路由托管 `/ui/`，ArkWeb 打开回环页面；订阅不能指定 UI 路径或联网更新资源，未增加另一套 HTTP 服务。

现有 Controller 统一回环绑定、端口、随机 secret、原生 REST/WS 与面板认证。静态 `/ui/` 与受认证的 API 是不同路由，不能把静态页可加载当成认证成功。限制外部导航及 JS bridge；密钥不得写入日志、导航历史或公开配置。面板保持 `disableUpgradeCore`、`disableTunMode` 等宿主边界；服务端拒绝不适合宿主的 `/restart` 和 `/upgrade` 路由树，不依赖前端隐藏。

验收离线资源、REST/WS、无凭据拒绝、正确凭据成功、PWA 缓存更新；关闭/重开 WebView、资源缺失及面板错误不影响 VPN；配置重载保留认证与 UI 参数。现有面板加载失败/离线状态及原生故障恢复是独立保留的链路；ArkWeb 真机行为按[设备指南](../how-to/device.md)验收。

## Mihomo Smart

当前 Go 模块替换为锁定的 `vernesong/mihomo` Smart fork，完整身份以 `core/go.mod` / `go.sum` 为准；经单一 C++ worker 暴露四个基础 C ABI（`mihomoInit`、`mihomoStartTun`、`mihomoStop`、`mihomoFree`）。升级须重验 gVisor 补丁、Smart 离线补丁、模块图和包内 ELF；不能直接复制其他客户端的 `.so`。

构建时自动应用 `core/patches/smart-offline.patch`，**保留统计 Smart 策略，禁用 LightGBM 模型加载、模型热重载与全部联网模型下载**；不再分发 `Model.bin`，也不暴露 `/smart/model` 或 `/smart/status` 管理接口。

策星采用纯 Smart 托管渲染（`core/smart_render.go`）：导入订阅时只保留 `proxies` 与 `proxy-providers`，由内核统一生成统计 Smart 主代理组、独立 AI 出口组与编译内置的离线 `.mrs` 分流规则，详见[配置契约](configuration.md)与[设备指南](../how-to/device.md)。
