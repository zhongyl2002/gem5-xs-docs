# 限制测例生成到 RV64G 的处理记录

> 目标：在生成 `nexus-am/apps/qemuTest` 测例时，避免引入 `RV64G` 之外的指令，防止生成出的程序包含 `src/arch/riscv/isa/decoder.isa` 不能稳定处理的指令。

## 背景

这次问题的根因不是 APU 扩展指令本身，而是**测试程序外围代码和运行时初始化代码**被编译器按当前 `-march` 自动生成为了额外指令。

当前 `qemuTest` 的构建参数里有：

- [nexus-am/apps/qemuTest/Makefile](/root/gem5-xs/nexus-am/apps/qemuTest/Makefile:28): `CFLAGS += -march=rv64gc`

这里的 `rv64gc` 会允许编译器和底层库自由使用：

- `C` 压缩指令
- `F/D` 浮点相关指令
- `M/A` 扩展中的常见指令
- CSR/FENCE 等运行时初始化中容易出现的指令

而生成出的反汇编里，已经能直接看到这些指令。例如：

- [nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt](/root/gem5-xs/nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt:7): `4081  li ra,0`，这是压缩指令编码
- [nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt](/root/gem5-xs/nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt:42): `fmv.w.x ft0,zero`
- [nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt](/root/gem5-xs/nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt:79): `csrr t4,mhartid`
- [nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt](/root/gem5-xs/nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt:80): `mul t5,t3,t4`
- 后文还能看到大量 `fld`、`fsd`、`fmul.d`、`fadd.d`、`fdiv.d`

如果后续流程假设“测例只包含 decoder 能处理的常规整数指令 + APU 自定义 `.insn` 指令”，那么这些自动引入的额外指令会成为不稳定来源。

## 这次处理的核心结论

要把测例生成流程限制到“安全子集”，需要同时控制三件事：

1. **编译选项不能继续放宽到 `rv64gc` 这类会自动引入额外指令的集合。**
2. **测试代码自身不能无意间触发编译器插入浮点、压缩或其他额外扩展指令。**
3. **生成产物必须做反汇编审计，不能只看 C 源码。**

## 推荐处理流程

### 1. 先从 `-march` 收紧指令集

首要动作是检查：

- [nexus-am/apps/qemuTest/Makefile](/root/gem5-xs/nexus-am/apps/qemuTest/Makefile:28)

本次经验里，`-march=rv64gc` 是最明显的风险源。后续如果目标是“避免 RV64G 以外指令”，应优先把这里收紧到**真正希望允许的 ISA 子集**，而不是继续使用 `gc`。

实践原则：

- 不要使用 `rv64gc`
- 不要默认带上压缩扩展 `c`
- 如果流程并不依赖浮点，避免显式或隐式允许 `f/d`
- 如果只想保留基础整数路径，应把 `-march` 改成更窄的集合，再重新生成产物验证

这里需要注意一点：`RV64G` 标准上本身包含 `IMAFD_Zicsr_Zifencei`，**不包含 `C`**。因此如果我们的真实目标是“不要产生 decoder 当前流程不想处理的附加指令”，那实际约束更接近：

- 至少先去掉 `C`
- 如果 decoder 当前路径对浮点也不稳定，还需要进一步比 `RV64G` 更严格

换句话说，文档标题里说“限制到 RV64G”，但工程上真正该做的是：**以 decoder 当前可稳定处理的指令集合为准，而不是只看 ISA 名字。**

### 2. 审查测试代码是否触发编译器生成附加指令

虽然 [nexus-am/apps/qemuTest/qemu_instruction_suite.c](/root/gem5-xs/nexus-am/apps/qemuTest/qemu_instruction_suite.c:1) 主体在使用 APU 扩展辅助函数，但最终产物里出现的大量浮点和压缩指令说明：

- 不只是手写 `.insn` 会决定最终指令流
- 启动代码、库代码、编译器优化、寄存器清零逻辑都会注入额外指令

处理时应重点排查：

- 是否链接了会初始化 FPU 状态的启动代码
- 是否有 `double`、`float`、64 位除法/复杂算术触发运行库 helper
- 是否因为 `-O2` 和 `-march=rv64gc` 组合而自动使用压缩指令
- 是否来自 `am` / `klib` / 启动文件，而不是 `qemu_instruction_suite.c` 本体

