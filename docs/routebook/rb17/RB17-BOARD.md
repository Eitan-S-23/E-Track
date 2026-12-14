# RB17 88 项子任务实施明细与动态看板台账

版本：`RB17.2-DRAFT`（北京时间 2026-12-14）。
本文件是 **动态实施台账**，与静态规范（`RB17-PLAN.md`、`RB17-ACCEPTANCE-MATRIX.md`）分离，以 `P7 ID` 1:1 关联原 [88 项子任务表](../implementation-tasks-20261207.md)。所有产品子任务当前均为 `待认领`，独立验收 `NOT_RUN`。**阶段里程碑与放行状态须同步回填项目主线看板 [PLAN-OTA-EXEC.md](../../../PLAN-OTA-EXEC.md)。**

## 1. 看板字段与状态约定

- **每项任务登记字段**（认领时在对应行或子卡片补齐）：
  `P7 ID | 父卡/能力/平台方向 | 派单位 | 单一主责 / 非实现独验人 | 开工条件 & 交件依赖（逗号=全需，斜杠=择一） | 允许写集 & 共同基点提交 | 合同/样本/候选 SHA | 板组 & 设备卡 | 候板状态（无/预留/就绪/执行/已归还） | 接审期限 & 实质退回轮次 | 正反判据/实测/原始证据/复用锚点 | 阻塞及恢复责任 | 独验状态 | 放行结论`
- **状态枚举**：任务状态 `待认领 / 进行中 / 待独验 / 退回修改 / 已交件 / 阻塞`；独验状态 `NOT_RUN / NOT_OBSERVED / PASS / FAIL`；放行结论 `未放行 / 有条件放行 / 已放行 / 关闭`。
- **宽目录列说明**：下表中的“入口提示”仅为定位参考，**不是宽泛写入授权**；任务认领时须在看板或子卡片中明确登记独立 `worktree`、精确允许写集与禁止写集。

---

## 2. 阶段 A · 数据与协议合同（8 项）

| P7 ID | 父卡/能力 | 派单位 | 主责 / 独验人 | 交件依赖 | 入口提示（认领登记精确写集） | 候板状态 | 退回轮次 | 独验状态 | 放行结论 | 备注/证据锚点 |
|---|---|---|---|---|---|---|---|---|---|---|
| A1.1 | A1 / GPX+RecV2 | 公共合同 | App 数据 / 待定 | - | `docs/routebook/` | 无 | 0 | NOT_RUN | 未放行 | 冻结原字节/来源/迁移/Recorder v2 头标记（不阻 M0） |
| A1.2 | A1 / 共享样本 | 公共合同 | 样本维护 / 待定 | A1.1 | `docs/routebook/`, `test/` | 无 | 0 | NOT_RUN | 未放行 | 离线可复算 GPX 与独立真值（含 RB14.3 §1 语料） |
| A1.3 | A1 / 示例许可 | 公共合同 | 内容负责人 / 待定 | - | `docs/routebook/` | 无 | 0 | NOT_RUN | 未放行 | 真实精选路线授权清单与脱敏副本 SHA |
| A2.1 | A2 / ETR v1 | 公共合同 | 格式负责人 / 待定 | - | `docs/routebook/etr-v1.md` | 无 | 0 | NOT_RUN | 未放行 | 冻结 144 B 头/保留位/CRC/未知版本拒绝/5 万点读窗 |
| A2.2 | A2 / ETR 语料 | 公共合同 | 格式测试 / 待定 | A2.1 | `docs/routebook/`, `test/` | 无 | 0 | NOT_RUN | 未放行 | schema 样本 + 独立手算短向量与真值 |
| A2.3 | A2 / C 读取器 | MCU 实现 | MCU 格式 / 待定 | A2.2 | `USER/App/Common/DataProc/` | 无 | 0 | NOT_RUN | 未放行 | 窗口友好 C 校验/读取器，对 A2.2 独立真值 |
| A3.1 | A3 / 文件协议 | 公共合同 | 协议负责人 / 待定 | - | `docs/routebook/file-service-v1.md` | 无 | 0 | NOT_RUN | 未放行 | 双向命令登记、拒绝码表、含 C1.4–C1.7 测试通道 |
| A3.2 | A3 / 协议向量 | 公共合同 | 协议测试 / 待定 | A3.1 | `docs/routebook/`, `test/` | 无 | 0 | NOT_RUN | 未放行 | 状态/幂等/回执/Companion 隔离向量，旧 OTA 回归 |

