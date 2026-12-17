# echofold_app

EchoFold 的 Flutter 外壳（`com.echofold.app`），承载录音与实时转写界面，并通过 EventChannel 接收原生 ASR 事件。

## 本地 ASR 与阅读

Android 生产路径使用本地 X-ASR，通过应用内模型配置导入经固定大小和 SHA-256 校验的模型包；模型状态由原生 `BuiltinXAsrBundle` 提供。模型文件、来源、许可及导入目录要求以设置界面、固定清单和 `BuiltinXAsrBundle` 实现为准。

阅读区使用连续段落视图，段级操作入口由 `TranscriptReader` 装配，交互式回放经 `PlaybackController` 提供。阅读页不提供说话人改名/归属与本地段菜单。播放高亮使用段的绝对采音起止时间，没有字级时间戳。性能浮层、阅读胶囊与倍速控件按 Material 3 和系统减少动态效果设置过渡。

## 目录与职责

| 路径 | 说明 |
|---|---|
| `lib/native/asr_event.dart` | 与 Kotlin `com.echofold.core.asr.AsrEvent` 字段一一对应的事件模型、解析与门控 [AsrEventGate] |
| `lib/native/asr_event_bridge.dart` | EventChannel `com.echofold.app/asr_events` 的薄封装，可注入 `Stream` 便于测试 |
| `android/core` | 纯 JVM Kotlin 模块：共享模型、`sourceSetHash`、事件协议、块接口与引擎契约 |
| `android/capture_android` | 采集侧 Android library：AudioRecord、PCM 分发、AAC 分块、前台服务与命令总线 |
| `android/asr_android` | 识别侧 Android library：模型清单信任、安装、租约与引擎适配 |
| `lib/ui/theme/echo_theme.dart` | 全项目 Material 3 主题入口：ColorScheme、Typography 与组件主题 |
| `lib/ui/motion/echo_motion.dart`、`lib/ui/motion/echo_press.dart` | 统一动效 token、减少动态效果与不争抢业务手势的被动按压反馈 |
| `lib/ui/recording/recording_page.dart` | 真实录制界面与列表/录音/设置三页外壳；会话续录、阅读交互、播放与分层设置见下节使用说明 |

## 本地开发

在仓库根目录使用统一的 Makefile 入口：

```bash
make build
make test
make lint
```

`make build` 构建 Android 应用及采集/ASR 两个 library 的 debug 产物；`make test` 运行 Flutter 单测、`:core:test` 和根目录的 Python pytest；`make lint` 运行 Flutter analyzer 与三个 Android 模块的 debug lint。Flutter 工作目录为 `app_shell`，Android wrapper 位于 `app_shell/android/gradlew`，Python 检查通过 `uv` 执行，不依赖全局 Python 包。`uv run` 会按项目配置解析依赖，Gradle 会解析依赖并可能下载 wrapper 分发版，因此这些命令可能联网。

`FLUTTER`、`JAVA_HOME`、`ANDROID_HOME` 可覆盖工具位置；`-k` 会继续尝试其余目标，任一失败仍使总命令失败。

项目工具版本：Flutter 3.47.9、Dart 3.13.7、JDK 21、Gradle wrapper 9.3.1、AGP 9.1.0、Kotlin 插件 2.4.0，源码 JVM 目标 17。`android/capture_android` 与 `android/asr_android` 使用 AGP 内置 Kotlin（`android.builtInKotlin=true`），`android/core` 继续使用 Kotlin JVM 插件 2.4.0；`android.newDsl=false` 是 Flutter 3.47.9 Gradle 插件的必需兼容项。`android/local.properties` 的 `sdk.dir` 与 `flutter.sdk` 须指向有效安装，此文件已被 `android/.gitignore` 忽略、不入库。更换 `FLUTTER` 时应同步核对 `flutter.sdk`，它决定 Gradle 加载的 Flutter 插件。

当前 AGP 9.1.x 内置的 SDK 解析库只识别到 SDK package.xml v3，而本地 platform 36 使用 v4，构建会输出一条 SDK XML 版本警告（不影响产物）；消除它需要升级到 AGP 9.2.x，而后者要求 Gradle 9.4.1，超出 Flutter 3.47.9 支持的 Gradle 9.3.1 上限，因此暂保留该警告，待升级 Flutter 后随工具链一并处理。

修改 `lib/data/echo_database.dart` 中的 drift schema 后，重新生成代码并执行静态检查和测试：

```bash
cd app_shell && dart run build_runner build
```

`dart` 应来自与 `FLUTTER` 一致的 Flutter SDK。

## Android 配置

| 模块 | minSdk | compileSdk | targetSdk |
|---|---|---|---|
| `android/app` | 29（显式配置） | 36（当前 Flutter SDK 默认值） | 36（当前 Flutter SDK 默认值） |
| `android/capture_android`、`android/asr_android` | 29 | 36（显式配置） | 未单独配置，由应用决定最终目标 |
| `android/core` | 不适用，纯 JVM | 不适用 | 不适用 |

应用的 compileSdk/targetSdk 使用 `flutter.compileSdkVersion` / `flutter.targetSdkVersion`，不是工程内固定常量；更换 Flutter SDK 后须重新确认。依赖许可与验证记录见[校验报告](../docs/validation-report.md)。

## 录音采集界面

首页为录音采集页。无已接入模型时，用户明确选择“仅录音”后，通过系统麦克风授权启动原生前台采集服务。顶部波形只接受实际 PCM 的 RMS/peak，时长使用实际采集内容偏移；暂停时冻结，继续时创建新音频块，结束或左滑达标时先封存再回到空闲，不自动开始下一次录音。

