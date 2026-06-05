# APU Data-Move Debug Playbook

## 目的

这份文档总结一次针对 `qemu_instruction_suite.c` 中 APU 数据移动类指令的实际排障过程，目标是让后续智能体能够更快定位类似问题，而不是反复从头试错。

本次问题集中在：

- `run_data_move()` 中的前置测例会在 `test_movd_g()` 之前先触发 fatal
- `MOVD_G` 的非法扩展寄存器类型错误
- `MOVD_WV -> MOVD_G(WVR)` 链路写回地址单位不一致，导致读回全 0

## 适用范围

适用于以下文件附近的 bug：

- `nexus-am/apps/qemuTest/qemu_instruction_suite.c`
- `src/cpu/o3/APUStage.cc`
- `src/cpu/o3/APUFuncUnit.cc`
- `src/cpu/o3/APU.cc`
- `src/cpu/o3/APU.hh`

典型症状：

- `fatal: ... MOVD_G 使用了非法的扩展寄存器类型索引`
- `movd_g` 读回值为 0，但写入路径看起来已经执行
- 某个 `run_case()` 的中间 `printf` 没出现，说明故障发生在更早的测例或 helper 中

## 先验结论

### 1. 不要假设错误发生在当前正在看的测例里

如果 `test_movd_g()` 内部的 `printf("movd_g test x")` 没打印，不代表 `movd_g` 主体有问题。更常见的情况是：

- `run_data_move()` 里更早的 `test_movw_v()/test_movd_v()/reset_quiet()` 已经触发 fatal
- 某个 helper，例如 `read_reg32()/reset_quiet()`，内部间接调用了 `execute_movd_g()`

### 2. `TVR` 是高风险误导项

本次环境中，`TVR` 不需要支持，但测试辅助代码里原本还残留了：

- `test_movw_v()` 中对 `REG_TYPE_TVR`
- `reset_quiet()` 中对 `TVR` 的批量清零
- `read_reg32()` 中 `REG_TYPE_TVR` 的分支

如果 APU 没有实现 `type_id = 13 (TVR)`，任何这些路径都会在真正进入 `test_movd_g()` 之前先炸。

### 3. `MOVD_G` 失败不一定是 `MOVD_G` 本身错

这次的一个关键 bug 是：

- `MOVD_WV` 写 WVR 成功“生成了写回”
- 但 `WbStage` 把最小粒度索引当成了物理寄存器地址
- 导致写回地址错位
- 后续 `MOVD_G(WVR, 63)` 读回全 0

因此要区分：

- `MOVD_G` 译码错误
- `MOVD_G` 读地址错误
- 源寄存器前序写回失败

## 推荐调试步骤

### Step 1: 先确认当前到底跑了哪些 data_move 测例

先看：

```c
static MAYBE_UNUSED void run_data_move(void)
```

不要默认用户只保留了某一个 case。很多时候用户说“我只看 movd_g”，但源码里已经重新打开了整组：

- `movw_v`
- `movd_v`
- `movw_wv`
- `movd_wv`
- `movw_sv`
- `movd_sv`
- `movd_g`
- `movw_so`
- `mova_so`

### Step 2: 判断失败是否发生在目标 case 之前

如果 `test_movd_g()` 中的中间 `printf` 没有出现，优先怀疑：

- `run_data_move()` 中前面的 case 已经失败
- 或 `reset_quiet()` 等 helper 在进入该 case 前先失败

本次就是这个情况。

### Step 3: 对 `MOVD_G` 临时打点时，最少打印三类信息

推荐打点位置：

- `fillInstMetadata()`：打印 `rs1/type_id/moveSrcExt/group`
- `buildReadAddrs()`：打印 `moveSrcExt/moveGroupBase`
- `runMoveFu()`：打印 `ctrl.moveSrcExt/readTypeMask`

建议打印的信息：

```text
rs1=0x...
type_id=...
moveSrcExt=0x...
group=...
moveGroupBase=...
readTypeMask=0x...
```

这样可以快速区分：

- 编码高 32 位是否正确
- `type_id -> ApuExtRegType` 是否映射成功
- 读地址是否按 group 正确展开
- 是否在进入 `runMoveFu()` 前已经损坏

### Step 4: 遇到 `非法扩展寄存器类型索引` 时先看最后一条日志

本次最关键的日志是：

```text
rs1=0x0000000d0000000f
type_id=13
moveSrcExt=0x0
group=15
```

这可以直接推出：

