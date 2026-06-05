# gem5-xs APU Phase2 流水化设计说明（讨论结论）

> 本文档整理了当前讨论已达成一致的设计方案：
> 1) CPU/APU 交互接口补全（基于 `交互接口.pdf`）；
> 2) 协处理器内部 Phase2 流水化；
> 3) 使用 `configs/apu/neuron_latency.json` 动态配置扩展指令延迟；
> 4) 按“分类1/分类2”实现扩展指令写回交互。

---

## 1. 目标与约束

### 1.1 目标
- 在不大改 O3 主体结构的前提下，先落地可运行的 Phase2 协处理器流水化骨架。
- 保持现有 `neuron_latency.json` 配置格式不变。
- 明确区分两类扩展指令写回路径：
  - **分类1（写 CPU GPR）**：走 O3 写回链路。
  - **分类2（只写 APU 扩展寄存器）**：在 APU 本地 WB 完成，不占 O3 WB slot。

### 1.2 当前阶段约束（Phase2）
- 继续使用 `IsNonSpeculative`（以及现有串行化约束）降低复杂度。
- APU 内部采用**单指令 in-flight**（single-entry scoreboard）模式。
- 扩展寄存器/协处理器内部状态的副作用统一在 **APU WB 阶段**提交。

---

## 2. CPU 与 APU 交互接口（补全）

以下接口定义来自 `交互接口.pdf`，并作为本设计的 CPU/APU 外部协议基线。

### 2.1 Request 通道

| 信号 | 位宽 | 说明 |
|---|---:|---|
| `req_vld` | 1 | 请求有效 |
| `req_cop` | unused | 协处理器 ID（单协处理器可省略） |
| `req_id` | 4 | 请求 ID |
| `req_insn` | 32 | 指令编码（当前仅使用低 15 bit） |
| `req_data` | 256 | 操作数（当前仅使用低 128 bit） |
| `req_hint` | unused | 扩展提示（可悬空） |
| `req_last` | 1 | 请求序列结束标记 |
| `req_rdy` | 1 | APU 就绪接收标记 |

要点：
- valid-ready 握手，`req_vld && req_rdy` 同时为 1 时传输成功。
- 若一个请求拆成多个分片，`req_id` 必须一致，最后一个分片置 `req_last=1`。
- 当前 APU 设计按单次请求承载 128-bit 数据，通常一个 request 即结束。

### 2.2 Response 通道

| 信号 | 位宽 | 说明 |
|---|---:|---|
| `resp_vld` | 1 | 响应有效 |
| `resp_cop` | unused | 协处理器 ID（单协处理器可省略） |
| `resp_id` | 4 | 响应 ID（与 `req_id` 对应） |
| `resp_status` | 3 | 响应状态（0=OK，3=ERROR_OP） |
| `resp_data` | 64 | 响应数据 |
| `resp_last` | 1 | 响应序列结束标记（可选） |
| `resp_rdy` | 1 | CPU 接收就绪标记 |

要点：
- `resp_vld && resp_rdy` 同时为 1 时响应传输成功。
- 若 `resp_rdy=0`，APU 需要保持待发响应，直到可被接收。
- 多响应场景需保持同一 `resp_id`，且同一序列内不能穿插其它指令响应。

---

## 3. O3 接入与执行触发（现状约束）

- 在 `decoder.isa` 中，神经扩展指令通过 `xc->coprocessorExec(...)` 进入 O3 CPU/协处理器路径。
- 当前扩展指令已标注 `IsNonSpeculative`，由 commit/IEW 非推测执行握手驱动。
- `CPU::coprocessorExec(...)` 当前转发到 `NeuronProcessor::coprocessorExec(...)`。

> 设计要求：Phase2 实现中，不能在“发射/执行入口”就提交扩展寄存器副作用；必须延迟到 APU WB。

---

## 4. 协处理器内部 Phase2 流水化

## 4.1 阶段划分（最小可行）

1. **APU Decode/Scoreboard 入口**
   - 接收指令元信息（含 `iid/seq/inst`）
   - 写入 single-entry scoreboard（满则 backpressure）
2. **APU EX（延迟执行）**
   - 根据延迟表倒计时/推进
   - 产生 deferred record（不提交副作用）
3. **APU WB（提交）**
   - 提交扩展寄存器写回（分类2）
   - 或触发 CPU 写回流程（分类1）

## 4.2 Single-entry scoreboard（Phase2）

