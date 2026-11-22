# 安全策略

## 支持范围

| 版本 | 状态 |
|---|---|
| 1.1.x | ✅ 接受安全报告 |
| ≤ 1.0.x | ❌ 内部迭代版本，请先升级 |

## 报告漏洞

**不要开公开 Issue。** 请用 GitHub 的
[Private vulnerability reporting](https://github.com/Anat0le7204/fnwebdesk/security/advisories/new)
提交，或在仓库 Security 页面点「Report a vulnerability」。

请尽量包含：

- 影响版本（`grep '^version' fpk/manifest`）
- 复现步骤 / PoC
- 影响面判断（是否需已登录、是否需本机访问）

我会在 7 天内回应，修好后在 CHANGELOG 的 `Security` 段落署名致谢（除非你要求匿名）。

## 威胁模型（部署前请读完）

这套东西的设计前提是**「局域网内可信、公网必须加壳」**：

| 面 | 现状 | 建议 |
|---|---|---|
| 传输 | `http://` 明文，VNC 密码在 WS 握手时按 noVNC 的默认方式传递 | **公网必须**套 HTTPS 反代（Nginx / Caddy），并透传 `Upgrade` |
| 入口 | 6081 是唯一对外端口；6080/5901 默认只监听 `127.0.0.1` | 不要用 `--bind 0.0.0.0` 直接对公网 |
| 认证 | VNC 密码（`VncAuth`，RFB 只取前 8 位有效） | 用 8 位以上随机串；共享给他人时定期 `passwd` 更换 |
| 明文密码 | `AUTOLOGIN=on` 时密码写在 `/etc/fnwebdesk/deploy.conf`（0644），供 FPK 一键进入 | 多用户/不可信环境请 `--autologin off` |
| 权限 | 默认 `--user root`，桌面进程即 root | 强烈建议 `--user <专用账号>` |
| 锁屏 | 网页会话内**关闭**了屏保与锁屏 | 这是可用性取舍：VNC 里锁上无法解锁。桌面内的敏感操作请自行注意 |
| 黑名单 | Xvnc 黑名单阈值放宽到 1000/1s | 因为只允许本机回环连接；若你改成对外监听，请调回默认 |

## 不认为是漏洞的情况

- 未加 HTTPS 时密码可被中间人看到 —— 已在上面写明，属部署方式问题；
- 同一 display 的多个客户端能看到同一个桌面 —— 这是 `-AlwaysShared` 的设计；
- 关掉锁屏导致物理接触者能看到桌面 —— 同上，属取舍，已在文档声明。
