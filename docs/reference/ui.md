# 界面与交互参考

## 入口与职责

主入口为连接、订阅、设置三个 Tab。二级页面包括订阅详情、网络设置、诊断、流量统计与 Zashboard。

- **连接**：展示连接状态、实时速率与本地流量摘要、当前订阅、代理模式（`rule`/`global`/`direct`）与 AI 出口入口；底部固定唯一启停操作。未导入订阅时引导添加订阅。未确认停止时展示“断开未完成”并提供重试断开，阻止新启动直到 `VpnController` 核实停止；连接且 Controller 会话 active 时显示 Zashboard 入口与 AI 出口状态。连接页的 Zashboard 承担运行节点、策略组、连接、规则与日志；不在原生界面复制节点选择器。
- **订阅**：列表与详情。支持 URL、本地文件、剪贴板、扫码以及系统外部分享导入；导入时可选择同时开启自动更新，导入后可直接启用并连接或稍后处理。每项提供启用、更新（URL 订阅）、重命名、导出、复制来源 URL 与删除；详情展示订阅来源、额度、到期与最近更新时间。界面始终显示订阅名（`ProfileMeta.name`）：重命名反馈、导入完成卡片与导出文件名均使用该名称，配置标识保持稳定。激活订阅、更新、AI 偏好修改、删除/重命名与热重载统一经 `ManagedRouting` 串行队列提交，成功才更新激活状态、偏好与已验证快照，失败保留原状态并显示短反馈。失败显示固定原因并提供重试。不提供原生 YAML 编辑器、Merge/覆写或高级策略模板。
- **设置**：分组卡片列表。运行组包含打开应用自动恢复与后台保活；订阅组包含订阅自动更新开关与间隔（12/24/48/72 小时）；系统连接组进入网络设置；诊断组包含诊断入口与“内核日志记录到文件”开关（默认关闭，下次启动生效）。普通日志默认 warning，日志级别当前不提供界面修改入口。

## 网络设置

网络设置页包含：IPv6 开关（下次启动生效）；局域网代理开关，开启前弹出共享风险确认，关闭失败保留提示并可重试；自定义直连 DoH 列表（保存与恢复默认）；按应用分流模式（全部应用走 VPN、仅名单内应用、名单外应用，互斥）与包名名单管理；路由说明弹层展示默认地址、MTU、默认全量路由与分流边界（不再显示空的例外路由列表）。修改需要重启 VPN 的字段后页面显示重连提示，用户可确认中断并重连；取消不改变偏好。

## 独立 AI 出口

首页 AI 出口面板支持默认模式：自动优选、固定节点、暂停（`REJECT`）。可在 `OpenAI`、`Claude`、`Gemini` 三项下分别选择继承默认、自动优选、暂停或固定某个节点；服务单独固定的节点失效时只降级该服务并提示重新选择。在线时可选节点列表取自 `/ohos/managed-status` 的 `proxies`（由 Go 在实际应用后汇总内联与 provider 节点），离线时仅保留 `ProxyNameParser` 解析本地快照；连接中修改经 `ManagedRouting.updateAiPolicy` 重载，成功才更新偏好并刷新，失败保持旧运行配置并显示旧偏好；未连接时仅保存偏好。已删除旧的 `manualOnlyProxies` 字段与独立 UI 入口。

## 诊断与流量

- **诊断页**：展示连接状态、本机 Controller 可达性、最近启动失败与当前容器版本；提供“检查本地服务”和“保存诊断包”，更多工具包含 DNS 检查、分享、复制摘要与反馈入口。检查类型仅为 `controller` 与 `dns`，不再展示连接/延迟/带宽探针或代理选择列表。详细证据边界见 [诊断参考](diagnostics.md)。
- **流量页**：展示今天、本月与会话累计上传/下载字节数、当前实时速率与最近采样时间；提供确认后清空本地累计记录。`TrafficLedger` 按内核计数器生命周期记账，采样携带会话与重置代次，丢弃迟到的旧采样与清空后的在途结果；只记录本地整体字节，不保存访问域名、目标地址或单条连接明细；后台被系统冻结期间可能有少量统计缺口。
- **Zashboard**：仅在已连接、Controller 会话 active 与当前固定离线资源均成立时打开；关闭、隐藏或失联不停止 VPN，面板故障恢复由面板页与原生诊断入口承担。原生 `TrafficWatcher` 固定订阅 `/traffic`（无路径状态），按页面可见性控制重连日志。

## 关闭与反馈