---

## 3. 阶段 B · 双平台本地版 M0（13 项）

| P7 ID | 父卡/能力 | 派单位 | 主责 / 独验人 | 交件依赖 | 入口提示（认领登记精确写集） | 候板状态 | 退回轮次 | 独验状态 | 放行结论 | 备注/证据锚点 |
|---|---|---|---|---|---|---|---|---|---|---|
| B1.1 | B1 / M0 存储 | App/PC 实现 | App 存储 / 待定 | A1.1 | `app/bluetooth_flutter_Trace/lib/` | 无 | 0 | NOT_RUN | 未放行 | 不可变 GPX 原件库、来源索引与原字节导出 |
| B1.2 | B1 / M0 解析 | App/PC 实现 | App 解析 / 待定 | A1.2 | `app/bluetooth_flutter_Trace/lib/`, `test/` | 无 | 0 | NOT_RUN | 未放行 | 分段解析器对 A1.2 逐字段核验 |
| B1.3 | B1 / M0 迁移 | App/PC 实现 | App 迁移 / 待定 | B1.1, A1.2 | `app/bluetooth_flutter_Trace/lib/` | 无 | 0 | NOT_RUN | 未放行 | 可重入迁移、旧抽样标“仅预览” |
| B1.4 | B1 / M0-Android | App/PC 实现 | Android 入口 / 待定 | B1.1, B1.2 | `android/.../AndroidManifest.xml`, `MainActivity.kt` | 无 | 0 | NOT_RUN | 未放行 | 选择器/外部打开/分享统一队列 |
| B1.5 | B1 / M0-Windows | App/PC 实现 | Windows 入口 / 待定 | B1.1, B1.2 | `windows/runner/main.cpp`, `lib/` | 无 | 0 | NOT_RUN | 未放行 | 可选 `.gpx` 关联、已运行实例转交 |
| B2.1 | B2 / M0 几何 | App/PC 实现 | App 几何 / 待定 | B1.2 | `app/bluetooth_flutter_Trace/lib/`, `test/` | 无 | 0 | NOT_RUN | 未放行 | 分段里程、简化误差 ≤5 m、关键点保留 |
| B2.2 | B2 / M0 引导 | App/PC 实现 | App 引导 / 待定 | B2.1 | `app/bluetooth_flutter_Trace/lib/`, `test/` | 无 | 0 | NOT_RUN | 未放行 | 编辑/反向/几何转弯/坡段（缺海拔不生坡） |
| B2.3 | B2 / Dart 编码 | App/PC 实现 | Dart 格式 / 待定 | A2.2, A2.3, B2.2 | `app/bluetooth_flutter_Trace/lib/`, `test/` | 无 | 0 | NOT_RUN | 未放行 | 写 ETR v1 并用 A2.3 交叉读核差异 |
| B2.4 | B2 / M0 界面 | App/PC 实现 | App 界面 / 待定 | A1.3, B1.1, B1.2, B2.3 | `app/bluetooth_flutter_Trace/lib/pages/` | 无 | 0 | NOT_RUN | 未放行 | 精选/个人列表、预览、收藏、导出 |
| B3.1 | B3 / 升级夹具 | 公共准备 | 安装验证 / 待定 | - | `docs/routebook/` | 无 | 0 | NOT_RUN | 未放行 | 双平台上一正式版原地升级夹具与验签清单 |
| B3.2 | B3 / 界面测试 | 公共准备 | 界面测试 / 待定 | B2.4 | `app/bluetooth_flutter_Trace/test/` | 无 | 0 | NOT_RUN | 未放行 | 空/100 条/窄屏/200% 字号可达性断言 |
| B3.3 | B3 / M0-Android 验 | 平台验证 | Android 验证 / 待定 | A2.3, B1.3, B1.4, B2.4, B3.1, B3.2 | 仅证据与报告 | 无 | 0 | NOT_RUN | 未放行 | Android 签名包原地升级与安装态报告 |
| B3.4 | B3 / M0-Windows 验 | 平台验证 | Windows 验证 / 待定 | A2.3, B1.3, B1.5, B2.4, B3.1, B3.2 | 仅证据与报告 | 无 | 0 | NOT_RUN | 未放行 | Windows 签名安装物原地升级报告 |

