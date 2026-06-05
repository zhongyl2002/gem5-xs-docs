# CPU 与协处理器交互接口设计

## 概述

本文档描述 BOOM CPU 与向量协处理器（VPU/APU）之间在指令发射、完成和提交阶段的交互协议。该接口基于 OVI（Open Vector Interface）并进行扩展，核心设计要点包括：

- **顺序单发射**：CPU 以顺序、单宽度方式向协处理器发射扩展指令
- **前瞻执行支持**：非访存指令允许在 PNR 之前 speculative 发射到 VPU；访存指令阻塞在 PNR
- **提交控制**：CPU 通过 `dispatch_next_senior` / `dispatch_kill` 管理协处理器中在飞指令的状态
- **完成返回**：协处理器通过 `completed_valid` / `completed_sb_id` 等信号向 CPU 报告指令完成
- **异常限制**：当前实现**暂不支持向量精确异常**

---

## 1. 指令发射路径（CPU → 协处理器）

### 1.1 发射流程

```
BOOM Issue Queue → OviReqQueue → OVI Scoreboard → tt_vpu_ovi
```

### 1.2 关键握手信号

| 信号 | 方向 | 宽度 | 含义 |
|------|------|------|------|
| `issue_valid` | CPU → VPU | 1 bit | 本周期有有效指令要发射 |
| `issue_sb_id` | CPU → VPU | 5 bit | 该指令在 scoreboard 中的 ID |
| `issue_inst` | CPU → VPU | 32 bit | 指令编码 |
| `issue_scalar_opnd` | CPU → VPU | 64 bit | 标量操作数（rs1 或 rs2） |
| `issue_vcsr` | CPU → VPU | 40 bit | 向量 CSR 状态（vl, vstart, vsew, vlmul, vxrm, frm） |
| `issue_vcsr_lmulb2` | CPU → VPU | 1 bit | vlmul 符号位扩展 |
| `issue_credit` | VPU → CPU | 1 bit | VPU 有空间接收新指令 |

### 1.3 发射约束

- `issue_credit` 由 VPU 内部 `tt_fifo` 和 scoreboard 容量共同决定
- 只有当 `issue_credit == 1` 且 BOOM 侧 `io.req.ready == 1` 时，指令才真正发射
- 发射时 VPU 内部同时完成：
  1. `tt_fifo` 写入指令 payload
  2. `tt_scoreboard_ovi` 建立该 `sb_id` 的 entry（记录 `vd`, `data_size`, `emul` 等）

### 1.4 前瞻发射策略

在 `OviReqQueue`（`execution-units/ovi.scala`）中：

```scala
io.deq.valid := entries_valid.asUInt =/= 0.U && (
  IsOlder(io.deq.bits.uop.rob_idx, io.rob_pnr_idx, io.rob_head_idx)
  || (io.deq.bits.uop.rob_idx === io.rob_pnr_idx)
  || (!kill_on_deq && (!deq_is_load_store))
)
```

**关键规则**：
- **非访存向量指令**（`!deq_is_load_store`）：允许 **bypass PNR**，前瞻发射到 VPU
- **访存向量指令**（load/store）：必须等待到达或超过 PNR 才能发射

---

## 2. 提交控制路径（CPU → 协处理器）

### 2.1 CPU 侧提交语义

CPU 通过 `dispatch_sb_id` 指向的指令，发送以下三类控制信号：

| 信号 | 方向 | 含义 |
|------|------|------|
| `dispatch_sb_id` | CPU → VPU | 目标指令的 sb_id |
| `dispatch_next_senior` | CPU → VPU | 该指令变为 senior（可安全提交） |
| `dispatch_kill` | CPU → VPU | 该指令被 squash，要求丢弃结果 |

### 2.2 VPU 内部响应

`dispatch_*` 信号同时影响两个模块：

#### (1) `tt_fifo`（指令队列）
- `dispatch_kill` 将匹配 `sb_id` 的 entry 标记为 `KILL` 状态
- `dispatch_next_senior` 将匹配 entry 标记为 `SENIOR` 状态

#### (2) `tt_lq`（Load Queue）
- `dispatch_next_senior`：使 `DISPATCH` → `SENIOR`，有数据后→ `COMMITTABLE`
- `dispatch_kill`：使 `DISPATCH` → `KILL`，有数据后→ `DISCARDABLE`

