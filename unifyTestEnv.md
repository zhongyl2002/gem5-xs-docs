# 接入统一测试框架的方法

本文描述如何把 benchmark 接入 `nexus-am/apuApps/benchmark/` 下的统一测试框架，并解释为什么建议优先在 golden model 版本中完成这一步。

这里的“统一测试框架”指的是当前公共 harness：

- `nexus-am/apuApps/benchmark/include/bench_harness.h`
- `nexus-am/apuApps/benchmark/bench_harness.c`

它的目标不是改变算法，而是统一 benchmark 的：

- 生命周期
- 统计边界
- 校验出口
- 批量调度接口

## 1. 为什么要先在 golden model 中改

我非常赞同“先在 golden model 中完成统一测试框架修改”这个判断。

原因有三点。

### 1.1 先把结构问题和算法问题分开

如果直接在硬件路径、RVNE 路径或者已经 heavily optimized 的实现上改 harness，往往会把两类问题混在一起：

- 是框架接错了
- 还是算法实现本身错了

而 golden model 的职责通常更清晰：

- 输入明确
- 输出明确
- 参考结果明确

先把 golden 版本接到统一 harness，可以先证明：

- 生命周期设计是合理的
- verify 方式是合理的
- 统计边界是合理的

这样后面再把硬件实现接进来时，问题范围会小很多。

### 1.2 更容易定义 verify 语义

统一测试框架里最重要的不是 `kernel()`，而是 `verify()`。

如果 benchmark 连 reference 输出都还没有稳定下来，那么：

- 统一 harness 虽然能跑
- 但只是“统一地不知道自己对不对”

所以更好的顺序是：

1. 先在 golden model 中确定输入、输出和校验方法
2. 再把这套校验逻辑迁到正式 benchmark

### 1.3 更容易稳定 warmup / reset 语义

当前 harness 的固定执行顺序是：

1. `init`
2. `reset_state`
3. `warmup`
4. `reset_state`
5. `m5_reset_stats(0, 0)`
6. `kernel`
7. `m5_dump_stats(0, 0)`
8. `verify`
9. `cleanup`

其中最容易出问题的是：

- `warmup` 会不会污染正式 kernel
- `reset_state` 能不能彻底复位

如果先在 golden model 中完成这套拆分，你会更容易观察：

- 哪些状态是输入数据状态
- 哪些状态是运行态 cache / buffer / register 状态
- 哪些内容应该 `init` 一次，哪些内容应该每次 `reset`

## 2. 当前统一测试框架长什么样

接口定义在：

- `nexus-am/apuApps/benchmark/include/bench_harness.h`

核心类型有：

```c
typedef enum
{
    BENCH_VERIFY_PASS,
    BENCH_VERIFY_FAIL,
    BENCH_VERIFY_SKIP,
} bench_verify_status_t;
```

```c
typedef struct
{
    const char *name;
    void (*init)(void);
    void (*reset_state)(void);
    void (*warmup)(void);
    void (*kernel)(void);
    bench_verify_status_t (*verify)(void);
    void (*cleanup)(void);
    const char *skip_reason;
} bench_case_t;
```

入口统一写成：

```c
int bench_run(const bench_case_t *tc);
```

## 3. `bench_run()` 的语义

统一 harness 的核心价值是固定 benchmark 生命周期。

当前行为是：

1. 打印 benchmark 名称
2. 执行 `init`
3. 执行 `reset_state`
4. 执行 `warmup`
5. 再执行一次 `reset_state`
6. `m5_reset_stats(0, 0)`
7. 执行 `kernel`
8. `m5_dump_stats(0, 0)`
9. 执行 `verify`
10. 打印 `VERIFY: PASS/FAIL/SKIP`
11. 执行 `cleanup`

这套流程有几个重要含义。

### 3.1 `init()` 负责“一次性准备”

适合放在这里的内容包括：

- 申请长期缓冲区
- 加载输入数据
- 加载权重
- 建立 context
- 解析 golden

原则是：

- 这些东西在一次 benchmark 运行中通常只需要做一次

### 3.2 `reset_state()` 负责“回到可重复执行的干净状态”

