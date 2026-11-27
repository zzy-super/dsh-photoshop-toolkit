# 可选：Photoshop 面板（UXP）

核心的 10 个 MCP 工具**不需要这个面板**：COM + ExtendScript 能跑绝大部分命令。
面板只补齐少数"只能在 modal 执行上下文里"的操作 —— 主要是**图层蒙版**、**按颜色选择**、以及部分 AI 动作。

> 面板是可选组件，装不上不影响核心功能；装之前请先确认核心已经跑通（`verify.ps1 -Live` 通过）。

## 组成

```text
panel/                 # UXP 面板（Adobe 的插件目录结构）
├── manifest.json      # host: PS >= 22.0，apiVersion 2（缺了 photoshop.constants 会拿不到）
├── index.html
├── main.js            # 面板逻辑：轮询 :9412，执行 batchPlay（executeAsModal）
└── icons/
toolkit/bridge/        # 中继（零依赖 Node，127.0.0.1:9412）
├── bridge-server.js
└── start-hidden.vbs   # 无窗口启动（install.ps1 会渲染其中的 node 与目录）
```

面板 ↔ 中继 ↔ `ps.ps1` 的关系：`ps.ps1` 把需要 modal 的命令 POST 到中继 `/exec`，中继长轮询把命令交给面板，面板在 Photoshop 里 `executeAsModal` 执行后把结果 POST 回 `/result`。队列会落盘到 `toolkit/bridge/state.json`，中继重启不丢命令。

## 安装步骤

1. 安装 **UXP Developer Tool**（Adobe Creative Cloud 里可装）。
2. 在 Photoshop 里打开「插件 → 开发 → 开发人员模式」（或 UXP Developer Tool 里的 Developer Mode）。
3. UXP Developer Tool → **Add Plugin** → 选本仓库的 `panel/manifest.json` → **Load**。
4. 启动中继（二选一）：

   ```powershell
   powershell -ExecutionPolicy Bypass -File toolkit\bridge.ps1 start     # 推荐
   node toolkit\bridge\bridge-server.js                                  # 或者直接跑
   ```

5. 面板里应该显示已连接；回到 DSH 调 `ps_status`，`relay.ok = true`、`panel = true` 就说明链路通了。

可选：常驻 COM 会话（写入命令更快，省掉每次 ~0.4s 的 COM 附着）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File toolkit\ps-session.ps1 -Port 9413
```

## 验证

```text
ps_status
→ sessionPort.listening = true
→ relay.error 不存在
→ sentry.verdict = "ok"
```

命令层面验证蒙版：

```text
ps_run command=mask params={mode:"revealAll"}
```

## 关闭 / 卸载

```powershell
powershell -ExecutionPolicy Bypass -File toolkit\bridge.ps1 stop
```

UXP Developer Tool 里 Unload 面板即可；不需要时把 `panel/` 删掉也不影响核心。

## 注意

- 中继**没有鉴权**，只绑 `127.0.0.1:9412`；本机其他程序可以调用它执行 batchPlay。不用时请停掉。
- 面板每个命令都包一层 `executeAsModal`，**写入类命令走 COM/常驻会话更快**（实测 211ms vs 284ms）。`ps.ps1` 只在 `mask` / `live` / `uxp` 三条命令上走面板，其余仍然走 COM；想强制走面板可以加 `-UseUxp`。
- 面板停轮询超过 20 秒会被中继判为卡死，`/exec` 直接 503，不会一直干等。
- 命令会排队落盘：面板关着时投递的变更类命令，会在面板回来后执行——**只能执行一次的操作**请显式传 `ttlMs` 并在调用侧做幂等。