最小状态建议：
- `busy`
- `iid/seqNum`
- `instClass`
- `Fi/Fj/Fk`
- `readyCycle`
- `writebackCycle`
- `deferredRecord`

行为约束：
- **写入检查（full）**：`busy=1` 时拒绝新指令。
- **选择检查（empty/ready）**：只允许单条 in-flight 指令进入 EX/WB。
- 仅当 APU WB 完成后清空 `busy`，允许下一条进入。

---

## 5. 延迟配置：`neuron_latency.json` 动态传递到 APU

### 5.1 配置来源
- 固定使用：`configs/apu/neuron_latency.json`
- 当前保持 schema 不变：
  - `latencies`（按 OpClass 配置）
  - `pipelined`
  - `count`

### 5.2 传递原则
- **不采用“动态生成头文件”方案**。
- 原因：
  1. 会把运行时配置变成构建时配置；
  2. 每次改延迟都要重生成/重编译；
  3. 易与 Python 侧配置产生“双真相”漂移。

### 5.3 推荐传递路径
1. `xiangshan_apu.py` 读取 `neuron_latency.json`；
2. 除现有 FU 注入外，将同一份 latency 表通过 Python->C++ 参数桥传入 CPU/APU；
3. APU 内部 scoreboard 使用该表作为**唯一时序依据**。

> 说明：Phase2 目标是让 APU 内部延迟成为权威时序，不再依赖 O3 neuron FU 的 `opLat` 作为最终完成时间。

### 5.4 实现落点（代码级）

为避免“描述正确但落地不清晰”，Phase2 的延迟传递落点建议固定为：

1. **Python 侧读取与分发**
   - 文件：`configs/apu/xiangshan_apu.py`
   - 行为：继续复用 `load_neuron_config()` 读取 `neuron_latency.json`。
   - 说明：不改 JSON schema，仅增加“同一份 latency 同时下发到 APU 运行时”的逻辑。

2. **CPU 参数桥（Python -> C++）**
   - 文件：`src/cpu/o3/BaseO3CPU.py`
   - 行为：新增 APU latency 相关参数（如表项数组/向量）用于携带 `opClass -> latency` 映射。
   - 说明：采用参数桥而非动态生成头文件，确保运行时可配置且不需重编译。

3. **C++ 接收与缓存**
   - 文件：`src/cpu/o3/cpu.hh` / `src/cpu/o3/cpu.cc`
   - 行为：`CPU(params)` 接收并缓存 latency 表，再传递给 APU/Neuron 执行通路。

4. **APU 时序使用点**
   - 文件：`src/cpu/o3/NeuronProcessor.hh` / `src/cpu/o3/NeuronProcessor.cc`（或 Phase2 新增 APU helper）
   - 行为：single-entry scoreboard 按 `instClass` 查表计算 `readyCycle/writebackCycle`。
   - 说明：此处是 Phase2 的唯一延迟依据。

---

## 6. 扩展指令写回交互（分类1/分类2）

## 6.1 分类定义

### 分类1：写回 CPU GPR（少数）
- 目前按讨论确认：`movd.g`、`mac.ns`
- 这类指令需要 CPU 可见结果，因此必须进入 O3 的写回链路。

### 分类2：仅写回 APU 扩展寄存器/内部状态（多数）
- 除分类1外的其余扩展指令
- 结果仅影响 APU 内部状态，不需要占用 O3 GPR 写回带宽。

## 6.2 写回路径

### 分类1路径（APU -> O3 WB）
`APU WB完成` -> `readyToFinish` 风格入口 -> `writebackInsts` -> `commit`

### 分类2路径（APU本地WB）
`APU WB完成` -> 本地提交扩展寄存器副作用 -> 向 O3 发送 done/可退休通知 -> `commit`

注意：
- 分类2**不走** O3 WB slot；
- 但分类2仍需向 O3 明确完成状态，否则 ROB 头可能永久阻塞。

### 6.3 分类清单（当前代码基线）

- **分类1（写 CPU）**：`movd.g`、`mac.ns`
- **分类2（写 APU）**：其余 neuron 扩展指令

> 该清单来自当前 `decoder.isa` + `NeuronProcessor` 接口行为；若后续新增“写 CPU”指令，需同步更新分类。

---

## 7. Completion 回调落点与原因

### 7.1 `processFUCompletion` 与 `readyToFinish` 语义区别
- `processFUCompletion`：更偏 FU 延迟到期后的“继续执行路径”入口；
- `readyToFinish`：表示结果已就绪并申请进入 O3 写回队列。