适合放在这里的内容包括：

- 清 APU/RVNE 寄存器
- 清临时输出 buffer
- 清中间 workspace
- 重置 context 中的运行态标志

原则是：

- `warmup()` 跑完以后，正式 `kernel()` 前必须能通过 `reset_state()` 回到干净状态

### 3.3 `warmup()` 负责“演练一遍”

通常直接调用同一个 `kernel()` 即可：

```c
static void foo_warmup(void)
{
    foo_kernel();
}
```

前提是：

- `kernel()` 的副作用能够被 `reset_state()` 清掉

### 3.4 `kernel()` 负责“真正被统计的主体”

统一框架中，性能统计只围绕这一段展开：

- `m5_reset_stats()` 之后
- `m5_dump_stats()` 之前

因此：

- 读输入
- malloc 大块资源
- 解析 golden

这些若不属于被测主体，就不要塞进 `kernel()`。

### 3.5 `verify()` 负责“把结果说清楚”

`verify()` 应该只做一件事：

- 把 `kernel()` 的结果与 golden 或期望行为做比较

返回值应该明确：

- `BENCH_VERIFY_PASS`
- `BENCH_VERIFY_FAIL`
- `BENCH_VERIFY_SKIP`

建议避免在 `verify()` 里再运行一遍完整算法。

### 3.6 `cleanup()` 负责释放长期资源

适合放在这里的内容包括：

- `free()` 长生命周期缓冲
- 释放 context
- 释放权重、输入、golden

## 4. 一个 benchmark 应该怎么拆

从旧代码迁移时，最常见的问题是：

- 原来所有逻辑都堆在 `main()` 里

推荐先把 `main()` 中的逻辑按职责拆开，而不是一边拆一边改算法。

一个典型拆分模板如下：

```c
static void case_init(void)
{
}

static void case_reset_state(void)
{
}

static void case_kernel(void)
{
}

static void case_warmup(void)
{
    case_kernel();
}

static bench_verify_status_t case_verify(void)
{
    return BENCH_VERIFY_SKIP;
}

static void case_cleanup(void)
{
}

int main(int argc, char **argv)
{
    const bench_case_t tc = {
        .name = "case_name",
        .init = case_init,
        .reset_state = case_reset_state,
        .warmup = case_warmup,
        .kernel = case_kernel,
        .verify = case_verify,
        .cleanup = case_cleanup,
        .skip_reason = "no golden yet",
    };

    (void)argc;
    (void)argv;
    return bench_run(&tc);
}
```

## 5. 推荐的接入步骤

这里给出一个比较稳妥的改造顺序。

### 第一步：先有一个稳定的 AM 版本

在接统一 harness 之前，建议 benchmark 已经完成：

- AM Makefile 改造
- `resources.S` / `resource_table.c`
- `am_compat.h` 迁移
- 目录内 `make` 能过

不要在 runtime 还没稳的时候直接改 harness。

### 第二步：先在 golden model 中拆结构

先把 golden model 的 `main()` 改造成：

- `init`
- `reset_state`
- `warmup`
- `kernel`
- `verify`
- `cleanup`

这里的重点不是性能，而是：

- 搞清楚 benchmark 的自然生命周期

### 第三步：确定 verify 的输入输出接口

在 golden model 中先想清楚下面这些事：

- kernel 产物是什么
- golden 放在哪里
- 是逐元素比较，还是统计指标比较
- mismatch 怎么打印

推荐 verify 至少打印：

- mismatch 数量
- 第一个 mismatch 的位置
- got / expect

### 第四步：把正式 benchmark 对齐到相同生命周期

golden model 跑通后，再把正式 benchmark 对齐成同样结构。

理想状态是：

- golden 和 optimized/hardware 版本拥有相同的 `kernel` 输入语义
- verify 也尽量共用同一套输出比较规则

### 第五步：再纳入批量调度

等 benchmark 已经具备统一：

- main 入口
- VERIFY 出口
- 构建产物命名

之后再去改：

- `sim_scheduler.py`

这样批量跑时会省很多麻烦。