二级页使用系统导航返回；导入与 AI 面板按当前页状态刷新，页面切换、重开或迟到异步结果不能修改新页面或错误关闭其他操作。风险确认只在触发动作时出现：开启局域网共享、导出包含订阅 URL/节点凭据的配置、删除订阅、清空流量记录。导出配置前提示文件中可能包含订阅地址与节点凭据。

设置保存成功后发出变更事件；`Settings.restartKey` 只比较 IPv6、按应用范围、mixed 端口、LAN、日志级别、日志落盘与自定义直连 DoH。合并失败时恢复旧值并显示短反馈。首页即时代理模式保存后热更新或下次连接生效，不产生重连提示。

未连接是正常状态；诊断检查在未连接或会话变化时标记跳过/取消，导出本地诊断与查看流量记录仍可用。Controller 可达只表示本机服务响应，实际转发仍需独立验证。停止请求失败时 `VpnController` 核实 `/ohos/session`，仅在确认 inactive 时完成停止；否则保留停止未确认状态并在首页、断开按钮和桌面卡片统一提供重试。

## 视觉与操作

复用 NativeTheme 的主操作、次操作、文字危险操作、列表入口、单选与开关样式；按钮与选择器显式主题、至少 44 vp 触区，使用最小高度允许大字号增长。选项同时呈现视觉选择和无障碍选择状态，busy/disabled 禁止重复提交。浅深色保留现有品牌与状态卡设计。

必要失败直接给修复操作；技术状态和帮助按需展开。构建、宿主 mock 与真实 ArkUI/转发验收分别记录，不以示意页面代替设备截图。

## 桌面卡片与快捷入口

`ConnectionFormAbility` 通过公开 `FormExtensionAbility` 的创建、更新、移除回调登记卡片 ID，使用 `formProvider.updateForm` 同步运行时核对的状态。卡片扩展不持有 VPN、后台任务或恢复定时器。`ConnectionCards` 只发布 `label`、`reportedAt`、`verifiedAt`、`action` 等最小快照，不再保存重复状态或 `stopUnknown` 副本；卡片保留运行时发布的状态与数值时间戳，一分钟内显示已核实状态，超过一分钟以“上次状态”标明历史结论。卡片使用公开 `TextClock.onDateChange` 核对新鲜度，按平台卡片的分钟回调节奏更新。`VpnController.stopUnconfirmed()` 统一决定“断开未完成”与重试断开保护；冷进程不自动清除此保护。