#### (3) `tt_scoreboard_ovi`
- scoreboard 本身**不直接响应** `dispatch_next_senior` / `dispatch_kill`
- 但这些信号通过控制 LQ 的 `senior/kill` 状态，**间接影响** `ref_count` 是否归零

### 2.3 提交顺序要求

- **LQ entry 出队要求**：状态为 `COMMITTABLE`/`DISCARDABLE` **且** 位于 `rd_ptr` 队首
- `COMMITTABLE` 的前提：entry 已变为 `SENIOR`（对非访存指令，数据返回后直接 `SENIOR→COMMITTABLE`）
- 因此：**无论访存还是非访存，LQ/scoreboard 层面的最终完成都要求指令已 senior**

---

## 3. 指令完成路径（协处理器 → CPU）

### 3.1 完成返回信号

| 信号 | 方向 | 宽度 | 含义 |
|------|------|------|------|
| `completed_valid` | VPU → CPU | 1 bit | 有一条指令完成 |
| `completed_sb_id` | VPU → CPU | 5 bit | 完成指令的 sb_id |
| `completed_dest_reg` | VPU → CPU | 64 bit | 目的寄存器的值（标量结果） |
| `completed_fflags` | VPU → CPU | 5 bit | 浮点异常标志 |
| `completed_vxsat` | VPU → CPU | 1 bit | 定点饱和标志（当前接地） |
| `completed_vstart` | VPU → CPU | 14 bit | vstart 值（当前接地） |
| `completed_illegal` | VPU → CPU | 1 bit | 非法指令标志（当前接地） |

### 3.2 scoreboard 中完成的条件

在 `tt_scoreboard_ovi.sv` 中，指令被标记为 `completed_entries` 的条件：

```systemverilog
completed_entries[i] = scoreboard_valid[i]
                        && scoreboard[i].ref_count == 0
                        && scoreboard[i].got_sync_end
                        && scoreboard[i].got_last_alloc;
```

**各条件含义**：
- `scoreboard_valid[i]`：该 entry 已生效
- `ref_count == 0`：所有关联的 LQ entry 都已处理完毕
- `got_last_alloc`：不会再有新的 LQ entry 分配给该指令
- `got_sync_end`：同步条件已结束（非访存指令在首条 uop 分配时置位；访存指令需 `memop_sync_end`）

### 3.3 完成到 CPU 的映射

在 `OviWrapper` 中：

```scala
io.resp.bits.data := vpu.io.completed_dest_reg
io.resp.bits.uop := resp_uop
io.resp.bits.uop.dst_rtype := Mux(resp_uop.dst_rtype === RT_VEC, RT_X, resp_uop.dst_rtype)
io.resp.bits.fflags.valid := vpu.io.completed_valid && vpu.io.completed_fflags.orR
```

- `completed_dest_reg` 作为普通功能单元响应数据返回 BOOM
- `dst_rtype` 从 `RT_VEC` 被改写为 `RT_X`，从而进入整数寄存器写回网络
- 标量结果最终写入 `iregfile`

---

## 4. 访存指令的特殊交互

### 4.1 发射阶段

访存指令**不能 bypass PNR**，必须等待变为 senior 后才能发射到 VPU。

### 4.2 VPU → LSU 请求

| 信号 | 方向 | 含义 |
|------|------|------|
| `memop_sync_start` | VPU → LSU | 开始一次向量访存同步 |
| `store_valid` | VPU → LSU | 有有效 store 数据 |
| `store_data` | VPU → LSU | store 数据（512 bit） |
| `mask_idx_valid` | VPU → LSU | mask/index 项有效 |

### 4.3 LSU → VPU 响应

| 信号 | 方向 | 含义 |
|------|------|------|
| `memop_sync_end` | LSU → VPU | 本次访存同步结束 |
| `memop_sb_id` | LSU → VPU | 同步结束的 sb_id |
| `load_valid` | LSU → VPU | 返回 load 数据有效 |
| `load_seq_id` | LSU → VPU | load 数据的序列标识（含 sb_id, el_id, v_reg 等） |
| `load_data` | LSU → VPU | 返回的 load 数据（512 bit） |
| `load_mask_valid` | LSU → VPU | 返回的 mask 有效 |

