# dsh-photoshop-toolkit

用聊天驱动你本机的 **Adobe Photoshop 2026**：10 个 MCP 工具、41 条 ExtendScript 命令、7 个配方，以及「结构 → 通道 → 像素」三路判定。

> ⚠️ **先读 [DISCLAIMER.md](DISCLAIMER.md)（免责声明）**。
> 自动化会真实操作你的 Photoshop：部分命令**会不保存直接关闭文档**，事务回滚依赖历史记录，生成式功能会上传图像到 Adobe 并可能计费。
> 请只在**已备份、可丢弃**的文件上使用；不同意免责声明请勿使用。

- [这是什么](#这是什么)
- [环境要求](#环境要求)
- [安装](#安装三步)
- [5 分钟上手](#5-分钟上手)
- [10 个 MCP 工具](#10-个-mcp-工具)
- [命令库](#命令库)
- [配方](#配方)
- [基线与三路判定](#基线与三路判定)
- [可选：Photoshop 面板](#可选photoshop-面板)
- [加载 / 不加载](#加载--不加载)
- [只下载你需要的部分](#只下载你需要的部分)
- [目录结构](#目录结构)
- [已知限制](#已知限制)
- [安全与隐私](#安全与隐私)
- [English quick start](#english-quick-start)

## 这是什么

一个 [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) 插件：装好后，DSH 里多出 `mcp__photoshoptoolkit__*` 一组工具，模型可以像操作对象一样操作 Photoshop：

| 环节 | 工具 | 做什么 |
|---|---|---|
| **看** | `ps_state` / `ps_shot` / `ps_analyze` / `ps_status` | 图层树、窗口截图、像素统计、链路健康 |
| **改** | `ps_run` / `ps_recipe` | 60 个命令里的任意一个；或跑一套参数化配方 |
| **验** | `ps_assert` / `ps_transaction` / `ps_judge` | 声明式断言；失败自动回滚；与基线比结构/通道/像素 |
| **存** | `ps_baseline` | 把当前文档批准为标准基线 |

它不只覆盖"新建图层写个字"：文档/选区/图层/文字/七种图层样式/智能对象/调色/滤镜/OCRS/多格式导出、AI 主体选择与移除背景、事务回滚、配方批跑都在里面。细节见 [docs/REFERENCE.md](docs/REFERENCE.md)。

## 环境要求

| 依赖 | 版本 / 说明 |
|---|---|
| Windows | 10 / 11（COM + PowerShell 路线，仅 Windows） |
| PowerShell | 5.1（系统自带） |
| Python | 3.9+（`analyze.py`、MCP 服务器） |
| Adobe Photoshop | 2026 实测；需**正版授权**并登录 Adobe 账号 |
| DeepSeek Harness | 桌面版，profile 可用（默认 `desktop`） |
| Node.js | 可选，仅 UXP 面板的中继需要 |

> Photoshop 装在非默认路径也可以：`ps.ps1` 会依次查 `DSH_PS_PHOTOSHOP` 环境变量、`Program Files\Adobe`、`D:\Program Files\photoshop`、`%LOCALAPPDATA%\Adobe`，也可以在调用时传 `-PhotoshopPath`。

## 安装（三步）

1. **克隆到任意目录**（建议路径不含空格与中文，例如 `D:\tools\dsh-photoshop-toolkit`）：

   ```powershell
   git clone https://github.com/zzy-super/dsh-photoshop-toolkit.git D:\tools\dsh-photoshop-toolkit
   ```

2. **运行安装脚本**（渲染绝对路径 + 注册到 DSH profile，会先备份 `package.json`）：

   ```powershell
   powershell -ExecutionPolicy Bypass -File D:\tools\dsh-photoshop-toolkit\install.ps1
   # 可选参数：-ProfileName <名字>  -Python <python.exe>  -Photoshop <Photoshop.exe>  -DryRun
   ```

3. **重启 DeepSeek Harness**，然后在新会话里说一句「看看 Photoshop 现在什么状态」，模型会调用 `ps_status`。

自检与卸载：

```powershell
powershell -ExecutionPolicy Bypass -File .\verify.ps1        # 静态检查
powershell -ExecutionPolicy Bypass -File .\verify.ps1 -Live  # 顺手起一次 MCP 服务器，确认 10 个工具
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1     # 从 profile 移除（文件保留）
```

> 手动安装也可以：把 `cordis.patch.yml.tmpl` 复制成 `cordis.patch.yml`，把里面的 `{{PYTHON}}`、`{{INSTALL_DIR}}` 换成真实路径，再在 DSH「设置 → 插件」里从本地目录添加。

## 5 分钟上手

在 DSH 里直接说需求即可，工具调用大致长这样：

```text
你：  在 Photoshop 里做一张 1080 的正方形封面，深色底、金色标题 "TITLE"，加描边和外发光，然后给我看看。

模型：ps_run command=new   params={width:1080, height:1080, name:"cover"}
       ps_run command=fill  params={hex:"101820", all:true}
       ps_run command=text  params={contents:"TITLE", size:120, x:90, y:760, hex:"FFD166", name:"Title"}
       ps_run command=style params={effects:[{type:"stroke",hex:"000000",size:6},{type:"glow",hex:"FFD166",size:24,opacity:60}]}
       ps_shot
       ps_analyze path="toolkit/out/cover-preview.png"
```

更省事的写法是配方：

```text
你：  跑一下 cover 配方，标题用 HELLO，导出到 out\hello.png。

模型：ps_recipe name=cover vars={title:"HELLO", out:"toolkit/out/hello.png"}
```

## 10 个 MCP 工具

| 工具 | 作用 |
|---|---|
| `ps_status` | 一眼看链路：开关/中继 9412/面板/常驻会话 9413/当前文档 + `build`、`pid`、哨兵结论 |
| `ps_run` | 通用入口，跑任意命令；**命令名本地预检**，拼错 10ms 返回并给候选 |
| `ps_state` | 当前文档与图层树（尺寸、位置、文字属性） |
| `ps_shot` | 截 Photoshop 窗口，返回路径 + 内嵌预览 |
| `ps_analyze` | 像素统计：亮度/标准差/锐度/裁切/主色/包围盒；传两张图则做差异 |
| `ps_assert` | 声明式校验，逐条返回 expected vs actual |
| `ps_transaction` | 快照 → 应用 → 断言 → **失败自动回滚** |
| `ps_baseline` | 批准/列出/清理结构基线（含亮度/边缘/alpha 三路信号） |
| `ps_recipe` | 跑存盘的配方（7 个内置），只传变量 |
| `ps_judge` | **先比结构，再比通道（RGB/alpha/边缘），最后比像素**，返回 0/2/3 |

## 命令库

`ps_run` 接受 **60 个命令名**：`lib.jsx` 里 41 个命令处理器 + `ps.ps1` 独有 19 个。按用途分：

| 类别 | 命令 |
|---|---|
| 文档与画布 | `new` `open` `close` `state` `canvas` `resize` `transform` `undo` `flatten` `snapshot` `restore` `eval` |
| 选区与填充 | `select`（矩形 / 全选 / 反选 / **羽化** / 扩展 / 收缩 / 平滑）`selchannel` `fill` `colormask` `colorselect` `mask` |
| 图层 | `layers` `layer` `addlayer` `removelayer` `layerprops` `group` `clip` `place` `cut` `so` |
| 文字 | `text` `textedit` `textfrom` |
| 样式 | `style`（描边 / 颜色叠加 / 外发光 / 内发光 / 斜面和浮雕 / 投影 / 渐变叠加，可叠加） |
| 调色与滤镜 | `adjust` `pixeladjust` `filter` `contentfill` |
| AI | `aiop`（主体 / 移除背景）`generative`（生成式填充）`neural`（Neural Filters，需 Adobe 登录）`ai` |
| 输出 | `export` `out` `preview` `convert` `passes` `batch` `batchfiles` `asset` |
| 取证与运维 | `analyze` `diff` `sample` `shot` `look` `read` `ocr` `assert` `transaction` `recipe` `diag` `dismiss` |

单条命令的参数、实测坑（蒙版为什么只能走 modal、色阶/曲线为什么换入口、窗口最小化为什么 `new` 会报错……）都在 [docs/REFERENCE.md](docs/REFERENCE.md)。

## 配方

`toolkit/recipes/` 里 7 个可以直接跑的 JSON：

| 配方 | 做什么 |
|---|---|
| `cover` | 1080 方形封面：深底 + 渐变 + 描边标题 + 外发光 |
| `poster` | 4:5 海报：渐变底 + 大标题 + 副标题 + 强调色块 |
| `series` | 当前文档导出 1080 / 720 / 480 三个宽度 |
| `deliver` | 交付：原尺寸 PNG + 半尺寸 JPG |
| `checked` | 带断言的卡片：建卡 → 查亮度 → 不达标自动回滚 |
| `variants-demo` | A/B 两组同配方各导出一张 |
| `retry-demo` | 断言永远不通过 → 演示重试与放弃 |

配方只是"参数化命令序列"，可以自己加：复制一个 JSON，改 `defaults` 与 `steps` 即可（`${var}` 替换、`variants`、`retries`、`assert`、`baseline`、`export` 都支持）。

## 基线与三路判定

`ps_judge` 的比较顺序是有原因的，不是"算个像素差"：

1. **结构**：图层树、位置、尺寸、文字属性 —— 能直接说出"Title 从 (90,760) 移到 (126,760)"，不用猜；
2. **通道**：RGB / alpha / 边缘能量 —— 抓"颜色整体偏了一点"这类结构看不出的问题；
3. **像素**：最后才统计整图差异百分比。

先比结构的好处：结构一致时直接短路，省掉像素比对；结构不一致时能说清差在哪。`examples/` 里有 4 套 demo 基线（JSON + PNG），也可以 `ps_baseline` 把自己的文档批准成基线。

## 可选：Photoshop 面板

核心的 10 个工具**不需要面板**——COM + ExtendScript 就能跑大部分命令。少数"只能在 modal 里执行"的操作（图层蒙版、按颜色选择等）需要 UXP 面板配合，安装步骤见 [panel/README.md](panel/README.md)。

## 加载 / 不加载

装上之后插件是**常驻**的：DSH 启动时会拉起一个 python MCP 服务器（空转时不碰 Photoshop，也不占端口；只有调用工具时才起 PowerShell 去连 PS）。

想"不加载"时不用改文件、不用重启，用 DSH 自带的插件开关即可：

- **界面**：设置 → 插件 → 找到 `dsh-photoshop-toolkit` → 停用/启用。停用后它的 patch 不再生效，`mcp__photoshoptoolkit__*` 工具从列表消失，MCP 服务器进程随之退出；重新启用就回来。
- **工具/脚本**：`plugin_manager` 的 `set_bundle`（`target: "dsh-photoshop-toolkit"`, `enabled: false/true`），或命令行 `dsh plugin --profile desktop disable dsh-photoshop-toolkit`。

> 注意：这是"整个 bundle 的加载开关"，不是你在输入框里切 DCC 的那种档位开关。想要 UE / Blender / Photoshop 之间一键切换、并共用一套开关服务，需要另一套 `workflow-switch`（多 DCC 调度，不在本仓库内）。

## 只下载你需要的部分

仓库本身不大，但 Release 里按用途拆了压缩包，按需取用：

| 资产 | 内容 |
|---|---|
| `dsh-photoshop-toolkit-v1.0.0.zip` | 完整仓库（等价于 clone） |
| `core.zip` | 插件 + 脚本库 + 配方 + 安装/校验脚本（**只要工具就用这个**） |
| `panel.zip` | UXP 面板 + 中继（可选） |
| `demos.zip` | 示例基线（`examples/`，可选） |

## 目录结构

```text
dsh-photoshop-toolkit/
├── ps-toolkit-server.py     # MCP 服务器（stdio JSON-RPC）
├── cordis.patch.yml.tmpl    # 模板；install.ps1 渲染成 cordis.patch.yml
├── install.ps1 / verify.ps1 / uninstall.ps1
├── toolkit/
│   ├── lib.jsx              # 41 条 ExtendScript 命令（纯 ASCII）
│   ├── ps.ps1               # COM/桥接驱动、60 个命令入口
│   ├── analyze.py           # 像素统计、差异、转换
│   ├── ps-session.ps1       # 常驻 COM 会话（:9413，可选）
│   ├── bridge.ps1           # 中继起停（:9412，可选）
│   ├── ps.cmd               # cmd 快捷入口
│   ├── recipes/             # 7 个配方
│   └── bridge/              # Node 中继（零依赖）
├── panel/                   # UXP 面板（可选）
├── scripts/                 # win-ocr.ps1、llm-small.py
├── examples/                # 4 套 demo 基线
└── docs/REFERENCE.md        # 实测细节与坑
```

## 已知限制

- **仅 Windows**：走 COM，macOS 不适用。
- **Adobe 账号门槛**：生成式填充、Neural Filters 需要登录并按 Adobe 规则计费；`aiop` 的本机 Sensei 动作（主体/移除背景）不需要登录。
- **脚本必须纯 ASCII**：`lib.jsx` 里一旦出现中文注释/字符串，ExtendScript 会解析失败——改脚本时请保持 ASCII。
- **色彩范围 / 曲线没有面板**：脚本里 `colorRange`、曲线调色板不可用，只能走 `levels` / `autoLevels`（详见 REFERENCE）。
- **图层蒙版需要 UXP modal**：没有面板时该命令不可用。
- **配方只能调 `lib.jsx` 命令**：`asset`、`analyze`、`transaction` 这类工具不在批处理上下文里。
- **批量即风险**：`batchfiles`、配方会连续改动多个文件，先在副本上跑。
- 不保证兼容未来 Photoshop 版本。

## 安全与隐私

- **无遥测**：不会向作者或第三方服务器发送数据；日志、状态文件只落在本地（`toolkit/out/`、`toolkit/bridge/`）。
- 面板中继只监听 `127.0.0.1:9412`，但**没有鉴权**——本机任意程序都能调用；不用面板时请关掉中继。
- 使用 Adobe 云端功能时，数据按 Adobe 的隐私政策处理。

## 许可

[MIT](LICENSE)。使用前请阅读 [DISCLAIMER.md](DISCLAIMER.md)。

---

## English quick start

**What it is** — a DeepSeek Harness plugin that exposes your local Adobe Photoshop 2026 as 10 MCP tools (`mcp__photoshoptoolkit__*`), backed by a 41-command ExtendScript library, 7 recipes, structure baselines and a structure → channels → pixels judge.

**Read [DISCLAIMER.md](DISCLAIMER.md) first.** Some commands close documents **without saving**; rollback depends on Photoshop history; cloud features upload images to Adobe and may be billed.

Requirements: Windows 10/11, PowerShell 5.1, Python 3.9+, a licensed Photoshop 2026, DeepSeek Harness desktop. Node.js is only needed for the optional panel.

```powershell
git clone https://github.com/zzy-super/dsh-photoshop-toolkit.git D:\tools\dsh-photoshop-toolkit
powershell -ExecutionPolicy Bypass -File D:\tools\dsh-photoshop-toolkit\install.ps1
# restart DeepSeek Harness, then ask: "check Photoshop status" -> ps_status
```

Verify: `./verify.ps1 -Live` starts the MCP server once and checks all 10 tools. Do not need it loaded all the time? Disable the `dsh-photoshop-toolkit` bundle in Settings, Plugins — it unloads the MCP server live, no restart. Remove with `./uninstall.ps1`. Command and parameter details: [docs/REFERENCE.md](docs/REFERENCE.md) (Chinese). Panel: [panel/README.md](panel/README.md).
