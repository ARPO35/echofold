# echofold_app

EchoFold 的 Flutter 外壳（`com.echofold.app`），承载录音与实时转写界面，并通过 EventChannel
接收原生 ASR 事件。

## 本地 ASR 与说话人工作流（2026-11-16，待真机验收）

纯手机本地采用 SenseVoiceSmall INT8 + sherpa-onnx，按停顿与最长切段持续出字；5–10 秒是端到端验收目标，不是已测性能，也不是原生流式承诺。双语 Zipformer 仅作评测对照，不并行运行双 ASR。独立切换检测、候选 ERes2Net 声纹与会话内聚类提供逐人稳定匿名 ID；文字可先出、标签后补，支持手动改名和归属纠正，短句待确认、重叠不保证完整拆分。不上传音频/声纹，不做云端校正或跨课程认人；服务器剩余内存不足 400 MiB，不承担推理。

生产路径已接入 `LocalSpeechRuntime`、原生 speaker 事件、Drift v2 转写/身份修订存储和实际阅读界面。SenseVoice 按 Silero 语音检测、500ms 静音及独立 6 秒硬上限分段；ERes2Net 按独立窗口分析声纹变化与会话内聚类。参数尚未经课堂语料标定，不自动声明重叠检测成功；混合区间显示多个标签或待确认，人工可以标记重叠。选型证据见 [`docs/research.md`](../docs/research.md)，行为契约见 [`speech-transcription`](../openspec/changes/add-live-semantic-transcript/specs/speech-transcription/spec.md)，评测见 [`docs/evaluation.md`](../docs/evaluation.md)。

### 准备与导入模型

设置中选择模型目录，目录根部直接放以下四个文件；导入会核验固定字节数与 SHA-256，错误不会替换当前模型。权重不随 APK 分发，本轮没有自动下载权重。旧 X-ASR 安装保留，但不能用于新路线。