### 7.2 Phase2 选择
- **分类1**：使用 `readyToFinish` 风格（需要 CPU GPR 写回）。
- **分类2**：不使用 `readyToFinish`，走 APU 本地 WB + done 通知（仅需可退休语义）。

该分流可以减少对 O3 WB 资源的占用，且符合“扩展寄存器状态属于协处理器内部”的架构事实。

### 7.3 APU completion 回调落点（函数级建议）

1. **分类1（写 CPU）**
   - APU 本地 WB 完成后，进入 `IEW::readyToFinish(...)` 风格入口；
   - 后续由 `IEW::writebackInsts()` 与 commit 链路完成退休。

2. **分类2（写 APU）**
   - APU 本地 WB 完成后，不进入 O3 WB slot；
   - 写入 APU done buffer（绑定 `DynInst/seq`）；
   - 由 IEW/Commit 消费 done buffer，将该指令标记为“已完成、可退休”。

3. **为什么不统一走 `readyToFinish`**
   - 统一走 O3 WB 会让“只写 APU 的多数指令”无谓占用 CPU 写回带宽；
   - 分类2本质不需要 GPR 可见写回，所需的是“退休可见完成语义”。

---

## 8. 正确性与最小交互要求

即使分类2不进入 O3 WB，也必须满足以下最小要求：
- 有明确 completion/done 信号（绑定对应 `DynInst/seq`）；
- 允许 commit 观察到“该指令已执行完成”；
- 正确处理 fault/异常状态传递；
- 正确维护 in-flight/drain 统计，避免“看起来已空但 APU 仍在执行”的状态不一致。

### 8.1 分类2最小完成协议（建议字段）

| 字段 | 说明 | 必需性 |
|---|---|---|
| `seqNum/iid` | 对应 O3 指令身份 | 必需 |
| `done` | APU 本地 WB 已完成 | 必需 |
| `fault` | 完成时异常状态 | 必需 |
| `canCommit` | 是否允许恢复 commit | 必需 |
| `inflight/drain` | 运行中计数与 drain 一致性 | 必需 |
| `timestamp` | 调试/时序追踪 | 建议 |

说明：分类2虽然不占 O3 WB slot，但必须具备“退休可见完成信号”，否则会造成 ROB 头阻塞。

---

## 9. Phase2 单条状态机（single-entry）

状态定义：
- `EMPTY`：无 in-flight 指令
- `ALLOC`：接收新指令并写入 scoreboard
- `EX_WAIT`：按 latency 表推进执行
- `WB_CPU`：分类1，等待进入 O3 WB
- `WB_APU`：分类2，在 APU 本地提交副作用
- `DONE`：完成信号已可被 O3 消费

状态迁移：
- `EMPTY -> ALLOC`：`busy=0` 且有新指令
- `ALLOC -> EX_WAIT`：分配成功，写入 deferred record
- `EX_WAIT -> WB_CPU/WB_APU`：到达 `writebackCycle`
- `WB_CPU -> DONE`：完成 O3 WB 入队
- `WB_APU -> DONE`：APU 本地提交完成并写入 done buffer
- `DONE -> EMPTY`：commit 消费完成并释放 entry

---

## 10. Phase3 演进方向（预留）

Phase3 再引入文档中完整记分牌能力：
- WAW/RAW/WAR
- SRAM 访问冲突检测
- wakeup 预测
- 写回时刻预测

Phase2 的 single-entry 设计是为降低改动风险、先打通端到端控制流与正确性边界；Phase3 再扩展并行度与复杂调度策略。

---

## 11. Phase2 验收标准（必须满足）

1. **分类1正确性**
   - `movd.g` / `mac.ns` 结果可正确写回 CPU GPR；
   - 指令可正常通过 writeback/commit 退休。

2. **分类2正确性**
   - 仅在 APU 本地 WB 提交扩展寄存器副作用；
   - 不占 O3 WB slot；
   - 仍能被 commit 正常退休。

3. **接口正确性**
   - `resp_rdy=0` 时响应保持不丢失；
   - `resp_id/req_id` 对应关系正确。

4. **时序正确性**
   - APU latency 由 `neuron_latency.json` 动态配置生效；
   - 不出现“APU未完成但指令已退休”或“已完成但无法退休”的异常。

5. **系统稳定性**
   - 无死锁（特别是 ROB 头与 APU done buffer 交互）；
   - drain/in-flight 统计一致。
