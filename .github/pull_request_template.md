## 这个 PR 做了什么

<!-- 一句话说明；关联 Issue 用 "Closes #12" -->

## 类型

- [ ] `fix` 修 bug
- [ ] `feat` 新功能
- [ ] `docs` 文档
- [ ] `test` 测试
- [ ] `refactor` 重构（不改行为）
- [ ] `chore` 构建 / CI

## 影响面

- [ ] `deploy/fnwebdesk-deploy.sh`（影响已部署的机器）
- [ ] `fpk/`（需要重新打包与安装）
- [ ] 仅文档 / 测试

## 怎么验证的

- [ ] `make test` 全绿（部署 72 项 + 反代 31 项）
- [ ] `make build` 能出 `dist/fnwebdesk.fpk`
- [ ] 真机装过（系统 / 架构：______）；**没在真机验证**（请维护者补测）

<details>
<summary>diagnose 输出（涉及部署脚本时贴）</summary>

```
sudo bash deploy/fnwebdesk-deploy.sh diagnose --hours 6
```

</details>

## 检查清单

- [ ] 换行是 LF，没有把 CRLF 带进来
- [ ] 没有提交密码、内网 IP、`deploy.conf`
- [ ] 没有引入新的运行时依赖（FPK 里只有 node 本体）
- [ ] 改了行为的话，CHANGELOG 加了条目