录音命令复用 `com.echofold.app/platform`，状态和振幅分别通过 `session_events`、`amplitude_events` 事件通道返回。Flutter 页面重建或退到后台不拥有采集资源；按钮仅在原生确认后改变状态。权限拒绝、存储/占位或封存失败不能显示为正常录音或保存成功。录音不依赖网络，不输出模拟转写。

振幅展示使用固定 −60～0dBFS 范围归一化的真实 RMS/peak，以受限三次曲线连接相邻采样点，形成连续对称包络。原生批量事件与显示刷新分离：波形通过 Flutter vsync 逐帧移动，不固定限制为 30/60fps；曲线路径仅在样本或尺寸变化时重算，每帧只平移并裁剪画布。显示游标略滞后于最新音频以吸收批次投递间隔，且不超过已收到的真实音频范围；暂停、后台、减少动态效果或没有可推进数据时停止持续刷新。应用回前台或 TickerMode 重新启用且仍在录音时，游标向前对齐到最新真实采样减 100ms，并限制在当前真实采样范围内；没有新增音频时不倒退。若恢复回调先于积压样本的 widget 更新，对齐请求保留到恢复后首次收到更新的真实采样，随后继续正常 vsync 推进，而不是每批强制对齐。录音暂停期间不因恢复可见而移动；减少动态效果仍直接显示最新真实采样，不启动持续刷新。

保存失败分两种：可安全重试的封存失败保留当前会话并提供明确重试；编码器 EOS 或封装资源已不可重放时，显示录音待恢复并禁止开始替代会话，保留原文件，不以重复 EOS 冒充重试成功。损坏块没有用户恢复入口。

调试包的私有文件可通过 `adb shell run-as com.echofold.app` 检查：会话与块索引分别为 `files/recording/sessions.json`、`files/recording/chunks.json`，块路径由索引给出，通常位于 `files/recording/sessions/<sessionId>/`。录音元数据使用原生文件仓储，未接入最终 Drift/SQLite 提交协议。

## Material 3 设计系统与录制界面

设计依据见 [establish-md3-recording-surface 提案](../openspec/changes/establish-md3-recording-surface/proposal.md)、[设计决策](../openspec/changes/establish-md3-recording-surface/design.md)及[实施验收任务](../openspec/changes/establish-md3-recording-surface/tasks.md)。

`lib/main.dart` 使用 `EchoTheme.dark`，主题定义在 `lib/ui/theme/echo_theme.dart`。当前通过 Material 3 `ColorScheme.fromSeed` 生成深色语义方案；页面与组件读取 surface、onSurface、primary、error 等角色，Typography、胶囊形状及按钮/导航/弹窗等组件主题在同一入口维护，标准交互色与状态层交给 Flutter Material 组件。参考图只提供布局与明暗关系，不按图片 RGB 固定品牌调色板；系统壁纸取色不是必需功能，不要求安装 `dynamic_color`。

录制界面沿用真实 RecordingController，呈现顶部波形与主控制胶囊、中央大字号真实 ASR 结果、底部列表/录音/设置胶囊导航；空闲、仅录音或无结果时中央留空。波形用主题最亮前景角色，左右 alpha 渐隐；附属状态图标不增加按钮。列表读取本地保存会话，不以当前会话拼装历史；设置只呈现真实可用能力，不用假配置或假转写填充页面。列表点击保存后同 ID 暂停续录、阅读交互、播放与分层设置见下节使用说明。

所有应用内操作及形状、颜色、内容、布局变化遵循统一连续、可打断反馈。`EchoMotion` 提供统一参数与系统减少动态效果例外，`EchoPress` 在内建反馈不足时提供被动按压状态层、缩放或形状反馈，不注册抢占业务手势的识别器；未触发、滑出与取消也应连续回弹。录音仍以原生确认更新状态，实际位移决定左滑结束，封存失败保留证据。

## 会话续录、阅读交互、播放与设置（使用说明）

- **列表与续录**：点击列表中的一条录音，会先保存当前录音，再切到该录音的暂停态；之前的 ASR 结果保留。点击继续后在同一录音 ID 上续录和转写，不会新建录音；当前录音保存失败则不切换。
- **阅读与选择**：点击普通段后，固定在阅读区底部的胶囊提供复制、编辑、播放、更多和右侧关闭按钮。关闭会清除选择。图标回底按钮与胶囊重叠时向上避让。长按进入多选，按住拖动可统一选中或取消区间内的段。空转写始终跟随底部。保存退出时结果从顶部向下渐隐。
- **段落状态**：按压、悬停、选中或状态提示会显示半透明圆角底色。同一段多行连成一个无缝背景，不同段留间隔。更多菜单顶部显示等级、处理状态、字数和时间；L0 不显示展开和原始证据。
- **播放**：从段操作选择播放，或在录制暂停时直接拖动顶部波形进入回放。波形和转写高亮跟随实际音频位置；支持变调和倒放，设备不支持时仍可静音定位。松手保留拖动前的播放状态。底部倍速胶囊提供 1x、1.5x、2x、3x 和退出按钮。
- **设置**：「回放」可分别调整拖动惯性和 TapeStop 时长。TapeStop 仅用于点击启停和松手恢复播放。「调试配置」可开启全屏日志，按类别选择最低等级；新日志从底部显示，覆盖区域仍可正常点击和滚动。性能折线图、诊断与导出也在调试配置中；设备不提供 GPU 数据时显示“—”。
- **标题**：自动标题保持独立生成与首次展示；修复矫正或折叠报错时不应影响标题。
