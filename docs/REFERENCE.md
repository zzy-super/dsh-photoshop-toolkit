# ps-toolkit — 从 DSH 驱动 Photoshop 的工具层

> **独立安装说明**：本文原为"DCC 开关"环境编写（输入框下面切换 Blender / UE / Photoshop）。
> 独立安装本仓库时**没有开关**：插件始终加载，面板与常驻会话需要手动启动
> （见 [panel/README.md](../panel/README.md)）。文中出现的「开关」「切换」按此理解即可。

一个 PowerShell 入口 + 一个 ExtendScript 命令库，把"每次现写 JSX、自己拼 COM 调用"收成可复用的具名命令。

| 文件 | 作用 |
|---|---|
| `ps.ps1` | 入口：自动拉起 PS、带重试地附着 COM、注入参数、读回 JSON；`mask/uxp/live` 走桥 |
| `ps-session.ps1` | 常驻会话：持有 COM，`:9413` 收命令（开关拉起/停止） |
| `ps.cmd` | cmd 包装，绕过 PowerShell 执行策略（本机 RemoteSigned 会拦 `.ps1`） |
| `lib.jsx` | COM 侧命令库：JSON 序列化 + 19 个命令 + 统一 dispatcher |
| `bridge/bridge-server.js` | 零依赖 Node 中继（`http :9412`，长轮询 + 落盘队列 + 面板注册表） |
| `bridge.ps1` | 中继运维（手动逃生口）：`start` / `stop` / `restart` / `status` |
| `bridge/start-hidden.vbs` | 无窗口启动器，**由 `bridge.ps1 start` 首次生成**（不入库） |
| `bridge/state.json` | 队列落盘文件（面板不在时排队的命令） |
| `analyze.py` | 像素级识别：单图统计 / 两图差异 / 格式转换（含 WebP） |
| `matrix*.jsx` / `mask-probe.jsx` / `final-probe.jsx` | 本机做能力矩阵时的探针，**不入库**（结论已固化在本文与 lib.jsx 里） |
| `out/` | 各轮探针的 JSON 结果和样张 |

## 用法

```powershell
# 方式 A：走 cmd（最省事，key=value 自动转型）
ps.cmd state
ps.cmd new  width=1080 height=1080 name=card
ps.cmd text contents=HELLO size=120 x=90 y=620 hex=FFFFFF
ps.cmd preview path=C:\tmp\p.png maxSize=560

# 方式 B：从 PowerShell 直接调（支持含空格的值）
$T = "D:\path\to\dsh-photoshop-toolkit\toolkit"
$sb = [scriptblock]::Create((Get-Content "$T\ps.ps1" -Raw -Encoding UTF8))
& $sb -ToolkitDir $T -Command text -Params @{ contents = "HELLO WORLD"; size = 120 }

# 方式 C：绕开执行策略的普通调用
powershell -NoProfile -ExecutionPolicy Bypass -File ps.ps1 -Command state
```

> 本机 `RemoteSigned` 策略会拦 `.ps1`，所以 `ps.cmd` 内部用了 `-ExecutionPolicy Bypass`。
> 参数名别叫 `-Args`——它和 PowerShell 自动变量 `$args` 冲突，从 `-File` 调用时会绑定失败。
> `ps.cmd` 的 key=value 按空格切分，**值里带空格**（如文字内容）要用方式 B。

返回值统一是 `{ ok, cmd, data, error }`，失败不会抛异常打断调用链。

## 两条通道

```
DSH ─┬─ COM + ExtendScript ─────────────────→ Photoshop   同步、全量 DOM；PS 弹模态时会挂住
     └─ HTTP :9412 → Node 中继 → UXP 面板 → batchPlay
                              └→ executeAsModal          能跑 modal-only 命令
```

UXP 插件不能监听 socket（只能作为客户端发请求），所以中继用**长轮询**：面板反复
`GET /next` 取任务，执行完 `POST /result` 回结果。面板掉线时中继返回 `503`，不会静默丢命令。

```powershell
.\bridge.ps1 status         # 面板连接、队列深度、当前开关模式
.\bridge.ps1 start          # 手动起（无窗口）
.\bridge.ps1 stop
```

### 谁负责起停：输入框下面的开关

中继**不做任何开机自启**。它的生命周期由 composer 里的四段开关控制：

```
关 | Blender 5.3 | UE 5.9 | Photoshop 2026
```

开关背后的服务是 `scripts/workflow-switch-server.py`（`:8713`）：

| 点击 | 行为 |
|---|---|
| `Photoshop 2026` | 把 profile 切成该模式，**拉起中继 + 常驻会话**，写 `session.pid`（中继无 pid 文件，按端口 `:9412` 反查） |
| `关` / `Blender 5.3` / `UE 5.9` | 先**停掉会话和中继**（`taskkill` 按 pid，找不到就按端口反查），再切插件 |
| 页面每 3 秒 | 轮询 `/state`，`alive.photoshop` 来自中继 `/health`，`alive.session` 是 `:9413` 连通性 |

也就是说：**关了 PS 那一段，中继就不会在后台占着端口；开了才会起来。**

### 生命周期与持久化

| 事件 | 行为 |
|---|---|
| 面板加载/首次轮询 | 中继注册该面板（`client id` 打印在面板上），写入**内存注册表** |
| 面板卸载 | 中继收到 `/bye` 立即注销；若通知丢失，20 秒无轮询后清扫 |
| 命令执行中 | 标记 `busyUntil`，**不会**因暂时不轮询而被误清 |
| 面板不在时 `/exec` | 命令**排队落盘**，面板回来后自动投递（不丢弃） |
| 开关切到 Photoshop | 中继启动，队列从磁盘恢复并投递 |
| 开关切走（关/Blender/UE） | 中继被停掉，`state.json` 里未执行的命令留着，下次切回再投 |
| 中继重启 | 从 `state.json` 恢复队列 |
| 过期命令 | 超过 TTL（默认 5 分钟）在加载时丢弃，不会隔夜重放 |
| 面板不在且命令已过期 | `/exec` 在 20s 后返回超时；`POST /purge` 可清空 |

