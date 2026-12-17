# 声叠（EchoFold）OpenSpec 项目设计包

> 工作代号：声叠 / EchoFold。本包是新项目的初始变更提案，不代表功能已经实现。方案已经过产品边界讨论，性能数字均为待验证目标。

## 1. 一句话定义

一款由用户显式启动的 Android 持续记录应用：以后台前台服务采集音频，以**外置模型的本地 ASR**实时生成文字，再通过**手机直连的 OpenAI-compatible BYOK**对旧内容校订、折叠和提炼，同时保留原始文字与音频证据。

## 2. 已确认的产品基线

- **Flutter 前端 + Android 原生音频/ASR 链路**：三页底部导航，左侧录音列表、中间录音、右侧设置。
- **本地 ASR 单模型路线**：X-ASR 480ms 为待验证候选，精确工件、INT8 来源与哈希须在模型决策前固定；SenseVoice 只作基准对照，不做双模型二次识别。
- **ASR 过载显式降级**：待识别音频落后超过 15 秒时，在文字流插入一行居中的 `...` 并跳到最新音频；音频证据不丢失。所有文本段和 `...` 段均可长按，用会话固定模型离线重识别，成功结果新增版本而不覆盖原缺口。
- **基本质量达标后优先速度**：冻结可复现数据集和最低语义正确性门槛，在合格候选中优先更快的配置；`RTF < 1` 只是实时必要条件。
- **模型不进入 APK**：支持签名清单、下载/导入、SHA-256 校验、版本固定、租约、延迟删除、更新和防回滚。
- **证据音频长期保留**：AAC-LC/M4A、单声道、目标 192kbps；默认 60 秒自动分块，导出时合并；新块先原子占位再初始化编码器；空间不足永不自动删除旧音频。
- **时间、来源与验证可追溯**：UTC、采集单调时钟和实际音频 offset 分离；多源产物使用有序来源与 `sourceSetHash`；预算在测试前冻结，未实测数值不得写成结果。
- **顶部实时振幅条**：最新振幅在右侧，历史向左移动；最右侧大红按钮在录音与暂停间切换，暂停后可继续。
- **左滑结束并新建**：录音或暂停时，按钮实际左滑超过阈值才封存旧会话并创建空闲新会话，不自动录下一段；速度不能替代位移门槛。
- **BYOK 手机直连**：只把稳定的旧文字发送给用户配置的兼容端点，不上传音频，不自建中继。
- **三级阅读 + L0 证据**：校订全文、段落要点、会话摘要；原始 ASR 独立保留，用户编辑产生校订层用户版本。
- **预处理与折叠分离**：ASR Final 且文字足够成段就立即预处理；折叠从 Final 时刻独立计时，结果迟到则在就绪后立即折叠。
- **阅读位置由用户控制**：手动展开的段落在当前会话的 `ReaderContext` 内不再自动收起；三页切换保持，换会话或进程重启清除；自由阅读时其余到期段落仍折叠，并通过锚点保持位置。
- **回听不污染录音**：正在录音时要求用户先手动暂停，应用不自动暂停或恢复。
- **标题首次可见动画**：生成标题只在条目第一次实际可见时替换占位标题并播放一次动画，状态跨重启持久化。

## 3. 阅读与滚动模型

| 层级 | 内容 | 生成方式 | 证据要求 |
|---|---|---|---|
| L0 | 原始 ASR、版本差异、音频定位 | 本地识别，不由 LLM 改写 | 不可变，绑定时间戳和音频块 |
| L1 | 校订全文 | 保守纠错、标点和口头重复清理 | 每处修改可追溯，用户版本优先 |
| L2 | 段落要点 | 从稳定段落提炼短要点 | 每个事实性要点绑定来源段 |
| L3 | 会话摘要 | 聚合 L2 形成主题/会话卡片 | 引用覆盖全部事实性陈述 |

单击折叠内容逐级展开，双击回到该节点最短档。跟随底部与自由阅读使用不同的展开/折叠方向和锚点，具体规则见 `design.md` 与能力规格。

## 4. 文档导航

