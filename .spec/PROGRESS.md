# Progress

18:42 INIT project

2026-11-16 DECISION 用户确认纯手机 SenseVoiceSmall INT8 分段 ASR、5–10 秒出字目标、会话内逐人实时区分与人工纠正；双语 Zipformer 仅评测对照，不云端校正。同步需求、设计、规格和评测任务；本记录不表示代码实现或真机验收完成。

2026-11-17 IMPLEMENT SenseVoiceSmall INT8/Silero/ERes2Net 本地运行时、模型包导入及租约、说话人事件/归属版本、Drift v2迁移、真实阅读标签与人工纠正、本地重识别、ASR过载隔离已接线。无头检查及最终APK构建通过，证据见 openspec/changes/add-live-semantic-transcript/tasks.md 的实现证据节；课堂质量、5–10秒及整场分人仍未真机验收，综合任务不标完成。