> ⚠️ 排队语义意味着：面板关闭期间投递的**变更类命令**会在面板回来时执行。
> 对一次性、可重放的操作没问题；对"只能执行一次"的操作请显式传 `ttlMs` 并在调用侧做幂等。

运维接口：`GET /health`、`GET /clients`、`GET /queue`、`POST /purge`、`POST /bye`。

## 三条执行路径（按实测选择）

同一条命令可以走三个地方，`ps.ps1` 自动挑：

| 路径 | 单条延迟 | 说明 |
|---|---|---|
| **UXP 面板**（`:9412` → 面板内 JS） | **63 ms** | JS 上下文常驻，不用重新解析；只用于**读**（`state`/`layers`） |
| 常驻会话（`:9413`，持有 COM） | 101 ms | 省掉 COM 附着，写操作走这里 |
| 直连 COM | 133 ms | 兜底 |

**为什么写操作不走 UXP**：面板里每个变更都要包一层 `executeAsModal`，这层开销比它替掉的
ExtendScript 解析还贵。实测 5 条变更的批量：会话 211ms、UXP 284ms。所以路由器只把只读命令
发面板；`-UseUxp` 可强制，`-NoUxp` / `-NoSession` 用于对照。

面板侧实现了 9 个原生命令（`state`/`layers`/`select`/`fill`/`filter`/`mask`/`flatten`/`undo`/`close`）
加 `batch`，在 UXP Developer Tool 里重载即生效。

> **坑 1**：`photoshop.constants` 要求 manifest 的 `host.data.apiVersion >= 2`，否则面板一加载就抛
> `Constants module is only available for host.data.apiVersion 2 or up`，整个面板不再轮询。
> **坑 2**：面板里任何一个命令卡住，面板就停止轮询。这一条现在有哨兵兜底，见下节。

## 面板哨兵（三层，照搬 Blender/UE 那套思路）

| 层 | 机制 | 阈值 |
|---|---|---|
| 面板自愈 | 每 5s 向中继发 `/heartbeat`；看门狗发现某条命令超时则切断它、用 `generation` 丢弃陈旧结果、重启轮询循环 | 25s |
| 中继判活 | `/health` 暴露 `beat.ageMs` 与 `stalled`；面板停跳时 `/exec` **立即 503** 而不是干等 | 20s |
| 开关服务复活 | 后台线程每 10s 检查：模式为 photoshop 且面板缺席 >45s 或停跳 >30s → 用 UXP CLI `unload + load` 重启面板 | 30/45s，限流 90s |

实测：手动 `plugin unload` 杀掉面板后

```
t+0    杀掉
t+20   panel=False
t+80   面板重新出现（stalled=True，还没心跳）
t+85   panel=True stalled=False beatAge=835ms  revives=1
```

日志：`revive (panel absent for 50s): [{'cmd': 'plugin unload', 'rc': 1}, {'cmd': 'plugin load --manifest …', 'rc': 0}]`

> **坑 3（这次踩到的）**：Windows 上 `SO_REUSEADDR` 允许两个进程同时绑同一端口，结果一个跑哨兵、
> 另一个服务请求，状态对不上。已加单实例保护（端口占用则拒绝启动）并关掉 `allow_reuse_address`。
>
> **坑 4**：Photoshop 窗口被最小化时（坐标 `-21333`）`new` 会报
> 「此显示器上没有足够的空间对其进行停放」；`shot` 也会截到垃圾。`Save-PhotoshopWindow` 现在会先
> `SW_RESTORE`。
>
> **坑 5**：常驻会话启动时把 `lib.jsx` 读进内存，改脚本后它不知道。已加 mtime 检测，源文件一变
> 就重新加载并在 `session.log` 记一行。
>
> **坑 6**：验证剪贴蒙版时差点误判——下层是**全不透明**背景时，裁剪前后看不出差别。必须用
> 透明底 + 局部色块验证：外区 `3333CC → FFFFFF`、内区保持蓝色，才算真生效。
>
> **坑 7（按颜色选择的真相）**：`colorRange` 动作在脚本里根本不可用（三种描述符全报"程序错误"）。
> 可行路线是：**Python 算掩膜 PNG（白=命中/其余透明）→ 作为临时图层导入 → 用
> `{_obj:"set", to:{_enum:"channel",_value:"transparencyEnum"}}` 把图层透明度变成选区 → 删临时层**。
> 这个 `set` 同样**只能在 UXP modal 里执行**（ExtendScript 报"命令设置当前不可用"）——和蒙版是同一个规律。
>
> **坑 8**：图层样式的 `setd` 会**整体替换** `Lfx`，逐个调用只有最后一个生效。要叠加必须一次提交
> `effects:[…]`。另外 `charIDToTypeID` 只接受 **4 字符**代码，`present`/`showInDialog` 必须用
> `stringIDToTypeID`。

## 关键发现：蒙版只能走 modal

同一个 ActionDescriptor，两条通道结果不同：

| 通道 | 结果 |
|---|---|
| ExtendScript `executeAction(Mk, desc)` | ❌ `命令"建立:"当前不可用` |
| UXP `batchPlay` @ `executeAsModal` | ✅ 建出蒙版 |

之前 7 种写法全灭，根因是 `using` 写成了 channel 对象。正确形态：

