# E-Track 路书与导航扩展方案（RB17 改进版）：从这里读

> **状态**：`RB17.2-DRAFT`（北京时间 2026-12-14）。本套文档基于历史已签基线 **RB14.3 + RB15.2 + RB16.2 + 判例 D** 进行工程化改进，由 `agy-2` 与 `codex-muyuan` 对齐方向并完成两轮交叉审校修订（`RB17.0-DRAFT`、`RB17.1-DRAFT` 审校摘要与任务锚点均已归档于 `RB17-RECEIPTS.md`）。**历史基线文件全部保持只读不动**。**双人交叉审校与正式三方同稿签认严格分开**，`DRAFTED` 不计同意票；本版生效前须取得正式三方对同一 `RB17-MANIFEST.md` 原始字节 SHA-256 的明确同意回执。本页不授予开工、刷机、设备操作、提交、推送或发布权限；所有 88 项产品子任务当前仍为待认领、独立验收 `NOT_RUN`。

## 1. 为什么有 RB17

历史基线（见 [ROUTEBOOK-START-HERE-20261207.md](ROUTEBOOK-START-HERE-20261207.md)）已经把产品边界、安全不变量、八步验收、20 张父卡与 88 项子任务定义得非常严密，但在真正进入编码与真机执行前，存在 7 类容易导致高返工或调度卡死的工程摩擦。RB17 **保留八步验收、20 张父卡、88 项子任务及全部安全硬约束不变**，重点将高风险验证前移、解耦测量与正式交件、分层治理签认，并把静态规范与动态实施看板分离：

1. **物理 GNSS 冒烟前移至步骤 0**：并入 `C1.2` / `D2.2`，换固件前先保全旧轨迹，再核目标板物理构型（`CONFIG_GPS_USE_SIMULATOR=0`），补齐 TinyGPS++ RMC/GGA 同采样去重、同秒独立 fix 保留、失锁旧点零推进、无可信 UTC 四类反例。
2. **生产 GCC 骨架尺寸探针前置**：开工摊开 88 包前，先编译真实链接窗口导航、SD 仲裁、FILE 状态机与新增提示字形的最小骨架（防空桩被链接器裁切），实测 `.map`、size 与含中断栈链。
3. **签认治理分层**：共享格式/拒绝码/预算/验收/调度规则变更仍须同稿重签；合同内实现由主责收敛并独验；共享 schema 生成双端样本的同时保留手算短向量与独立真值。
4. **宿主优先 + 补齐 C1 链路测量通道**：以 95% 作为冻结用例宿主自动化工程目标，保留真机物理效应最小必测矩阵；明确 `C1.4–C1.7` 独立 1 MiB 测量通道，避免与 `C4` 交件互锁；`C1.8` 同时保留最慢写与最慢 sync 卡。
5. **离线地图 M3 边界明晰**：首版默认关闭无线地图，`M3-PC` 优先；完整 `F3.7` 保留 ≥900 张真实无线验收，未来若做小包无线补图须单独签认（不代签 `F3.7`）；低层兜底如用 Natural Earth 须按区域裁切并明示许可/CRS/切层验收。
6. **文件授权 UX 与 ETR v1 扩展规则**：保留码表唯一显式授权（增加快捷入口）及首次点击起算的 10 秒体验目标；`A2.1` 冻结 144 B 头的保留位/CRC/未知版本拒绝，不预支未签 TLV。
7. **Android D1.2 三拆与动态看板分离**：Android D1.2 拆分为屏外滚动、点选新建连接、写入归因三项（结合判例 D）；静态规范与 88 包动态实施台账分离，签认清单与回执分离。

## 2. RB17 文档导航

| 序号 | 文档 | 性质 | 作用 |
|---|---|---|---|
| 1 | [RB17-PLAN.md](docs/routebook/rb17/RB17-PLAN.md) | 静态规范 | 完整执行正文与方案细则（步骤 0 至 M3、硬件/存储/协议/导航/录制/地图/UX） |
| 2 | [RB17-DIFF-INHERITANCE.md](docs/routebook/rb17/RB17-DIFF-INHERITANCE.md) | 静态规范 | 相对 RB14.3/RB15.2/RB16.2/判例 D 的条款差异与逐项继承映射表 |
| 3 | [RB17-CONTRACTS-AND-BUDGETS.md](docs/routebook/rb17/RB17-CONTRACTS-AND-BUDGETS.md) | 静态规范 | 共享合同边界、`C1.4–C1.7` 独立测量通道、待冻结预算与能力开关表 |
| 4 | [RB17-ACCEPTANCE-MATRIX.md](docs/routebook/rb17/RB17-ACCEPTANCE-MATRIX.md) | 静态规范 | 八步验收标准矩阵、硬门禁、反例口径与 Android D1.2 三拆 |
| 5 | [RB17-BOARD.md](docs/routebook/rb17/RB17-BOARD.md) | 动态台账 | 88 项 P7 子任务实施明细与动态看板（里程碑回填主线 `PLAN-OTA-EXEC.md`） |
| 6 | [RB17-HARDWARE-QUEUE-EVIDENCE.md](docs/routebook/rb17/RB17-HARDWARE-QUEUE-EVIDENCE.md) | 动态台账 | 单台 F435 真机预约、候板队列（≤2）、待独验队列（≥2 限流）与原始证据台账 |
| 7 | [RB17-MANIFEST.md](docs/routebook/rb17/RB17-MANIFEST.md) | 签认清单 | 绑定 RB17 静态规范文件原始字节 SHA-256（不含自身与回执） |
| 8 | [RB17-RECEIPTS.md](docs/routebook/rb17/RB17-RECEIPTS.md) | 独立回执 | 审校意见、表决回执与签认记录（独立于清单，避免循环计算指纹） |

## 3. 继承的历史只读基线

本套 RB17 草案继承以下已签历史原件（只读不改）：
- [ROUTEBOOK-START-HERE-20261207.md](ROUTEBOOK-START-HERE-20261207.md)
- [docs/routebook/final-plan-set-20261207.md](docs/routebook/final-plan-set-20261207.md)（及其绑定的 12 件原件，含 `PLAN-ROUTEBOOK.md`、`PLAN-ROUTEBOOK-EXEC.md`、`implementation-tasks-20261207.md` 等）
- [docs/routebook/chair-claude-rb13r3-20261207.md](docs/routebook/chair-claude-rb13r3-20261207.md)（RB13.3）
- [docs/routebook/chair-agy-rb14r3-20261207.md](docs/routebook/chair-agy-rb14r3-20261207.md)（RB14.3）
- [PLAN-ROUTEBOOK-PARALLEL.md](PLAN-ROUTEBOOK-PARALLEL.md)（RB15.2）
- [docs/routebook/routebook-android-test-rb16r2.md](docs/routebook/routebook-android-test-rb16r2.md)（RB16.2）
- [docs/routebook/routebook-android-test-rb16-case-d.md](docs/routebook/routebook-android-test-rb16-case-d.md)（判例 D）
