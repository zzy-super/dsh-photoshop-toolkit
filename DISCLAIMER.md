# 免责声明 / Disclaimer

> 本文件是对 [LICENSE](LICENSE)（MIT）的补充说明，不改变 MIT 的授权条款。
> 下载、安装、运行或修改本项目，即视为你已阅读、理解并同意以下全部内容；如果不同意，请立即停止使用并删除本项目。
>
> This file supplements the [LICENSE](LICENSE) (MIT) and does not change its terms. By downloading, installing, running, or modifying this project you confirm that you have read, understood, and accepted everything below. If you do not agree, stop using the project and delete it.

---

## 一、非官方项目

- 本项目是**个人开源项目**，由社区维护，**不是 Adobe 官方产品**，也不是 DeepSeek Harness 官方产品。
- 与 Adobe Inc. 及其关联公司**没有任何隶属、合作、赞助或背书关系**；与 DeepSeek Harness 的维护方同样没有隶属或背书关系。
- 项目名称中出现的 Adobe、Photoshop、DeepSeek 等字样仅用于**说明兼容性与用途**，相关商标归各自权利人所有。

## 二、你必须具备的前提

- 你需要**自行拥有合法授权的 Adobe Photoshop**（本项目按 Photoshop 2026 验证，其他版本不保证可用）以及有效的 Adobe 账号。
- 本项目通过 COM / ExtendScript / UXP 自动化**你自己机器上已授权的 Photoshop**，属于对你已获授权软件的操作；你仍需遵守 Adobe 的最终用户许可协议（EULA）、生成式 AI 相关条款以及所在地区的法律。
- 你需要自行准备 Python 3、PowerShell 与 Node.js（仅面板需要）等运行环境。

## 三、风险提示（请务必阅读）

自动化会真实操作你的 Photoshop 和你的文件，以下风险由使用者自行承担：

1. **未保存的修改可能丢失。** 部分命令（例如导出、预览、批量、菜谱）在完成后会**不保存直接关闭文档**，文档里未保存的改动会消失。请始终在**已备份、可丢弃**的工程上使用，或先手动另存。
2. **不可逆的文档改动。** 事务回滚依赖 Photoshop 的历史记录；崩溃、断电、历史记录被清空、模态对话框卡住等情况都可能让回滚失效，改动无法恢复。
3. **软件稳定性。** 通过 COM / 脚本驱动 Photoshop 可能触发崩溃、卡死、弹窗阻塞；面板依赖的 UXP 服务也可能掉线，导致命令超时或失败。
4. **云端功能会产生费用与数据传输。** 生成式填充、Neural Filters 等由 Adobe 云端完成，会把相关图像上传到 Adobe 服务器，并可能消耗你的生成额度、按 Adobe 的规则计费，受 Adobe 服务条款约束。
5. **批量操作影响范围大。** 配方（recipe）与批量命令会连续执行多步操作，请先在小文件上演练。
6. **不适用于高价值场景。** 本项目**不适合**用于无法承受返工的商业交付、法务取证、医疗影像、印刷付印等场景，除非你自己完成了充分验证。

## 四、无担保

本项目按 **MIT 许可「按现状（AS IS）」** 提供，**不附带任何明示或默示的担保**，包括但不限于对适销性、特定用途适用性、正确性、稳定性、无中断、无错误以及不侵犯第三方权利的担保。本项目**不保证**在未来的 Photoshop 版本、Windows 版本或 DSH 版本上继续可用。

## 五、责任限制

在适用法律允许的最大范围内，**作者及所有贡献者不对因使用或无法使用本项目而产生的任何直接、间接、偶然、特殊、惩罚性或后果性损失承担责任**，包括但不限于：数据或文件丢失、工程损坏、业务中断、利润损失、重新制作的成本、账号被限制或封禁、Adobe 服务费用、因违反第三方条款或许可协议而产生的责任、以及任何法律纠纷。

你使用本项目的风险由你自行承担；是否使用、如何使用、以及在什么数据上使用，完全由你决定。

## 六、合规使用

使用本项目时，你应自行确保：

- 不用于侵犯他人著作权、肖像权、商标权或其他合法权益；
- 不用于绕过软件授权、破解、规避技术保护措施；
- 不用于生成、传播违反所在地法律或平台规则的内容；
- 遵守 Adobe 的相关条款以及你所在组织的内部规范。

## 七、隐私与数据处理

- 本项目**不包含遥测**，默认**不会**向作者或任何第三方服务器发送数据。
- 运行过程中会在本地产生日志、状态文件、临时文件（例如 `toolkit/out/`、面板的 `state.json`）；这些文件由你自行保管和清理。
- 当你使用 Adobe 的云端功能时，相关数据按 Adobe 的隐私政策处理，与本项目作者无关。

## 八、无技术支持义务

作者不承诺提供技术支持、修复、更新或响应时间。Issue / PR 由维护者视情况处理，不构成任何服务承诺。

## 九、条款变更

本免责声明可能随项目更新而修订，**以仓库中的最新版本为准**。继续使用即视为接受修订后的条款。

---

## English summary

This is a **personal, unofficial open-source project**. It is **not affiliated with, endorsed by, or sponsored by Adobe Inc. or the DeepSeek Harness maintainers**. Adobe and Photoshop are trademarks of Adobe Inc.

You must own a valid Adobe Photoshop license and comply with Adobe's EULA and the laws of your jurisdiction. The toolkit drives **your own licensed Photoshop** through COM / ExtendScript / UXP.

**Risks you accept:** automation can modify, close, or corrupt documents (some commands close documents **without saving**); rollback depends on Photoshop history and can fail; Photoshop or the UXP service may crash or hang; cloud features (Generative Fill, Neural Filters) upload image data to Adobe and may consume paid credits; batch recipes act on many steps at once. Always work on backed-up, disposable files.

**No warranty. Use at your own risk.** The software is provided "AS IS" under the MIT License, without warranty of any kind. To the maximum extent permitted by law, the authors and contributors accept **no liability** for data loss, project damage, business interruption, lost profits, account restrictions, Adobe charges, or any other direct or indirect damages arising from use of this project.

**No telemetry.** Nothing is sent to the author; local logs and state files are yours to manage. Data processed by Adobe cloud features is governed by Adobe's policies.

Use it lawfully: no copyright or likeness infringement, no license circumvention, no illegal content. No support obligation is implied.
