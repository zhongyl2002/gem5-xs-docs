# SCNN Out-of-Memory 修改经验

这份文档总结 `nexus-am/apuApps/benchmark/scnn` 当前为了解决内存相关问题采用的两类修改：

1. 把测试数据通过汇编资源段拼接进 ELF，避免运行时依赖宿主文件系统。
2. 把原本容易压垮栈的大数组搬到堆上，避免栈溢出。

目标是把这套经验复用到其他 benchmark，例如 `spikformer_end2end`。

## 1. SCNN 当前采用的方案总览

### 1.1 把测试数据拼进 ELF

SCNN 通过 [resources.S](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/resources.S:1) 使用 `.incbin` 把资源直接放进 `.rodata`：

```asm
.section .rodata

.global scnn_res_layer_1_bin_begin, scnn_res_layer_1_bin_end
scnn_res_layer_1_bin_begin:
.incbin "data/weights/layer_1.bin"
scnn_res_layer_1_bin_end:
```

当前嵌入了 3 份资源：

- `data/weights/layer_1.bin`
- `data/weights/layer_2.bin`
- `data/samples/inspike-0.txt`

对应的符号在 [resource_table.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/resource_table.c:1) 中注册成名字到内存区间的映射：

```c
static const BenchmarkResource resources[] = {
    {"data/weights/layer_1.bin", scnn_res_layer_1_bin_begin, scnn_res_layer_1_bin_end},
    {"data/weights/layer_2.bin", scnn_res_layer_2_bin_begin, scnn_res_layer_2_bin_end},
    {"data/samples/inspike-0.txt", scnn_res_inspike_0_txt_begin, scnn_res_inspike_0_txt_end},
};
```

构建时，`Makefile` 把 `resources.S` 和 `resource_table.c` 一起编进 ELF，见 [Makefile](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/Makefile:12)：

```make
SRC = src/main.c src/common_scnn.c src/rvne_scnn.c src/utils.c resource_table.c resources.S ../am_runtime.c
```

### 1.2 为什么原来的 `fopen/fread` 还能继续用

SCNN 源码里包含了 [am_compat.h](/root/gem5-xs/nexus-am/apuApps/benchmark/include/am_compat.h:1)。这个头把标准 C 文件接口重定向成 benchmark 自己的实现：

- `fopen -> benchmark_fopen`
- `fread -> benchmark_fread`
- `fseek -> benchmark_fseek`
- `ftell -> benchmark_ftell`

真正的运行时逻辑在 [am_runtime.c](/root/gem5-xs/nexus-am/apuApps/benchmark/am_runtime.c:1)：

- 读模式下先查虚拟文件
- 查不到就调用 `benchmark_find_resource(path)`
- 若命中 `resource_table.c` 里的资源表，就直接返回一段内存视图

所以像 [utils.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/utils.c:126) 这种老代码：

```c
FILE* fp = fopen(filename, "rb");
fseek(fp, 0, SEEK_END);
int filesize = ftell(fp);
fseek(fp, 0, SEEK_SET);
fread(srcArray, sizeof(int), elementCount, fp);
```

即使不改成“裸指针访问”，也可以直接从 ELF 内嵌资源里读数据。

## 2. 栈溢出是怎么规避的

SCNN 的 `main` 里已经把大块工作缓冲区改成了指针，并统一用 `malloc` 申请，见 [src/main.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/main.c:37)。

典型模式如下：

```c
int *common_outspike0 = NULL;
uint64_t *rvne_outspike0 = NULL;
...
common_outspike0 = (int *)malloc((size_t)element_cnt * sizeof(*common_outspike0));
rvne_outspike0 = (uint64_t *)malloc(((size_t)element_cnt / 64) * sizeof(*rvne_outspike0));
```

同时，原本最危险的一类“按最大层尺寸开的大临时状态数组”也从栈上搬到了堆上。源码里保留了注释，方便对照，见 [src/main.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/main.c:198)：

