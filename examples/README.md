# 示例基线

这里放 4 套在 Photoshop 2026 上批准过的 demo 基线，用来演示 `ps_judge` 怎么比：

| 基线 | 侧重 |
|---|---|
| `judge-demo` | 结构与亮度的基本对比 |
| `channel-demo` | RGB / alpha 通道信号 |
| `aov-demo` | 三路信号（亮度、边缘、alpha）一起看 |
| `checked-card` | 与 `checked` 配方配套的卡片 |

每套是 **JSON + PNG** 一对：

- JSON：图层树快照、位置/尺寸、文字属性，以及亮度/边缘/alpha 三路统计；
- PNG：批准时的整图，用作像素对比的底图。

## 怎么用

```text
ps_judge baseline="judge-demo"
→ 结构：一致
→ 通道：R-34 G+33 B+18
→ 像素：changed 0.1%
→ verdict: 0
```

想把自己的文档也变成基线：

```text
ps_run command=preview params={path:"toolkit/out/mine.png"}
ps_baseline action="approve" name="mine" png=true   # 快照结构 + 通道（+ 当前预览 PNG），存进 toolkit/baselines/
ps_judge baseline="mine"
```

> 这些 demo 数据不是"标准答案"，只是示例。真正可信的基线要你在自己的机器上、用同一版 Photoshop 批准。
> 直接使用别人的基线跨版本比较没有意义（字体渲染、抗锯齿、GPU 设置都会带来差异）。
