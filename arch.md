# 参考Ocelot的APU前瞻架构设计

## 概述

参考向量处理器[Ocelot](https://github.com/tenstorrent/riscv-ocelot/blob/bobtail/main/README-TT.md)实现APU前瞻执行逻辑。Ocelot由BOOM CPU + OVI wrapper + OVI interface + VPU构成。参考设计如下图所示

![arch](./imgs/arch.png)

若只关注本文涉及的“非向量访存指令执行流程”，其主干生命周期可概括为：

1. 扩展指令在 CPU 侧进入顺序单发射队列；
2. 发射后进入 CPU/VPU 边界上的 `Req Que`，根据 PNR 与指令类型判断是否允许继续前进；
3. 进入 CPU 侧 `OVI Scoreboard` 分配 `sb_id`，并跟踪 `DISPATCH / SENIOR_PENDING / SENIOR / KILL_PENDING` 等状态；
4. 指令 payload 通过 OVI `ISSUE` 信号组直接进入 VPU 前端 `inst Que`；
5. VPU 内部通过 `lq_fifo` 和 `coprocessor Scoreboard` 跟踪 micro-op 完成、结果退休与整条指令完成；
6. 当某条指令对应的内部 ROB/LQ entry 全部出队后，VPU 再通过 OVI `COMPLETED` 信号组向 CPU 报告完成，由 CPU 侧恢复原始 `uop` 并走标准写回路径。

需要特别说明两点：

- 文中“APU ROB”沿用接口文档中的称呼，在本文中具体落到 `lq_fifo` 这一顺序结果/退休队列；
- 文中“待写回值缓冲”表示 VPU 完成侧用于暂存 `completed_*` 的输出寄存器/缓冲职责，并不是 Ocelot 中一个独立命名的大模块。

## 接口定义

CPU 与协处理器之间遵循 OVI（open vector interface）协议。本文主要关注 `ISSUE`、`DISPATCH`、`COMPLETED` 三组信号，以及用于流控的 `issue_credit`。

### ISSUE 信号组

用于把一条扩展指令的执行 payload 从 CPU 送入协处理器，至少包括：

- `issue_inst`：指令编码；
- `issue_scalar_opnd`：依赖的标量寄存器值；
- `issue_sb_id`：CPU 侧 OVI Scoreboard 为该指令分配的 scoreboard id；
- `issue_vcsr`：向量配置状态，如 `vl / vstart / vsew / vlmul` 等；
- `issue_valid`：payload 有效；
- `issue_credit`：由 VPU 返回给 CPU，表示当前是否还有可接收新指令的空间。

其中 `issue_credit` 的作用是做边界流控；CPU 侧只有在 Req Que / OVI wrapper 判定请求可推进，且 VPU 侧仍有 credit 时，才应发送新的 `ISSUE` payload。

### DISPATCH 信号组

用于 CPU 侧 OVI Scoreboard 向协处理器声明某条 `sb_id` 对应指令的提交属性变化，主要包括：

- `dispatch_sb_id`；
- `dispatch_next_senior`：该指令已经到达 PNR 之前或等于 PNR，可以被协处理器视为非前瞻；
- `dispatch_kill`：该指令应在协处理器侧被丢弃。

在 Ocelot 中，CPU 侧所有 pending 条目共用一组 dispatch 控制信号，因此**每周期最多只向协处理器发送 1 组 dispatch 控制**。

### COMPLETED 信号组

用于协处理器向 CPU 返回整条扩展指令的完成结果，主要包括：

- `completed_valid`；
- `completed_sb_id`；
- `completed_dest_reg`：需要写回 CPU 标量寄存器文件的结果值；
- `completed_fflags`：需要回传的浮点异常标志（若有）。

这里的 `COMPLETED` 是**指令级完成**，不是某个 micro-op 或某个 LQ entry 先完成。对一条指令而言，只有当其关联的内部 ROB/LQ entry 全部满足退休条件并从 `lq_fifo` 出队后，协处理器才应对 CPU 声明 `completed_valid`。

### 异常与冲刷约束

- 本设计依赖 `PNR + squash/kill` 机制管理前瞻执行，不支持在 CPU/VPU 边界上重新建立精确异常；
- 因此协处理器侧只在 `dispatch_next_senior` 之后把对应 entry 视为可以正常完成；
- 对仍处于推测态的 entry，若收到 kill/squash，应优先丢弃，而不是继续向 CPU 汇报完成。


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

**顺序、单发射。** 满足通用寄存器依赖的扩展指令，若最老的扩展指令未满足，则阻塞后续扩展指令的发射

#### 核心数据结构

复用`src/cpu/o3/issue_queue.cc`中的`IssueQue`类

#### 关键成员变量

1. `outports`:执行端口数量，应为1
2. `selector`：选择器，修改以支持顺序单发射

#### 工作流程

1. 接收来自dispatch阶段分发的指令，放入`IssueQue::instList`中
2. 满足通用寄存器依赖后，该指令被放入对应发射端口的readyQ中
3. 从端口的readyQ中，由选择器选择这个周期计划发出的指令，放入该发射队列的selectQ

#### 与其他组件交互

1. 接收`iew`中的dispatch阶段发射的指令
2. `selectQ`中的指令发送到功能单元

### Req Que

8 entry & 预留3项停顿缓冲（后续stall无法第一时间传递到Req Que）

#### 功能

输入：

- 来自CPU ROB的PNR和Squash信号
- 来自扩展指令发射队列的扩展指令，通用寄存器值
- ROB head（用于比较PNR和待判断指令间的大小关系）

输出：

- Squash信号
- 可以进行后续处理的指令
- **输出带宽为1**

功能：

- 筛选：对于非访存指令前瞻执行；对于PNR之前的指令发射执行
- 阻塞：阻塞PNR后的访存指令
- 与 `issue_credit` 配合，在 VPU 侧不可接收新请求时对上游形成反压

#### 核心数据结构

只支持队头队尾操作，核心是**队列**，使用`std::queue`

```cpp
#include "cpu/inst_seq.hh"                  // 定义InstSeqNum
#include "cpu/o3/comm.hh"                   // 定义阶段间传递信息结构体

struct specStruct
{
    InstSeqNum PNR;
    InstSeqNum squash;
}

struct extIssueStruct
{
    std::deque<DynInstPtr> insts;
}

struct extReqQueStruct
{
    DynInstPtr insts;
}

class ReqQue {
    TimeBuffer<specStruct>* CommitToCoprocQueue;
    TimeBuffer<specStruct>::wire fromCommit;

    TimeBuffer<extIssueStruct>* IssueToCoprocQueue;
    TimeBuffer<extIssueStruct>::wire fromIssue;

    TimeBuffer<extReqQueStruct>* ReqQueToScoreboard;
    TimeBuffer<extReqQueStruct>::wire toScoreboard;

    std::deque<DynInstPtr> insts;
    InstSeqNum PNR;
}
```

#### 关键成员

1. `tick()`时间推动
1. `sortInsts`读取`fromCommit`和`fromIssue`
1. `updatePNR(InstSeqNum newPNR)`更新`PNR`
1. `checkSingalsAndUpdate()`
1. `squash(InstSeqNum squashId)`根据`squashId`删除更年轻的指令完成冲刷
1. 读取
1. `send(DynInstPtr inst)`发射当前阶段认为可以开始执行的指令，写`toScoreboard`

#### 工作流程

每周期调用`tick`函数，其中按顺序调用`sortInst` `updatePNR` `squash`  `send`。需要注意，Req Que 是**顺序队列**，因此只检查队头项是否允许向下游发送，且每周期最多发送 1 条。

```mermaid
graph TD
    A[开始周期/触发] --> B[接收 inInsts 列表]
    B --> C[将 inInsts 追加至 Internal_Buffer 末尾]
    C --> D{是否有 Squash 信号?}
    
    D -- 是 --> E[清理 Buffer: 移除所有 ID > squash 的指令]
    D -- 否 --> F[检查队头 entry]
    E --> F
    
    F --> G{队头是否命中 kill?}
    G -- 是 --> H[删除队头并结束本拍]
    G -- 否 --> I{队头是否老于PNR或等于PNR?}
    I -- 是 --> J[发送队头 entry]
    I -- 否 --> K{队头是否为非访存指令?}
    K -- 是 --> J
    K -- 否 --> L[保持队头阻塞]

    H --> M[结束周期]
    J --> M
    L --> M
```

### InstructionStateScoreboard

#### 功能

输入：

- 来自CPU ROB的robHeadIdx（用于比较指令和PNR之间的大小关系）
- 来自ReqQue的inst和Squash
- 来自coprocessor的完成指令sb_id

输出：

- 发送至coprocessor instQue的`dispatch_sb_id / dispatch_next_senior / dispatch_kill`

功能：

- 为向量指令分配sb_id（在ovi scoreboard中注册这个指令），在硬件实现中，按照coprocessor完成指令编号sb_id找到对应的macroop，以写回对应的通用寄存器
- 根据PNR、rob_head_idx、squash信息，管理在飞指令状态
- 在所有 `SENIOR_PENDING / KILL_PENDING` 条目中，每拍选择 **sb_id 最小** 的 1 项向协处理器发送 dispatch 控制


#### 核心数据结构

支持随机访问，核心是**双端队列**，使用`std::deque`

```cpp
class Scoreboard {
    enum InstState {INVALID, DISPATCH, SENIOR_PENDING, \
                 SENIOR, KILL_PENDING};

    struct entry {
        int sb_id;
        DynInstPtr inst;
        InstState state;
    };

    std::deque<entry> insts;
}
```

#### 工作流程

先锁存输入，再在单宽度消息带宽约束下选择输出，最后按 FSM 更新状态

- 每周期最多插入 1 条新指令；
- 每周期最多接收 1 个 `completed sb_id`；
- 每周期最多向 coprocessor 发送 1 组 `dispatch_sb_id / dispatch_next_senior / dispatch_kill`。

可写为：

```cpp
void tick()
{
    // 1. 接收输入：锁存本周期输入
    bool hasNewInst = (newInst != nullptr);
    bool hasCompletion = completedValid;

    // 2. 默认输出：CPU 侧 OVI Scoreboard 每周期最多发送 1 条 dispatch 控制消息
    bool dispatchNextSenior = false;
    bool dispatchKill = false;
    int dispatchSbId = -1;

    // 3. 选择本周期要发送的 pending 条目（带宽 = 1）
    //    从所有 pending entry 中选 1 个
    Entry *selectedPending = nullptr;
    for (size_t i = 0; i < insts.size(); ++i) {
        if (insts[i].state == SENIOR_PENDING || insts[i].state == KILL_PENDING) {
            selectedPending = &insts[i];
            break;
        }
    }

    if (selectedPending != nullptr) {
        dispatchSbId = selectedPending->sb_id;
        if (selectedPending->state == SENIOR_PENDING) {
            // 本周期发送 senior 控制
            dispatchNextSenior = true;
        } else {
            // 本周期发送 kill 控制
            dispatchKill = true;
        }
    }

    // 4. 更新内部状态：逐项按当前状态处理
    for (size_t i = 0; i < insts.size(); ++i) {
        Entry &entry = insts[i];

        if (entry.state == INVALID) {
            // INVALID：空槽，仅处理本周期新插入的指令
            // 新指令只能插入 tail 指向的条目
            if (hasNewInst && i == tailPtr) {
                entry.sb_id = nextSbId;
                entry.inst = newInst;

                // 新插入条目若同拍命中 kill，则直接进入 KILL_PENDING
                if (killedInSameCycle(newInst, squashInfo, pnr, robHeadIdx)) {
                    entry.state = KILL_PENDING;
                } else {
                    // 否则进入 DISPATCH，等待后续判定
                    entry.state = DISPATCH;
                }

                // 插入成功后，tail 前进一格
                tailPtr = wrapInc(tailPtr, insts.size());
            }
        } else if (entry.state == DISPATCH) {
            // DISPATCH：已进入 scoreboard，等待变成 senior 或 kill
            if (olderThanPnr(entry.inst, pnr, robHeadIdx) ||
                equalToPnr(entry.inst, pnr)) {
                // 已经到达 PNR 之前，转为 SENIOR_PENDING
                entry.state = SENIOR_PENDING;
            } else if (killedBySquash(entry.inst, squashInfo, pnr, robHeadIdx)) {
                // 命中 squash，转为 KILL_PENDING
                entry.state = KILL_PENDING;
            } else {
                // 其余情况保持 DISPATCH，仅更新推测信息
                updateSpecInfo(entry, squashInfo);
            }
        } else if (entry.state == SENIOR_PENDING) {
            // SENIOR_PENDING：若本周期被选中发送 senior，则转为 SENIOR
            if (dispatchNextSenior && dispatchSbId == entry.sb_id) {
                entry.state = SENIOR;
            }
        } else if (entry.state == SENIOR) {
            // SENIOR：已通知 coprocessor，可等待完成返回
            if (hasCompletion && completedSbId == entry.sb_id) {
                entry.state = INVALID;
            }
        } else if (entry.state == KILL_PENDING) {
            // KILL_PENDING：若本周期被选中发送 kill，则直接失效
            if (dispatchKill && dispatchSbId == entry.sb_id) {
                entry.state = INVALID;
            }
        }
    }

    // 5. 更新逻辑 head：只检查当前 head 指向的条目，每周期最多前进一格
    if (!empty() &&
        (insts[headPtr].state == INVALID ||
         (hasCompletion && completedSbId == insts[headPtr].sb_id))) {
        headPtr = wrapInc(headPtr, insts.size());
    }

    // 6. 提交输出：向 coprocessor 发送本周期唯一一组 dispatch 控制消息
    out.dispatch_sb_id = dispatchSbId;
    out.dispatch_next_senior = dispatchNextSenior;
    out.dispatch_kill = dispatchKill;
}
```

其中：

- `killedInSameCycle(...)` 表示新插入指令在插入当拍即命中 kill 条件；
- `olderThanPnr(...)` / `equalToPnr(...)` 表示条目已经到达可向 coprocessor 声明为 senior 的边界；
- `selectedPending` 对应 Ocelot 中对所有 `SENIOR_PENDING` 和 `KILL_PENDING` 条目的统一 pending 选择器
- `dispatchSbId / dispatchNextSenior / dispatchKill` 是 CPU 侧 scoreboard 在本周期对 coprocessor 发出的唯一一组 dispatch 控制信号。
- `tailPtr` 只在成功插入新指令后前进一格；`headPtr` 只在当前 `head` 指向的表项已经无效，或本拍刚好完成回收 `head` 指向的表项时前进一格。

为了和接口文档保持一致，可以把这里的 `InstructionStateScoreboard` 视作 **CPU 侧 OVI Scoreboard**；本文使用更偏软件建模的名称，但语义上与接口文档中的 `OVI scoreboard` 一致。

对应 Ocelot 代码可验证的 CPU 侧 `OVI Scoreboard` 状态转移关系如下：

```mermaid
stateDiagram-v2
    [*] --> INVALID

    INVALID --> DISPATCH: 插入新指令且未命中同拍 kill
    INVALID --> KILL_PENDING: 插入新指令且命中同拍 kill

    DISPATCH --> SENIOR_PENDING: 指令老于 PNR 或等于 PNR
    DISPATCH --> KILL_PENDING: 命中 kill 条件

    SENIOR_PENDING --> SENIOR: 被 pending 选择器选中\n发送 dispatch_next_senior
    KILL_PENDING --> INVALID: 被 pending 选择器选中\n发送 dispatch_kill

    SENIOR --> INVALID: 收到 coprocessor 返回的 completed sb_id
```

3. **产生输出**

   - 在所有处于“待通知coprocessor”的条目中，按 `sb_id` 从小到大选择一条进行输出。
   - 若选中的条目状态为`SENIOR_PENDING`，则输出：
     - `dispatch_sb_id = 该条目的sb_id`
     - `dispatch_next_senior = true`
     - `dispatch_kill = false`
   - 若选中的条目状态为`KILL_PENDING`，则输出：
      - `dispatch_sb_id = 该条目的sb_id`
      - `dispatch_next_senior = false`
      - `dispatch_kill = true`
   - 若本周期没有需要通知coprocessor的条目，则不输出dispatch控制信号。


### inst Que

> instQue若无状态记录，无法仅靠自身判断一条已入队指令状态（kill/senior/dispatch）

#### 功能

输入：

- 来自 CPU 侧 `OVI Scoreboard` / `OviWrapper` 的指令 payload：`inst`、`sb_id`、标量操作数、`vcsr`
- 来自 CPU 侧 `OVI Scoreboard` 的 `dispatch_sb_id` / `dispatch_next_senior` / `dispatch_kill`

输出：

- 发往 coprocessor 内部译码级的指令 payload

功能：

- 作为 coprocessor 入口处的顺序指令队列，保存从 CPU 侧送来的完整 payload；
- 维护每条入口指令在 coprocessor 视角下的状态（`DISPATCH / SENIOR / KILL`）；
- 对纯计算指令，主要作用是**顺序**并以**单宽度**向后级 `tt_id` 提供指令；
- 对访存类指令，还需要保留 `vcsr` 等上下文，以便后续生成 `memop_sync_start/end`、load buffer 分配和执行控制；

#### 核心数据结构

核心是一个顺序 FIFO，建议在 gem5 中建模为顺序队列，每项保存完整的入口 payload 和状态。Ocelot 对应实现为 `src/main/resources/vsrc/vpu/tt_fifo.sv` 中的 `fifo_entry`：

```cpp
enum InstState {
    INVALID,
    DISPATCH,
    SENIOR,
    KILL
};

struct InstQueEntry
{
    DynInstPtr inst;
    int sbId;
    uint64_t scalarOpnd;
    uint64_t vcsr;
    InstState state;
};

class InstQue {
  private:
    std::deque<InstQueEntry> entries;
};
```

#### 关键成员变量

1. `entries`：顺序保存 instQue 中的入口指令；
1. `wrPtr` / `rdPtr`：写入和读出指针；
1. `dispatchSbId / dispatchNextSenior / dispatchKill`：来自 CPU 侧 scoreboard 的状态更新输入；
1. `issueCredit`：反馈给 CPU 侧的剩余可接收能力；

#### 工作流程

每周期按顺序执行：接收来自 CPU 侧的新指令 payload、根据 CPU 侧 scoreboard 的 dispatch 控制更新队列中匹配 `sb_id` 的条目状态、判断队头是否允许被后级读取、最后向译码级输出最多 1 条指令。

```cpp
void tick()
{
    // 1. 接收输入：锁存本周期来自 CPU 侧的新 payload 和 dispatch 控制
    bool hasNewIssue = issueValid;
    bool hasDispatchUpdate = dispatchNextSenior || dispatchKill;

    // 2. 根据 dispatch_sb_id 更新队列中已有条目的状态
    if (hasDispatchUpdate) {
        for (auto &entry : entries) {
            // 仅处理仍处于 DISPATCH 状态且 sb_id 匹配的条目
            if (entry.state == DISPATCH && entry.sbId == dispatchSbId) {
                if (dispatchNextSenior) {
                    // CPU 侧 scoreboard 允许这条指令继续向完成推进
                    entry.state = SENIOR;
                }
                if (dispatchKill) {
                    // CPU 侧 scoreboard 要求丢弃这条指令
                    entry.state = KILL;
                }
            }
        }
    }

    // 3. 写入新 entry：instQue 接收来自 CPU 侧的完整 payload
    if (hasNewIssue && !queueFull()) {
        InstQueEntry newEntry;
        newEntry.inst = issueInst;
        newEntry.sbId = issueSbId;
        newEntry.scalarOpnd = issueScalarOpnd;
        newEntry.vcsr = issueVcsr;

        // 若同拍 dispatch 信号就针对这条新 entry，也要立刻反映到状态上
        if (dispatchNextSenior && dispatchSbId == issueSbId) {
            newEntry.state = SENIOR;
        } else if (dispatchKill && dispatchSbId == issueSbId) {
            newEntry.state = KILL;
        } else {
            newEntry.state = DISPATCH;
        }

        pushBack(newEntry);
    }

    // 4. 生成读出条件：允许向后级输出
    readValid = !queueEmpty() &&
                front().state != INVALID;

    // 5. 若后级 tt_id 发出 readReq，则弹出队头，带宽为 1
    if (readReq && readValid) {
        popFront();
    }

}
```

其中需要注意：

- instQue 的**写入带宽为 1**，因为每周期最多接收 1 组 `issue_*` payload；
- instQue 的**读出带宽也为 1**，因为后级 `tt_id` 通过单个 `readReq` / `readValid` 与其握手；
- `issue_credit` 本质上由 instQue / VPU 前端剩余空间决定，CPU 不应在 credit 为 0 时继续发送新的 `ISSUE` payload。

### 待写回值缓冲

#### 功能

输入：

- 来自 coprocessor Scoreboard 的 `completed_valid`、`completed_sb_id`、`completed_dest_reg`、`completed_fflags`
- 来自 OVI / CPU 返回通路的 ready 或消费条件

输出：

- 暂存后对外可见的 `completed_*` 信号组

功能：

- 在 VPU 完成侧对 `completed_*` 做一级寄存/缓冲，避免组合路径直接跨越 scoreboard 选择器与 OVI 边界；
- 保证一旦某拍选中了完成项，即使对外接口当拍不能立即消费，结果也不会丢失；
- 该缓冲只保存“已经满足整条指令完成条件”的结果，不参与 `sb_id` 的完成判定本身。

#### 核心数据结构

可抽象为一个单项或极小深度的寄存缓冲：

```cpp
struct CompletedBufferEntry
{
    bool valid;
    int sbId;
    uint64_t destReg;
    uint8_t fflags;
};

class CompletedBuffer {
  private:
    CompletedBufferEntry entry;
};
```

#### 关键成员变量

1. `entry.valid`：当前是否缓存了一个尚未被对外消费的完成结果；
2. `entry.sbId`：该完成结果对应的指令标识；
3. `entry.destReg / entry.fflags`：准备回传 CPU 的结果数据；

#### 工作流程

1. coprocessor Scoreboard 在本拍从候选完成项中选中 1 个 `sb_id`；
2. 将对应的 `completed_*` 写入该缓冲；
3. 当 OVI/CPU 返回通路允许消费时，再由缓冲对外驱动 `completed_valid` 和相关 payload；
4. 结果被成功消费后，清空该缓冲。

### lq_fifo

#### 功能

输入：

- 来自 ID/执行级的 LQ 分配信息：`i_id_mem_lqalloc`、`i_id_mem_lqinfo`、`o_mem_id_lqnxtid`
- 来自标量/向量执行单元的结果写入口：`i_ex_mem_lq*`、`i_vex_mem_lq*`、`i_vex_mem_lq*_div`
- 来自 LSU / load return 的返回数据：`i_data_vld_*`、`i_data_resp_id_*`、`i_data_rddata_*`
- 来自 CPU 侧 scoreboard 的提交/冲刷控制：`dispatch_sb_id`、`dispatch_next_senior`、`dispatch_kill`

输出：

- 发往提交/写回级的队首数据：`o_lq_rdid`、`o_lq_rdinfo`、`o_lq_rddata`、`o_lq_rdexc`
- 发往上层的可写回/可丢弃握手：`o_lq_data_wb_ready`、`o_lq_data_discard_ready`
- 发往上游分配逻辑的下一个可分配 `lqid`：`o_mem_id_lqnxtid`
- 发往 `tt_vpu_ovi` 写回级的数据/元信息：用于后续生成整数 RF、FP RF、VRF 写端口控制

功能：

- 作为 coprocessor 内部统一的**结果缓冲与提交队列**，为每个 micro-op / load-return 分配 `lqid`；
- 汇聚来自 `tt_ex`、`tt_vec`、load return 的结果，将其按 `lqid` 写入对应 entry；
- 维护每个 entry 的提交状态，只允许**队首且已批准提交**的 entry 真正出队；
- 在出队时向后级提供 `lqid + data + info`；这些输出一方面送给 scoreboard 做 `lqid -> sb_id` 归属和完成聚合，另一方面送给 `tt_vpu_ovi` 中的写回逻辑生成整数 RF、FP RF、VRF 写端口控制；
- 因此，**`lq_fifo` 的职责是提供“可提交的队首结果”**，而不是直接驱动寄存器文件写端口；真正的寄存器文件写控制信号（如 `mem_rf_wr / mem_fp_rf_wr / mem_vrf_wr_qual`）是在 `tt_vpu_ovi` 中由 `lq_rden + lq_rdinfo + lq_rddata` 组合生成的。

这里需要强调，`lq_fifo` 同时承担了接口文档中“ROB（代码中叫 lq）”的职责：**是否允许协处理器对 CPU 声明某条指令完成，取决于该指令关联的所有 entry 是否都已经完成并从 `lq_fifo` 按顺序出队**，而不是只看某个执行结果是否已经先返回。

#### 核心数据结构

核心是一个顺序 FIFO，每个 entry 由**tag + data + state**组成；同时维护读写指针。可抽象为：

```cpp
enum LqState {
    INVALID,
    DISPATCH,
    SENIOR,
    KILL,
    COMPLETE,
    COMMITTABLE,
    DISCARDABLE
};

struct LqEntry
{
    int lqid;
    int sbId;
    DynInstPtr inst;
    LqState state;
    bool dataValid;
    uint64_t exc;
    std::vector<uint8_t> data;
};

class LqFifo {
  private:
    std::deque<LqEntry> entries;
    unsigned wrPtr;
    unsigned rdPtr;
};
```

#### 关键成员变量

1. `wrPtr / rdPtr`：顺序分配和顺序提交的写指针、读指针；
2. `entries[i].state`：entry 当前是否可提交、可丢弃；
3. `entries[i].sbId`：entry 对应的指令级身份，供 dispatch/kill 使用；
4. `o_lq_data_wb_ready`：队首 entry 满足“数据已到 + 已 committable”时拉高；
5. `o_lq_rdinfo.vrf_wr_flag / rf_wr_flag / fp_rf_wr_flag`：表明该队首结果在后级应被解释为哪一类写回；

#### 工作流程

每周期按顺序执行：分配新 entry、接收执行/访存返回并写 entry、根据 `dispatch_sb_id` 更新匹配 entry 的提交状态、检查队首是否可提交、最后在单宽度约束下出队 1 个 entry。出队后，`tt_vpu_ovi` 根据该 entry 携带的 `rf_wr_flag / fp_rf_wr_flag / vrf_wr_flag` 和 `lq_rddata` 生成对应的整数 RF、FP RF 或 VRF 写回控制。

需要注意：

- `COMMITTABLE` 只表示 **entry 具备出队资格**；
- 真正离开 `lq_fifo` 仍必须要求 **该 entry 恰好位于 `rdPtr` 指向的队首**；
- 因此 LQ 的退出顺序是 **按队首顺序退休**，而不是任意挑选某个已完成 entry 直接退出。
- 对向量结果而言，`lq_rden` 表示“LQ 队首结果被 `tt_vpu_ovi` 接收用于后续写回判定”；真正写入扩展向量寄存器文件的是 `tt_vpu_ovi` 中生成的 `mem_vrf_wr_qual`，而不是 `lq_fifo` 模块本身。

对应 Ocelot 代码可验证的 `lq_fifo` entry 状态转移关系如下：

```mermaid
stateDiagram-v2
    [*] --> INVALID

    INVALID --> DISPATCH: 新 entry 分配且尚未拿到数据
    INVALID --> SENIOR: 新 entry 分配且已被声明 senior
    INVALID --> KILL: 新 entry 分配且已被 kill
    INVALID --> COMPLETE: 新 entry 分配且同拍数据已到

    DISPATCH --> COMPLETE: 数据返回写入 entry
    DISPATCH --> SENIOR: 收到 dispatch_next_senior
    DISPATCH --> KILL: 收到 dispatch_kill

    SENIOR --> COMMITTABLE: 数据返回写入 entry
    KILL --> DISCARDABLE: 数据返回写入 entry

    COMPLETE --> COMMITTABLE: 收到 dispatch_next_senior
    COMPLETE --> DISCARDABLE: 收到 dispatch_kill

    COMMITTABLE --> INVALID: 该 entry 位于队首且被读出提交
    DISCARDABLE --> INVALID: 该 entry 位于队首且被读出丢弃
```

### coprocessor Scoreboard

#### 功能

输入：

- 来自 issue/instQue 的指令级信息：`i_issue_valid`、`i_issue_sb_id`、`i_issue_inst`、`i_vd`
- 来自 LQ 出队/退休路径的结果：`i_rd_valid`、`i_rd_lqid`、`i_rd`、`i_fflags`
- 来自分配/同步路径的控制：`i_id_mem_lqalloc`、`i_lqnxtid`、`i_first_alloc`、`i_last_alloc`、`i_memop_sync_start/end`

输出：

- 对外完成接口：`o_completed_valid`、`o_completed_sb_id`、`o_completed_dest_reg`、`o_completed_fflags`
- 对 load buffer 的排空控制：`o_drain_load_buffer`、`o_drain_ref_count`、`o_drain_lqid_start`、`o_drain_ldb_start`

功能：

- 按 `sb_id` 维护 **指令级完成状态**，而不是按 `lqid` 维护 entry 级状态（一条sb_id对应一条指令，一条指令可能对应多个lq entry）；
- 在 LQ 分配时记录 `lqid -> sb_id` 的归属关系，在 LQ entry 实际出队时将结果重新归并到对应指令；
- 用 `ref_count` 聚合一条指令关联的多个 LQ entry，仅当所有相关 entry 都已经退休后才宣布完成；
- 对 load 指令额外管理 load buffer 排空与 memop sync 收尾；
- **scoreboard 不负责实际驱动 RF/FP RF/VRF 写端口**；它只负责按 `sb_id` 保存结果、维护完成条件，并在满足条件时输出 `completed_*`。

#### 核心数据结构

核心是一个按 `sb_id` 索引的 scoreboard 表项数组，以及一个按 `lqid` 索引的反查表：

```cpp
struct ScoreboardEntry
{
    int sbId;
    int vd;
    uint64_t rd;
    int lqidStart;
    int refCount;
    bool isLoad;
    bool gotLastAlloc;
    bool gotSyncEnd;
    bool drained;
    uint8_t fflags;
};

class CoprocessorScoreboard {
  private:
    std::array<ScoreboardEntry, 32> entries;
    std::array<int, 8> sbIdBuffer; // lqid -> sb_id
};
```

#### 关键成员变量

1. `entries[sb_id]`：按指令粒度维护完成状态；
2. `sbIdBuffer[lqid]`：将 LQ 出队路径中的 `lqid` 重新映射回 `sb_id`；
3. `refCount`：表示该指令尚有多少个 LQ entry 未退休；
4. `gotLastAlloc / gotSyncEnd`：分别表示“最后一次分配已发生”和“同步收尾已完成”；
5. `completed_entries`：满足完成条件的候选集合；

#### 工作流程

每周期按顺序执行：接收新 issue 建立/更新 `sb_id` 表项、在 LQ 分配时更新 `lqid -> sb_id` 映射并增加 `refCount`、在 LQ entry 实际出队时根据 `i_rd_lqid` 反查 `sb_id` 并写入最终退休结果/减少 `refCount`、最后从所有已完成表项中选出 1 个对外输出 `completed_*`。这里的“写入结果”是写入 scoreboard 内部表项（如 `rd / fflags / debug_commit_data`），不是写入寄存器文件。

需要注意：

- LQ 的退休/出队接口天然按 `lqid` 工作，而 completion 接口天然按 `sb_id` 工作；
- 因此 scoreboard 的核心职责不是“保存一个值”，而是完成 **entry 级退休事件到指令级完成事件** 的聚合；
- 寄存器文件写回发生在 `tt_vpu_ovi` 写回路径；scoreboard 只观察 LQ 已退休结果并维护完成元数据；
- 一条指令并不是“某次结果先返回就完成”，而是必须满足：
  - `scoreboard_valid == 1`
  - `refCount == 0`
  - `gotLastAlloc == 1`
  - `gotSyncEnd == 1`

这一定义与接口文档中的“当 `sb_id` 对应的 ROB entry 全部出队后，才向 CPU 写 `COMPLETED` 信号组”保持一致。

对应 Ocelot 代码可验证的 coprocessor scoreboard 生命周期如下：

```mermaid
stateDiagram-v2
    [*] --> INVALID

    INVALID --> ALLOCATED: 收到 issue_valid
    ALLOCATED --> TRACKING: 首次 LQ 分配
    TRACKING --> TRACKING: 后续 LQ 分配/refCount增加
    TRACKING --> TRACKING: LQ 出队/refCount减少并更新 rd、fflags
    TRACKING --> READY: refCount归零且 gotLastAlloc 且 gotSyncEnd
    READY --> INVALID: 被 completed 选择器选中并对外输出 completed_sb_id
```

### 扩展向量寄存器结果写回通用寄存器

#### 功能

输入：

- 来自 VPU 完成接口的标量结果：`completed_valid`、`completed_dest_reg`、`completed_sb_id`、`completed_fflags`
- 来自 CPU 侧 OVI Scoreboard 的原始 `uop`：用于恢复目的寄存器、ROB 信息、异常标志归属

输出：

- 发往 BOOM 标准功能单元返回通路的 `resp.valid / resp.bits.data / resp.bits.uop`
- 最终发往 CPU 标量寄存器文件的写端口：`iregfile.write_ports[*]`

功能：

- 将 VPU 内部已经完成的标量结果包装为 **BOOM 标准功能单元返回包**；
- 把原本属于扩展/向量执行路径的结果，转换为 CPU 可识别的 `RT_X` 标量写回；
- 复用 BOOM 现有的 functional-unit response / wakeup / writeback 机制，将值写入物理整数寄存器。

#### 核心数据结构

核心不是新的大数组，而是复用 BOOM 现有的 `FuncUnitResp` / `MicroOp` 写回描述信息：

```cpp
struct FuncUnitResp
{
    bool valid;
    MicroOp uop;
    uint64_t data;
    FFlagsResp fflags;
};
```

其中关键字段是：

- `uop.pdst`：目标物理寄存器；
- `uop.rf_wen`：是否允许写整数寄存器文件；
- `uop.dst_rtype`：在 OVI 边界被改写为 `RT_X`，从而进入 BOOM 的整数写回网络。

#### 关键成员变量

1. `vpu.io.completed_dest_reg`：VPU 对外提供的 64-bit 标量结果；
2. `OviWrapper.io.resp.bits.data`：CPU 侧接住该结果的第一个标准化接口；
3. `resp_uop`：由 CPU 侧 OVI Scoreboard 用 `completed_sb_id` 反查得到的原始 uop；
4. `dst_rtype := RT_X`：将向量路径结果转为普通整数写回路径；

#### 工作流程

1. VPU 内部执行单元（典型为 `tt_vec` / `tt_ex`）产生标量结果，并通过 LQ + coprocessor scoreboard 聚合出 `completed_dest_reg`；
2. `OviWrapper` 将 `completed_valid/completed_dest_reg/completed_sb_id` 封装为标准 `FuncUnitResp`；
3. CPU 侧用 `completed_sb_id` 从 OVI Scoreboard 中恢复原始 `uop`，并将其 `dst_rtype` 从 `RT_VEC` 改写为 `RT_X`；
4. 该响应进入 `VecExeUnit / ALUExeUnit` 的普通 `iresp` 仲裁路径；
5. 在 `core.scala` 的 writeback stage 中，若 `rf_wen == 1` 且 `dst_rtype == RT_FIX`，则将 `resp.bits.data` 写入 `iregfile` 对应的物理寄存器。

这条路径的本质不是“CPU 直接读取 VPU 的向量寄存器文件”，而是：

- **VPU 内部先把向量源数据计算/提取为标量结果；**
- **再通过 OVI completion 接口，把该结果伪装成一个普通标量功能单元返回值；**
- **最终复用 BOOM 原有的整数寄存器写回网络完成写值。**

其 CPU 侧接收与写回流程可概括为：

```mermaid
flowchart TD
    A[VPU completed_dest_reg] --> B[OviWrapper.io.resp.bits.data]
    B --> C[恢复 resp_uop]
    C --> D[dst_rtype: RT_VEC -> RT_X]
    D --> E[VecExeUnit / ALUExeUnit iresp]
    E --> F[core writeback stage]
    F --> G[iregfile write port]
```