### 4.4 访存完成条件

访存指令的 `got_sync_end` 需要 `memop_sync_end`，因此其完成时间取决于 LSU 侧访存全部结束。

---

## 5. 异常处理现状

### 5.1 当前限制

README-TT 明确声明：

> **No vector exception support - vector instructions do not generate precise exceptions**

### 5.2 为什么这是必要的妥协

| 矛盾点 | 说明 |
|--------|------|
| speculative 执行 | 非访存指令允许 bypass PNR 提前发射到 VPU |
| 完成需 senior | LQ/scoreboard 的 `ref_count==0` 和 `COMMITTABLE` 间接要求 senior |
| 异常检测需执行后 | 若执行中产生异常，但指令尚未 senior，则无法精确报告 |
| 当前选择 | 干脆不支持向量精确异常，避免架构死锁 |

### 5.3 预留的异常信号

`completed_vxsat`, `completed_vstart`, `completed_illegal` 在 `tt_vpu_ovi.sv` 中被接地：

```systemverilog
completed_vxsat <= 0;
completed_vstart <= 0;
completed_illegal <= 0;
```

这些是为未来扩展精确异常预留的接口，当前未生效。

---

## 6. 完整时序示例：非访存向量指令

```mermaid
sequenceDiagram
    participant CPU as BOOM CPU
    participant SB as OVI Scoreboard (CPU侧)
    participant VPU as tt_vpu_ovi
    participant LQ as tt_lq
    participant CSB as Coprocessor Scoreboard

    CPU->>VPU: issue_valid + issue_sb_id + inst
    Note over VPU: tt_fifo 写入队列<br>tt_scoreboard_ovi 建立 entry

    CPU->>VPU: dispatch_next_senior (sb_id)
    Note over VPU: tt_fifo entry 变 SENIOR<br>LQ 如有分配也同步变 SENIOR

    VPU->>LQ: 执行结果写入 (vex_mem_lqdata/lqvld)
    Note over LQ: entry 数据就绪 → COMMITTABLE

    LQ->>CSB: lq_rden + lq_rdid
    Note over CSB: sb_id_buffer 反查 sb_id<br>ref_count -= 1

    alt ref_count == 0 && got_sync_end && got_last_alloc
        CSB->>VPU: o_completed_valid + o_completed_sb_id
        VPU->>CPU: completed_valid + completed_dest_reg
        Note over CPU: 写入 iregfile
    end
```

---

## 7. 完整时序示例：访存向量指令

```mermaid
sequenceDiagram
    participant CPU as BOOM CPU
    participant VPU as tt_vpu_ovi
    participant LSU as LSU / Memory
    participant LQ as tt_lq
    participant CSB as Coprocessor Scoreboard

    Note over CPU: 等待 PNR 到达
    CPU->>VPU: issue_valid (senior 后才发射)
    CPU->>VPU: dispatch_next_senior

    VPU->>LSU: memop_sync_start
    Note over LSU: 执行向量 load/store

    LSU->>VPU: load_valid + load_data + load_seq_id
    VPU->>LQ: 写入 load 返回数据
    Note over LQ: entry 状态演进：SENIOR → COMPLETE → COMMITTABLE

    LSU->>VPU: memop_sync_end + memop_sb_id
    Note over CSB: got_sync_end <= 1

    LQ->>CSB: lq_rden (多次可能)
    Note over CSB: ref_count 递减

    alt ref_count == 0 && got_sync_end && got_last_alloc
        CSB->>VPU: o_completed_valid
        VPU->>CPU: completed_valid
    end
```

---

## 8. 设计原则总结

1. **Issue 可前瞻**：非访存指令允许在 PNR 之前发射，充分利用 VPU 执行带宽
2. **Commit 需 Senior**：LQ 出队和 scoreboard 完成聚合间接要求 senior，保证有序退休
3. **Kill 可丢弃**：speculative 指令可通过 `dispatch_kill` 在 VPU/LQ 中被标记为丢弃
4. **完成按 sb_id**：协处理器内部按 `lqid` 追踪结果，但向 CPU 返回时统一按 `sb_id` 聚合
5. **异常暂不支持**：当前不处理向量精确异常，以此避免 speculative 执行与提交顺序的架构死锁