```json
{
  "_obj": "make",
  "new": { "_class": "channel" },
  "at": { "_ref": "channel", "_enum": "channel", "_value": "mask" },
  "using": { "_enum": "userMaskEnabled", "_value": "revealAll" }
}
```

`_value` 取 `revealAll` 或 `revealSelection`（后者要求当前有选区）。
检测已有蒙版用 `executeActionGet` 取 **`hasUserMask`**——`layerMask` 属性在这版读不到。

## 命令表

| 命令 | 参数 | 说明 |
|---|---|---|
| `state` | — | 全量快照：app / 偏好 / 前景背景色 / 当前工具 / 所有文档 / 图层树 / 选区 / 历史 |
| `layers` | — | 当前文档图层树（组会递归，带 text 内容和 bounds） |
| `new` | `width,height,name,resolution,transparent` | 新建文档 |
| `open` | `path` | 打开文件 |
| `close` | `save` | 关闭当前文档 |
| `export` | `path,format(png/jpg/psd/tif),quality` | 导出 |
| `preview` | `path,maxSize` | 导出**等比缩略图**（我看画布用这个） |
| `select` | `all` / `none` / `x1,y1,x2,y2` | 选区 |
| `fill` | `hex,mode,opacity` | 填充（在当前图层） |
| `text` | `contents,size,x,y,hex,font,name` | 新建文字图层 |
| `adjust` | `kind`（`brightnessEvent` 等） | 新建调整图层（ActionManager） |
| `filter` | `name`（`gaussianBlur`/`invert`）,`radius` | 滤镜 |
| `resize` | `width,height,canvas` | 改图像尺寸 / 画布尺寸 |
| `transform` | `resizePct,translateX,translateY,rotate` | 变换当前图层（背景层会自动解锁） |
| `undo` | `steps` | 通过 `activeHistoryState` 回退 |
| `flatten` | — | 拼合图层 |
| `cut` | — | 破坏性抠除（选区内的像素被删掉） |
| `eval` | `jsx` | 任意 JSX 逃生口 |
| **`mask`** | `mode`（`revealAll`/`revealSelection`） | **新建非破坏图层蒙版（走桥，必须 modal）** |
| **`maskState`** | — | 读当前图层 `hasUserMask`（命令名区分大小写） |
| **`live`** | — | 从 UXP 面板直接读状态，**不经过 COM**（COM 被模态占用时仍可用） |
| **`uxp`** | `descriptors` / `modal` | 任意 batchPlay 描述符，UXP 全权限逃生口 |
| **`look`** | `maxSize,path` | 预览 + 量化一次完成：返回预览路径和像素统计 |
| **`analyze`** | `path` | 单图统计：亮度/对比/透明度/主色/3×3 亮度网格/是否空白 |
| **`diff`** | `a,b` | 两图差异：变化百分比、平均/最大差异、变化包围盒 |
| **`convert`** | `from,to,quality` | 格式转换（PNG→WebP/JPG 等），走 Python |
| **`batch`** | `ops[]`（`{cmd,params}`）, `stopOnError` | 一次调用连跑多条命令，只附着一次 COM |
| **`shot`** | `path` | 整窗口截图（含对话框/面板），配合 `analyze` 读 |
| **`ocr`** | `path` | 图片转文字（Windows 原生 OCR，离线，带词框坐标） |
| **`read`** | `path` | 截图 + OCR 一步到位：读出界面上写了什么 |
| **`assert`** | `path` + 条件 | 声明式校验，失败时给出 expected 与 actual |
| **`transaction`** | `ops`, `assert`, `path` | 快照 → 批量应用 → 预览 → 断言 → **失败自动回滚** |
| **`layer`** | `name` / `index` / `top` / `bottom` | 切换活动图层（`fill`/`filter` 作用于它） |
| **`layerprops`** | `name,visible,opacity,mode` | 改图层名/可见性/不透明度/混合模式 |
| **`clip`** | `on` | 剪贴蒙版（裁到下方图层的不透明区） |
| **`group`** | `name,layers[]` | 建图层组并把指定图层移进去 |
| **`textedit`** | `contents,size,font,hex,x,y` | 修改**已有**文字图层（不是新建） |
| **`style`** | `effects[]` | 图层样式：描边/颜色覆盖/外发光/**内发光**/**渐变叠加**/**斜面和浮雕**/投影，**一次可叠加** |
| **`selchannel`** | `op=save/list/load/delete`, `name` | 选区存为通道 / 从通道载入选区 |
| **`colorselect`** | `hex`, `tolerance` | 按颜色载入选区（抠图用） |
| **`place`** | `path` | 置入文件，自动成为智能对象 |
| **`so`** | `op=make/replace/edit/export`, `path` | 智能对象：转智能对象 / 替换内容 / 打开编辑 / 导出内容 |
| **`generative`** | `prompt` | 生成式填充（**需 Adobe 登录**） |
| **`neural`** | `filter` | Neural Filters（**需 Adobe 登录**） |
| **`textfrom`** | `path?`, `text?` | 把图上的文字还原成**可编辑文字层**（OCR 定位 + 取色 + 自动校准） |
| **`asset`** | `kind,width,height,colorA,colorB` | 程序化生成素材（gradient/rings/grid/noise）并置入为智能对象 |
| **`canvas`** | `op=crop/rotate/flip/resize`, `x1,y1,x2,y2`/`degrees`/`direction`/`width` | 画布级操作 |
| **`adjust`** | `kind`, `brightness`, `contrast`, `hue`, `saturation`, `lightness` | 调整图层**并带数值**（走 UXP，ExtendScript 建不出这个描述符） |
| **`pixeladjust`** | `op=levels/curves/brightness/desaturate/autolevels/autocontrast/equalize/blur/unsharp` | 像素级（破坏性）调整，参数见下 |
| **`out`** | `op=pdf/svg/profile/channelsplit` | 非栅格输出：多页 PDF、矢量 SVG、ICC 转换、通道分离 |
| **`recipe`** | `name`, `vars` | 跑一个存盘的配方（`recipes/*.json`），`${var}` 占位符替换 |
| **`dismiss`** | — | 关掉 Photoshop 的模态弹窗，让 COM 恢复可用 |
| **`passes`** | `dir`, `name` | 导出真实通道文件：R/G/B + 透明区域（+ 蒙版），原文档不动 |
| **`diag`** | — | 通道健康：COM 是否响应、UXP 面板是否在线、窗口标题、当前开关模式 |
| **`snapshot`** | `path` | 存 PSD 快照（含图层），**不改变当前文档** |
| **`restore`** | `path` | 关掉当前文档并重新打开快照，用于回滚 |

