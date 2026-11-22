# 贡献指南

欢迎 PR、Issue，以及「我按文档装成功了 / 装失败了」这类反馈 —— 后者对兼容性最有价值。

## 先看看这些

- [README](README.md) —— 项目是什么、怎么装
- [docs/architecture.md](docs/architecture.md) —— 为什么这样设计（改架构前请先读）
- [docs/manual.md](docs/manual.md) —— 完整参数与排障

## 开发环境

只需要 **bash + node**（Python 仅打包/生成图标时才用）：

```bash
git clone https://github.com/Anat0le7204/fnwebdesk.git
cd fnwebdesk
make test        # 语法检查 + 两套功能测试，约 1 分钟
```

测试**不需要 NAS**：`tools/test-deploy.sh` 会造一个沙箱，用桩程序替换
`systemctl / apt-get / id / getent / vncpasswd`，再用 Node 真监听端口冒充 VNC 与 noVNC；
`tools/test-server.js` 造一个假后端验证反代（含 WebSocket 隧道）。

改完代码请确保：

```bash
make test        # 全绿
make build       # 能打出 dist/fnwebdesk.fpk
```

## 仓库约定

| 项 | 约定 |
|---|---|
| 换行 | **一律 LF**。CRLF 会让 bash 报 `$'\r': command not found`，`.gitattributes` 之外的补救成本很高 |
| Shell | `bash` 4+，`set -uo pipefail`；不要引入 `jq`、`yq` 之类飞牛上未必有的依赖 |
| Node | 零第三方依赖（FPK 运行环境只保证有 node 本体） |
| 注释 | 中文优先，写**为什么**而不是**做了什么** |
| manifest | `fpk/manifest` 的字段值里**不能出现 ASCII 分号**（fnpack 当注释截断）；也不能写多行 |
| 提交 | [Conventional Commits](https://www.conventionalcommits.org/zh-hans/)：`feat:` `fix:` `docs:` `test:` `refactor:` `chore:` |

## 改完之后

1. `make test` 全绿；
2. 涉及部署脚本的改动，请贴一段 `diagnose` 的输出（真机或沙箱都行）；
3. 涉及 FPK 的改动，请说明是否已在真机装过 —— 没有的话明确写「未真机验证」，我会在合并前补测。

## 真机验证的安全姿势

部署脚本会写 systemd 单元、装 apt 包。在**不是主力 NAS** 的机器上试，或者至少先：

```bash
sudo bash deploy/fnwebdesk-deploy.sh uninstall    # 记住怎么退
sudo bash deploy/fnwebdesk-deploy.sh install --user <专用账号>
```

**不要**在 PR 里提交任何真实密码、内网 IP、`deploy.conf`。

## 报告问题

用 [Bug 模板](https://github.com/Anat0le7204/fnwebdesk/issues/new?template=bug_report.yml)，附上：

```bash
sudo bash deploy/fnwebdesk-deploy.sh diagnose --hours 24
```

脱敏后再贴（IP、用户名、密码）。

## 行为准则

参与本项目即表示同意遵守 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。
