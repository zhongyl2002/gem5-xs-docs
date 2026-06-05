# CPU与协处理器交互逻辑

> 本文档用于描述Ocelot中感兴趣部分（非向量访存指令执行流程）的设计

## 背景概述

### CPU部分修改

1. 在CPU中新增一个顺序单发射的扩展指令发射队列，当队头指令满足了通用寄存器依赖后发射
2. 新增ReqQueue，保存已发射的扩展指令，允许非访存指令前瞻离开进入后续流程，**检查队头指令，仅允许比PNR老的访存指令离开进入后续流程，阻塞比PNR年轻的访存指令**
3. 新增OVI scoreboard
   - 用于**管理扩展指令状态**，分为`INVALID` `DISPATCH` `SEN.P` `SEN` `KILL.P`
   - 保存发射指令信息（uop：rob idx，物理寄存器编号，用于在VPU写回CPU时给出目的物理寄存器，VPU只提供写回的值）
   - 接收CPU中PNR信息，接收协处理器completed信息，发出sen/kill信息
   - 从多个pending状态的指令中选择指令发送sen/kill信号，在ocelot中公用一组信号，物理地址sb_id小的优先

OviScoreboard中条目的状态转移图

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

### 协处理器微架构

1. fifo：接收DISPATCH和ISSUE信号组，保存通用寄存器的值
2. scoreboard
   - 接收DISPATCH和ISSUE信号组，接收scoreboard出队信号，向OVI接口写完成信号
   - 指令到uop的管理，跟踪一条指令拆分出来的uop的执行状态，当所有uop完成执行才向CPU写完成新仓
   - 使用sb_id管理指令，保存需要写回CPU的值
   - 出队，当sb_id对应的ROB entry全部出队，才向CPU写Completed信号，并且传递写回CPU的结果
   - 满足出队条件即可，不要求队首
3. ROB（代码中叫lq）
    - 接收DISPATCH信号组
    - 保存非访存指令的中间结果，load指令的加载结果
    - 使用条目索引管理条目（一条指令可能对应多个条目）
    - 跟踪条目状态，在`DISPATCH` `SEN` `KILL` `COMMITTABLE` `DISCARDABLE` `COMPLETE` `INVALID`状态间变化
    - 出队，当一个条目位于队首，数据就绪且处于`COMMITTABLE`状态，将这个条目移除队列，正常读出时通知scoreboard该条目出队（与kill相对），给出条目结果写回regFile的信息

### 接口定义

OVI（open vector interface）协议是Ocelot的协处理器接口，本设计主要使用了：`ISSUE` `DISPATCH` `COMPLETED` 信号组，如下图所示

![](./imgs/OVI.png)

- ISSUE信号组用于发射指令、依赖的标量寄存器的值
- DISPATCH信号组用于发射提交和冲刷信号
- COMPLETED信号组用于将结果从协处理器搬运到CPU

> 1. 以记分牌编号索引一条指令
> 2. 使用credit表示资源间占用

## 扩展指令发射

当OVI scoreboard接收扩展指令时，检查是否有额度，发射该指令，填写ISSUE信号组中的`inst` `scalar_opnd` `sb_id` `valid`信号组

## 扩展指令完成

在协处理器ROB中和PNR比较，当该指令确定为非前瞻时，从ROB中出队，写回regFile

## 扩展指令提交

当该指令所有ROB entry从ROB出队，该指令被标记为完成，向OVI接口写`COMPLETED`信号组
