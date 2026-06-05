# 从 std 环境切换到 AM 环境的方法

本文记录如何把一个原本依赖 `std`/宿主运行时的 benchmark，改造成可以在 `nexus-am/apuApps/benchmark/` 下直接使用 AM 环境构建和运行的版本。

这里的“std 环境”主要指下面这类模式：

- 代码默认认为自己运行在宿主机或类 Linux 环境
- 通过普通 `FILE *` / `fopen` / `fread` / `fseek` 访问文件
- 通过 `stdio` 的 `putchar` / `stdout` 输出
- 通过原始 `run.sh` + 本机工具链 + QEMU/plugin 路径进行构建和运行

这里的“AM 环境”主要指下面这类模式：

- 使用 `nexus-am` 自身的工具链和链接脚本构建
- 程序运行在 AM 提供的执行环境中
- 输入、权重、golden 等资源通过 `.incbin` 内嵌进镜像
- 文件访问由 benchmark 目录下的兼容层接管

## 1. 总体思路

切换时建议坚持一个原则：

- 尽量不要一上来重写算法主体

更稳妥的做法是：

1. 先保留原来的算法逻辑
2. 把“运行时依赖”从宿主机替换成 AM 兼容层
3. 把“外部文件输入”替换成“镜像内嵌资源”
4. 最后再处理统一测试框架和 golden 校验

也就是说，第一阶段优先解决“能在 AM 下编译和跑起来”，而不是“先把结构改漂亮”。

## 2. 需要复用的公共基础设施

AM 迁移时，不要每个 benchmark 自己造一套兼容层。当前公共基础设施已经放在：

- `nexus-am/apuApps/benchmark/include/am_resource.h`
- `nexus-am/apuApps/benchmark/include/am_compat.h`
- `nexus-am/apuApps/benchmark/am_runtime.c`

它们的职责分别是：

- `am_resource.h`
  - 定义资源表项
  - 提供 `benchmark_find_resource()` 的声明
- `am_compat.h`
  - 把 `fopen/fread/fseek/ftell/fprintf/perror/calloc/exit` 等接口重定向到 benchmark 兼容实现
  - 提供 `stderr/stdout/putchar` 的 AM 兼容处理
- `am_runtime.c`
  - 实现内嵌资源访问
  - 实现“虚拟文件”
  - 让原有代码中的大部分文件接口不必大改

因此，迁移 benchmark 时应尽量接入这套共用层，而不是再引入新的 runtime。

## 3. 目录级改造步骤

下面按推荐顺序描述迁移步骤。

### 3.1 改 Makefile

目标是让 benchmark 不再依赖宿主运行脚本中的 clang/qemu/plugin 路径，而是能在 `benchmark/<case>/Makefile` 中直接构建。

可以参考这些目录：

- `nexus-am/apuApps/benchmark/ssa_384/Makefile`
- `nexus-am/apuApps/benchmark/spikformer_sps_384/Makefile`

Makefile 至少要具备下面这些点：

- 固定 `AM_HOME` 和 `GEM5_HOME`
- 固定 `CC/LD/OBJCOPY/OBJDUMP`
- 固定 `CFLAGS/INCLUDES/DEFINES/ARCH_FLAG/LDFLAGS`
- 链接：
  - `$(AM_HOME)/am/build/am-rvne-xs.a`
  - `$(AM_HOME)/libs/klib/build/klib-rvne-xs.a`
  - `$(GEM5_HOME)/util/m5/build/riscv/out/libm5.a`
- 明确把本 benchmark 的 `resource_table.c`、`resources.S`、`putchar_shim.c`、以及公共 `../am_runtime.c` 编进来

建议遵守这个构建链：

- `SRC -> OBJS -> ELF -> BIN/ASM`

这样后续排查链接和资源问题会比较直接。

### 3.2 把运行时资源改成内嵌

AM 环境没有宿主文件系统，所以原来代码里用到的：

- 输入 `.bin`
- 权重 `.bin`
- golden `.bin`
- 必要的文本资源

都要改为镜像内嵌。

通常需要新增两个文件：

- `resources.S`
- `resource_table.c`

#### `resources.S` 的职责

用 `.incbin` 把资源打进镜像，例如：

```asm
.section .rodata

.global demo_input_begin, demo_input_end
demo_input_begin:
.incbin "data/input/foo.bin"
demo_input_end:
```

注意事项：

- `.incbin` 路径应相对当前 benchmark 目录书写
- 不要写成宿主绝对路径
- 以 `ssa_384/resources.S` 的写法为准

#### `resource_table.c` 的职责

建立“文件名字符串 -> 资源地址范围”的映射，例如：

```c
static const BenchmarkResource resources[] = {
    {"data/input/foo.bin", demo_input_begin, demo_input_end},
    {"data/golden/bar.bin", demo_golden_begin, demo_golden_end},
};
```

这样原算法里如果仍然调用：

```c
fopen("data/input/foo.bin", "rb");
```

兼容层就能把它导向镜像中的那段内存，而不是真的去找宿主文件。

### 3.3 头文件从 `std_compat` 切到 `am_compat`

这是最关键的一步。

原先很多 benchmark 会在源码里包含：

- `../include/std_compat.h`

迁移到 AM 后，应改为：

- `../include/am_compat.h`

典型需要排查的文件包括：

- `main.c`
- `data.h`
- `utils.c`
- `weightUtils.c`
- `rvne_lib.c`
- `spikformer_function.c`

如果某个 benchmark 目录下面自己还有一层 `include/std_compat.h` 包装，也要确认它是否还需要保留。通常：

