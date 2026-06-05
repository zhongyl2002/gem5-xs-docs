# Memory Align Debug 记录

## 1. 问题现象

在 gem5 仿真 `leinao_threeway` 测例时，出现 Commit 卡死：

```text
head inst is : [sn:2890980 pc:0x800008b8] addi t1, zero, 63, res: 0x3f
head inst is : [sn:2890981 pc:0x800008bc] srliw a3, a5, 1, res: 0
head inst is : [sn:2890982 pc:0x800008c0] bltu t1, a3, 30
warn: can't commit inst [sn:2890983 pc:0x800008c4] ld a3, 0(a6), paddr: 0x803363fc
panic: Commit stage is stucked for more than 40,000 cycles!
```

表面现象是：

- ROB 头指令长期停在 `sn:2890983`
- 指令是 `ld a3, 0(a6)`
- Commit 一直认为它 `not ready`
- 最终触发 Commit stuck 检查

## 2. 初始误判与澄清

一开始容易误以为问题出在：

- Commit 逻辑
- `readyToCommit` 没有正确置位
- IEW/LSQ 到 Commit 的回传链路断了

后来确认：

- `can't commit inst ...` 这条日志是 Commit stuck 事件在超时后重新读取 ROB 头打印的，不是问题首次发生点
- 真正需要追的是 `sn:2890983` 在 `LSQ -> IEW -> Commit` 之间的状态变化

## 3. 调试过程

### 3.1 从 Commit 倒查

先在 `src/cpu/o3/commit.cc` 中观察：

- `commitInsts()`
- `commitHead()`
- `markCompletedInsts()`

发现：

- `sn:2890983` 一直是 ROB 头
- 但没有进入 `commitHead()` 的正常提交路径
- Commit 侧没有看到 `fromIEW->insts[]` 中出现该指令

这说明问题不在 Commit 本身，而是更早的流水阶段。

### 3.2 追踪 `readyToCommit`

普通 load 的 `readyToCommit()` 不是 dispatch 时就置位，而是：

1. LSQ/IEW 执行完成
2. IEW 将完成指令送入 `iewQueue`
3. Commit 从 `fromIEW->insts[]` 读取
4. 在 `Commit::markCompletedInsts()` 中执行 `setCanCommit()`

即主链路为：

```text
LSQ 完成 -> IEW::readyToFinish() -> IEW::writebackInsts() -> Commit::markCompletedInsts()
```

### 3.3 在 LSQ/IEW 增加特征点

在以下位置加入针对 `seqNum == 2890983` 的 `DPRINTF`：

- `LSQUnit::loadDoSendRequest()`
- `LSQUnit::executeLoadPipeSx()`
- `IEW::readyToFinish()`
- `IEW::writebackInsts()`
- `Commit::markCompletedInsts()`

观察到关键日志：

```text
loadDoSendRequest: load [sn:2890983]
Not completing instruction [sn:2890983] access due to pending fault.
Load [sn:2890983] not executed from fault
Load [sn:2890983] ready to finish
```

进一步在 `finish gate` 处打印得到：

```text
target finish gate: sn=2890983 normal=0 pred=1 replay=0 executed=1 fault=1
```

这说明：

- 该 load 在 LSQ 中已经走到完成阶段
- 但它带着 fault
- 因而没有正常走入 Commit-ready 链路

### 3.4 定位 fault 真正来源

继续细化 fault 产生点后，捕获到关键日志：

```text
892316457: system.cpu.iew.lsq: [sn:2890983] misaligned: size: 8, Addr: 0x803363fc, code: 4
```

至此确认根因：

- `ld a3, 0(a6)` 是 8 字节 load
- 实际访问地址 `0x803363fc`
- `0x803363fc % 8 == 4`
- 访问未按 8 字节自然对齐
- gem5 正常抛出 `LOAD_ADDR_MISALIGNED`

## 4. gem5 中对齐要求与代码位置

gem5 在 `src/cpu/o3/lsq.cc` 中做 misaligned 检查：

位置：

- `LSQ::isMisaligned()`

核心逻辑：

```cpp
if (!inst->isVector() && request->mainReq()->getSize() > 1 &&
    request->mainReq()->getVaddr() % request->mainReq()->getSize() != 0) {
    inst->getFault() = std::make_shared<RiscvISA::AddressFault>(...);
    return true;
}
```

语义很直接：

- 访问大小为 `N` 字节
- 则地址必须满足 `% N == 0`

对这条 `ld` 而言：

- 大小 = 8 字节
- 要求地址 8 字节对齐

因此 gem5 的行为是正确的，不是模拟器 bug。

## 5. 地址来源回追

### 5.1 指令级别

`rvne_util_load_weight` 反汇编中：

```text
800008b4: mv a6,a0
800008c4: ld a3,0(a6)
```

说明：

- `a6` 直接来自函数入参 `a0`
- 即 fault 地址不是 gem5 生成的，而是软件传入

### 5.2 C 源码级别

`rvne_util_load_weight()` 原型：

```c
void rvne_util_load_weight(wvint* weight_addr, int num, bool align);
```

