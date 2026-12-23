# Handoff — codex-remaining

## Completed
- 2026-09-16：用瘦身判据对**真实代码**做了第一次审查（此前的测试只用 `scratch_probe.swift` 这类探针验证机制，没有审过真实代码）。
- 2026-09-16：版本号双写已修复，`main.swift` 从 `CFBundleShortVersionString` 读取 app-server `clientInfo.version`（commit `51cdd0e`）。

## Current State
- 2026-12-22：菜单改为统一行视图，删除 `agy` 重复取数，Muse 登录失效时立即报失败。版本号未改，未发 release。
- 2026-12-23：owner 决定删除 lean-review 试点（脚本、测试、hook 配置、验收文档），与另一试点仓同步删除；历史见 git。
- 2026-12-23：GitHub macOS 与 Windows 检查在 `855a9eb` 均通过；此前 `c621752`、`ee52769` 的 macOS 项因 GitHub 没分到 Mac 机器被取消，未执行。

## Next Steps（按优先级）
1. **legacy `rateLimits` 兼容路径**（判据4，**待核实，先别删**）：`main.swift:33` 的 `rateLimits` 与 `rateLimitsByLimitId` 并存，`:90-93` 优先取后者。要删必须先确认**支持的 codex-cli 最低版本**——本机 0.147.0 走新字段，不代表所有用户。没有这个结论前保留。
2. **`~/.muse-usage.json` 回退**：2026-12-23 实测 Muse 网页读取已恢复，前置条件满足；文件停在 12 月 2 日，建议删除 `MuseReader` / `parseMuseUsage`，待 owner 决定。
3. **陈旧本地分支**（范围外，只报告）：`signed-notarized-distribution`（本地+远端，已决定永久不合并）、`v0.2.0-distribution`、`archive/local-main-pre-consolidation-20260913`、`docs/install-experience`。删远端分支需要你拍板。

## Key Decisions
- `build-app.sh:95-97` 的 ad-hoc `codesign` **不是**公证残留，是当前发布流程的一部分，保留。
- 付费 Apple Developer Program 已被明确拒绝，`signed-notarized-distribution` 不合并、不打 tag，不要再提证书/公证方案。