```c
// int common_current[max_alloc_size];
// int common_pre_voltage[max_alloc_size];
// int common_post_voltage[max_alloc_size];
// int rvne_current[max_alloc_size];
// int rvne_pre_voltage[max_alloc_size];
// int rvne_post_voltage[max_alloc_size];
```

现在改成：

```c
common_current = (int *)malloc((size_t)max_alloc_size * sizeof(*common_current));
common_pre_voltage = (int *)malloc((size_t)max_alloc_size * sizeof(*common_pre_voltage));
...
```

并且做了三件重要的收尾工作：

1. 申请后立刻判空，失败则 `goto cleanup`。
2. 对需要清零的缓冲区立刻 `memset`。
3. 在函数尾部统一 `free(...)`，避免泄漏。

这套方式比“在局部作用域里直接定义超大数组”稳健得多，特别适合 `timestep * H * W * C` 这种很容易爆栈的场景。

## 3. SCNN 新增的堆内存生命周期优化

在最新一轮调整中，SCNN 又进一步把“统一申请、最后统一释放”的模式，收紧成了“使用前申请、使用完立即释放”的生命周期管理。对应实现见 [src/main.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/main.c:22)。

### 3.1 为什么还要继续收紧生命周期

虽然“大数组搬到堆上”已经能规避栈溢出，但如果所有中间结果、权重和状态缓冲都在程序一开始就 `malloc`，并一直保留到 `main` 结束，会带来两个问题：

- 峰值堆占用偏大，不同层的临时缓冲会长期同时存在。
- 已经不再使用的堆块不能尽早回收，也就无法验证后续 `malloc` 是否能复用这些释放出来的空间。

因此，这一轮改动的目标变成了：

- 数据在真正使用前才 `malloc`
- 数据在最后一次使用后立刻 `free`
- 即使中途失败，也仍然能通过 `cleanup` 兜底回收

### 3.2 当前 SCNN 的释放策略

SCNN 现在在 [src/main.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/main.c:26) 定义了一个统一宏：

```c
#define FREE_AND_NULL(ptr)    \
    do {                      \
        free(ptr);            \
        (ptr) = NULL;         \
    } while (0)
```

这样做有两个好处：

- 正常路径可以在“某层结束后”立刻释放对应缓冲。
- 指针被置回 `NULL` 后，尾部 `cleanup` 再次回收时不会重复释放。

### 3.3 这次调整后的实际生命周期

当前 `scnn` 的 `main` 中，内存分配和释放顺序已经按层拆开：

1. 输入缓冲 `common_l0_inspike`、`rvne_l0_inspike`
   - 在每个 `sample` 开始时申请。
   - 第一层池化完成后立即释放。

2. 第一层输出 `common_outspike0`、`rvne_outspike0`
   - 在第一层池化开始前申请。
   - 第二层卷积及其验证完成后释放。

3. 第二层卷积输出 `common_outspike1`、`rvne_outspike1`
   - 在第二层卷积开始前申请。
   - 第三层池化完成后释放。

4. 第二层权重 `int_weight1`、`q4_weight1`
   - 在第二层卷积开始前申请并读取。
   - 第二层卷积验证完成后释放。

5. 第二层状态缓冲 `common_current/common_pre_voltage/common_post_voltage`
   与 `rvne_current/rvne_pre_voltage/rvne_post_voltage`
   - 只在第二层卷积前申请。
   - 第二层验证完成后立即释放。

6. 第三层输出 `common_outspike2`、`rvne_outspike2`
   - 在第三层池化开始前申请。
   - 第四层卷积验证完成后释放。

7. 第四层输出 `common_outspike3`、`rvne_outspike3_q4`
   - 在第四层卷积开始前申请。
   - 第四层验证完成后释放。