## 可测量的闭环

以前"改完"只能靠我看图判断；现在每步都有数字。实测一轮（`ceiling-demo`）：

| 步骤 | 观测值 |
|---|---|
| 基线 `look` | 平均亮度 **48.9**，标准差 49.03，主色 `#000000` 占 66.1% |
| `snapshot` | 264 KB PSD（4 图层） |
| 编辑：flatten + invert | — |
| 编辑后 `look` | 平均亮度 **206.1**，主色变为 `#E0E0E0` 66.1% |
| `diff` | **100%** 像素变化，平均差异 235.83，变化包围盒覆盖全图 |
| `restore` + `look` | 平均亮度回到 **48.9** |
| `diff`（对照基线） | **完全相同，0.0% 变化** |

也就是说：改了什么、改了多少、回滚有没有干净——全部可断言，不靠感觉。

## 吞吐与盲区

**吞吐。** 一条命令原本要新起一个 PowerShell 进程 + 重新附着 COM（约 0.2s）。
`batch` 把多条命令塞进同一次 JSX 执行：

| 5 条等价操作 | 耗时 |
|---|---|
| 分 5 次调用 | 2.11s |
| 一次 `batch` | **1.13s** |

`stopOnError` 让批量具备事务性：某步失败后，后续步骤标 `skipped` 而不是继续乱改；
不加则逐条记录失败原因继续跑。

> **常驻会话（已启用，跟开关同生共死）。**
> `ps-session.ps1` 常驻持有 COM 并通过 `:9413` 收命令；`ps.ps1` 检测到它在就自动走快路径
> （`-NoSession` 可强制绕回直连）。实测 **150ms → 116ms/命令（1.30x）**。
>
> 为什么只有 1.3 倍：Photoshop 的 `DoJavaScript` **每次调用都是全新的全局作用域**
> （`$.global` 不跨调用保留，已用探针证实），命令库必须每条命令重新解析一遍——
> 常驻进程只能省掉「附着 COM」那 ~35ms。真正的杠杆仍是 `batch`（一次解析跑多条）。
>
> 启动方式：开关选 `Photoshop 2026` 时由 `workflow-switch-server.py` 拉起，选关/切走时
> `taskkill`。**坑**：不能用 `DETACHED_PROCESS` 标志启动 `powershell.exe`——会静默 exit 0
> 连监听都不建；只加 `CREATE_NO_WINDOW` 才行（node 没这个问题）。

**盲区。** 画布预览看不到对话框。PS 一旦弹模态框，COM 整条通道会返回
`RPC_E_SERVERCALL_RETRYLATER`——以前只能猜"它为什么不理我"：

- `diag` 给出答案：COM 是否响应、UXP 面板是否在线、**PS 的窗口标题列表**（弹窗会列在这里）、当前开关模式
- `shot` 截整个窗口，配合 `analyze` 就是"看一眼它现在卡在哪"
- 实测：一个「系统信息」模态框挂着时，COM 返回 busy，而 `live`（UXP）照常返回文档状态——
  这正是双通道冗余的价值

**文字。** 有图还不够，弹窗说的是什么、画布上写的对不对，得读出来：

- `ocr` 走 Windows 原生引擎（`Windows.Media.Ocr`），离线、约 50ms 识别、带词框坐标
- `read` = 截图 + OCR，一次拿回整屏文字（实测能读出菜单栏、字体名、画布上的标题文案）
- `assert` 把"我觉得没问题"变成"通过/不通过"：

```powershell
ps.cmd assert path=out\card.png notBlank=true minLum=5 color=000000
ps.cmd assert path=out\after.png before=out\before.png minChangedPct=50
```

失败时逐条给出 expected / actual，例如 `mean_lum >= minLum  expected=200 actual=20.0`，
调用方据此决定重试还是换做法——这是"改进"那一环从感觉变成闭环的关键。

可用条件：`minLum` `maxLum` `minStd` `minSharpness` `maxShadowClip` `maxHighlightClip`
`notBlank` `color` `before`+`minChangedPct`/`maxChangedPct` `text` `point`+`pixelColor`+`tolerance`。

## 事务：改 + 验 + 自动回滚

`transaction` 把"盲改"变成一次原子操作：

```
快照 PSD → 批量应用 ops → 导出预览 → 跑断言 → 不通过就 restore 回快照
```

实测（把背景强行填红，再断言"平均亮度必须 ≥250"）：

| 阶段 | 像素 (5,5) |
|---|---|
| 事务前 | `203040` |
| 应用后 | `FF0000` ← 断言失败 |
| 回滚后 | `203040` ✓ |

返回值里带 `applied` / `rolledBack` / `failed` / 每条 check 的 expected-actual，
所以"改坏了"会自动复原并留下证据，不需要人工兜底。

