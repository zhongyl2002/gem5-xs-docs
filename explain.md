# `buildReadAddrs()` 逐段拆解说明

先给一句总览：`buildReadAddrs()` 的作用是，把一条已经解码好的 APU 指令 `inst`，结合“当前是第几轮 `roundIdx`”以及“这一轮对应的写窗口起点 `roundWriteBegin` / 大小 `roundWriteCount`”，翻译成一个 `ApuReadAddrBundle`。这个 bundle 后面会直接送给 `ApuExtRegFile::read()`，决定“这一轮到底从哪些寄存器文件读、从哪里开始读”。

下面按代码顺序、以“连续简单赋值 / 简单分支”为粒度拆。

---

## 0. 函数开头：先造一个默认的读地址包

### `1046: ApuReadAddrBundle addrs;`
创建一个局部变量 `addrs`。

此时里面所有地址字段都还是结构体默认值，基本都是 0，`valid=false`。

### `1047: addrs.valid = true;`
把这个读请求标成有效。

注意：后面的 `ApuExtRegFile::read()` 实际上并**不检查**这个 `valid` 位，它更像是流水线里给别的逻辑看的“这是个合法 bundle”。

### `1048: addrs.readMask = buildReadDataMask(inst);`
先根据指令类型算出“要读哪些东西”。

这一步非常关键：后面 switch 里虽然会填很多地址字段，但真正会不会去读，是由 `readMask` 决定的。

比如：
- `readMask` 有 `Wvr`，才会用 `wvrAddr` 去读 WVR。
- `readMask` 有 `Ncr`，才会用 `ncrAddr` 去读 NCR。
- `readMask` 有 `Dma`，才会用 `dmaAddr` 去读 SPM/DMA 数据。

---

## 1. 预先拆出几组常用中间量

### `1050: roundBase32 = roundIdx * ApuLaneCount`
因为 `ApuLaneCount = 32`，所以这里是在算“第 `roundIdx` 轮对应的 32 元素窗口起点”。

典型含义是：
- 第 0 轮 -> 基址 0
- 第 1 轮 -> 基址 32
- 第 2 轮 -> 基址 64

这个量主要给那些“每轮处理 32 个元素”的指令用，比如 `UPDA` / `CLRA_NS` / `CLRA_V`。

### `1051: rs1Low = inst.rs1 低 32 位`
把 `rs1` 的低半部分拿出来。

### `1052: rs1High = inst.rs1 高 32 位`
把 `rs1` 的高半部分拿出来。

### `1053: rs2Low = inst.rs2 低 32 位`
把 `rs2` 的低半部分拿出来。

这里的设计说明一个事实：很多 APU 指令把 `rs1` / `rs2` 当成“编码后的地址参数包”，高 32 位和低 32 位经常有不同语义。

---

# 2. switch 主体：按指令类型填地址

---

## 2.1 `LA_WV` / `LA_SV`

### `1056-1059`
```cpp
addrs.dmaAddr = inst.rs1低32位;
```

意思很直接：

这两类 load 指令要从 DMA/SPM 空间里读数据，起始地址就放在 `rs1` 低 32 位里。

配合前面的 `readMask`：
- `LA_WV`
- `LA_SV`

都会让 `readMask` 包含 `Dma`，所以后面的 `regFile.read()` 会真的去读 `spm[dmaAddr + i]`。

---

## 2.2 `MOVD_G`：从“某种扩展寄存器”搬到 GPR

这是第一个比较像“分派器”的 case。

### `1060: case ApuInstType::MOVD_G:`
说明当前指令是“从扩展寄存器读，回 CPU/GPR”。

### `1061: switch (inst.moveSrcExt)`
这里不是按 opcode 再分，而是按“源扩展寄存器类型”分。

也就是：这条 move 指令到底是从 WVR / SVR / SOR / NCR / ... 里的哪一种读。

下面每个分支本质都在做一件事：

> 把 `inst.rs1` 里的索引，写到对应的地址字段里。

#### `WVR`
`addrs.moveWvrAddr = rs1Low;`

表示：如果源是 WVR，就从 `moveWvrAddr` 开始读。

#### `SVR`
`addrs.moveSvrAddr = rs1Low;`

#### `SOR`
`addrs.moveSorAddr = rs1Low;`

#### `NCR`
`addrs.ncrAddr = rs1Low;`

#### `NVR`
`addrs.nvrAddr = rs1Low;`

#### `NSR`
`addrs.nsrAddr = rs1Low;`

#### `NPR`
`addrs.nprAddr = rs1Low;`