8. 第四层权重 `int_weight3`、`q4_weight3`、`q8_weight3`
   - 在第四层卷积开始前申请并读取。
   - 第四层卷积验证完成后释放。

9. 第四层状态缓冲
   - 只在第四层卷积前申请。
   - 第四层验证完成后立即释放。

这种安排使得“上一层已经不需要的数据”能尽早归还给堆分配器，减少同一时刻并存的大块缓冲数量。

### 3.4 这次顺手修正的一处容量问题

输入 spike 的位压缩缓冲 `rvne_l0_inspike`，现在已经按 1-bit packed 的实际需求申请：

```c
rvne_l0_inspike = (uint64_t *)malloc((input_element_cnt / 64) *
                                     sizeof(*rvne_l0_inspike));
```

这比“按原始元素数直接申请同样多个 `uint64_t`”更合理，也能明显减少输入缓冲占用的堆空间。

### 3.5 对其他 benchmark 的可复用结论

如果其他 benchmark 也遇到 out-of-memory 或峰值堆占用过高问题，可以直接套用这条经验：

- 不要只满足于“把大数组从栈搬到堆”
- 还要继续检查这些堆对象是否真的需要长期存活
- 按 layer、stage、sample 拆分生命周期
- 让前一阶段释放出来的堆块，有机会被后一阶段的 `malloc` 直接复用

对于串行执行的多层网络，这种“边用边释放”的方式通常比“所有层缓冲一次性全申请”更接近真实需求，也更容易定位堆空间是否足够。

## 4. 可直接复用到其他工程的迁移步骤

下面这套流程基本可以直接套到其他 benchmark。

### 步骤 1：先识别两类高风险对象

优先排查：

- 大输入张量
- 大权重数组
- 大中间激活/脉冲缓冲区
- 按“最大层尺寸”开辟的临时工作区
- `char/int/uint64_t buf[巨量常数]`
- `Type buf[max_alloc_size]`

经验上，只要数组规模和 `T * H * W * C`、`OC * IC * K * K` 同级，就不应该继续放在栈上。

### 步骤 2：把静态测试资源嵌入 ELF

适用于：

- 固定输入样本
- 固定权重
- golden 数据
- label 文件

做法：

1. 新建 `resources.S`
2. 用 `.incbin "相对路径"` 嵌入每个资源
3. 为每个资源导出 `*_begin` / `*_end` 符号
4. 新建或更新 `resource_table.c`
5. 在资源表里把“文件名字符串”映射到 `begin/end`
6. 在 `Makefile` 里把 `resources.S`、`resource_table.c`、`../am_runtime.c` 编进目标

注意：

- 资源表里的名字必须和代码里 `fopen()` 传入的路径完全一致。
- 如果代码里 `snprintf(filename, ..., "data/xxx-%d.bin", i)` 动态生成文件名，那就要把所有会访问到的文件都注册进去，或者改读取逻辑。

### 步骤 3：把大数组从栈迁移到堆

迁移模板：

```c
Type *buf = NULL;
buf = (Type *)malloc((size_t)count * sizeof(*buf));
if (!buf) {
    printf("malloc failed for buf\n");
    ret = -1;
    goto cleanup;
}
memset(buf, 0, (size_t)count * sizeof(*buf));
```

收尾模板：

```c
cleanup:
    free(buf);
    return ret;
```

推荐习惯：

- 所有大缓冲区先统一声明成指针并初始化为 `NULL`
- 所有失败路径都汇总到一个 `cleanup`
- `free(NULL)` 是安全的，所以统一回收最省心

### 步骤 4：优先复用已有 `fopen/fread` 风格代码

如果工程已经 `#include "../include/am_compat.h"`，通常不必把读取逻辑改成“直接访问嵌入符号地址”。

优先保留原有调用：

```c
readIntData(buf, "data/weights/xxx.bin");
```

只需要保证：

- 资源确实被 `.incbin`
- `resource_table.c` 已注册
- 路径字符串严格一致