| 导入文件 | 字节数 | 固定来源 |
|---|---:|---|
| `model.int8.onnx` | 239233841 | [SenseVoice revision 2365bae](https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/tree/2365baeacb507f821a0c8120fcee3d484dba7a07) |
| `tokens.txt` | 315894 | 同一 SenseVoice revision |
| `silero_vad.onnx` | 643854 | [sherpa-onnx 发布工件 271935959](https://api.github.com/repos/k2-fsa/sherpa-onnx/releases/assets/271935959) |
| `speaker.onnx` | 39593761 | [ERes2Net revision 0743f30](https://huggingface.co/csukuangfj/speaker-embedding-models/blob/0743f301363dec56491a490f6d6cbc9d67f9a3bf/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx)，下载后以 `speaker.onnx` 文件名导入 |

完整哈希、来源及分别适用的 FunASR Model License 1.1、MIT、Apache-2.0 由 `android/app/src/main/kotlin/com/echofold/app/BuiltinLocalSpeechBundle.kt` 固定，并在模型状态中提供。SenseVoice 权重不应误标为 Apache-2.0；使用/分发前阅读模型许可。

真实文字旁可改说话人名称、纠正整段归属或标为待确认/重叠；段操作菜单可查看原始证据并请求本地重识别。自动身份修订不覆盖人工选择，重识别成功新增版本，失败保留原展示。录音列表读取本地保存会话；点击另一条会话会先保存当前录音，再切到选中会话并停在其暂停态，可按同一会话 ID 续录（见下节）。重识别仅处理已封存音频，模型忙时明确拒绝，不再同时加载另一个 ASR。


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

## 本地开发入口

在仓库根目录使用统一的 Makefile 契约：

```bash
make build
make test
make lint
```

`make build` 构建 Android 应用及采集/ASR 两个 library 的 debug 产物；`make test` 运行 Flutter 单测、`:core:test` 和根目录的 Python pytest；`make lint` 运行 Flutter analyzer 与三个 Android 模块的 debug lint。Flutter 工作目录为 `app_shell`，Android wrapper 位于 `app_shell/android/gradlew`，Python 检查通过 `uv` 执行，不依赖全局 Python 包。入口不额外执行工具安装命令；默认 `uv run` 会按项目配置解析并同步依赖，Gradle 会解析依赖，wrapper 在分发版未缓存时可能下载 Gradle，均可能联网。本轮使用 `GRADLE_FLAGS='--offline --console=plain'`、`UV_FLAGS='--offline --python 3.12'` 和已有 wrapper 缓存，没有下载依赖或安装包，uv 仅创建本地 `.venv`。Gradle 的 `--offline` 不替代 wrapper 分发版预缓存。命令存在或执行成功均不能代替真机与前置评测验收。

`FLUTTER`、`JAVA_HOME`、`ANDROID_HOME` 可覆盖本机工具位置。当前接手环境的 Flutter/Java 不在 PATH 中，已有缓存的离线门禁可在仓库根目录按下例执行；`-k` 会继续尝试不依赖失败项的其他目标，便于收集各项结果，任一失败仍使总命令失败：

```bash
make -k build test lint \
  FLUTTER=/home/lzx/dev/tools/flutter/bin/flutter \
  JAVA_HOME=/home/lzx/dev/tools/jdk21 \
  ANDROID_HOME=/home/lzx/dev/tools/android-sdk \
  GRADLE_FLAGS='--offline --console=plain' \
  UV_FLAGS='--offline --python 3.12'
```

接手工具记录为 Flutter 3.47.9、Dart 3.13.7、JDK 21、`/usr/bin/uv`、`/usr/bin/make`；Gradle wrapper 固定为 9.3.1，AGP 为 9.1.0，Kotlin 插件为 2.4.0，源码 JVM 目标为 17。`android/local.properties` 的 `sdk.dir` 与 `flutter.sdk` 也必须指向有效安装；此文件已被 `android/.gitignore` 忽略，不入库。更换 `FLUTTER` 时应同步核对 `flutter.sdk`，它决定 Gradle 加载的 Flutter 插件。

修改 `lib/data/echo_database.dart` 中的 drift schema 后，应使用已准备的项目依赖重新生成代码，再执行静态检查和测试：

```bash
cd app_shell && dart run build_runner build
```

`dart` 应来自与 `FLUTTER` 一致的 Flutter SDK；未加入 PATH 时可使用 `/home/lzx/dev/tools/flutter/bin/dart`。默认 Dart 项目依赖解析机制可能同步依赖或联网，不能把此命令本身视为离线保证。本轮使用已缓存的 build_runner 成功生成真实 schema，输出为 `Built with build_runner/aot in 4s; wrote 14 outputs.`，未执行 `pub get` 或下载、安装依赖。代码生成成功不等同于数据库迁移、文件/数据库恢复提交协议或 OpenSpec §1.10 验收通过；这些验证及真机验收仍未完成。

## Android 配置与验收边界

2026-11-14 静态读取配置的结果如下，尚未作为构建产物或真机兼容性结论：

| 模块 | minSdk | compileSdk | targetSdk |
|---|---|---|---|
| `android/app` | 29（显式配置） | 36（当前 Flutter SDK 默认值） | 36（当前 Flutter SDK 默认值） |
| `android/capture_android`、`android/asr_android` | 29 | 36（显式配置） | 未单独配置，由应用决定最终目标 |
| `android/core` | 不适用，纯 JVM | 不适用 | 不适用 |

应用的 compileSdk/targetSdk 使用 `flutter.compileSdkVersion` / `flutter.targetSdkVersion`，不是工程内固定常量；换 Flutter SDK 后须重新确认。依赖许可已核对的具体版本、原始证据和未覆盖范围见[校验报告](../docs/validation-report.md)。这次核对没有完成全部传递依赖、原生工件或发布告知审查，也没有核验商店目标 API 政策。

接手时 `adb devices` 无已连接设备属于历史状态；2026-11-15 已连接 NX712J（ADB `D123060104D2`、Android 14）并通过 `adb install -r` 安装本轮 APK，完成部分真实录音、麦克风前台服务、暂停/继续和编码解码验证，详情见[校验报告](../docs/validation-report.md)。两台参考设备、模型工件、预注册评测和 30 分钟可行性尖刺仍未通过。§1.1 与 TASK-01 保持未完成，继续工作范围见 [TASK-01](../.spec/tasks/TASK-01-foundation-spike.md)。

全局 `openspec` 与 `pnpm` 启动脚本在接手环境中失效且未修复；本次未重跑 OpenSpec 结构校验，历史通过记录不代表当前工作树通过。已执行的统一门禁命令、实际结果与未测项见[校验报告](../docs/validation-report.md)。

## 录音采集界面接入

首页由占位文本切换为录音采集页；无已接入模型时，用户明确选择“仅录音”后，通过系统麦克风授权启动原生前台采集服务。顶部波形只接受实际 PCM 的 RMS/peak，时长使用实际采集内容偏移；暂停时冻结，继续时创建新音频块，结束或左滑达标时先封存再回到空闲，不自动开始下一次录音。

录音命令复用 `com.echofold.app/platform`，状态和振幅分别通过 `session_events`、`amplitude_events` 事件通道返回。Flutter 页面重建或退到后台不拥有采集资源；按钮仅在原生确认后改变状态。权限拒绝、存储/占位或封存失败不能显示为正常录音或保存成功。录音不依赖网络，不输出模拟转写。

振幅展示使用固定 −60～0dBFS 范围归一化的真实 RMS/peak，以受限三次曲线连接相邻采样点，形成连续对称包络。原生批量事件与显示刷新分离：波形通过 Flutter vsync 逐帧移动，不固定限制为 30/60fps；曲线路径仅在样本或尺寸变化时重算，每帧只平移并裁剪画布。显示游标略滞后于最新音频以吸收批次投递间隔，且不超过已收到的真实音频范围；暂停、后台、减少动态效果或没有可推进数据时停止持续刷新。应用回前台或 TickerMode 重新启用且仍在录音时，游标向前对齐到最新真实采样减 100ms，并限制在当前真实采样范围内；没有新增音频时不倒退。若恢复回调先于积压样本的 widget 更新，对齐请求保留到恢复后首次收到更新的真实采样，随后继续正常 vsync 推进，而不是每批强制对齐。录音暂停期间不因恢复可见而移动；减少动态效果仍直接显示最新真实采样，不启动持续刷新。系统最终提供的刷新率及实际帧耗时须以设备测量为准。

本轮恢复对齐修复的检查范围为目标 Flutter 文件静态分析和 widget 回归，不修改原生采集、不补造波形、不强制后台刷新。本轮未构建或安装 Android APK，也未进行真机后台/锁屏恢复验证；Flutter 检查不能替代设备上的采集连续性、生命周期投递顺序与刷新性能验收。

此处描述录音采集切片；本机与真机的实际验证、失败和待测项以[验证报告](../docs/validation-report.md)后续记录为准。后续 Material 3 切片已接入最小三页导航，但完整录音历史与设置后端、ASR、Drift 迁移与崩溃恢复、双设备尖刺和长测仍不在已验收范围内；页面可切换不代表完整三页功能完成，TASK-01 和 TASK-04 的整体验收不因这些切片改变。

保存失败分两种：可安全重试的封存失败保留当前会话并提供明确重试；编码器 EOS 或封装资源已不可重放时，显示录音待恢复并禁止开始替代会话，保留原文件，不以重复 EOS 冒充重试成功。当前没有提供损坏块的用户恢复入口；不能把这一保护状态记作恢复能力已完成。

调试包的私有文件可通过 `adb shell run-as com.echofold.app` 检查：会话与块索引分别为 `files/recording/sessions.json`、`files/recording/chunks.json`，块路径由索引给出，通常位于 `files/recording/sessions/<sessionId>/`。当前复用原生文件仓储，未接入最终 Drift/SQLite 提交协议。检查文件存在不能替代逐块解码、时长与 PCM 计数对账；仅录音模式不绑定虚构的模型版本。

## Material 3 设计系统与录制界面

设计依据见 [establish-md3-recording-surface 提案](../openspec/changes/establish-md3-recording-surface/proposal.md)、[设计决策](../openspec/changes/establish-md3-recording-surface/design.md)及[实施验收任务](../openspec/changes/establish-md3-recording-surface/tasks.md)，独立跟踪为 [TASK-10](../.spec/tasks/TASK-10-md3-recording-surface.md)。此变更关联原有未归档规格，不替代 TASK-01 前置尖刺或 TASK-04 完整界面验收。

`lib/main.dart` 使用 `EchoTheme.dark`，主题定义在 `lib/ui/theme/echo_theme.dart`。当前通过 Material 3 `ColorScheme.fromSeed` 生成深色语义方案；页面与组件读取 surface、onSurface、primary、error 等角色，Typography、胶囊形状及按钮/导航/弹窗等组件主题在同一入口维护，标准交互色与状态层交给 Flutter Material 组件。参考图只提供布局与明暗关系，不按图片 RGB 固定品牌调色板；系统壁纸取色不是本次必需功能，不要求安装 `dynamic_color`。

录制界面沿用真实 RecordingController，呈现顶部波形与主控制胶囊、中央大字号真实 ASR 结果、底部列表/录音/设置胶囊导航；空闲、仅录音或无结果时中央留空。波形用主题最亮前景角色，左右 alpha 渐隐；附属状态图标不增加按钮。列表读取本地保存会话，不以当前会话拼装历史；设置只呈现真实可用能力，不用假配置或假转写填充页面。本次新增的列表点击保存后同 ID 暂停续录、阅读交互、播放与分层设置见下节使用说明。

所有应用内操作及形状、颜色、内容、布局变化遵循统一连续、可打断反馈。`EchoMotion` 提供统一参数与系统减少动态效果例外，`EchoPress` 在内建反馈不足时提供被动按压状态层、缩放或形状反馈，不注册抢占业务手势的识别器；未触发、滑出与取消也应连续回弹。录音仍以原生确认更新状态，实际位移决定左滑结束，封存失败保留证据。现有 `lib/ui/reading/` 组件已接入录制页并按本规范验收；TalkBack、大字号与系统减少动态效果仍需真机确认。

本变更实际验证见 [Evidence](../openspec/changes/establish-md3-recording-surface/tasks.md#evidence)：首轮录音测试 35 项通过、5 项失败，修复 reduced AnimatedSize 与 deactivate 拖动取消后曾通过 40 项；最终修复后 `flutter test --no-pub test/recording` 输出 `+41 All tests passed`，`flutter analyze --no-pub` 输出 `No issues found`，均退出 0。临时 Web 壳使用真实 lib 与原 package_config，debug Web 构建退出码 0；Edge 412×915、320×800 实际三页导航和布局正常，浏览器 errors 为空，截图仅存 /tmp、未入库。Web 无原生通道时正确显示连接错误并禁用录音，不能证明 Android 采集。

上轮 Android 离线 `:app:assembleDebug` 退出码 1，缺 Kotlin 1.8.22、ASM 9.6 等依赖缓存，原始输出 `artifact://25`；当时 Flutter devices 只列 Linux，均保留为历史。本轮原 Maven Central 地址 403 后，使用显式 `-I /tmp/echofold-task10-central-mirror.init.gradle` 映射 Google 官方 `https://maven-central.storage-download.googleapis.com/maven2`，初版 assembleDebug 18s 成功；最终修复重建输出 `BUILD SUCCESSFUL in 7s`、215 tasks（24 executed），未改依赖、项目配置或全局配置。初版日志 `/tmp/echofold-task10-assembleDebug.log`；最终 APK `build/app/outputs/apk/debug/app-debug.apk`，SHA-256 `19edc09dce6bd9e575903361bafed283be95e10842adde5a7e449c1338b8d5af`，两次 `adb install -r` 均返回 `Success`。

本轮真机已观察取消确认不建会话、空闲达标左滑不改变 sessions、录制中三页往返保持同一会话、短拖不结束、暂停冻结/继续及慢长拖结束退出前台服务。受控会话两块 SEALED 合计 30.280s，ffprobe 为 AAC mono 48kHz，ffmpeg 两块完整解码均退出 0。保存后空闲时长残留已修复：权威 IDLE 归零当前显示并清波形，原生历史 snapshot 不改，失败仍保留旧时长；最终重启与新录音保存均复验空闲 00:00:00。主按钮重复语义已修复，最终语义树只有一个有“开始仅录音”标签、可点击且 enabled 的 Button，重复 NAF 内按钮消失。完整证据见上述 Evidence；设备截图和索引仅在 `/tmp/echofold-md3-device`，未入库，旧用户音频保留，未改手机系统设置。

uiautomator 语义探测触发 accessibleNavigation 后，EchoMotion 按该信号显示减少动态效果；系统 font_scale、animator 仍为 1，不能据此认定系统 reduce 验收或标准动画流畅。TalkBack 未启动，大字与系统减少动态效果尚未实机验证。OpenSpec CLI shim 引用入口不存在，strict 未执行，未安装全局工具。TASK-10 为 in-progress，局部设备与浏览器结果不代表完整项目门禁通过。

## 会话续录、阅读交互、播放与设置（使用说明）

以下为当前界面的实际操作方式。触控手感、搓碟变调/倒放与缓动音质，以及不同机型的刷新率和 GPU 可读性仍需真机验收；无头测试不能替代这些结论。

- **列表与续录**：点击列表中的一条录音，会先保存当前录音，再切到该录音的暂停态；之前的 ASR 结果保留。点击继续后在同一录音 ID 上续录和转写，不会新建录音；当前录音保存失败则不切换。
- **阅读与选择**：点击普通段会高亮并显示悬浮胶囊（复制、编辑、播放、更多），“更多”打开原底部抽屉。长按进入多选：松开后点击切换；按住拖动做相册式连选，经过的区间统一为同一目标状态（已选段起手则统一取消，未选段起手则统一选中），缩回时还原离开的段。结果为空时始终跟随底部，不出现“回到最新”；保存退出时结果从顶部向下遮罩渐隐。
- **段落状态**：悬停、按下、点击或状态提示时，段背后显示半透明圆角矩形；同一段换行背景连续，不同段之间保留间隔。失败段改用黄色/红色等背景表达严重程度并显示文字状态，不再插入感叹号符号。
- **播放**：对段选择播放后，结果中出现播放光标，可拖动定位；底部悬浮胶囊提供 1x、1.5x、2x、3x 倍速，普通倍速保持音高，顶部录音按钮切换为播放/暂停。波形跟随播放：普通左右拖动即搓碟，音高随拖动速度连续变化，可反向倒放，松手按缓动停止；仅当设备无法输出搓碟音频时退化为静音定位并自动暂停。设置里的“搓碟缓动”只控制速度缓动和 TapeStop，不会关闭搓碟变调。进入播放时光标从波形左侧滑到中央，波形以中央为播放点（录音时仍以最右侧为采集点）。录音与播放互斥。
- **设置**：分为模型配置、LLM 配置、文本矫正、调试配置四层。调试配置包含“搓碟缓动”、性能折线图、诊断与导出。性能折线图可分别开关应用帧率、CPU 与 GPU，每项显示具体数值；背景更透明、绘图区更大。GPU 只从设备可读的 busy/load 节点取值，读不到时显示“—”，不伪造 0。
- **标题**：自动标题保持独立生成与首次展示；修复矫正或折叠报错时不应影响标题。

真机人工验证至少覆盖：悬停/长按拖选触感、直接拖动搓碟的手感（含设备无法输出搓碟音频时的静音定位）、变调/倒放/TapeStop 听感与音质、播放光标与波形居中观感、不同刷新率/字体缩放/TalkBack，以及 CPU/GPU 在目标机型的实际可读性。