> 新增测量项：`sharpness`（拉普拉斯方差，判纹理/清晰度）、`clip_shadows_pct` /
> `clip_highlights_pct`（暗部/高光裁切占比）、`median_lum` `min_lum` `max_lum`。
> 实测：有文字的图 sharpness 805，纯白图 0；高光裁切 1.56% vs 100%。

## 能力矩阵（实测结论）

**读通道：全通。** `app` 版本/区域、`preferences`、前景背景色、`currentTool`、文档列表、文档属性
（模式/位深/尺寸/分辨率/色彩配置/图层数/历史数/未保存标志）、图层树（组递归、kind、可见性、不透明度、
混合模式、文字内容、bounds）、选区 bounds、历史状态名、字体数（本机 765）——全部能读到并序列化成 JSON。

**写通道：**

| 能力 | 状态 | 备注 |
|---|---|---|
| 新建/打开/关闭文档、导出 PNG/JPG/PSD/TIFF | ✅ | |
| 图层增删改名、不透明度、混合模式、可见性、复制 | ✅ | |
| 文字图层新建与改内容/字号/颜色 | ✅ | 默认字体 `AdobeHeitiStd-Regular` |
| 选区：矩形/全选/反选/扩展/羽化/取消 | ✅ | |
| 填充、破坏性抠除（cut） | ✅ | |
| 调整图层（亮度对比度等） | ✅ | 走 ActionManager `adjustmentLayer` |
| 滤镜（高斯模糊、反相） | ✅ | |
| 图像/画布尺寸、拼合、历史回退 | ✅ | |
| 变换（缩放/位移/旋转） | ✅ | 背景层需先解锁，工具层已自动处理 |
| 图层样式（投影） | ✅ | ActionManager `setd` + `Lfx` |
| 智能对象转换 | ✅ | `newPlacedLayer` |
| 色彩模式切换（RGB↔CMYK） | ✅ | |
| 置入文件（place） | ✅ | `placeEvent` |
| **非破坏性图层蒙版** | ✅ | **必须走 UXP 桥**（`executeAsModal`），见上文 |
| **读取任意面板/工具状态** | ✅ | `live` 走 UXP，`state` 走 COM，互为冗余 |
| **任意 batchPlay** | ✅ | `uxp` 命令，UXP 全权限逃生口 |
| **WebP 导出** | ✅ | PS 原生出 PNG → `convert` 转 WebP（UXP 直写被 file token 挡住） |
| **量化识别**（亮度/主色/空白/两图差异） | ✅ | `look` / `analyze` / `diff` |
| **批量执行**（一次附着重放多条） | ✅ | `batch`，5 条 2.11s → 1.13s |
| **窗口级观察**（对话框/面板/工具态） | ✅ | `shot` + `diag` 的窗口标题列表 |
| **界面文字识别（OCR）** | ✅ | `read` / `ocr`：菜单、字体名、画布文案、报错文本 |
| **声明式断言** | ✅ | `assert`：亮度/对比/主色/空白/前后变化幅度 |
| **通道健康诊断** | ✅ | `diag`：COM 响应性 + UXP 在线 + 开关模式 |
| **快照与回滚** | ✅ | `snapshot` / `restore`，回滚后可与基线逐像素比对 |
| **按 ID 触发 PS 菜单项** | ❌ | `runMenuItem("addLayerMask"/"revealAll"/…)` 均报"未知菜单项目" |
| **矢量形状图层** | ❌ | `make contentLayer` 描述符未跑通 |

## 剩余缺口

只剩三个，且都能量化绕开：

- **菜单项 API**：`runMenuItem` 认不出任何 ID。需要"点菜单"的操作改用 batchPlay 事件描述符。
- **矢量形状图层**：`make contentLayer` 描述符未跑通，可先用栅格层 + 选区替代。
- **UXP 直接写文件**：`batchPlay` 的 `save` 用路径会报 `invalid file token used`，
  必须持有 `localFileSystem` 的 session token（要改 manifest 权限并可能弹窗）。
  目前用"PS 原生导出 + Python 转换"绕过，够用。

## 生成式 / Neural：命令就位，卡在 Adobe 会话

`generative` 和 `neural` 两个命令已经写好，但它们在这台机器上会返回：

```
generative fill refused: 命令"<未知的>"当前不可用。(Adobe sign-in / credits)
```

注意是 **"未知的"**——不是"被拒绝"，而是这条 action 压根没注册。实测六个候选 ID
（`generativeFill` / `generativeFillEvent` / `generativeLayer` / `neuralGallery` / `neuralFilter` /
`neuralFiltersGallery`）全部同样报错，而二进制里其实有 `Required\sensei_models` 和
`generative_recompose_dialog` 布局，说明**功能在，运行时没启用**。

旁证：UXP 日志持续刷 `UXP-IMS Error: There is no valid user profile to get an access token`，
即 Photoshop 处于**登出**状态。

结论：这两个能力不是工具能绕的，登录 Adobe 账号后同样的命令应当可用。命令层无需再改。

## 识别 → 操作的两条新链路

**`textfrom`：把图里的文字变成可编辑图层。**
OCR 给出词框 → 用 `--ink` 取"墨色"（离局部中位数最远的像素，避免文字与背景混成灰）→
按框高建文字层 → **渲染出来再 OCR 一次，按比例修正字号和位置**（最多 3 轮）。

实测（900×500 画布，原文 88px / `FFB347`）：

| 项 | 原图 | 还原 |
|---|---|---|
| 文本 | `REBUILD ME` | `REBUILD ME` ✓ |
| 颜色 | `FFB347` | `FFB347` ✓ |
| 位置 | `96,208` | `102,214`（偏差 6px） |
| 字号 | 88 | 88 |