---

## 4. 阶段 C · 设备资源、存储与链路（23 项）

| P7 ID | 父卡/能力 | 派单位 | 主责 / 独验人 | 交件依赖 | 入口提示（认领登记精确写集） | 候板状态 | 退回轮次 | 独验状态 | 放行结论 | 备注/证据锚点 |
|---|---|---|---|---|---|---|---|---|---|---|
| C1.1 | C1 / SD 基线 | 基线验证 | SD 测量 / 待定 | - | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 两张 FAT32 专用卡 8 KiB 写/sync 基线 |
| C1.2 | C1 / 步骤 0 录基线 | 基线验证 | 录制基线 / 待定 | - | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | **换固件前先保全旧轨迹与断电基线** |
| C1.3 | C1 / USB 基线 | 基线验证 | USB 测量 / 待定 | - | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 现行基线 MSC 挂载/弹出/拔线记录 |
| C1.4 | C1 / Android PUT | 基线验证 | Android 链路 / 待定 | - | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 测前须 A3.1 登记测试命令与归属、留正式构建禁用证据；连 3 次 SHA 一致 |
| C1.5 | C1 / Windows PUT | 基线验证 | Windows 链路 / 待定 | - | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 测前须 A3.1 登记测试命令与归属、留正式构建禁用证据；不借 Android 值 |
| C1.6 | C1 / Android GET | 基线验证 | Android 链路 / 待定 | - | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 测前须 A3.1 登记测试命令与归属、留正式构建禁用证据；不借 PUT 值 |
| C1.7 | C1 / Windows GET | 基线验证 | Windows 链路 / 待定 | - | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 测前须 A3.1 登记测试命令与归属、留正式构建禁用证据；不借 Android/PUT |
| C1.8 | C1 / 预算冻结 | 公共合同 | 性能验收设计 / 待定 | C1.1, C1.2 | `docs/routebook/rb17/` | 无 | 0 | NOT_RUN | 未放行 | 最慢写/最慢 sync 分栏、帧时 p50/p95/max 分列、T/J 同单位相加，三方核准 |
| C2.1 | C2 / 窗口存储 | MCU 实现 | MCU 导航存储 / 待定 | A2.3 | `USER/App/Common/DataProc/DP_Navigation.cpp` | 无 | 0 | NOT_RUN | 未放行 | 有界点/提示窗口替换 768 常驻数组 |
| C2.2 | C2 / 步骤 0 探针+构 | MCU 实现 | 构建负责人 / 待定 | C2.1 | `MDK-ARM_F435/`, `cmake/` | 无 | 0 | NOT_RUN | 未放行 | 含前置真实链接骨架探针 + 完整 GCC/模拟器资源与零缺字报告 |
| C2.3 | C2 / 实机峰值 | 集成验证 | 运行资源验证 / 待定 | C2.2, C3.2 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 候选板峰值、Stack Guard、LVGL 连续块与工作区切换 |
| C2.4 | C2 / I/O 调度 | MCU 实现 | MCU I/O 调度 / 待定 | C1.8, C2.1, C3.1 | `USER/App/Common/DataProc/`, `USER/HAL/` | 无 | 0 | NOT_RUN | 未放行 | 录制优先、导航逐 tick 让出，5 万点不利卡并录 |
| C3.1 | C3 / SD 仲裁 | MCU 实现 | MCU 介质 / 待定 | A3.1, C1.1, C1.3 | `USER/HAL/HAL_SD_CARD.cpp`, `HAL_USB.cpp` | 无 | 0 | NOT_RUN | 未放行 | 单一 SD 所有者、复位孤件上电对账、USB 忙时拒移交 |
| C3.2 | C3 / 40 KiB 共享 | MCU 实现 | MCU 显示存储 / 待定 | C3.1 | `USER/App/Pages/LiveMap/`, `USER/HAL/` | 无 | 0 | NOT_RUN | 未放行 | 停渲染/清缓存/关句柄后移交 40 KiB，反序归还 |
| C3.3 | C3 / 不可变发布 | MCU 实现 | MCU 文件持久化 / 待定 | A2.1, C3.1 | `USER/HAL/` | 无 | 0 | NOT_RUN | 未放行 | 临时件/sync/重开 SHA/短 ID 碰撞保旧拒新 |
| C3.4 | C3 / 状态两阶段 | MCU 实现 | MCU 状态持久化 / 待定 | C3.1 | `USER/HAL/`, `DP_Navigation.cpp` | 无 | 0 | NOT_RUN | 未放行 | 导航状态/地图清单两阶段提交，不先删唯一旧件 |
| C3.5 | C3 / 存储故障矩阵 | 集成验证 | 介质故障验证 / 待定 | C3.2, C3.3, C3.4 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 两卡断电矩阵 + USB 双向四项计数 + 复位孤件反例（与 C4.2 同窗分交） |
| C4.1 | C4 / 文件会话 | MCU 实现 | MCU 文件会话 / 待定 | A3.2, C2.3, C3.2, C1.4/C1.5/C1.6/C1.7 | `Libraries/OTA/ota_ble_frame.c`, `HAL_Bluetooth.cpp` | 无 | 0 | NOT_RUN | 未放行 | 显式文件模式、快捷入口、Companion 隔离、冻结超时表 |
| C4.2 | C4 / MCU PUT | MCU 实现 | MCU PUT / 待定 | C4.1, C3.5, C4.4, C1.4/C1.5 | `USER/HAL/`, `Libraries/OTA/` | 无 | 0 | NOT_RUN | 未放行 | 单块停等 PUT、三级回执、健康 PUT 中接 USB 主机反例 |
| C4.3 | C4 / MCU GET | MCU 实现 | MCU GET / 待定 | C4.1 | `USER/HAL/`, `Libraries/OTA/` | 无 | 0 | NOT_RUN | 未放行 | 已关闭轨迹只读分页，拒活动录制与复位孤件 |
| C4.4 | C4 / 观测工装 | 公共准备 | 协议验证 / 待定 | A3.2 | `Tools/`（独立夹具） | 无 | 0 | NOT_RUN | 未放行 | 设备边界观测与受控丢回执工装，1 条请求校准 |
| C4.5 | C4 / Android GET 验 | 平台验证 | Android GET 验证 / 待定 | C4.3, C4.4, C1.6 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | Android 真机 GET 互通与反例 |
| C4.6 | C4 / Windows GET 验 | 平台验证 | Windows GET 验证 / 待定 | C4.3, C4.4, C1.7 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | Windows 真机 GET 互通与反例 |