1×2 卡片以状态和单个操作并排显示，根容器铺满主题背景、由桌面处理外轮廓，避免自绘圆角暴露底层背景；文字与按钮复用应用深浅色资源。未连接时连接，已连接或连接中时断开，断开中禁用操作；停止未确认时执行重试断开。桌面长按菜单通过 API 20 的 `shortcutManager.setShortcutVisibleForSelf` 同步同一连接意图，先隐藏另一项再显示当前项；异步调用串行处理最新状态，避免迟到回调恢复旧入口。静态配置默认只显示连接。显示控制遵循官方 [shortcutManager](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-ability-kit/js-apis-shortcutManager.md)，背景叠层问题参考[圆角边框说明](https://developer.huawei.com/consumer/cn/doc/doccenter-dev-faq/faqs-arkui-1083)。

卡片的 `postCardAction(router)` 和图标的 `ohos.ability.shortcuts` 都进入 singleton `EntryAbility`。前者的 JSON 数据位于 `Want.parameters.params`，后者直接位于 `Want.parameters`；冷启动由 `onCreate` 接收，已有实例由 `onNewWant` 接收。`ConnectionEntry` 仅接受显式 connect/disconnect 请求，运行时恢复后直接执行一次。每次异步步骤前后重新核对最新请求、上下文、当前订阅、`VpnController.stopUnconfirmed()` 与请求代次；重复请求保持对应连接意图，断开意图能取消在途准备或启动。连接和断开仍由 `VpnController` 执行，连接保留系统正常授权流程。可分别移除 form 扩展注册或 shortcuts metadata 停用对应桌面入口。

## 中文资源与无障碍契约

默认层只保留当前状态、核心操作、必要失败及修复。新增可见文案必须回答：是否影响当前决策、能否自动处理、能否用布局或操作替代、能否按需展示。技术证据放详情，完整脱敏日志由既有诊断导出承担。LAN 共享授权、导出含凭据配置、删除订阅或清空本地流量记录等确认只在触发相应动作时出现；读屏标签不能成为重复的可见长说明。

### 字符串资源

原生操作、状态、弹层、占位符、失败及读屏文本使用 entry/resources/zh_CN/element/string.json，base/element/string.json 提供同名英文 fallback。品牌与必要协议名保留原名。相同含义共用资源，不将具体节点、策略名、订阅名或用户输入翻译成固定文案。内部状态码、日志/导出 schema 和 Controller 参数不做显示文案替换。

ResourceStr 支持位置直接使用 `$r('app.string.<name>')`。需要 string 的 API 在展示层用 context.resourceManager.getStringSync(resource.id, ...args) 格式化；不要拼接固定中文句子，不引入另一个偏好、配置或发布系统。错误保留结构化原因，在展示层映射短反馈；未知状态不能借翻译映射成成功。

资源名采用用途明确的 snake_case：共用动作 action_retry/action_cancel 等，领域状态 smart_*、background_*、diagnostics_* 等。所有 locale 的同名资源使用相同格式参数数量和顺序；动态数量使用参数，必要时采用平台 plural 资源。资源文件不得加入私人 URL、Token、真实节点和日志。

### 操作语义

优先使用原生 Button/Toggle/Select。需要保留 Row/Text 点击时使用等价 role、名称、selected/checked 和 disabled 语义；不把点击容器及子文本同时暴露成重复动作。装饰图形排除读屏，按钮名称说明动作；分流三模式、标签与导航提供真实选中态。禁用操作提供简短原因，可在 accessibilityDescription 中补足，不在默认层复制整段说明。

本项目最低兼容 API 允许的语义使用 AccessibilityRoleType.BUTTON、accessibilityText、accessibilityDescription、accessibilitySelected、accessibilityChecked；不要将 role 写成未经 SDK 验证的字符串。ArkUI Component 继承 CommonAttribute，组件状态/方法不能与 background 等平台属性重名。宿主 TypeScript 转译不能证明 ArkTS 类型与 API 兼容，必须由官方 SDK 编译。

### 字号、焦点与异步交互

操作区使用最小高度和内容自适应，避免固定高度裁切增长的文字。长内容放可滚动区，主连接/保存/退出动作和底部导航保持可达；多动作窄屏可以纵向排列。主要触控目标至少 44 vp，按组件实际内容增加。

人工布局矩阵：字号 1.0×、1.3×、1.75×；窄屏/横屏；浅色/深色；读屏和焦点。检查名称/动作/选中/禁用原因、焦点顺序、弹层打开与系统返回后的焦点恢复，以及键盘不遮挡保存。尺寸的源码检查和编译均不能替代实际读屏与布局验收。

每个异步入口保留少量关键风险回归：重复点击、取消/返回、页面切换/重开、旧回调或旧 Controller 结果。页面仅拥有展示观察者，离开不能停止 VPN/后台任务。已经明确生效的操作不能在“取消”文案中伪称已撤销。

### 全仓收口

运行 `node scripts/audit-ui.cjs` 生成当前提交的资源候选/点击点清单。它只读 Git 跟踪的生产 ArkTS 和资源，不访问应用沙箱、私人订阅或设备；候选包括库中的中文错误，需确认是否用户可见。报告为静态线索，不能当成无障碍通过证明。

页面合流前由其单一所有者维护，资源/语义收口在稳定页面上逐个执行，不同时横扫多个组施工的页面。清单中的每个主要操作必须核对资源、原生或等价角色、选中/禁用语义、字号与焦点，验收结果记录在对应 PR/Issue，不在入口文档重复进度表。真机验证按[设备指南](../how-to/device.md)执行。

依据：[OpenHarmony 通用无障碍属性](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/arkui-ts/ts-universal-attributes-accessibility.md)、[ResourceManager 官方接口](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-localization-kit/js-apis-resource-manager.md)。接口签名另与本项目固定 API 26 SDK 声明核对。只借鉴平台契约，无复制外部 UI 模板。

## HarmonyOS 原生材质与布局

保留 Ark minimal：白色状态场、静态灰黑斜面、连接时青色接缝、黑色速率带，以及连接/订阅/设置三入口。材质用于导航和系统交互区域，内容卡片保持实体表面。API 26 构建通过只证明接口及打包有效；实际光感、系统强度、低算力降级、手势区和无障碍必须在手机验证。

### 官方能力使用矩阵

起始版本按实际接口区分，最低兼容为 API 22，目标 API 26。

| 能力及官方资料 | 起始 API | 使用条件及当前状态 | 本产品适用性/复杂度 | 兼容与功耗影响 |
| --- | --- | --- | --- | --- |
| [uiMaterial / ImmersiveMaterial](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/arkts-apis-uimaterial)；[官方 API 正文](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/arkts-apis-uimaterial.md) | 26.0.0 | Stage、ArkUI.Full；先版本/Syscap，再 `isImmersiveMaterialSupported()`。导航明确设置 THIN；不铺主卡或全页 | 适合悬浮交互，中 | 系统决定硬件算力等级与强度；不强制模拟高档。静态内容无材质循环或额外传感器 |
| [应用级 MaterialState](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/arkts-apis-uimaterial.md#materialstate) | 26.0.0 | entry metadata `ohos.arkui.UIMaterial.state=enable` | 启用系统交互，低 | DEFAULT 只默认开启部分弹出/文本菜单；ENABLE 扩至 Toggle/Select/Sheet 等；DISABLE 禁止。全局 enable 不能使任意卡片自动变玻璃 |
| [HDS hdsMaterial](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ui-design-hds-material) | 6.1.0(23) | UIDesign.HDSComponent.Core；`getSystemMaterialTypes()` 查询；MaterialType/Level 可用 ADAPTIVE。仅独立试验使用 | 适用 HDS 导航，中 | HarmonyOS/HMS 能力不是通用 OpenHarmony 承诺；ADAPTIVE 依据设备策略，不固定 EXQUISITE |
| [普通 Tabs 官方悬浮](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/arkui-ts/ts-container-tabs.md#barfloatingstyle) | 26.0.0；基础 Tabs 7、barOverlap 10 | End、横向、barOverlap=true 三条件；生产已接官方 FloatingTabBarStyle。最大 472vp，左右 16vp，底 8vp，68vp 栏高 | **采用**，中 | 无重复背景模糊；内容另留 92vp，不让固定按钮藏底栏。API<26 不调用新方法，普通 Tabs 回退 |
| [HdsTabs / HdsTabsFloatingStyle](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ui-design-hdstabs) | HdsTabs 6.0.0(20)，悬浮 23 | `systemMaterialEffect` 不是普通 Tabs 的 `systemMaterial`；两套 width 字段不同。试验已编译，生产不替换组件 | 候选，中到高 | 需 HDS Core；迁移与页面生命周期必须真机对比，不能以可编译推断更稳定 |
| [Navigation / NavDestination](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/arkui-ts/ts-basic-components-navigation.md) | 现有导航满足 21；title systemMaterial 为 26 | 保留现有 Navigation/页面栈及 onShown/onHidden。ENABLE 可使系统标题交互背板采用默认材质 | 适合，低 | 标题材质范围是返回键、菜单按钮和更多弹出背板，不是整条标题或整页。不为光感改导航模式或铺全屏模糊 |
| [ActionSheet](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ts-methods-action-sheet)、[Dialog](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ts-methods-alert-dialog)、[Sheet](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/arkui-ts/ts-universal-attributes-sheet-transition.md) | 基础 ActionSheet/Dialog 8、bindSheet 10；systemMaterial 选项 26 | 现有原生控件继承 ENABLE，不逐个强加材质或模糊 | 适合，低 | 老静态 ActionSheet/AlertDialog 接口有弃用警告；自定义 Sheet 内部实体白卡可能遮部分光感，须截图后局部处理 |
| [Toggle](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ts-basic-components-toggle)、[Select](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ts-basic-components-select) | 基础 Toggle 8、Select 8；ENABLE 材质 26 | 生产已用 Switch 与 Select，无自绘替身；应用级使能，选中色保留原青色 | 适合，低 | 全局 ENABLE 可能优先于背景/阴影参数，静态色对比检查不能代替实际系统材质可读性 |
| [SymbolGlyph 与符号效果](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ts-basic-components-symbolglyph) | SymbolGlyph 11；symbolEffect 常见 Bounce 12 | 已用系统符号；保留小符号与页签无障碍标签，未增加循环 Bounce | 适合符号，低 | 系统原生光感反馈代替自绘扫光，无新定时动画 |
| [可变字重 / fontFeature](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/arkui-ts/ts-basic-components-text.md) | fontWeight options 12；fontFeature 12 | 标题 600 并启用可变字重；速率用 tnum，数字 28fp、单位 12fp。只用系统字体，不分发字体文件 | 适合，中 | 可变字重需要对应系统字体；不保证每一系统字体都有 tnum，系统回退可用。不开字重动画 |
| [系统主题与资源限定词](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/resource-categories-and-access.md) | base/dark 资源机制非 26 专属 | NativeTheme 指向 base/dark 资源；不强制系统 ColorMode。白色状态场使用独立固定墨色，保持确认设计 | 适合，中 | 系统弹层、Web 与应用可能有不同主题时机，切换待测；亮色接缝不是全局品牌改动 |
| [安全区与窗口](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/arkts-adaptation-screen.md) | expandSafeArea 10、safeAreaPadding 14；基础尺寸监听已满足 21 | 沿用系统避让，未启用全屏覆盖手势区；根页预留底栏占位，工具页 max760、首页 max1120 | 必需，中 | 沉浸式全屏与沉浸材质是两件事。避免把可点按钮扩入系统手势区 |
| [字体缩放与无障碍](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-arkui/arkui-ts/ts-universal-attributes-accessibility.md) | accessibilityGroup/Text 等非 26 专属；配置 fontSizeScale 满足 21 | 保留 fp；主卡高度按系统字号放大，短屏隐藏重复眉题；速率不强制单行截断，页签/速率整组朗读 | 必需，中 | 系统字号没有被全局封顶；布局公式不是渲染验证，最大字号/键盘/焦点须真机 |
| [触觉反馈](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-sensor-service-kit/js-apis-vibrator.md) | startVibration 的 effect 接口 9；各组件自身 enableHapticFeedback 版本不同 | 当前生产无 VIBRATE 权限；不加主动震动，不以点击导航触发额外振动 | 普通切签无需新增，低 | 额外权限与硬件能力需要明确用途；高频震动增加打扰和功耗 |

### 材质实际启用方案

生产仅在 entry 添加 `enable`，由系统为原生弹窗/开关/选择/半模态提供可用材质。Tabs 显式设置 THIN；设备不支持材质时保留官方悬浮几何与实体背景，关闭该分支的普通模糊。API 22–25 不调用 barFloatingStyle 或 uiMaterial 查询，保留普通 TabBar；不承诺旧系统具有 26 的光感效果。

`NativeTabStyle` 用 AttributeModifier 把新方法调用放入运行分支。`getGlobalMaterialLevel()` 反映设备能力，不是用户设置的强/均衡/弱；应用不伪造开关去改变系统强度，不固定最高算力档位。

可生效区域按具体组件契约判断：Tabs 悬浮背板需 End/横向/overlap；Navigation 标题选项只作用于交互背板；Dialog/Sheet 作用于系统容器。本产品无需在页面背景、全部卡片、密集设置行增加材质。没有额外 shadow、backgroundBlurStyle 与材质重复叠加；不使用自绘玻璃、光斑或循环动效。

### 普通 Tabs 与 HdsTabs 的选择

| 维度 | 普通 Tabs 加官方悬浮 | HdsTabs 加 HDS 材质 |
| --- | --- | --- |
| 设计还原 | 支持独立背板、明确留白、三项布局；保留原有选中胶囊 | 同样支持浮动背板；HDS 默认栏宽/样式不同，需实机确认 |
| 光感与性能 | uiMaterial THIN、交互形变/光反馈；不固定硬件等级 | HDS ADAPTIVE type/level，试验开启温控；不能凭接口断言比前者省电 |
| 栈与运行风险 | 现有 Tabs 实例/提供者/页面栈关系保持，改动小 | 需要替换组件与核对选择、缓存、销毁/显示回调，整合风险更大 |
| 安全区/响应式 | 栏宽随实际窗口计算，max472；根内容预留 92 | 有独立 HDS width 分档和底边距；试验同样预留 92 |
| 版本/依赖 | 悬浮 26，旧设备基础 Tabs 回退，无 HDS 生产依赖 | 悬浮 23，HDS Core 可用且有 HMS 组件；不能只看 SDK 版本 |
| 当前建议 | **用于生产，等待真机验收** | 保留试验用于同机比较，不为多一层材质重写页面栈 |

### 局部视觉实现与降级

- 首页保持白场/斜面/接缝，不改变其信息所有权；速率标签在上、数字在下、小单位，未连接黑带恢复短提示。短窗压缩眉题，字号增大时主卡增加高度。
- 三根页内容预留底栏区域，固定连接按钮仍在导航上方。最大栏宽 472 及侧边 16 使它区别于全宽底条。
- 工具页限制 760vp，居中保留空白；未引入另一套页面状态，也未为设置两列重排增加不稳定组件挂载。
- Smart 只保留统计权重策略与独立 AI 出口分组并缩短操作文案；LightGBM 模型与联网下载已禁用，不再提供模型安装、摘要校验或重启操作。Zashboard 只修宿主错误壳层；Web 配置、认证、事件和运行页面不变，正常时取消冗余版本行/重复重开按钮。
- 主题颜色按资源自动切换。状态色 `#00869B`，青缝 `#18D1FF`；小字用深青 `#006E83`、实色按钮用 `#007F91`。深色按钮前景为深墨，避免亮青底配白字。

配置重载与 LKG、系统健康、VPN Extension、核心、Controller 安全与品牌不属于此规范的修复范围。
