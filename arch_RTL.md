# 参考Ocelot的APU前瞻架构设计

## 概述

参考向量处理器[Ocelot](https://github.com/tenstorrent/riscv-ocelot/blob/bobtail/main/README-TT.md)实现APU前瞻执行逻辑。Ocelot由BOOM CPU + OVI wrapper + OVI interface + VPU构成。参考设计如下图所示

![arch](./imgs/arch.png)

向量计算指令在 Ocelot 中的大致生命流程为：

1. 在 BOOM 后端进入专用的顺序发射队列；
2. 发射后进入 CPU/VPU 边界上的 `Req Que`；
3. 进入 `OVI Scoreboard` 分配 `sb_id` 并建立 CPU 侧在飞指令跟踪；
4. 指令 payload 直接送入 VPU 前端 `inst Que`（对应 Ocelot 中的 `tt_fifo`）；
5. VPU 内部 `Scoreboard` 跟踪指令完成条件并在完成时产生 `completed_sb_id`；
6. CPU 侧 `OVI Scoreboard` 依据 `completed_sb_id` 取回原始 uop，交还 BOOM 写回/ROB。

其中，若只关注向量计算指令而暂不展开向量访存，则主干模块是：

- 【O3 CPU】扩展指令发射队列
- 【interface】Req Que
- 【interface】OVI Scoreboard
- 【APU】inst Que
- 【APU】Scoreboard

“待写回值缓冲”和“APU ROB”在 Ocelot 中并不是以独立、同名模块存在，而是分别由 VPU 完成侧寄存器和 VPU 内部 scoreboard/状态机共同承担其职责，因此在下文中按真实代码位置描述。

## 核心组件

1. 【O3 CPU】扩展指令发射队列
1. 【interface】Req Que
1. 【interface】OVI Scoreboard
1. 【APU】inst Que
1. 【APU】Scoreboard
1. 【APU】待写回值缓冲
1. 【APU】ROB

### 扩展指令发射队列

#### 功能

**顺序、单发射。** 满足通用寄存器依赖的扩展指令进入该队列；队列按年龄顺序维护 entry，并按从前到后的顺序选择可发射指令。若最老的扩展指令未满足，则后续扩展指令会受到队头阻塞。

Ocelot 对应 BOOM 代码位置：

- 配置：`src/main/scala/common/config-mixins.scala`
- 实例化：`src/main/scala/exu/core.scala`
- 实现：`src/main/scala/exu/issue-units/issue-unit-ordered.scala`

关键配置为：

```scala
IssueParams(issueWidth=1, numEntries=32, iqType=IQT_VEC.litValue, dispatchWidth=coreWidth)
```

含义是：

- `issueWidth = 1`：每周期最多发 1 条向量指令；
- `numEntries = 32`：队列深度 32；
- `dispatchWidth = coreWidth`：每周期可接收最多 `coreWidth` 条 dispatch 来的向量 uop。

#### 核心数据结构

复用 BOOM 的 `IssueUnit` / `IssueSlot` 框架，实现特化的 `IssueUnitOrdered`。从实现上看，它不是简单 FIFO，而是由多个 slot 组成的 **collapsing ordered queue**。

#### 关键成员变量

1. `issue_slots`：保存各个在队 uop；
2. `shamts_oh`：用于计算空洞压缩后的前移距离；
3. `will_be_valid`：标记下一拍仍有效的 entry；
4. `iss_valids` / `iss_uops`：本拍真正要发出的指令；
5. `io.dis_uops(w).ready`：向 dispatch 侧反馈是否还能接收新指令。

#### 工作流程

1. 接收 dispatch 阶段送来的向量 uop；
2. 结合 `IssueSlot` 的寄存器 wakeup 状态判断每个 slot 是否 ready；
3. 通过 `shamts_oh` 将无效/被发射后的空洞压缩掉，使老指令始终靠前；
4. 通过 `for (i <- 0 until numIssueSlots)` 按从前到后顺序扫描 slot；
5. 因为 `issueWidth = 1`，每周期只会选出最靠前、且满足功能单元匹配与依赖就绪的 1 条向量指令发给后端。

顺序发射与队头阻塞的关键代码证据：

```scala
val uops = issue_slots.map(s=>s.out_uop) ++ dis_uops.map(s=>s)
for (i <- 0 until numIssueSlots) {
  ...
  when (shamts_oh(i+j) === (1 << (j-1)).U) {
    issue_slots(i).in_uop.valid := will_be_valid(i+j)
    issue_slots(i).in_uop.bits  := uops(i+j)
  }
}
```

```scala
for (i <- 0 until numIssueSlots) {
  ...
  when (requests(i) && !uop_issued && can_allocate && !port_issued(w)) {
    issue_slots(i).grant := issue_slots(i).request
    io.iss_valids(w) := issue_slots(i).request
    io.iss_uops(w) := issue_slots(i).uop
  }
}
```

#### 与其他组件交互

1. 接收 dispatch 阶段送来的向量 uop；
2. 发射结果进入向量执行单元 `VecExeUnit`；
3. 在 Ocelot 的向量路径中，进一步进入 `Req Que`。

### Req Que

8 entry，并在上游使用“预留 3 项停顿缓冲”的限流策略；也就是说，物理深度为 8，但不会等到完全写满才反压上游。

#### 功能

输入：

- 来自 CPU ROB 的 `rob_pnr_idx` 和 `rob_head_idx`；
- 来自 BOOM 的 `brupdate` 和 `exception`；
- 来自向量执行单元/发射队列的扩展指令及其通用寄存器值；

输出：

- 对分支错误预测 / exception 的冲刷结果；
- 可以送往 `OVI Scoreboard` / `OviWrapper` 的请求；
- **输出带宽为 1**。

功能：

- 作为 CPU 与 OVI/VPU 边界上的顺序请求缓冲；
- 对仍然处于推测状态的请求进行最后一层过滤；
- 对**非访存**向量指令允许前瞻执行；
- 对**访存**向量指令要求过 PNR 后再继续；
- 在 branch mispredict / exception 时删除已不安全的 entry。

对应 Ocelot 代码位置：`src/main/scala/exu/execution-units/ovi.scala`

#### 核心数据结构

从实现上看是一个带 `enq_ptr/deq_ptr` 的环形队列：

```scala
val entries = Reg(Vec(num_entries, new FuncUnitReq(xLen)))
val entries_valid = RegInit(VecInit.fill(num_entries)(false.B))
val enq_ptr, deq_ptr = RegInit(0.U(log2Ceil(num_entries).W))
```

建议在 gem5 中实现为：

- 一个保存 `DynInstPtr` 或扩展请求结构体的顺序队列；
- 辅以 PNR/head、squash 信息；
- 仅支持队头出队、单项发射。

#### 关键成员

1. `insts` / `entries`：内部顺序缓冲；
2. `PNR` / `rob_pnr_idx`：前瞻执行边界；
3. `rob_head_idx`：与 PNR 一起用于环形 ROB 的年龄比较；
4. `tick()`：驱动一个周期内的接收、更新、冲刷、发送；
5. `squash()`：根据分支或异常杀掉更年轻指令；
6. `send()`：向下游发送 1 条本拍允许进入 OVI 的请求。

#### 工作流程

每周期按顺序执行：接收新请求、更新 branch mask、应用 squash / exception、判断队头是否允许出队、向下游发送最多 1 条请求。

对 Ocelot 来说，决定队头能否出队的核心代码是：

```scala
io.deq.valid := entries_valid.asUInt =/= 0.U && (
  IsOlder(io.deq.bits.uop.rob_idx, io.rob_pnr_idx, io.rob_head_idx)
  || (io.deq.bits.uop.rob_idx === io.rob_pnr_idx)
  || (!kill_on_deq && (!deq_is_load_store))
)
```

含义是：

1. 队头若老于 PNR，或正好位于 PNR，可出队；
2. 队头若是**非 load/store**，并且不会在同拍被 kill，也允许绕过 PNR 出队；
3. 队头若是 PNR 之后的访存指令，则阻塞。

这也意味着 Req Que 是顺序结构，会出现队头阻塞。

#### 与其他组件交互

1. 上游接收向量执行单元送来的 `FuncUnitReq`；
2. 接收 ROB 的 `rob_pnr_idx` / `rob_head_idx` 以及 core 的 `brupdate` / `exception`；
3. 下游将 `deq` 口连到 `OviWrapper.io.req`；
4. 上游额外限流：`io.req.ready := req_queue.io.count <= (req_queue.num_entries - 3).U`，目的是为后续 request pipeline 的 stall 传播预留缓冲，而不是专门为某一单独模块预留。

### InstructionStateScoreboard

这里对应 Ocelot 的 **CPU 侧 `OviScoreboard`**，位于 `src/main/scala/exu/ovi_wrapper/ovi_sb.scala`。

#### 功能

输入：

- 来自 Req Que / `OviWrapper.io.req.fire` 的原始 `uop`；
- 来自 CPU ROB 的 `rob_pnr_idx` 和 `rob_head_idx`；
- 来自 core 的 `brupdate` / `exception`；
- 来自 coprocessor 完成侧的 `completed_sb_id`；

输出：

- 发送至 coprocessor 的 `dispatch_sb_id` / `dispatch_next_senior` / `dispatch_kill`；
- 供新指令使用的 `next_sb_id`；
- 按 `completed_sb_id` 取回的原始 `uop`；

功能：

- 为每条跨 CPU/VPU 边界的向量指令分配 `sb_id`；
- 保存原始 BOOM `uop`，用于完成时按 `sb_id` 找回；
- 依据 `PNR`、`rob_head_idx`、`branch update`、`exception` 判断某条在飞指令应进入 `SENIOR_PENDING` 还是 `KILL_PENDING`；
- 每周期向 coprocessor 发出 1 个 `next_senior` 或 `kill` 控制事件。

条目状态转移关系如下图所示：

![FSM](./imgs/FSM.png)

#### 核心数据结构

Ocelot 中该模块不是简单 FIFO，而是“带洞的 uop 表”：

```scala
val sb_uop   = Reg(Vec(SB_SIZE, new MicroOp()))
val sb_state = RegInit(VecInit(Seq.fill(SB_SIZE)(SBState.INVALID)))

object SBState extends ChiselEnum {
  val INVALID, DISPATCH, SENIOR_PENDING, SENIOR, KILL_PENDING = Value
}
```

建议在 gem5 中实现为：

- 支持随机索引访问的 `entry[sb_id]` 数组；
- 每项保存 `inst / state / sb_id`；
- 额外维护逻辑上的 `head` / `tail` 以表达顺序推进和“holes”。

#### 关键成员变量

1. `next_sb_id`：下一条请求分配到的 scoreboard id；
2. `sb_uop`：保存原始 `uop`；
3. `sb_state`：每条在飞请求的状态；
4. `head` / `tail`：顺序推进指针；
5. `pending_psel`：从 `SENIOR_PENDING` / `KILL_PENDING` 中选择本拍要通知 VPU 的那一项；
6. `remove.idx`：由 coprocessor 返回的 `completed_sb_id`。

#### 工作流程

1. 当 `OviWrapper.io.req.fire` 时，将当前 `uop` 插入 scoreboard，并将 `tail_ptr` 作为 `sb_id`；
2. 插入时根据 `brupdate` / `exception` 判断是否直接进入 `KILL_PENDING`；
3. 在 `DISPATCH` 状态下，持续根据 `rob_pnr_idx` 和 `rob_head_idx` 判断是否可以转为 `SENIOR_PENDING`；
4. 通过 `PriorityEncoderOH` 每拍从 pending 条目中选出 1 条，向 coprocessor 发 `dispatch_next_senior` 或 `dispatch_kill`；
5. coprocessor 完成时返回 `completed_sb_id`，scoreboard 用该 id 取回原始 `uop` 并清空对应 entry。

几个关键实现点：

```scala
def is_to_be_senior(uop: MicroOp): Bool = {
  IsOlder(uop.rob_idx, io.core.rob_pnr_idx, io.core.rob_head_idx) ||
  (uop.rob_idx === io.core.rob_pnr_idx)
}
```

```scala
when (io.insert.fire && (tail_ptr === i.U)) {
  sb_uop(i) := io.insert.bits
  ...
  sb_state(i) := Mux(is_to_be_killed(io.insert.bits), SBState.KILL_PENDING, SBState.DISPATCH)
}
```

```scala
io.remove.uop := sb_uop(io.remove.idx)
```

#### 与其他组件交互

1. 从 `OviWrapper.io.req.fire` 接收 uop；
2. 从 ROB 侧接收 `rob_pnr_idx` / `rob_head_idx`，并与 `brupdate` / `exception` 一起参与状态迁移；
3. 向 coprocessor 顶层 `tt_vpu_ovi` 发送 `dispatch_sb_id` / `dispatch_next_senior` / `dispatch_kill`；
4. coprocessor 内部接收这些信号的模块包括 `tt_fifo`、`tt_id`、`tt_lq`；
5. 从 coprocessor 顶层 `tt_vpu_ovi` 接收 `completed_sb_id`，其内部来源是 `tt_scoreboard_ovi`。

> 需要特别强调两点。第一，`OviScoreboard` 并不驱动指令 payload；payload 是在 `OviWrapper` 中通过 `vpu.io.issue_inst / issue_sb_id / issue_scalar_opnd / issue_vcsr / issue_valid` 直接送入 VPU，并首先被 `tt_fifo` 保存。第二，`rob_head_idx` 不是冗余信号；由于 ROB index 是环形编号，`IsOlder(i0, i1, head)` 必须同时知道 `PNR` 和 `head` 才能正确判断一条指令在年龄顺序上是否已经到达 PNR 之前。

### inst Que

这里对应 Ocelot VPU 前端的 `tt_fifo`，位于 `src/main/resources/vsrc/vpu/tt_fifo.sv`。

#### 功能

输入：

- 来自 `OviWrapper` 的 `issue_inst` / `issue_sb_id` / `issue_scalar_opnd` / `issue_vcsr` / `issue_valid`；
- 来自 CPU 侧 `OVI Scoreboard` 的 `dispatch_sb_id` / `dispatch_next_senior` / `dispatch_kill`；

输出：

- 发往 `tt_id` 的 `read_issue_*`；
- 对访存指令的 `memop_sync_start`、`ldb_alloc_*`；
- `read_valid` / `read_req` 握手；

功能：

- 作为协处理器入口的指令 FIFO；
- 保存完整 payload，而不仅仅是 `sb_id`；
- 跟踪每条 entry 的状态 `DISPATCH/SENIOR/KILL`；
- 对访存指令额外处理 `pending_mem_sync` 和 load buffer 分配；
- 对纯计算指令，主要功能是排队并向 `tt_id` 提供入口指令。

#### 核心数据结构

```verilog
typedef struct packed {
  logic [31:0] issue_inst;
  logic [4:0]  issue_sb_id;
  logic [63:0] issue_scalar_opnd;
  logic [39:0] issue_vcsr;
  logic        issue_vcsr_lmulb2;
  logic        pending_mem_sync;
  logic        ldb_allocated;
  inst_state_e state;
} fifo_entry;
```

#### 关键成员变量

1. `wr_ptr` / `rd_ptr`：写入和读出指针；
2. `ls_ptr`：额外跟踪需要发起 `memop_sync_start` 的访存候选项；
3. `queue_full` / `queue_empty`；
4. `read_issue_*`：送往 `tt_id` 的读出口。

#### 工作流程

1. 接收来自 OVI 的 `issue_*` payload；
2. 按 `issue_valid` 写入 FIFO；
3. 根据 CPU 侧 scoreboard 发来的 `dispatch_next_senior` / `dispatch_kill` 更新匹配 `sb_id` 的 entry 状态；
4. 当 `tt_id` 发出 `read_req` 且队头 `read_valid` 时，将队头 payload 送入 `tt_id`；
5. 对访存类 entry 由 `ls_ptr` 额外处理 `memop_sync_start` / `ldb_alloc`。

### Scoreboard

这里对应 VPU 内部的 `tt_scoreboard_ovi`，位于 `src/main/resources/vsrc/vpu/tt_scoreboard_ovi.sv`。

#### 功能

输入：

- issue 侧输入：`i_issue_valid / i_issue_sb_id / i_issue_inst / i_issue_scalar_opnd` 等；
- 来自 `tt_id`、`tt_lq`、load return 路径的各种状态与数据返回；
- `i_memop_sync_start` / `i_memop_sync_end`；

输出：

- `o_completed_valid / o_completed_sb_id / o_completed_dest_reg / o_completed_fflags`；
- 访存类的 `o_drain_load_buffer`、`o_vd`、`o_ldb_start` 等信息；

功能：

- 在 VPU 内部跟踪每个 `sb_id` 对应指令是否已获得全部完成条件；
- 对访存类指令跟踪 `ref_count`、`got_sync_end`、`got_last_alloc` 等；
- 当某条指令满足完成条件时，选择一个 `completed_sb_id` 返回 CPU。

#### 核心数据结构

```verilog
logic            [31:0] scoreboard_valid;
scoreboard_entry [31:0] scoreboard;
```

其中 `scoreboard_entry` 保存了 `vd/rd/lqid/ref_count/fflags/debug_commit_data` 等完成所需信息。

#### 关键成员变量

1. `scoreboard_valid`：哪些 `sb_id` 当前有效；
2. `ref_count`：对 load 类指令跟踪仍未返回的数据块数；
3. `completed_entries`：标记当前已经满足完成条件的条目；
4. `i_completed_ffs`：从 `completed_entries` 中选出本拍要完成的 `sb_id`。

#### 工作流程

1. issue 时按 `i_issue_sb_id` 建立 / 更新 entry；
2. load/store 执行过程中持续更新 `ref_count`、`got_sync_end`、`got_last_alloc`；
3. 组合逻辑计算 `completed_entries`：

```verilog
completed_entries[i] = scoreboard_valid[i] &&
                       scoreboard[i].ref_count == 0 &&
                       scoreboard[i].got_sync_end &&
                       scoreboard[i].got_last_alloc;
```

4. 用 `tt_ffs` 选出一个完成项，输出 `o_completed_valid / o_completed_sb_id / o_completed_dest_reg`；
5. 顶层 `tt_vpu_ovi` 将这组信号转发回 CPU 侧 `OviScoreboard`。

### 待写回值缓冲

Ocelot 中没有一个单独命名为“待写回值缓冲”的模块；这部分职责由 VPU 完成侧寄存器和内部组合结果共同承担。

#### 功能

输入：

- 来自 VPU 内部执行 / 访存返回路径生成的完成数据；
- 来自 `tt_scoreboard_ovi` 的 `sb_completed_*`；

输出：

- 向 CPU 侧返回的 `completed_valid / completed_sb_id / completed_dest_reg / completed_fflags`；

功能：

- 将本拍选中的完成项寄存后送出；
- 形成协处理器对 CPU 的稳定完成接口。

#### 核心数据结构

对应 `tt_vpu_ovi.sv` 中的完成寄存器：

```verilog
completed_valid
completed_sb_id
completed_fflags
completed_dest_reg
```

#### 关键成员变量

1. `sb_completed_valid` / `sb_completed_sb_id` / `sb_completed_dest_reg`：来自 `tt_scoreboard_ovi`；
2. 顶层输出寄存器 `completed_*`。

#### 工作流程

在 `tt_vpu_ovi` 中，每拍将 `tt_scoreboard_ovi` 选出的完成项寄存到对外输出：

```verilog
completed_valid <= sb_completed_valid;
completed_sb_id <= sb_completed_sb_id;
completed_fflags <= sb_completed_fflags;
completed_dest_reg <= sb_completed_dest_reg;
```

### APU ROB

Ocelot 中也没有一个与 BOOM ROB 对等、独立命名的“APU ROB”模块。更接近该职责的是：

- VPU 前端 `tt_fifo`：保持入口指令的顺序；
- CPU 侧 `OviScoreboard`：按 `sb_id` 维护跨边界指令顺序与状态；
- VPU 内部 `tt_scoreboard_ovi`：跟踪何时完成；

也就是说，APU 侧的“ROB 功能”被拆散到了多个模块中实现，而不是集中为一个单独队列。

#### 功能

输入：

- 来自 CPU 的新发射指令及 `sb_id`；
- 来自 CPU 侧 scoreboard 的 `dispatch_next_senior / dispatch_kill`；
- 来自 VPU 执行和访存返回路径的完成信息；

输出：

- 保序的完成选择结果；
- 对被 kill 指令的丢弃；

功能：

- 保持协处理器内部对在飞指令的顺序感知；
- 让被 CPU 认可为 senior 的指令继续向完成状态推进；
- 阻止被 kill 的指令继续作为有效结果返回；
- 最终只向 CPU 暴露 `completed_sb_id`，由 CPU 侧 scoreboard 再映射回原始 uop。

#### 核心数据结构

不是单一数据结构，而是以下几部分共同组成：

1. `tt_fifo` 中的顺序 entry；
2. `OviScoreboard` 中按 `sb_id` 保存的 uop 和状态；
3. `tt_scoreboard_ovi` 中按 `sb_id` 保存的完成条件。

#### 关键成员变量

1. `dispatch_sb_id / dispatch_next_senior / dispatch_kill`；
2. `issue_sb_id / completed_sb_id`；
3. `tt_fifo.state`、`OviScoreboard.sb_state`、`tt_scoreboard_ovi.scoreboard_valid`。

#### 工作流程

1. CPU 发射时为每条指令分配 `sb_id`；
2. VPU 前端和内部 scoreboard 按 `sb_id` 跟踪该指令；
3. CPU 侧 `OviScoreboard` 发出 senior/kill 控制，VPU 内部多个模块据此更新状态；
4. VPU 内部当某条 `sb_id` 满足完成条件时对外返回 `completed_sb_id`；
5. CPU 侧再凭该 `sb_id` 取回原始 uop，实现最终写回与提交。