- [变更提案](openspec/changes/add-live-semantic-transcript/proposal.md)：为什么做、做什么、影响范围。
- [技术设计](openspec/changes/add-live-semantic-transcript/design.md)：架构、状态机、数据模型、手势、动画、音频、BYOK 与风险。
- [实施任务](openspec/changes/add-live-semantic-transcript/tasks.md)：按依赖排序的可勾选任务及验证方式。
- [能力规格](openspec/changes/add-live-semantic-transcript/specs/)：7 个能力域的可测试行为契约。
- [调研与依据](docs/research.md)：ASR 对比、TextFold、Flutter/Android 包、弹簧动画与参考来源。
- [评测与验收](docs/evaluation.md)：识别、校订、折叠、交互、可靠性、隐私与性能矩阵。
- [评审决策清单](docs/review-checklist.md)：已确认决策、待技术验证项与阶段出口。

## 5. 首个版本包含

- 显式开始、暂停、继续、左滑结束新建；通知栏状态与页面切换独立。
- 实时振幅、AAC 192kbps 分块、原子块占位、长期保留、按段回听、整段合并导出。
- 外置 X-ASR 模型、中文及中英混合流式识别、临时/最终文字与时间戳、15 秒过载缺口及逐段离线重识别。
- 即时预处理、可配置延迟折叠、三级阅读、单段展开、手动编辑、差异回查。
- OpenAI-compatible BYOK、多源版本校验、自动标题与首次可见动画、密钥本机保护。
- 断网、杀进程、麦克风占用、低存储、模型/端点失败的显式降级。

## 6. 非目标

- 远端 ASR、音频上传、双模型二次识别、本地 LLM、说话人分离、翻译与云同步。
- 隐蔽录音、通话录音、绕过系统麦克风指示、无条件开机自动录音。
- 对“绝不漏字”“摘要绝对正确”“所有机型相同码率或续航”的承诺。
- 首版自建账号、计费、API 网关或模型中继服务。

## 7. 使用与校验

OpenSpec CLI 历史记录使用 Node.js 20.19+ 与固定版本 `@fission-ai/openspec@1.16.1`。在工具可用时，预期命令为：

```bash
pnpm dlx @fission-ai/openspec@1.16.1 list
pnpm dlx @fission-ai/openspec@1.16.1 validate add-live-semantic-transcript --strict --no-interactive
pnpm dlx @fission-ai/openspec@1.16.1 status --change add-live-semantic-transcript
```

接手时全局 `pnpm` 与 `openspec` 启动脚本失效，未重装、未修复、未下载新工具；本轮未执行上述命令。2026-11-09 的固定版本严格结构校验结果仅作为历史记录，不能据此证明当前工作树通过。当前任务仍未完成，OpenSpec `tasks.md` §1（含 1.1）保持未勾选；预注册冻结、技术尖刺、真实设备与实现验收均未完成，不能据此宣称可实施或进入 apply。构建、测试、lint 和真机门禁也不由本 README 预先宣称通过，接手基线与缺口见[校验报告](docs/validation-report.md)和 [add-live-semantic-transcript 实施任务](openspec/changes/add-live-semantic-transcript/tasks.md)。

2026-12-17：本机 `openspec` CLI 已用 npm 恢复到固定版本 1.16.1（用户目录安装），`openspec validate --all --strict --no-interactive` 对两个变更均通过；`pnpm` 启动脚本仍失效。步骤 7 的 `pnpm dlx` 命令在 pnpm 修复前可用 `openspec` 直接执行。

实现验收完成后，才可在工具恢复并重新验证后归档变更，再将 delta specs 合并到 `openspec/specs/`。

## 8. 包信息

OpenSpec schema：`spec-driven`；变更 ID：`add-live-semantic-transcript`；文档语言：简体中文；保留 OpenSpec 结构标题与 RFC 2119 关键字。

设计基线日期：2026-11-09。目标平台：Android；当前工程配置读取结果为应用 minSdk 29、compileSdk 36、targetSdk 36（后两项来自接手时 Flutter SDK 3.47.9 默认值），`capture_android` / `asr_android` 为 minSdk 29、compileSdk 36，`core` 为纯 JVM。应用的 compileSdk/targetSdk 随 Flutter SDK 变化，须在更换 SDK 或正式验收时重新核对；该配置读取不等同于最终 APK 或设备兼容性验证。

