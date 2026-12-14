# RB17 版本清单与原始字节指纹

版本：`RB17.2-DRAFT`（北京时间 2026-12-14，替代未通过的 `RB17.1-DRAFT` 清单 `905395b1e0f3597fff7d9f30d58954b4539a087ed4be101d6d1f3befb6339e14` 与 `RB17.0-DRAFT` 清单 `dbab08f4c4f13004a06c67a9de393ad53434f27fea1e4e3e7750c1518ddf8970`）。
本清单按磁盘原始字节计算 SHA-256（不转换换行），绑定 RB17 的静态规范文件与初始动态台账快照。本页不包含自身指纹，签认回执另存 [RB17-RECEIPTS.md](RB17-RECEIPTS.md)，以避免循环签认。

**签认口径**：本轮 `agy-2` 与 `codex-muyuan` 之间为**双人交叉审校**，`DRAFTED` 不计同意票；**正式生效仍须完成三方同稿签认**（三方对同一份 `RB17-MANIFEST.md` 原始字节 SHA-256 明确同意）。静态规范变更须重新冻结本清单并重签；动态台账在实施过程中随任务推进更新，不触发静态规范重签。

## 1. 静态规范文件（签认绑定范围）

| 序号 | 路径（相对仓库根） | 字节数 | SHA-256 |
|---|---|---:|---|
| S1 | `ROUTEBOOK-RB17-START-HERE.md` | 5,641 | `a258cb583b674616405da10be404428f1ec53eb4f8ea290fed1a781603820fd2` |
| S2 | `docs/routebook/rb17/RB17-PLAN.md` | 12,806 | `20dd5dcbc14bf8fa5eeac18cd3227f343dad79cfd1323c031c913f5b968ecdc9` |
| S3 | `docs/routebook/rb17/RB17-DIFF-INHERITANCE.md` | 6,417 | `ddaf5fcb378421ebdd5c84a5f8f505ea5c18b7824c133ac292b723287a739b61` |
| S4 | `docs/routebook/rb17/RB17-CONTRACTS-AND-BUDGETS.md` | 8,959 | `a0eb4a139cf287434b2c502a180e9502184c77447f35a5e5d28362b66f931bc9` |
| S5 | `docs/routebook/rb17/RB17-ACCEPTANCE-MATRIX.md` | 9,986 | `7571951320389e67239ff36da8ddfdcf8b7db4b09e3673d17672013a3084304c` |

## 2. 动态台账初始快照（实施期动态更新）

| 序号 | 路径（相对仓库根） | 初始字节数 | 初始 SHA-256 |
|---|---|---:|---|
| T1 | `docs/routebook/rb17/RB17-BOARD.md` | 21,604 | `b958f1dd22b01657ae32f649bcfa4d9653eeaabbf08a2ca5a61f228dabe76315` |
| T2 | `docs/routebook/rb17/RB17-HARDWARE-QUEUE-EVIDENCE.md` | 1,891 | `72858a23ff3e95703f57a1c1baefbf77a6224819b42ab8bb48ec1dc6f1509697` |

## 3. 继承的历史只读基线

本版继承 `ROUTEBOOK-START-HERE-20261207.md` 所索引的全部 18 份历史基线文件（只读不动），不修改其原始内容或历史回执。
