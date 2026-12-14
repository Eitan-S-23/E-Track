# RB17 条款差异与历史基线继承映射表

版本：`RB17.2-DRAFT`（北京时间 2026-12-14）。
本表逐项说明 RB17 相对历史已签基线（RB14.3 + RB15.2 + RB16.2 + 判例 D）的**保留、增强与新增**，确保历史每一条判据都可追溯至 RB17 条款、P7 ID、正反例与证据要求，无静默降级或删减。

## 1. 变更总览

| 编号 | 议题 | 历史基线状态 | RB17 变更类型 | RB17 落地条款与关联 P7 ID | 是否降级原判据 |
|---|---|---|---|---|---|
| D-01 | 物理 GNSS 验证时机与 TinyGPS++ 边界 | 物理 GNSS 放在 M1 前 `D2.2`/`D2.3`；源码默认 `CONFIG_GPS_USE_SIMULATOR=1` | **前移 + 补强反例** | `RB17-PLAN §2.1`；并入步骤 0（先 `C1.2` 保全旧轨迹再 `D2.2` 冒烟），新增 RMC/GGA 去重、同秒独立 fix、失锁零推进、无可信 UTC 四类反例；保留最终候选 `D2.3`/`D3.2` | **否**（更早暴露风险） |
| D-02 | 生产 GCC 内存/Flash 摸底 | `C2.2` 在 `C2.1` 后核资源；历史 `newlib` 仅超下限 640 B | **前移探针** | `RB17-PLAN §2.2`；开工前先编真实链接窗口/仲裁/FILE/字形的最小骨架探针（防空桩被裁）；保留 `C2.2`/`C2.3` 全部硬限与实机峰值 | **否**（防后期撞线） |
| D-03 | `C1.4–C1.7` 1 MiB 基线测量通道 | `C1.4–C1.7` 要求测 1 MiB PUT/GET 基线，但未定义独立于 `C4` 的测量通道，易与 `C4` 互等 | **补齐解耦** | `RB17-CONTRACTS-AND-BUDGETS §2`；明确独立最小 1 MiB 链路测量通道，解耦 `C1` 与 `C4` 交件依赖 | **否**（消除死锁） |
| D-04 | `C1.8` 双不利卡预算 | `C1.1` 提到写最慢与 sync 最慢可能不在同一卡，但在预算表结构中需显式分列 | **显式固化** | `RB17-CONTRACTS-AND-BUDGETS §3`；`C1.8` 预算表分别保留最慢写卡与最慢 sync 卡条件，冻结每 tick、重捕获、帧时与 `T/J` | **否**（更严密） |
| D-05 | 签认治理与 schema 样本 | 所有细则变更均需三方重签；未区分硬契约与合同内实现 | **分层治理** | `RB17-PLAN §5.2`；共享格式/拒绝码/预算/验收/调度维持同稿重签；合同内实现由主责收敛并独验；schema 配合独立手算短向量与真值 | **否**（不降级契约） |
| D-06 | 宿主/模拟器自动化 vs 真机矩阵 | 强调真机覆盖，未明确宿主自动化覆盖率目标 | **工程前移** | `RB17-PLAN §5.1`；以 95% 作为冻结用例宿主自动化工程目标；保留全部真机物理效应必测项与 `C3.5`/`C4.2` 同窗分交 | **否**（不削减真机项） |
| D-07 | 离线地图 M3 无线范围与低层兜底 | `M3-PC` 优先，`F3.7` 要求 ≥900 张无线；高德 z1/z2 纯背景 | **边界明晰** | `RB17-PLAN §4`；首版默认关闭无线地图；完整 `F3.7` 保留 ≥900 张，未来小包无线另签且不代签 `F3.7`；Natural Earth 仅允许区域裁切并明示许可/CRS/切层 | **否**（防混签） |
| D-08 | 文件模式快捷入口与 ETR v1 保留位 | RB14.3 要求码表显式授权、首次点击计 10 s；旧草案含保留字但无已签 TLV | **UX 增强 + 冻结规则** | `RB17-PLAN §3.2, §3.4`；码表增一级快捷入口，App 授权前禁轮询/自动重试/提前取 UID；`A2.1` 冻结保留位与未知版本拒绝，不预支 TLV | **否**（保留全部安全门） |
| D-09 | Android D1.2 三拆与判例 D | RB16.2 + 判例 D 分散在两份补充文档中 | **合入主验收矩阵** | `RB17-ACCEPTANCE-MATRIX §3`；D1.2 明确拆分为屏外滚动（冷启动/权限恢复/受控广播/连续滑动排除重排）、点选新建连接（复用在途/不能排除自动发起按判例 D 记 `NOT_OBSERVED`）、写入归因与读回（发送前同 SHA 旧件记缺证 `NOT_OBSERVED`，独立证实错板/错提交/读回不符才 `FAIL`，缺项不签整项） | **否**（完整承接） |
| D-10 | 静态规范与动态看板分离 | 88 包与状态混在静态文档中，缺少真机预约与退回轮次台账 | **结构重构** | `RB17-BOARD.md` + `RB17-HARDWARE-QUEUE-EVIDENCE.md` + `RB17-MANIFEST.md` 与 `RB17-RECEIPTS.md` 分离；里程碑回填主线 `PLAN-OTA-EXEC.md` | **否**（提升可追踪性） |