#### `NTR`
`addrs.moveNtrAddr = rs1Low;`

#### `default`
`addrs.vtrAddr = inst.rs1 & 0x1;`

这个默认分支其实是在处理标量配置寄存器那一类，比如 `VTR/RPR/LPR/RVR/RCR`。

它们在这个设计里都复用 `vtrAddr` 作为基址，而且这些寄存器只有 2 个标量槽位，所以这里只取最低 1 bit，范围自然就是 0 或 1。

---

## 2.3 `MOVW_SO`

### `1091-1094`
```cpp
addrs.moveSorAddr = rs1Low;
addrs.sorAddr = addrs.moveSorAddr;
```

这里连续赋值有两个层次：

1. `moveSorAddr = rs1Low`

   表示真正供 move 读路径使用的 SOR 起始地址。

2. `sorAddr = moveSorAddr`

   只是把同一个地址再抄一份到 `sorAddr`。

从当前代码看，真正被 `regFile.read()` 消费的是 `moveSorAddr`，`sorAddr` 在读路径里没有被实际用到。

---

## 2.4 `MOVA_SO`

### `1095-1098`
```cpp
addrs.moveSorAddr = 0;
addrs.sorAddr = 0;
```

表示：这条指令从 SOR 的 0 号位置开始读，也就是整块搬。

和上一个 case 对称，只不过这里地址不是来自 `rs1`，而是固定为 0。

---

## 2.5 `MAC_NS`

### `1099-1102`
```cpp
addrs.nsrAddr = rs2Low * 8;
addrs.nsrParallelism = 0;
```

两层意思：

1. `nsrAddr = rs2Low * 8`

   说明 `rs2Low` 不是最终的“最小粒度地址”，而是一个逻辑索引；乘 8 后才得到实际 NSR 读起点。

   因为这条指令一次会消费 8 个 neuron state 字节。

2. `nsrParallelism = 0`

   这是额外带出去的“并行模式/窗口模式”信息。

   但要注意：**当前 `ApuExtRegFile::read()` 根本不使用这个字段**，它只是被填出来了。

---

## 2.6 `ACCH`

### `1103-1110`
```cpp
addrs.wvrAddr = rs1High;
addrs.svrAddr = rs1Low;
addrs.ncrAddr = roundWriteBegin;
addrs.ncrParallelism = 0;
addrs.xbarNtrAddr = 0;
addrs.vtrAddr = 0;
```

逐项看：

- `wvrAddr = rs1High`

  WVR 的基地址来自 `rs1` 高 32 位。

- `svrAddr = rs1Low`

  SVR 的基地址来自 `rs1` 低 32 位。

- `ncrAddr = roundWriteBegin`

  当前轮要读取/关联的 NCR 窗口，从本轮写窗口起点开始。

  这说明这类 ACC 指令的读地址和“当前 round 的写目标区间”是绑定的。

- `ncrParallelism = 0`

  表示单组模式。

- `xbarNtrAddr = 0`
- `vtrAddr = 0`

  都是把一些辅助寄存器地址固定到 0。

  不过当前实现里 `xbarNtrAddr` 实际不会被读路径用到，因为没有对应 mask 被置位。

---

## 2.7 `ACCA`

### `1111-1118`
和 `ACCH` 基本一样，只是：

```cpp
addrs.svrAddr = rs1Low * 4;
```

也就是说 `ACCA` 把 `rs1Low` 当成“组号”，实际 SVR 起点要乘 4。

其余 NCR / VTR / XBAR NTR 的处理模式不变。

---

## 2.8 `ACCAE`

### `1119-1126`
模式继续类似，但缩放更大：

```cpp
addrs.wvrAddr = rs1High * 32;
addrs.svrAddr = rs1Low * 4;
```

说明它访问的是更大块的 WVR 区域。

其他字段仍然是：
- `ncrAddr = roundWriteBegin`
- `ncrParallelism = 0`
- `xbarNtrAddr = 0`
- `vtrAddr = 0`

---

## 2.9 `ACCE`

### `1127-1134`
和前面同模板，只是：

```cpp
addrs.svrAddr = rs1Low * 2;
```

说明它读取的 SVR 块大小/步长比 `ACCA` 小。

---

## 2.10 `ACCMW`

### `1135-1140`
```cpp
addrs.wvrAddr = 0;
addrs.svrAddr = rs1Low * 4;
addrs.ncrAddr = roundWriteBegin;
addrs.vtrAddr = 0;
```

特点是：
- WVR 基址直接固定为 0
- SVR 基址按 `rs1Low * 4`
- NCR 仍绑定当前 round 的写窗口