**`asset`：程序化素材直接进入设计。**
`gradient` / `rings` / `grid` / `noise`，用 numpy 生成后置入为**智能对象**，
可以继续 `layerprops`（透明度/混合）、`style`（描边发光）、`so replace`（换色版）。

> 注意：验证时区分**预览图**和**全分辨率导出**——`preview` 会等比缩放，OCR 坐标也跟着缩放，
> 拿缩放后的坐标比对原图会得到假误差（这轮踩过一次）。
>
> **`layers` 里的几何**：`position` / `size` / `bounds` / 文字层的 `text`·`font`·`fontSize`·`color`
> 都会返回，变换（裁剪/旋转/缩放）之后坐标是准确的。
>
> ⚠️ **lib.jsx 必须保持纯 ASCII**：ExtendScript 解析器遇到源码里的中文注释会直接报
> `JavaScript 代码丢失`（整份脚本失效，所有命令一起挂）。这轮加了一行中文注释就踩了，
> 排查花了好几步——注释、字符串一律用英文。

## 调整图层终于能带数值了

原先只能建空壳（保留默认值）。两条硬约束：

1. **数值必须写进 `make` 的 `using.type` 里**——建完之后再 `set` 一律被拒
   （`命令"设置"当前不可用`，四种 target 写法全试过）。
2. **这个描述符 ExtendScript 造不出来**：`stringIDToTypeID("brightnessEvent")` 返回的不是
   合法类 ID（`toStream()` dump 出来是乱码 `N®^¦`）。所以 `adjust` 带值时改走 UXP batchPlay。

实测：

| 操作 | 结果 |
|---|---|
| `brightness=40` | 平均亮度 128 → **168** |
| `brightness=-40` | 128 → **88** |
| `contrast=60`（双色图） | 标准差 64 → **95.5** |

**色相/饱和度也通了**，但结构不一样——值必须放进 `adjustment` 数组，且 `presetKind` 必须是
`presetKindCustom`：

```json
"type": {
  "_obj": "hueSaturation",
  "presetKind": { "_enum": "presetKindType", "_value": "presetKindCustom" },
  "colorize": false,
  "adjustment": [{ "_obj": "hueSaturationAdjustment", "hue": 0, "saturation": -100, "lightness": 0 }]
}
```

否则 Photoshop 会**静默归一化**：把 `presetKind` 改回 `presetKindDefault`、把 `saturation` 整个丢掉，
图层建出来了但画面毫无变化（回显的 `toStream()` 里能直接看到这个替换过程）。PS 还会把
`hueSaturationAdjustment` 改写成 `hueSatAdjustmentV2`。

实测：

| 操作 | 结果 |
|---|---|
| `saturation=-100` | 红 `C02020` → 灰 **`606060`** |
| `hue=120` | 红 `C02020` → 绿 **`20C020`** |

**色阶 / 曲线仍不可用**（这一版封死了）：`adjustment` 数组对这些类会被丢弃或直接报错；
建完再 `set` 一律 `命令"设置"当前不可用`；ExtendScript 的经典 `setd` 能执行不报错，但值不落到图层上。
三条路都试过，暂时没有可用形态。

## 色阶 / 曲线：换个入口就通了

调整**图层**这条路确认封死（`adjustment` 数组被丢、`set` 被拒、经典 `setd` 执行成功但值不落地）。
但 DOM 上有一组**破坏性**方法，实测全部可用：

| op | 方法 | 参数 | 实测 |
|---|---|---|---|
| `levels` | `adjustLevels()` | `black` `white` `gamma` `outBlack` `outWhite` | 128 → **204**（white=160） |
| `curves` | `adjustCurves()` | `points` 支持 `[[in,out],...]` 或扁平 `[in,out,in,out]` | S 曲线 std 64 → **87.5** |
| `brightness` | `adjustBrightnessContrast()` | `brightness` `contrast` | 灰 → **A0A0A0** |
| `desaturate` | `desaturate()` | — | 红 → **606060** |
| `autolevels` | `autoLevels()` | — | 范围 96-144 → **0-255** |
| `autocontrast` | `autoContrast()` | — | 同上 |
| `equalize` | `equalize()` | — | 同上 |
| `blur` | `applyGaussianBlur()` | `radius` | ✓ |
| `unsharp` | `applyUnSharpMask()` | `amount` `radius` `threshold` | ✓ |

gamma 语义已校准：`0.5 → 64`、`1.0 → 128`、`2.0 → 181`（中间调）。

**图层类型限制**（实测）：`levels` / `curves` / `brightness` 在**智能对象**上也能用；
`desaturate` / `equalize` 只能作用于**栅格层**，智能对象上会报"命令当前不可用"。
另外 `equalize` 拒绝纯色图（"图像只有一个亮度值"）——这是 PS 的规矩，不是我们封的。

**色相没有破坏性版本**：这个 build 里 `layer.adjustHueSaturation` 根本不存在（探测了 15 个候选方法名，
只有上面这些）。色相/饱和度请走 `adjust`（调整层）。

破坏性操作记得配合 `snapshot` / `transaction` 用——那两个就是为了这个场景做的。

## 窗口太小时 Photoshop 拒绝建文档

报错是「此显示器上没有足够的空间对其进行停放」。实测窗口 **1721×1033 也会触发**，
放大到 2432×1520 立刻正常。`Restore-PhotoshopWindow` 现在在每次 COM 调用前检查：
最小化就 `SW_RESTORE`，小于 1500×900 就最大化并重设尺寸。

## 图层样式七件套

`style` 现在覆盖：`overlay` `stroke` `glow` `innerglow` `gradient` `bevel` `shadow`，
一次调用可叠加任意多个。