---

## 5. 阶段 D · 无底图导航 M1（14 项）

| P7 ID | 父卡/能力 | 派单位 | 主责 / 独验人 | 交件依赖 | 入口提示（认领登记精确写集） | 候板状态 | 退回轮次 | 独验状态 | 放行结论 | 备注/证据锚点 |
|---|---|---|---|---|---|---|---|---|---|---|
| D1.1 | D1 / App 发送 | App/PC 实现 | App 发送 / 待定 | B2.4, C4.2 | `app/bluetooth_flutter_Trace/lib/services/` | 无 | 0 | NOT_RUN | 未放行 | 前台发送、取消、Companion 隔离、授权前禁轮询/取 UID |
| D1.2 | D1 / Android PUT 验 | 平台验证 | Android PUT 验证 / 待定 | D1.1, D1.6, B3.3, C1.4, C4.4 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | **三拆**：D1.2a 屏外滚动 / D1.2b 点选新建连接（判例 D） / D1.2c 写入归因与重启读回 |
| D1.3 | D1 / Windows PUT 验 | 平台验证 | Windows PUT 验证 / 待定 | D1.1, D1.6, B3.4, C1.5, C4.4 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | Windows 真 BLE 双入口 3 次计时与重启读回 |
| D1.4 | D1 / SD 兼容回归 | 集成验证 | SD 兼容验证 / 待定 | C2.1, C3.1 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 既有 SD 路书入口与旧 App/固件兼容回归 |
| D1.5 | D1 / 延后直拷转 ETR | MCU 实现 | MCU 可选导入 / 待定 | A2.3, C3.5, D1.4 | `USER/App/Pages/RouteImport/` | 无 | 0 | NOT_RUN | 关闭 | **延后项**：未开启不得宣称支持 |
| D1.6 | D1 / 码表目录 | MCU 实现 | MCU 路书目录 / 待定 | A2.3, C2.1, C3.3 | `USER/App/Pages/RouteSelect/` | 无 | 0 | NOT_RUN | 未放行 | 列出已提交 ETR 并打开确切版本 |
| D2.1 | D2 / 导航真值 | 公共合同 | 导航真值设计 / 待定 | - | `docs/routebook/`, `test/` | 无 | 0 | NOT_RUN | 未放行 | 逐 fix 独立标注回放（吸收步骤 0 真实失锁样本） |
| D2.2 | D2 / 步骤 0 GNSS | MCU 实现 | GNSS 接口 / 待定 | - | `USER/HAL/HAL_GPS.cpp`, `DP_GPS.cpp`, `Config.h` | 无 | 0 | NOT_RUN | 未放行 | 物理隔离 + RMC/GGA 去重、同秒独立 fix、失锁冻结、无 UTC 不造时间 |
| D2.3 | D2 / 真定位验证 | 集成验证 | 真定位验证 / 待定 | D2.2 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 绑定目标板与最终候选，手机断开实采移动/失锁/复得 |
| D2.4 | D2 / 导航算法 | MCU 实现 | 导航算法 / 待定 | A2.3, C2.4, D2.1, D2.2 | `USER/App/Common/DataProc/DP_Navigation.cpp` | 无 | 0 | NOT_RUN | 未放行 | 匹配、中途加入/选起点、跨 tick 重捕获 |
| D2.5 | D2 / 导航状态 | MCU 实现 | 导航状态 / 待定 | D2.4, C3.4 | `DP_Navigation.cpp` | 无 | 0 | NOT_RUN | 未放行 | 500/200/50 m 提示、到达判定、重启继续 |
| D2.6 | D2 / 可选声音坡段 | MCU 实现 | 导航提示 / 待定 | D2.5, B2.2 | `DP_Navigation.cpp`, `USER/HAL/` | 无 | 0 | NOT_RUN | 未放行 | 声音与坡段各自开关，不合格关该项 |
| D3.1 | D3 / 码表界面 | MCU 实现 | MCU 界面 / 待定 | D2.5 | `USER/App/Pages/LiveMap/`, `RouteSelect/` | 无 | 0 | NOT_RUN | 未放行 | 240×320 布局、新增系统提示清单与零缺字实拍 |
| D3.2 | D3 / M1 整机验证 | 集成验证 | 导航整机验证 / 待定 | D1.2/D1.3, D1.4, D2.3, D3.1, C2.3, C1.8 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | M1 脱机无底图导航 + 不利卡 5 万点并录 + 真实移动失锁复得 |

