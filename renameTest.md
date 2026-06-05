# renameTest 验证指南

## 目的

用 `renameTest` 的最小 APU 序列检查 `src/cpu/o3/rename.cc` 中 APU 动态 `SB` 语义是否正确。

## 测例结构

测试程序包含 4 组最小序列：

- `APU APU APU`
- `APU APU NON_APU`
- `NON_APU APU NON_APU`
- `APU APU NON_APU APU`

其中 APU 指 `execute_movd_g(0, 0)`，`NON_APU` 指 `volatile` 普通算术/存储操作。

## 运行方式

```bash
./build/RISCV/gem5.opt --outdir=<outdir> --debug-flags=Rename \
  ./configs/apu/xiangshan_apu.py -I 0 --raw-cpt \
  --generic-rv-cpt=./nexus-am/apuApps/renameTest/build/renameTest-rvne-xs.bin \
  --neuron-config=./configs/apu/neuron_latency.json \
  --serialize-before-mode=<All|FirstOnly|Xuantie> \
  > tmp_<mode> 2>&1
```

注意 `--debug-flags=Rename` 必须放在 `./configs/apu/xiangshan_apu.py` 之前。

## 期望行为

### `All`

- 每条 APU 都应出现 `Serialize before instruction encountered.`
- 连续 APU 块内部会逐条触发，这是正常行为。

### `FirstOnly`

- 只给连续 APU 块的第一条 APU 打 `SB`
- 连续块内后续 APU 不应再触发 `Serialize before instruction encountered.`
- 块尾的 `NON_APU` 不应作为 `FirstOnly` 的触发点

### `Xuantie`

- APU 块第一条是 `SB`
- APU 块后第一条是 `SB`
- 连续块内其余 APU 不应重复触发

## 检查方法

优先看 `Rename` 日志中的这些信息：

- `Processing instruction [sn:...] with PC ...`
- `Serialize before instruction encountered.`
- `Serialize after instruction encountered.`
- `Instruction must be processed by rename. Adding to front of list.`

把日志中的 `sn` 和 `renameTest-rvne-xs.s` 里的 PC 对上，确认触发点落在预期边界上。

## 判定标准

- `All`：每条 APU 都挡住
- `FirstOnly`：每个连续 APU 块只挡第一条
- `Xuantie`：块首和块尾后第一条各挡一次

如果 `FirstOnly` 或 `Xuantie` 在块内多次触发 `Serialize before instruction encountered.`，说明 `rename` 的 APU 状态推进有问题。