相比前面的 ACCH/ACCA 系列，少了显式设置 `ncrParallelism` 和 `xbarNtrAddr`。

---

## 2.11 `ACCMWE`

### `1141-1146`
和 `ACCMW` 完全同模板，只是：

```cpp
addrs.svrAddr = rs1Low * 2;
```

---

## 2.12 `ACCXC`

### `1147-1150`
```cpp
addrs.ncrAddr = roundWriteBegin;
addrs.vtrAddr = 0;
```

这个 case 最简洁。

说明它的重点不是从 WVR/SVR 取基址，而是直接围绕当前 round 的 NCR 窗口工作。

---

## 2.13 `ACCMSE`

### `1151-1156`
```cpp
addrs.wvrAddr = rs1High * 16;
addrs.svrAddr = 0;
addrs.ncrAddr = roundWriteBegin;
addrs.vtrAddr = 0;
```

含义：
- WVR 从 `rs1High * 16` 开始
- SVR 固定从 0 开始
- NCR 仍然从本轮窗口起点开始

---

## 2.14 `ACCM`

### `1157-1164`
这是第一个明显依赖 `roundIdx` 的 ACC 类 case：

```cpp
addrs.wvrAddr = roundIdx * 32;
addrs.svrAddr = roundIdx * 8;
addrs.ncrAddr = roundWriteBegin;
addrs.ncrParallelism = 0;
addrs.xbarNtrAddr = 0;
addrs.vtrAddr = 0;
```

这里的意思是：

这条指令每一轮不是从固定的 `rs1` 派生地址读，而是随着轮次推进，在 WVR/SVR 中滑动窗口。

- 第 0 轮：WVR 从 0，SVR 从 0
- 第 1 轮：WVR 从 32，SVR 从 8
- 第 2 轮：WVR 从 64，SVR 从 16

NCR 仍然跟本轮写窗口 `roundWriteBegin` 对齐。

---

## 2.15 `DOTH`

### `1165-1172`
```cpp
addrs.wvrAddr = rs1High * 4;
addrs.svrAddr = rs1Low / 32;
addrs.ncrAddr = roundWriteBegin;
addrs.ncrParallelism = 0;
addrs.xbarNtrAddr = 0;
addrs.vtrAddr = 0;
```

和 ACC 类很像，只是地址换算不同：

- `wvrAddr = rs1High * 4`
- `svrAddr = rs1Low / 32`

这里 `svrAddr` 用的是“除以 32”，表示把 `rs1Low` 当成更细粒度偏移，再折算成 SVR 组基址。

---

## 2.16 `DOTA`

### `1173-1180`
仍然是同模板，只是 WVR 缩放换成：

```cpp
addrs.wvrAddr = rs1High * 16;
```

---

## 2.17 `DOTAE`

### `1181-1188`
和 `DOTA` 一样，但 WVR 基址变成：

```cpp
addrs.wvrAddr = rs1High * 32;
```

---

## 2.18 `UPDS`

### `1189-1202`
这是神经元阵列 update 指令的第一种模式。

```cpp
addrs.ncrAddr = roundWriteBegin;
addrs.nvrAddr = roundWriteBegin;
addrs.nsrAddr = roundWriteBegin;
addrs.nprAddr = roundWriteBegin;
addrs.ncrParallelism = 0;
addrs.nvrParallelism = 0;
addrs.nsrParallelism = 0;
addrs.nprParallelism = 0;
addrs.sorAddr = roundWriteBegin / 32;
addrs.moveSorAddr = addrs.sorAddr;
addrs.naNtrAddr = 0;
addrs.vtrAddr = 0;
```

这段特别有代表性，可以拆成三层：

### 第一层：四个 neuron state SRAM 同步对齐
`NCR/NVR/NSR/NPR` 全都从同一个 `roundWriteBegin` 开始。

意思是这一轮对神经元状态的读取，是按统一窗口对齐的。

### 第二层：并行度都设成 0
表示这是单组/单窗口模式。

同样，当前 `regFile.read()` 并不实际用这些 parallelism 字段。

### 第三层：SOR 地址按 `/32` 折算
`sorAddr = roundWriteBegin / 32`

说明 SOR 的寻址粒度比 NCR/NVR/NSR/NPR 粗一个 32 倍的尺度。

然后：
`moveSorAddr = sorAddr`

表示真正读 SOR 时走 move 路径用的那个地址，也取同样的组号。

最后：
- `naNtrAddr = 0`
- `vtrAddr = 0`

作为固定辅助地址。

---

## 2.19 `UPDG`

### `1203-1216`
和 `UPDS` 几乎完全相同。