---

## 6. 阶段 E · 只读同步 M2 与可选删除（13 项）

| P7 ID | 父卡/能力 | 派单位 | 主责 / 独验人 | 交件依赖 | 入口提示（认领登记精确写集） | 候板状态 | 退回轮次 | 独验状态 | 放行结论 | 备注/证据锚点 |
|---|---|---|---|---|---|---|---|---|---|---|
| E1.1 | E1 / Recorder v2 | MCU 实现 | MCU Recorder / 待定 | C1.2, C3.1, D2.2 | `USER/App/Common/DataProc/DP_Recorder.cpp` | 无 | 0 | NOT_RUN | 未放行 | 排他建文件、有效新 fix、版本/UTC 标记、零有效点提示 |
| E1.2 | E1 / 录制持久化 | MCU 实现 | 录制持久化 / 待定 | E1.1, C1.8, C3.5 | `DP_Recorder.cpp`, `USER/HAL/` | 无 | 0 | NOT_RUN | 未放行 | 定期 sync、错误报告、断电尾恢复（保留头标记，损失 ≤T+J） |
| E1.3 | E1 / 录制验证 | 集成验证 | 录制设备验证 / 待定 | E1.2, C2.3 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | 真实新格式轨迹与资源回归（若已开 M1 须重核 D3.2 共存） |
| E2.1 | E2 / App 拉取 | App/PC 实现 | App 轨迹传输 / 待定 | A1.1, B1.1, C4.3 | `app/bluetooth_flutter_Trace/lib/services/` | 无 | 0 | NOT_RUN | 未放行 | 只拉已关闭文件、按身份续传、拒孤件 |
| E2.2 | E2 / 原件落盘 | App/PC 实现 | App 持久化 / 待定 | B1.1, E2.1 | `app/bluetooth_flutter_Trace/lib/services/` | 无 | 0 | NOT_RUN | 未放行 | 同卷原子发布 + 目录持久化 + 重开 SHA |
| E2.3 | E2 / 单事务入库 | App/PC 实现 | App 数据库 / 待定 | A1.2, E2.2 | `database_service.dart` | 无 | 0 | NOT_RUN | 未放行 | 单事务提交摘要/全部点/来源/同步记录，支持无 UTC 点 |
| E2.4 | E2 / 恢复与回收 | App/PC 实现 | App 恢复 / 待定 | E2.3 | `database_service.dart` | 无 | 0 | NOT_RUN | 未放行 | 全中断边界重启对账 + 共享 SHA 引用安全回收 |
| E3.1 | E3a / 只读夹具 | 集成验证 | 同步边界验证 / 待定 | C4.4, E2.4 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | App DELETE=0 + 隔离测试端直发 DELETE 被拒 |
| E3.2 | E3a / Android M2 验 | 平台验证 | Android 同步验证 / 待定 | C1.2, E1.3, E2.4, E3.1, C4.5 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | Android 真机 GET 一旧一新、重启导出 SHA、`/Track` 零差异 |
| E3.3 | E3a / Windows M2 验 | 平台验证 | Windows 同步验证 / 待定 | C1.2, E1.3, E2.4, E3.1, C4.6 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | Windows 真机独立完成 E3.2 口径 |
| E3.4 | E3b / App 删保护 | App/PC 实现 | App 删除保护 / 待定 | E2.4, E3.2/E3.3 | `app/bluetooth_flutter_Trace/lib/` | 无 | 0 | NOT_RUN | 关闭 | 可选：显式选择 + 发令前即时重开校验本地原件 SHA |
| E3.5 | E3b / MCU 删保护 | MCU 实现 | MCU 删除保护 / 待定 | A3.2, C3.1, C4.4 | `USER/HAL/` | 无 | 0 | NOT_RUN | 关闭 | 可选：排他锁重验 UID/卡/对象/全文 SHA，分块让出 |
| E3.6 | E3b / 删除整机验 | 集成验证 | 删除整机验证 / 待定 | E3.4, E3.5 | 仅测试与证据 | 无 | 0 | NOT_RUN | 关闭 | 每平台单独开放或关闭结论，丢回执不误删同名新件 |