```powershell
style -Params @{ effects = @(
  @{ type="gradient"; hex="FF4D6D"; hex2="3D7DFF"; angle=90 },
  @{ type="bevel";    depth=150; size=100 },
  @{ type="innerglow"; hex="FF6B35"; size=16; opacity=90 },
  @{ type="shadow";   size=12; opacity=60; distance=8 }
) }
```

实测（文字层）：渐变粉→蓝、斜面高光/暗面、内发光边缘扩散、投影全部正确叠加。

几个要点：

- **内发光**的 `glwT` 决定光源：`Splt`=边缘、`CtrC`=中心。
- **渐变叠加**要自己拼 `Grdn`：两个色标（`Lctn` 0 / 4096）+ 两个透明度标记，
  外加 `GrdF=CstS`（自定义）和 `Intr=4096`。`Type` 用 `GrdT`：`Lnr ` / `Rdl `。
- **斜面**用 `BESl`：`InrB`（内斜面）/ `Embs`（浮雕），`BESs` 是平滑方式。
- 这条路径**必须走 ExtendScript**：UXP 的 `set` 对 `layerEffects` 一律报
  `命令"设置"当前不可用`（连 `get` 也一样），而 `lib.jsx` 里的 `executeAction(setd)`
  是通的——和亮度/色相那两条正好相反。

## 非栅格输出：PDF / SVG / ICC / 通道

`out` 命令补上了"输出不止 PNG"这一块，四种都已实测：

| op | 用途 | 实测 |
|---|---|---|
| `pdf` | 多张图合成多页 PDF（`makePDFPresentation`） | 3 页，102 KB，文件头 `%PDF-` |
| `svg` | 选区 → 工作路径 → 矢量 SVG（自定义写出） | `M 60 40 L 280 40 L 280 200 L 60 200 Z`，195 字节 |
| `profile` | ICC 色彩配置转换（`convertProfile`） | sRGB → Adobe RGB (1998) → 回到 sRGB |
| `channelsplit` | 通道分离并逐张导出 | R/G/B 三个 PNG，各 32 KB |

要点：

- `makePDFPresentation` 的第二个参数**必须是 File 对象**，传字符串会报"应为文件/文件夹"。
- 路径点坐标是**纯数字**（不是 `UnitValue`），`anchor[0].as("px")` 会报错。
- SVG 需要 `#RRGGBB`，命令内部会自动补 `#`。
- `channelsplit` 会改变原文档（分离后原文档只剩一个通道），属于破坏性操作。

**联系表 `makeContactSheet` 试不通**：无论传 File、Folder 还是带 `ContactSheetOptions`，
参数 2 一律报"应为对象"。签名与文档描述不符，暂时搁置。

## 不登录也能用的本地 AI

`ai` 命令封装了三个**端上模型**能力，实测在**登出状态**下可用：

| op | 事件 | 实测 |
|---|---|---|
| `subject` | `autoCutout` | 风景照选区 `244,230,2346,1600` |
| `removebg` | `removeBackground` | 真实照片去掉 **43.9%** 像素（变透明） |
| `contentfill` | `fill` + `contentAware` | 正常执行 |

两个反直觉的点：

1. **同一个事件，两条通道结果不同**：`autoCutout` 走 UXP `batchPlay` 返回 OK 但**什么都不做**（选区为空），
   走 ExtendScript `executeAction` 才真正选中。所以这三个固定走 ExtendScript。
2. **模型需要"真主体"**：在纯色矩形上 `removeBackground` 是 no-op（成功但无变化），
   换成真实照片立刻生效。验证 AI 类能力必须用照片，不能用合成图形——否则会误判成"功能坏了"。

## 多通道判决：真实通道数据

UE 有 Lit/Normal/Depth 分离通道；Photoshop 只能给一张渲染图，但**导出会保留 alpha**（实测 RGBA、
alpha 0–255），所以 alpha 和 RGB 三通道是**真数据**，不是从亮度推的。边缘能量仍是派生量。

| 通道 | 来源 | 说明什么问题 |
|---|---|---|
| `r` `g` `b` | 导出的 RGBA 逐通道均值 | 色偏 vs 整体明暗 |
| `alpha` | 导出的 alpha 覆盖率 | 形状 / 透明度 |
| `luma` | 灰度直方图 | 整体光照 |
| `edge` | FIND_EDGES 能量（派生） | 细节 / 几何 |
| `sat` | 缩略图的平均饱和度 | **材质/重绘**（光照变化时饱和度比亮度稳） |

实测：只加 45 亮度 → `brightness: R+43, G+43, B+43`（三通道等量变化，判为明暗而非偏色），
同时 `detail/geometry: edge energy x1.37`；而做去饱和 → `colour shift: R-34, G+33, B+18`。

## 配方（recipes）

把固定流程存成 JSON，调用时只传变量：

```powershell
.\ps.ps1 -Command recipe -Params @{ name = 'cover'; vars = @{ title = 'HELLO'; out = 'C:\tmp\cover.png' } }
```

| 配方 | 内容 | 实测 |
|---|---|---|
| `cover` | 1080 方封面：渐变底 + 描边标题 + 发光 | 8 步 |
| `poster` | 1080×1350 海报：渐变底 + 强调条 + 主副标题 | 10 步 |
| `series` | 导出 1080/720/480 三档 | 6 步 |
| `deliver` | 全尺寸 PNG + 半尺寸 JPG | 3 步，4275 KB + 35 KB |

配方里只允许出现 **lib.jsx 命令**——`asset`、`analyze`、`transaction` 这类 ps.ps1 层命令在 `batch` 里不存在。

## 回滚不再留下临时文档