这样迁移成本最低，也最不容易把业务逻辑一起改坏。

## 5. SCNN 这份实现里值得特别注意的点

### 4.1 资源嵌入目前不是“全量样本”

SCNN 当前只在 [resources.S](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/resources.S:13) 里嵌入了 `inspike-0.txt`。

但 [src/main.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/main.c:246) 里读取输入样本的方式是：

```c
snprintf(filename, sizeof(filename), "data/samples/inspike-%d.txt", sample);
readIntData(common_l0_inspike, filename);
```

这说明：

- 只有在 `sample == 0`，或者 `testSampleNum == 1` 时，当前嵌入资源方案才能完全覆盖读取需求。
- 如果后续工程会循环读取多份样本，必须把全部样本都加进 `resources.S` 和 `resource_table.c`。

### 4.2 `readIntData()` 没有判空

[utils.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/utils.c:126) 里的 `readIntData()` 默认 `fopen` 成功，没有检查 `fp == NULL`。

迁移到其他工程时建议顺手补上：

```c
FILE *fp = fopen(filename, "rb");
if (!fp) {
    printf("open failed: %s\n", filename);
    exit(1);
}
```

这样一旦资源表漏配，能更快定位问题。

### 4.3 输入位压缩缓冲区大小要再确认一次

SCNN 里输入缓冲区有一段：

```c
rvne_l0_inspike =
    (uint64_t *)malloc((size_t)timestep * l0_inheight * l0_inwidth * l0_inchannel *
                       sizeof(*rvne_l0_inspike));
```

如果它存的是 1-bit packed spike，理论上更常见的容量公式会是“元素数 / 64 个 `uint64_t`”。当前实现虽然更保守，但会多占不少堆空间。

迁移时建议区分清楚：

- 原始整型输入：`count * sizeof(int)`
- 1bit 压缩输入：`(count / 64) * sizeof(uint64_t)`，前提是 `count % 64 == 0`

## 6. 给其他工程的最小改造清单

当你要改一个新 benchmark 时，可以直接按下面清单走：

1. 搜索所有大数组定义，先把明显的大对象改成堆分配。
2. 列出运行时需要读取的全部静态文件。
3. 新建 `resources.S`，把这些文件 `.incbin` 进 ELF。
4. 新建 `resource_table.c`，注册所有路径。
5. 确认 `Makefile` 已编入 `resources.S`、`resource_table.c`、`../am_runtime.c`。
6. 确认源码包含 `../include/am_compat.h`。
7. 检查所有 `fopen` 的路径字符串是否和资源表完全一致。
8. 如果文件名是循环生成的，确认循环范围内每个文件都已嵌入。
9. 为所有 `malloc/fopen` 增加失败检查。
10. 跑一次样本，若失败优先检查“路径不一致”和“少嵌资源”。

## 6. 可以直接参考的 SCNN 文件

- 资源嵌入示例：[resources.S](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/resources.S:1)
- 资源注册表示例：[resource_table.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/resource_table.c:1)
- 构建接线位置：[Makefile](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/Makefile:12)
- `fopen` 兼容层接口：[include/am_compat.h](/root/gem5-xs/nexus-am/apuApps/benchmark/include/am_compat.h:1)
- 资源查找/虚拟文件运行时：[am_runtime.c](/root/gem5-xs/nexus-am/apuApps/benchmark/am_runtime.c:1)
- 堆分配主改动位置：[src/main.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/main.c:37)
- 数据读取实现：[src/utils.c](/root/gem5-xs/nexus-am/apuApps/benchmark/scnn/src/utils.c:126)

如果后面你要把这套经验迁到 `spikformer_end2end`，优先看它是否也满足这两个条件：

- 有大量固定权重/输入/golden 文件可提前嵌入
- 有巨大的局部数组或按层展开的临时缓冲区可迁到堆上

满足的话，基本就可以按 SCNN 这套方式平移。