---

## 7. 阶段 F · 离线地图 M3（17 项，M3-PC 优先）

| P7 ID | 父卡/能力 | 派单位 | 主责 / 独验人 | 交件依赖 | 入口提示（认领登记精确写集） | 候板状态 | 退回轮次 | 独验状态 | 放行结论 | 备注/证据锚点 |
|---|---|---|---|---|---|---|---|---|---|---|
| F0.1 | F0 / 图源许可 | 公共合同 | 内容负责人 / 待定 | - | `docs/routebook/` | 无 | 0 | NOT_RUN | 未放行 | 离线/批量/设备/分发依据，不留密钥 |
| F0.2 | F0 / 卡上清单 | 公共合同 | 地图元数据 / 待定 | F0.1 | `docs/routebook/` | 无 | 0 | NOT_RUN | 未放行 | 首个合规本地包参数与逐字节卡上清单样例 |
| F0.3 | F0 / 在线档案 | 公共合同 | 在线图源 / 待定 | F0.1 | `docs/routebook/` | 无 | 0 | NOT_RUN | 未放行 | 逐源小样资格检查，区分陆地控制点缺图/错误背景图与合法纯色海域 |
| F1.1 | F1 / 范围枚举 | App/PC 实现 | 地图范围 / 待定 | A1.1, F0.3 | `app/bluetooth_flutter_Trace/lib/` | 无 | 0 | NOT_RUN | 关闭 | 走廊/区域枚举，8,192/8,193 边界 |
| F1.2 | F1 / App 下载 | App/PC 实现 | App 地图下载 / 待定 | F1.1 | `app/bluetooth_flutter_Trace/lib/` | 无 | 0 | NOT_RUN | 关闭 | 缓存、校验、断网续下、限流/错图处理 |
| F1.3 | F1 / Android 下载验 | 平台验证 | Android 图源验证 / 待定 | F1.2 | 仅测试与证据 | 无 | 0 | NOT_RUN | 关闭 | Android 空缓存真实获准源下载 |
| F1.4 | F1 / Windows 下载验 | 平台验证 | Windows 图源验证 / 待定 | F1.2 | 仅测试与证据 | 无 | 0 | NOT_RUN | 关闭 | Windows 独立执行 F1.3 口径 |
| F2.1 | F2 / PC 编码 | App/PC 实现 | PC 编码 / 待定 | F0.2 | `Tools/map_pack/` | 无 | 0 | NOT_RUN | 未放行 | 确定性转 131,076 B RGB565，承接旧 PNG 样本 |
| F2.2 | F2 / PC 写卡 | App/PC 实现 | PC 写卡 / 待定 | F2.1 | `Tools/map_pack/` | 无 | 0 | NOT_RUN | 未放行 | 受管清单、冲突预检、重插核 SHA、保旧图与 `/Route`/`/Track` |
| F2.3 | F2 / 跨端编码 | App/PC 实现 | 跨端编码 / 待定 | A3.2, F2.1, F1.2 | `Tools/map_pack/`, `app/.../lib/` | 无 | 0 | NOT_RUN | 未放行 | PNG/JPEG/静态 WebP/标注层逐字节对 LVGL 参考 |
| F3.1 | F3 / 地标真值 | 公共合同 | 地标真值设计 / 待定 | F0.2 | `docs/routebook/` | 无 | 0 | NOT_RUN | 未放行 | 独立地标坐标与显示容差（显示前冻结） |
| F3.2 | F3 / MCU 读图 | MCU 实现 | MCU 地图读取 / 待定 | F0.2 | `USER/App/Utils/MapConv/`, `LiveMap/` | 无 | 0 | NOT_RUN | 未放行 | 识别重插包清单/坐标/实际级/缓存身份 |
| F3.3 | F3 / M3-PC 验图 | 集成验证 | 地图设备验证 / 待定 | F3.1, F3.2, F2.2 | 仅测试与证据 | 无 | 0 | NOT_RUN | 未放行 | **M3-PC 主力闭环**：真机重插逐级实拍核地标 |
| F3.4 | F3 / MCU 无线图 | MCU 实现 | MCU 地图传输 / 待定 | C2.3, C3.5, C4.2, D3.1, F2.3, F3.2 | `USER/HAL/`, `Libraries/OTA/` | 无 | 0 | NOT_RUN | 关闭 | 可选：单块 TILE 传输与可恢复包提交 |
| F3.5 | F3 / MCU 解压 | MCU 实现 | MCU 地图解码 / 待定 | F3.4 | `USER/HAL/` | 无 | 0 | NOT_RUN | 关闭 | 可选：片上解压或明确拒绝压缩载荷 |
| F3.6 | F3 / App 无线图 | App/PC 实现 | App 地图下发 / 待定 | F2.3, C4.2, F3.4 | `app/bluetooth_flutter_Trace/lib/` | 无 | 0 | NOT_RUN | 关闭 | 可选：前台按已提交瓦片续传 |
| F3.7 | F3 / 完整无线验 | 集成验证 | 地图整机验证 / 待定 | F1.3/F1.4, F2.3, F3.3, F3.5, F3.6, D3.2 | 仅测试与证据 | 无 | 0 | NOT_RUN | 关闭 | 可选：固定真实清单 **≥900 张**逐张摘要核对，小包不代签 |
