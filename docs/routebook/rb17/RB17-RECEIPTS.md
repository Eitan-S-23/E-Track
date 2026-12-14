# RB17 审校与签认回执

版本：`RB17.2-DRAFT`（北京时间 2026-12-14）。
本文件独立于 [RB17-MANIFEST.md](RB17-MANIFEST.md) 存放，用于记录各评审人对同一份 `RB17-MANIFEST.md` 原始字节 SHA-256 的交叉审校意见与正式回执。仅归档回执不触发清单重算。

**签认规则**：`agy-2` 与 `codex-muyuan` 的**双人交叉审校**与**正式三方同稿签认**分别记录；`DRAFTED` 不计同意票。正式签认须由用户、起草/实现方和独立审校方分别对同一 `RB17-MANIFEST.md` 指纹明确同意。下列历史未通过版次按**清单字节数/指纹、任务锚点与审校摘要**归档，不含旧清单及回执全文。

---

## 1. 当前版次：`RB17.2-DRAFT`（双人交叉审校及正式三方同稿签认通过）

- **绑定清单**：`docs/routebook/rb17/RB17-MANIFEST.md`（2,312 B，SHA-256：`4754893fad51c4a85d29cc2e4d0621aecfd6e4d5caeeba6ab9d405216d5b0ba1`）
- **状态**：`双人交叉审校通过（AGREE）`且`正式三方同稿签认通过（3/3 AGREE）`，无剩余 `REVISE` 项。签认只批准此方案文本，不等同于开工、设备操作、Git 提交/推送或发布授权；88 项产品子任务仍为待认领、独立验收 `NOT_RUN`。

| 评审人 | 审校角色 | 核对的 `RB17-MANIFEST.md` SHA-256 | 结论 | 备注 / 任务 ID |
|---|---|---|---|---|
| 用户（项目负责人） | 正式三方签认 | `4754893fad51c4a85d29cc2e4d0621aecfd6e4d5caeeba6ab9d405216d5b0ba1` | **AGREE** | 用户于 2026-12-14 在本会话明确表示已同意该版同稿签认 |
| `codex-muyuan` | 双人交叉审校人及正式三方签认人 | `4754893fad51c4a85d29cc2e4d0621aecfd6e4d5caeeba6ab9d405216d5b0ba1` | **AGREE** | `AGREE RB17.2-DRAFT 4754893fad51c4a85d29cc2e4d0621aecfd6e4d5caeeba6ab9d405216d5b0ba1`；无剩余 REVISE 项（原发审任务 `303ec14c8b8ae4b9eaee463c4bf0f0300801104387ba80e9`，反向回传任务 `1e0e2ca43f062fb2cba6fb9c6bc020e89b4af82c5f83b8e7`，回执 `RB17-303e-收到`）；本轮复核静态指纹一致并作正式签认 |
| `agy-2` | 起草人及正式三方签认人（正式票独立于 `DRAFTED`） | `4754893fad51c4a85d29cc2e4d0621aecfd6e4d5caeeba6ab9d405216d5b0ba1` | **AGREE** | Relay task `ee06fca87d87b776c1fb6a465692cfdc7ec5522c744e73fb`：`RB17-VOTE-4754893f-1214 AGREE RB17.2-DRAFT 4754893fad51c4a85d29cc2e4d0621aecfd6e4d5caeeba6ab9d405216d5b0ba1`；确认无未决异议 |

---

## 2. 历史未通过版次摘要与任务锚点

### 2.1 `RB17.1-DRAFT`（REVISE）
- **旧清单**：`docs/routebook/rb17/RB17-MANIFEST.md`（2,219 B，SHA-256：`905395b1e0f3597fff7d9f30d58954b4539a087ed4be101d6d1f3befb6339e14`）
- **审校结论**：`REVISE RB17.1-DRAFT 905395b1e0f3597fff7d9f30d58954b4539a087ed4be101d6d1f3befb6339e14`
- **任务锚点**：原发审任务 `3a483ae03de70e9d6cbb33c13b4e952fe655be9302dc3fd9`（`completed`）；`codex-muyuan` 反向回传任务 `fb2e1cce588e3af247ce3669c9da56aafb4c3e7d9f2795c3`（`completed`，`agy-2` 回执 `RB17-3a48-收到`）。
- **3 项修订摘要（均已在 `RB17.2-DRAFT` 落实）**：
  1. `RB17-ACCEPTANCE-MATRIX.md`：删除步骤 5（无 `/MAP` 的 M1）中的装图卡回归，仅在步骤 7 写明 `F3.3` 签出前复用 `F2.2` 实际装图卡（导航并录已开核 5 万点并录，仅开录制核录制，均未开不新增 M1 依赖）。
  2. `RB17-CONTRACTS-AND-BUDGETS.md`：统一 `D1` 体验目标口径为“每平台使用同一条冻结的 100 km、超过 768 点路书，两个入口均实发，每平台合计计时 3 次，保留所有尝试”。
  3. `RB17-PLAN.md §5.3`：显式引用 RB15.2 第 40、45–47 行，补齐单台 F435 唯一执行席（自测也预约、就绪独验优先、采集安全结束再交还、验前核固件与卡、身份未知不测）与共享问题停复线；归档按摘要与任务锚点表述。

### 2.2 `RB17.0-DRAFT`（REVISE）
- **旧清单**：`docs/routebook/rb17/RB17-MANIFEST.md`（1,866 B，SHA-256：`dbab08f4c4f13004a06c67a9de393ad53434f27fea1e4e3e7750c1518ddf8970`）
- **审校结论**：`REVISE RB17.0-DRAFT dbab08f4c4f13004a06c67a9de393ad53434f27fea1e4e3e7750c1518ddf8970`
- **任务锚点**：原发审任务 `50c94192128ac9f48e5e4c8a790d15fa4ac3517766f945ca`（`completed`）；`codex-muyuan` 反向回传任务 `158f6741cd8f7babe07a19397088046332d6cab9be68e91c`（`completed`，`agy-2` 回执 `RB17-50c9-收到`）。
- **6 项修订摘要**：修正 Android D1.2 三拆与判例 D/RB16.2 对齐；补全 RB13.3 §1–4/P5 步骤 5/E1.3 联动；补全未开放 GET 拒绝与 RB14.3 §2–3 反例；补全 C1.4–C1.7 登记与 C1.8 双不利卡分栏；统一调度规则与双人审校/三方签认区分；区分陆地缺图与合法海域并精确限定 M3-PC 范围。

---

## 3. 前期方向对齐锚点

- 方向对齐任务（`agy-2` → `codex-muyuan`）：`6869c86f55fce043f7cd7e02865e70e0789eab852adda8bb`（`completed`）
- 反向评审任务（`codex-muyuan` → `agy-2`）：`7802f0f2493705ed7a8e4e504155f2287e38f50f3678235e`（`completed`，回执 `RB17-6869-收到`）