## 2. 历史基线完整继承清单（零删除）

| 历史基线文件 | 继承内容 | RB17 承接位置 |
|---|---|---|
| `PLAN-ROUTEBOOK.md`（P1） | 产品范围、三层数据、ETR v1 上限、导航行为表、SD/USB/FILE/录制/地图核心设计 | `RB17-PLAN.md` 全文 |
| `PLAN-ROUTEBOOK-EXEC.md`（P2） | 6 阶段、20 张父卡、41–69 人日参考估算、PNG 宿主预研承接规则 | `RB17-ACCEPTANCE-MATRIX.md` + `RB17-BOARD.md` |
| `docs/routebook/map-download-design.md`（P3） | 多图源适配、RGB565 131,076 B 转换规则、坐标变换与设备读图细则 | `RB17-PLAN.md §4` + `RB17-CONTRACTS-AND-BUDGETS.md` |
| `docs/routebook/consensus-20261207.md`（P4） | M0–M3 交付顺序与独立放行边界 | `RB17-PLAN.md §1` |
| `docs/routebook/execution-gates-20261207.md`（P5） | 八步执行顺序、三条判定规则、三个易误判交付边界 | `RB17-ACCEPTANCE-MATRIX.md §1–§2` |
| `docs/routebook/hardware-feasibility-20261207.md`（P6） | AT32F435RGT7 资源证据、真实 GNSS 独立发布前置 | `RB17-PLAN.md §2` + `RB17-CONTRACTS-AND-BUDGETS.md` |
| `docs/routebook/implementation-tasks-20261207.md`（P7） | 88 项子任务、依赖、主责、入口与正反判据 | `RB17-BOARD.md`（逐项 1:1 映射） |
| `docs/routebook/chair-claude-rb13r3-20261207.md`（RB13.3） | 来源坐标证据、不利卡、旧模式可录继续录、路书名缺字消歧、失锁不显假位置 | `RB17-PLAN.md` + `RB17-ACCEPTANCE-MATRIX.md` |
| `docs/routebook/chair-agy-rb14r3-20261207.md`（RB14.3） | Recorder v2 无 UTC 保留有效点、排他建文件、暂停与重启孤件分离、USB 四项计数、显式文件模式与 Companion 隔离、系统提示零缺字 | `RB17-PLAN.md §2–§3` + `RB17-ACCEPTANCE-MATRIX.md` |
| `PLAN-ROUTEBOOK-PARALLEL.md`（RB15.2） | 两条实现线 + 第三人集成/独验、不开第三服务器线、候板 ≤2 与待独验 ≥2 双队列限流、共享问题停线规则 | `RB17-PLAN.md §5` + `RB17-HARDWARE-QUEUE-EVIDENCE.md` |
| `docs/routebook/routebook-android-test-rb16r2.md`（RB16.2）+ 判例 D | Android D1.2 连接归因、排除在途/自动连接、`NOT_OBSERVED` 判例 | `RB17-ACCEPTANCE-MATRIX.md §3` |