## 6. 关于 golden model 的具体建议

既然你准备先改 golden model，这里给出几个非常具体的建议。

### 6.1 golden model 的 `kernel()` 不要再掺杂输入准备

错误倾向：

- `kernel()` 里读文件
- `kernel()` 里建大块权重
- `kernel()` 里建 golden

更好的做法：

- `init()` 读输入、权重、golden
- `kernel()` 只做推理/计算

这样统计结果才稳定。

### 6.2 golden model 的 `verify()` 应该先做到严格

golden model 既然是 reference，那它的 `verify()` 最好不要一开始就 `SKIP`。

建议优先做到：

- 逐元素比较
- 明确 fail 原因

即使正式硬件版一开始还是 `SKIP`，golden 版也应该尽早 `PASS/FAIL` 可判定。

### 6.3 golden model 的状态也要可 reset

很多人会默认认为：

- golden model 没有硬件状态，不需要 reset

实际上不一定。

如果 golden model 内部有：

- 输出缓存
- workspace
- 中间态 tensor
- context 标志位

那么一样应该有 `reset_state()`。

否则 warmup 后正式跑的结果可能被污染。

## 7. `SKIP`、`PASS`、`FAIL` 应该怎么用

### 7.1 什么时候用 `SKIP`

只建议在下面场景使用：

- 还没有 golden
- 还没有稳定 verify 方法
- benchmark 暂时只做性能跑通

这时需要给出：

- `skip_reason`

例如：

```c
.skip_reason = "no golden yet"
```

### 7.2 什么时候必须用 `FAIL`

下面这些情况不要返回 `SKIP`，应该直接 `FAIL`：

- golden 打不开
- golden 长度不对
- 输出长度不对
- 逐元素比较失败
- kernel 根本没产出结果

否则会掩盖真实错误。

### 7.3 什么时候可以用 `PASS`

只有在 verify 完整跑过并确认结果正确后，才返回 `PASS`。

## 8. `spikformer_sps_384` 这种 benchmark 的改法参考

像 `spikformer_sps_384` 这类 benchmark，比较适合用“context + 全局 bench 状态”的方式接入。

可以参考这种思路：

- 定义一个全局 `ctx`
- `init()` 中做 `context_init`
- `reset_state()` 中做寄存器清理和 workspace 清理
- `kernel()` 中做 `spikformer_sps_run(&ctx)`
- `verify()` 中把输出和 golden 做比较
- `cleanup()` 中释放 context 和输出

这样好处是：

- 原算法主体可以少改
- `main()` 非常清晰
- 之后迁移到别的 benchmark 也容易照抄

## 9. 推荐的文档化内容

当你在 golden model 中完成统一 harness 改造后，建议顺手把下面这些信息写进 benchmark 自己的 README 或设计说明里：

- benchmark 的输入文件列表
- golden 文件列表
- `init/reset/kernel/verify` 各自负责什么
- verify 的判定标准
- 当前是 `PASS`、`FAIL` 还是 `SKIP`
- 是否已纳入 `sim_scheduler.py`

这样后面其他人接手会轻松很多。

## 10. 一个建议的实施顺序

如果你接下来要继续推进多个 benchmark，我建议按这个顺序来：

1. 先挑一个 golden model 版本最完整的 case
2. 把它接入统一 harness，并确保 `verify = PASS/FAIL` 可判定
3. 固化这套结构，形成模板
4. 再迁移对应的 optimized / RVNE / hardware 版本
5. 最后纳入统一 scheduler

这个顺序的优点是：

- 结构先稳定
- 校验先稳定
- 性能测试边界也先稳定

## 11. 结论

统一测试框架改造，本质上是在做三件事：

- 统一 benchmark 生命周期
- 统一性能统计边界
- 统一结果校验出口

而 golden model 是最适合先完成这件事的地方，因为它最容易先把：

- 输入
- 输出
- verify
- reset 语义

定义清楚。

因此一个推荐策略是：

- 先把 golden model 改成统一 harness 的标准样板
- 再让正式 benchmark 去贴这个样板

这样整体推进会更稳，也更容易定位问题。