- 如果已经全量迁移到 AM，可以不再继续依赖这层 `std` 包装

### 3.4 修正输出接口

很多旧代码会通过下面这些方式输出：

- `putchar(...)`
- `stdout`
- `putc`

在 AM 环境里，最稳妥的办法是提供一个 `_putchar` shim，并最终调用：

- `_putc(ch)`

可参考：

- `nexus-am/apuApps/benchmark/ssa_384/src/putchar_shim.c`
- `nexus-am/apuApps/benchmark/spikformer_sps_384/src/putchar_shim.c`

推荐实现：

```c
#include <am.h>

void _putchar(char ch)
{
    _putc(ch);
}
```

如果这里仍然保留：

```c
#include <stdio.h>
putchar(...)
```

就很容易在链接阶段遇到 `stdout` / `putc` 未定义的问题。

### 3.5 处理“只在宿主环境成立”的代码路径

虽然 `am_compat.h` 会帮忙托管一大批 C 标准库风格接口，但仍然有几类代码需要人工判断。

#### 一类：调试性写文件

例如：

- 中间结果 dump 到磁盘
- 将算子输出保存到 `*.bin`

在 AM 环境中，这种代码虽然有时还能通过“虚拟文件”继续工作，但它通常已经不适合作为正式执行路径。

建议做法：

- 保留函数，但不要让 benchmark 主流程依赖这些中间文件
- 如果只是 debug 功能，可以保留但不在主路径使用

#### 二类：先写文件再读文件的流程

这是 AM 迁移里最不稳定的一类。

例如：

- 先把中间结果写到 `A.bin`
- 再从 `A.bin` 读回来继续计算

这类逻辑说明原算法链路仍带有明显的“宿主调试流程”痕迹。建议尽量改成：

- 同一进程内纯内存传递

如果不先去掉这种中间态文件依赖，后续接统一测试框架时会很痛苦。

### 3.6 处理 `exit` / 错误退出

切换到 `am_compat.h` 后，`exit(code)` 会被重定向到：

- `_halt(code)`

因此：

- 普通错误退出逻辑通常可以保留
- 但需要确认代码中没有依赖宿主进程清理副作用的行为

对于 benchmark 来说，这通常是可接受的。

## 4. 一个推荐的最小迁移清单

如果你要迁移一个新的 benchmark，建议至少完成下面这些检查项。

### 必做项

- Makefile 改成 AM 版本
- 引入 `../am_runtime.c`
- 新增 `resources.S`
- 新增 `resource_table.c`
- 源文件中的 `std_compat.h` 改为 `am_compat.h`
- 新增或修正 `putchar_shim.c`
- 保证输入/权重/golden 都能通过 `fopen("相对路径", "rb")` 读到

### 强烈建议项

- 去掉主路径中的“写文件再读回来”
- 去掉强依赖宿主 shell 路径的脚本假设
- 明确哪些文件是 debug-only，哪些文件是 benchmark 主流程必须项

## 5. 迁移后的验证方法

建议按下面顺序验证。

### 5.1 先做目录级编译验证

进入 benchmark 目录执行：

```bash
make -j$(nproc)
```

如果失败，优先检查：

1. `resources.S` 的 `.incbin` 路径是否写对
2. 是否还有 `stdio` 风格的 `_putchar` 实现残留
3. 是否漏编了 `resource_table.c` / `../am_runtime.c`
4. 是否仍然包含 `std_compat.h`

### 5.2 再做产物检查

确认下面文件存在：

- `build/<case>-rvne-xs.elf`
- `build/<case>-rvne-xs.bin`
- `build/<case>-rvne-xs.s`

### 5.3 最后再接 gem5 / scheduler

不要一开始就把问题扩大到 gem5。

更推荐：

1. 先让 benchmark 自己 clean build 成功
2. 再接统一 harness
3. 最后再纳入 `sim_scheduler.py`

## 6. 以 `spikformer_sps_384` 为例的经验总结

这次迁移暴露出的两个高频坑很值得记下来。

### 坑 1：`resources.S` 路径写成宿主布局

错误示例：

```asm
.incbin "benchmark/spikformer_sps_384/data/input/xxx.bin"
```

正确思路是：

- 以 benchmark 自己目录为相对基准

正确示例：

```asm
.incbin "data/input/xxx.bin"
```

### 坑 2：`putchar_shim.c` 仍走 `stdio`

错误示例：

```c
#include <stdio.h>
putchar(...)
```

这会把链接拉回宿主运行时。

正确示例：

```c
#include <am.h>
_putc(...)
```

## 7. 推荐的迁移顺序

如果后面还要继续迁移其他 benchmark，推荐固定采用下面的顺序：

1. 复制一个已完成 AM 迁移的 Makefile 模板
2. 补齐 `resources.S` 和 `resource_table.c`
3. 把源码头切到 `am_compat.h`
4. 修正 `_putchar` shim
5. 让 benchmark 本目录 `make` 通过
6. 再进入统一测试框架改造

不要反过来。

原因很简单：

- 如果 AM 运行时都还没站稳，统一测试框架只会把问题包得更深

## 8. 结论

从 `std` 环境切到 AM 环境，本质上不是“改算法”，而是把 benchmark 的外部依赖抽走，替换成：

- AM 工具链
- 内嵌资源
- 统一兼容运行时

如果按本文顺序做，绝大多数 benchmark 都可以在不大改算法核心的前提下完成迁移。

后续再做统一测试框架改造时，工作量也会明显更可控。