结论是：**不能只修改测试函数本身，必须连同构建参数和链接后的最终反汇编一起看。**

### 3. 以反汇编结果作为最终验收依据

这次最有效的证据来自：

- [nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt](/root/gem5-xs/nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt:1)

建议每次修改后都重新检查反汇编，重点搜索这些高风险模式：

- `c.` 或 16-bit 压缩编码痕迹
- `fmv` `fld` `fsd` `fadd` `fmul` `fdiv`
- `csrr` `csrw` `csr*`
- `fence` `fence.i`
- `amo*` `lr.*` `sc.*`
- 任何不是预期整数指令或 APU `.insn` 的条目

可直接使用类似搜索：

```bash
rg -n "fmv|fld|fsd|fadd|fmul|fdiv|csrr|csrw|fence|amo|lr\\.|sc\\." \
  nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt
```

如果要检查压缩指令，也要留意反汇编中类似下面这种 16 位编码特征：

- `4081`
- `4781`
- `0785`

它们虽然未必都显示成 `c.xxx` 助记符，但本质上已经是压缩编码。

## 如何确认某条指令是不是 `decoder.isa` 路径问题

仓库里已经有一个现成脚本：

- [find_riscv_decoder_entry.py](/root/gem5-xs/find_riscv_decoder_entry.py:1)

它的作用是：

- 读取 `src/arch/riscv/isa/bitfields.isa`
- 解析 [src/arch/riscv/isa/decoder.isa](/root/gem5-xs/src/arch/riscv/isa/decoder.isa:1)
- 对给定机器码逐层走 decode 树
- 找出最终匹配到的 decoder entry

适合在下面两种场景里使用：

1. 反汇编里出现可疑指令，想确认 gem5 侧到底匹配到了哪个 decode entry。
2. 某条机器码执行异常，想判断是“完全没匹配上”还是“匹配到了但语义路径不符合预期”。

使用方式：

```bash
python3 find_riscv_decoder_entry.py 0xf0000053
```

例如，`0xf0000053` 就是本次反汇编里出现的 `fmv.w.x ft0,zero` 编码之一，可用它来核对 `decoder.isa` 里到底走到了哪里。

## 后续 agent 的建议操作顺序

如果其他 agent 继续处理“限制测例只生成安全指令”这个问题，建议按下面顺序执行：

1. 检查 [nexus-am/apps/qemuTest/Makefile](/root/gem5-xs/nexus-am/apps/qemuTest/Makefile:1) 中的 `-march` 是否仍然过宽。
2. 重新构建 `qemuTest`，导出最新反汇编。
3. 在反汇编里搜索浮点、压缩、CSR、AMO、FENCE 等高风险指令。
4. 若发现可疑机器码，用 [find_riscv_decoder_entry.py](/root/gem5-xs/find_riscv_decoder_entry.py:1) 回查 [src/arch/riscv/isa/decoder.isa](/root/gem5-xs/src/arch/riscv/isa/decoder.isa:1)。
5. 只有当**最终反汇编**满足约束时，才认为“限制成功”。

## 这次处理沉淀出的经验

- “C 源码里没写某类指令”不代表最终二进制里没有。
- `-march` 比测试逻辑本身更容易决定最终会不会混入额外 ISA 扩展。
- `decoder.isa` 的问题排查，最好基于“反汇编机器码 + decode entry”双向定位，而不是只看助记符。
- 对这类问题，**最终产物审计**比“感觉应该不会生成”更重要。

## 当前已确认的风险点

- [nexus-am/apps/qemuTest/Makefile](/root/gem5-xs/nexus-am/apps/qemuTest/Makefile:28) 仍是 `-march=rv64gc`
- [nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt](/root/gem5-xs/nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt:7) 开头就已出现压缩指令
- [nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt](/root/gem5-xs/nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt:42) 起出现浮点初始化
- [nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt](/root/gem5-xs/nexus-am/apps/qemuTest/build/qemuTest-rvne-xs.txt:79) 起还能看到 CSR / `mul`

因此，后续如果要真正把测例限制到 decoder 可稳定处理的集合，第一优先级仍然是**收紧构建 ISA 配置并重新验收反汇编**。