- `type_id=13`
- 即 `REG_TYPE_TVR`
- gem5 当前没有把它映射到合法的 `ApuExtRegType`
- 所以错误不是 `WVR/NSR/RPR`，而是前置 `TVR` 路径

这一步可以避免把时间浪费在 `movd_g` 主体上。

### Step 5: 如果 `MOVD_G(WVR)` 读回 0，回头查 `MOVD_WV` 写回链路

本次日志中：

```text
type_id=0 moveSrcExt=0x1 group=63
moveGroupBase=126
```

说明 `MOVD_G(WVR, 63)` 的读地址本身是对的，应该读取 `wvr[126]` 和 `wvr[127]`。

但测例读回全 0，说明问题更可能出在：

- `MOVD_WV` 没写进去
- 或写回地址单位错了

这时要看：

- `fillInstMetadata()` 里 `primaryWrite` 的单位
- `buildRoundWriteInfo()` 的单位
- `WbStage::tick()` 生成 `ApuExtRegWrite` 时，是否错误地把“最小粒度索引”直接当作“物理寄存器索引”

## 本次实际定位出的两个问题

### 问题 A: `run_data_move()` 早期仍残留 `TVR` 路径

表现：

- 看不到 `movd_g test x`
- fatal 最后日志显示 `type_id=13`

实际来源：

- `test_movw_v()` 中的 `TVR` 子例
- `reset_quiet()` 中 `execute_movd_v(0, type_index(REG_TYPE_TVR, i))`

处理方式：

- 删掉 `test_movw_v()` 中 `TVR` 相关 case
- 删掉 `reset_quiet()` 中对 `TVR` 的清零

注意：

- 即使你已经删掉显式 `TVR` 测例，只要 `reset_quiet()` 还保留 `TVR`，每个 case 开头仍然会炸

### 问题 B: `MOVD_WV` 写回 WVR 时地址单位错误

表现：

- `MOVD_G(WVR, 63)` 的译码和地址展开都正常
- 但读回值为 0

根因：

- `WbStage::tick()` 生成 move 写回时
- 直接把 `in.move.writeInfo.begin/end` 用作寄存器地址
- 但对 `WVR` 来说，这个值是“最小粒度索引”，不是物理寄存器索引

修复方式：

- 根据 `dstType` 先计算 `apuElemsPerReg(dstType)`
- 用 `begin / elemsPerReg` 转回物理寄存器地址
- 再依据 `dataBytes` 和 `apuRegStorageBits(dstType)` 计算实际物理寄存器数量

核心修复位于：

- `src/cpu/o3/APUStage.cc`
- `WbStage::tick()`

## 建议的排障策略模板

当后续智能体再遇到 APU 指令问题时，建议按下面顺序执行：

1. 先确认当前测试入口真实启用了哪些 case。
2. 如果目标 case 的中间日志没出现，先查目标 case 之前的 helper 和前置 case。
3. 对关键指令链路临时加三段式日志：
   - metadata
   - read addr
   - execute input
4. 看到 `type_id` 后，先做人类可读映射，不要直接盯着枚举值。
5. `MOVD_G` 失败时一定检查“前序写回是否真的落到了正确物理寄存器”。
6. 区分两类单位：
   - 依赖分析/最小粒度索引
   - 物理寄存器索引
7. 修完后优先跑最小闭环 case，再放大到整组 `run_data_move()`。

## 本次有价值的经验

- `MOVD_G` 常常只是“读出错误”的最后表现，真正 bug 可能在前一个写指令。
- `reset_quiet()` 这类 helper 可能比单个 test case 更危险，因为它会在所有 case 开头执行。
- 对这种自定义寄存器文件，最容易错的不是功能逻辑，而是“地址单位”和“宽度换算”。
- 当用户明确说某类寄存器不需要支持时，测试和 helper 里所有相关路径都要一起清掉，只删显式 case 不够。

## 后续智能体的执行建议

如果再次接手类似问题，建议先做这两件事：

1. `rg -n "REG_TYPE_TVR|type_index\\(REG_TYPE_TVR|reset_quiet|execute_movd_g\\(" nexus-am/apps/qemuTest/qemu_instruction_suite.c`
2. `rg -n "moveSrcExt|buildReadAddrs|fillInstMetadata|WbStage::tick|apuElemsPerReg|apuRegStorageBits" src/cpu/o3/APUStage.cc src/cpu/o3/APUFuncUnit.cc src/cpu/o3/APU.hh`

这样通常能在几分钟内先把问题归类到：

- unsupported type path
- address expansion bug
- writeback unit mismatch
- test helper contamination

