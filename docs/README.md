# 文档索引

| 目的 | 入口 |
|---|---|
| 了解产品定位与品牌规范 | [策星](brand.md) |
| 了解数据边界与隐私原则 | [隐私声明](privacy.md) |
| 查询入口与界面路径 | [界面与交互](reference/ui.md) |
| 理解模块所有权与生命周期 | [架构](architecture.md) |
| 构建与自动检查 | [构建](how-to/build.md)、[CI](how-to/ci.md) |
| 签名、安装与设备验证 | [设备指南](how-to/device.md) |
| 离线 Zashboard 构建与维护 | [Zashboard 构建](how-to/zashboard.md) |
| 查询平台、网络与配置边界 | [平台与网络](reference/platform.md)、[配置与 Smart](reference/configuration.md) |
| 控制面、日志与后台契约 | [Controller 与面板宿主](reference/controller.md)、[诊断与日志](reference/diagnostics.md)、[后台保活](reference/background.md) |
| 查询版权与来源 | [第三方声明](../THIRD_PARTY_NOTICES.md) |

## 维护约定

文档保留操作方法、接口契约和设计原因，每项事实只有一个主要来源。版本声明以源码和锁文件为准。

问题、进度、调查快照和一次性验收结果放入对应 Issue/PR；本地原始证据放在忽略目录。历史文档通过 Git 查阅，保留精确提交链接，避免复制归档。

未实现能力须注明目标条件；构建、模拟回归与真机验收分别报告。修改实现时同步对应契约，删除文档时修复引用。密钥、真实订阅及用户配置永不入库。