以前 `transaction` 回滚是"关掉当前文档 → 打开快照 PSD"，结果窗口名字变成 `dsh-txn-<guid>.psd`。
现在 `snapshot` 会记住历史状态下标，`restore` 优先**跳回历史**（`restoreMode: history`），
文档对象和名字都保住；历史不可用时才退回打开 PSD 的老路。

## 色阶 / 曲线仍未做成调整图层

**五条路都封死**（本轮又试了两条）：

| 写法 | 结果 |
|---|---|
| `make` + `adjustment` 数组（levels） | 报错 |
| `make` + `adjustment` 数组（curves） | 接受类名，丢弃 adjustment |
| 建完再 `set` | 命令不可用 |
| 经典 `setd` | 执行成功但值不落地 |
| **智能滤镜**：`levels` 事件 + `dontDisplay` | 返回 **-128**（仍需弹框） |
| **智能滤镜**：`autoLevels` 事件 | 智能对象上直接失败 |

功能由 `pixeladjust` 的像素级版本覆盖，代价是破坏性——配合 `transaction` 用即可。

## 弹窗兜底

失败的高级动作（如 `autoLevels`）会在 Photoshop 里留下**模态错误框**，把 COM 整个挡住，
后续调用全部报 `could not attach to Photoshop` / `RPC_E_SERVERCALL_RETRYLATER`。

`dismiss` 用来清场，并且 COM 调用失败时会**自动先清一次再重试**：

1. 找对话框：Photoshop 不用标准 `#32770` 类，它的调板也是顶层窗口——但调板带
   `WS_EX_NOACTIVATE (0x08000000)`，所以判定是「可见、非主窗口、可激活」。
2. 激活并回车：`PostMessage` 对 PS 无效（它只认真实输入队列），必须用 `SendKeys("{ENTER}")`。

实测：故意用 `dialogOptions: "display"` 打开色阶对话框 → `before=1, dismissed=1, dialogs=0`，
随后 `state` 立刻恢复正常。

**巡检**：开关服务里有一个 15 秒的 `dialog_guard` 线程，只要处于 Photoshop 档就主动清一次，
不再等下一次调用失败才被动处理；清不掉会写 `dialog-stuck` 告警。

## 配方守卫与基线联动

配方可以声明两个可选项：

```json
"assert": { "minLum": 20, "notBlank": true },
"baseline": "checked-card"
```

- 有 `assert` → 按事务方式跑：快照 → 步骤 → 预览 → 断言，失败自动回滚。
  配方自己新建的文档会被关掉（`restoreMode: closed-created-doc`），不会留下垃圾。
- 有 `baseline` → 断言通过后，MCP 侧自动批准该名字的基线（含通道信号），
  **跑完立刻可以 `ps_judge`**。
- `"variants": [ {...}, {...} ]` → 同一份配方按不同变量各跑一遍（A/B 对比），
  每个变体各自导出、各自带断言结果；变量值里的 `${...}` 会先做两遍展开
  （`out` 引用 `outDir` 这种嵌套可用）。
- `"retries": 2` → 断言失败时回滚后重跑，最多 N 次；结果里带 `attempt` 计数。

实测：`variants-demo` 一次跑出 `ab-alpha.png` 与 `ab-beta.png`（各 1057 KB）；
`retry-demo` 断言永远失败 → `attempt=3`、`rolledBack=true`、结构化返回而不是抛异常。

实测 `checked` 配方：5 步 0 失败，2 条断言通过，自动批准 `checked-card`；紧接着判决返回 0。

## 通道导出：passes

`d.duplicate()` + `splitChannels()`：复制一份文档再拆通道，**原文档不动**，每个通道各自存成 PNG。

实测一个透明底文档产出 4 个文件：

```
pp-1.png  红通道
pp-2.png  绿通道
pp-3.png  蓝通道
pp-4.png  图层 1 透明区域     ← 真实透明/蒙版通道
```

这是"真 AOV"在 Photoshop 里能做到的部分：RGB 分离与透明/蒙版确实是独立数据；
深度图 Adobe 不提供导出，只能等 Neural Filters（需要登录）。

`ps_judge channels` 目前消费的是导出 RGBA 的逐通道均值 + alpha 覆盖率 + 饱和度，
`passes` 产出的文件可用于更细的离线比较（尚未接进判决）。

## 为什么需要两条通道

~~图层蒙版~~ **已解决**：根因是 `using` 描述符形态写错，且该命令在这版只接受 modal 上下文。
修正后 UXP `batchPlay` 稳定成功；ExtendScript 侧仍然不行（无 modal）。

ExtendScript 覆盖面广但同步、易被模态卡死；UXP 能进 modal、拿到 `batchPlay` 全权限，
但要靠中继转一手。两者互补，`state`（COM）与 `live`（UXP）读取互为冗余。

## 已知限制（和工具无关，是机制本身）

- **模态对话框会阻塞整个 COM 调用**，表现为 `RPC_E_SERVERCALL_RETRYLATER`（application is busy）。
  `ps.ps1` 附着时有 5 次退避重试，但一旦脚本已经在跑而 PS 弹出模态框，调用会挂住。
  此时用 `live` 走 UXP 仍能读到状态。
- 脚本里统一设了 `app.displayDialogs = DialogModes.NO`，可减少弹窗。
- `DoJavaScriptFile` 是同步的，长任务（大图滤镜）会占满调用周期。
- UXP 面板是长轮询，单条命令有 ~25ms 轮询延迟 + 传输开销；批量小命令仍应优先走 COM。
- 中文文件名/图层名：JSX 侧用 `File.encoding = "UTF8"` 写，PowerShell 侧必须 `-Encoding UTF8` 读，
  否则会看到"鍥惧眰"这类乱码。