而 `wvint` 定义为：

```c
typedef uint32_t wvint;
```

即：

- `weight_addr` 按接口语义只是 `uint32_t*`
- 天然只保证 4 字节元素访问合理

调用链中，`weight_ptr` 从 `rvne_util_current_vma()` 等处按 `wvint*` 步进传入：

```c
register wvint* weight_ptr = weight;
rvne_util_load_weight(weight_ptr, spike_cnt, true);
```

## 6. 根本原因

根本原因不是 `resources.S` 直接把对象摆错了，而是：

**调试路径中的实现把按 `uint32_t`/`wvint` 布局的数据，直接当成 `uint64_t*` 去解引用读取。**

在 `rvne_utils.c` 中，`USE_DEBUG_INSTRUCTION` 路径原先存在如下代码：

```c
rvne_write_wvr_group2(*((uint64_t*)weight_ptr), wvr_idx >> 1);
```

这里的风险是：

- `weight_ptr` 的静态类型是 `wvint*`，即 `uint32_t*`
- 它只需要 4 字节对齐
- 直接强转成 `uint64_t*` 后解引用，要求地址必须 8 字节对齐

当某次 `weight_ptr == 0x803363fc` 时：

- 对 `uint32_t` 访问是合法的
- 对 `uint64_t` 访问就是未对齐的

因此引发 misaligned load fault。

## 7. 修改方法

### 7.1 不推荐的方向

不推荐：

1. 修改 gem5，放宽对齐检查
2. 试图仅通过强制全局数据 8 字节对齐来规避

原因：

- gem5 的行为符合 RISC-V 自然对齐要求
- 仅靠布局兜底，后续指针偏移后仍可能再次失配

### 7.2 推荐修法

推荐修法是：

**修改使用方式，消除对 `uint64_t*` 对齐的隐式依赖。**

最终采用了统一安全读写辅助函数：

```c
static inline uint64_t rvne_util_load_u64_unaligned(const void *ptr)
{
    uint64_t value = 0;
    memcpy(&value, ptr, sizeof(value));
    return value;
}

static inline void rvne_util_store_u64_unaligned(void *ptr, uint64_t value)
{
    memcpy(ptr, &value, sizeof(value));
}
```

然后将一批类似代码：

```c
*((uint64_t*)ptr)
*((uint64_t*)ptr) = value
```

替换为：

```c
rvne_util_load_u64_unaligned(ptr)
rvne_util_store_u64_unaligned(ptr, value)
```

### 7.3 已修改的范围

本次不仅修了 `rvne_util_load_weight()`，还一并修复了 `rvne_utils.c` 中同类风险点，包括：

- `rvne_util_set_neuron_type`
- `rvne_util_load_input_spike`
- `rvne_util_load_weight`
- `rvne_util_load_current`
- `rvne_util_load_voltage`
- `rvne_util_load_period`
- `rvne_util_load_state`
- `rvne_util_save_output_spike`
- `rvne_util_save_current`
- `rvne_util_save_voltage`
- `rvne_util_save_period`
- `rvne_util_save_state`

这样可以避免修完一个点后，在其他寄存器通路上再次出现同类 misaligned fault。

## 9. 编码建议

### 9.1 不要把低对齐类型直接强转成高对齐指针再解引用

例如：

```c
uint32_t *p32;
uint64_t x = *((uint64_t*)p32); // 危险
```

这类写法在很多宿主机上“看起来能跑”，但在严格对齐架构或精确仿真中会直接暴露问题。

### 9.2 接口承诺什么粒度，就按什么粒度访问

如果接口是：

```c
wvint* weight_addr;   // wvint == uint32_t
```

那实现就不应该偷偷增加“必须 8 字节对齐”的隐含前提。

### 9.3 对需要 64 位聚合写寄存器的场景，优先使用：

- `memcpy`
- 显式拼接两个 `uint32_t`
- 显式拆分/组合辅助函数

而不是依赖：

```c
*((uint64_t*)ptr)
```

### 9.4 在 gem5 中调试对齐问题时，优先检查：

1. 指令大小
2. 实际访问地址
3. `% access_size`
4. fault 类型是否为 `LOAD_ADDR_MISALIGNED` / `STORE_ADDR_MISALIGNED`

### 9.5 调试流水问题时，建议沿链路插桩

本次比较有效的插桩路径是：

```text
LSQUnit::loadDoSendRequest()
-> LSQUnit::executeLoadPipeSx()
-> IEW::readyToFinish()
-> IEW::writebackInsts()
-> Commit::markCompletedInsts()
```

并只针对特定 `seqNum` 打印，能明显减少噪音。

## 10. 结论

本次问题的本质是：

**工作负载调试路径中，将 `uint32_t` 对齐语义的数据误用为 `uint64_t` 直接解引用访问，导致 `ld` 访问 8 字节未对齐地址，从而在 gem5 中触发 misaligned fault，最终表现为 Commit stuck。**

修复方式应集中在 workload/helper 的使用方式上，而不是修改 gem5 的对齐检查逻辑。