唯一实质区别是：

```cpp
addrs.ncrParallelism = 1;
addrs.nvrParallelism = 1;
addrs.nsrParallelism = 1;
addrs.nprParallelism = 1;
```

也就是把四类状态寄存器都切到“并行模式 1”。

地址本身没有变。

---

## 2.20 `UPDA`

### `1217-1230`
这是 update-all 风格，和前两个最大的区别是不用 `roundWriteBegin`，而直接用 `roundBase32`：

```cpp
addrs.ncrAddr = roundBase32;
addrs.nvrAddr = roundBase32;
addrs.nsrAddr = roundBase32;
addrs.nprAddr = roundBase32;
...
addrs.sorAddr = roundBase32 / 32;
addrs.moveSorAddr = addrs.sorAddr;
```

意思是：
- 每轮固定处理 32 个元素
- 第 `roundIdx` 轮的窗口基址就是 `roundIdx * 32`

因此：
- round 0 -> 0
- round 1 -> 32
- round 2 -> 64

这和 `roundWindowForInst()` 给 `UPDA` 生成窗口的方式是严格一致的。

---

## 2.21 `CLRS_NS`

### `1231-1234`
```cpp
addrs.nsrAddr = roundWriteBegin;
addrs.nsrParallelism = 0;
```

这类 clear 指令只关心 NSR。

而且是当前窗口、单组模式。

---

## 2.22 `CLRG_NS`

### `1235-1238`
和 `CLRS_NS` 完全一样，只是：

```cpp
addrs.nsrParallelism = 1;
```

也就是并行模式不同。

---

## 2.23 `CLRA_NS`

### `1239-1242`
```cpp
addrs.nsrAddr = roundBase32;
addrs.nsrParallelism = 1;
```

和 `UPDA` 那类“全量多轮”模式一致：

每轮按 `roundIdx * 32` 滑动 NSR 窗口。

---

## 2.24 `CLRA_V`

### `1243-1252`
```cpp
addrs.ncrAddr = roundBase32;
addrs.nvrAddr = roundBase32;
addrs.nsrAddr = roundBase32;
addrs.nprAddr = roundBase32;
addrs.ncrParallelism = 1;
addrs.nvrParallelism = 1;
addrs.nsrParallelism = 1;
addrs.nprParallelism = 1;
```

这可以看成是 `UPDA` 的“无 SOR 版本”：
- 四类神经元状态窗口都按 `roundBase32` 对齐
- 并行模式全部为 1
- 但这里不需要去取 `SOR`

---

## 2.25 `SDOT`

### `1253-1256`
```cpp
addrs.wvrAddr = (inst.rs1 >> 2) & 0x7f;
addrs.svrAddr = 0;
```

这里 WVR 地址的编码方式很特别：
- 先右移 2 位
- 再取 7 bit

说明 `rs1` 里塞的是一个压缩编码后的 WVR 索引。

而 `svrAddr = 0` 表示 LLM 路径下 SVR 总是从头开始读。

---

## 2.26 `default`

### `1257-1258`
什么都不做。

也就是如果某条指令没被显式处理，就保留前面初始化后的字段值。

---

# 3. 函数结尾

### `1261: return addrs;`
把整理好的地址 bundle 返回给调用者。

调用链是：

1. `roundWindowForInst(...)` 算当前轮窗口
2. `buildReadAddrs(...)` 生成地址
3. `regFile.read(addrs)` 真正取数

---

# 4. 这整个函数最核心的功能，可以压缩成三句话

1. **先定“读什么”**：`readMask = buildReadDataMask(inst)`
2. **再定“从哪读”**：按 `instType` 把 `rs1/rs2/roundIdx/roundWriteBegin` 翻译成各寄存器文件的起始地址
3. **必要时带上“轮次窗口信息”**：尤其是 `roundBase32` 和 `roundWriteBegin`

---

# 5. 两个很重要的观察

## 观察 1：`roundWriteCount` 传进来了，但这个函数里根本没用
它在 `buildReadAddrs()` 中完全未参与任何地址计算。

它的作用更多是在后续执行控制里用，比如 `fillExeCtrl()`。

## 观察 2：有些字段会被填，但当前读路径并不消费
例如：
- `sorAddr`
- `ncrParallelism/nvrParallelism/nsrParallelism/nprParallelism`
- `xbarNtrAddr/naNtrAddr`

这些字段现在更像是“为后续设计预留”或者“给别的阶段看的辅助信息”，因为 `ApuExtRegFile::read()` 真正依赖的是 `readMask + 对应地址字段`。
