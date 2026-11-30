# DeepSeek Harness (dsh)

DeepSeek 官方的 Agent Harness 运行时，npm 包 [`@deepseek-ai/dsh`](https://www.npmjs.com/package/@deepseek-ai/dsh)（MIT）。

上游：<https://github.com/deepseek-ai/deepseek-harness> · 官网：<https://www.deepseek.com/harness/>

dsh 不是模型，而是一层把**模型 / 工具 / 技能 / 会话 / 工作区 / 权限 / UI**
组合起来的运行时。上游的说法是 "Model + Harness = Agent"：底层是 Cordis 插件
框架，模型适配器、工具注册表、会话日志、agent loop、调度器、沙箱、存储、UI
全部是可替换的插件。

## 本仓库里与 dsh 相关的注意事项

1. **payload 必须在 linux/amd64 里解析**。dsh 依赖树里有 6 个按平台分发的
   optional dependency（`node-addon-require-builtin`、`sherpa-onnx-node`、
   `@img/sharp`、`@vscode/ripgrep`、`@deepseek-ai/node-addon-system`、`koffi`）。
   在 macOS 构建机上解析会装进 darwin 二进制，Linux 上启动即崩。详见
   [upstream/0.2.2-rc.3/README.md](upstream/0.2.2-rc.3/README.md#payload-是怎么构建的)。

2. **Node.js >= 24.9.0 是硬门槛**，不是建议。`install.sh` 显式校验并 exit 50。

3. **端口固定 8080**（仓库的硬约束），监听默认 loopback，对外暴露靠宿主机
   反向代理。dsh 上游的 Web UI 自带**启动 token + 签名 cookie** 鉴权，这套
   机制过不了反向代理（token 每个进程现场生成，cookie 绑定浏览器发的 Host），
   所以本包默认**关掉它**，由平台自己的认证代理鉴权——见下面的
   [Web UI 的鉴权](#web-ui-的鉴权)。

4. **离线部署不能装插件**：npm 安装的 dsh CLI 会拒绝插件管理请求（`dsh plugin`
   需要 pnpm）。只能用镜像自带的 bundle。

5. **配置落在 harness home**（`~/.dsh`），而不是 profile 目录
   （`~/.dsh/profiles/web/`）。home 层的 patch 在合成顺序里排在 profile 之后，
   所以平台渲染的配置优先级高于 Web UI 写的。

6. **上游至今没有正式版**：npm 44 个版本、GitHub 全部 release 都是 `rc`/`alpha`。
   本仓库锁定 `0.2.2-rc.3`（最新一条 rc 线，channel = `beta`）。上游出正式版
   后按同一流程加一个新版本目录。

## Web UI 的鉴权

dsh 上游的 Web UI 自带一套浏览器鉴权：启动时打印一行带 token 的 `dsh web:`
URL，浏览器带上它拿到签名 cookie，之后每个请求都要带这个 cookie。没有 cookie
的请求会收到

```
401 dsh web authentication required; reopen the URL printed by dsh web.
```

这套机制**没法透过反向代理**：

- token 每个进程现场生成，重启就变，代理无从得知，也没有 URL 可以改写；
- cookie 绑定在浏览器发的 Host 上，代理改写 Host 就让刚签发的 cookie 失效。

agent web 在平台上始终挂在统一认证代理后面，所以本包默认把这套鉴权**关掉**，
由代理负责鉴权。开关是 `dsh` slot 的 `web.auth.mode`：

| mode | 行为 |
|---|---|
| `trusted-proxy`（默认） | 不查凭据，也不校验 Host/Origin 身份——上游代理就是信任边界。跨站浏览器请求仍然拒绝。 |
| `none` | 不查凭据，但保留 dsh 自带的 Host/Origin 围栏（只服务 loopback、bind 地址和 `web.trustedHosts`）。 |
| `token` | 走上游行为：启动 token + cookie，启动时打印的那行 URL 必须能透给浏览器。 |

`web.trustedHosts` 支持通配符：`*`（任意 host）和 `*.suffix`（suffix 的任意子域）。
**dsh 自己没有这个能力**——它的匹配是字面精确比较，`*` 能过校验但永远匹配不上，是
静默失效；通配符由本包的无鉴权插件兑现，方式是让上游**重跑它自己整套围栏**，
只放弃"认 Host 名字"那一半（DNS rebinding 的防线），跨站标记和 Origin 比对照旧。
`token` 模式下渲染时直接报错。

实现是一个几十行的 Cordis 插件
（[upstream/0.2.2-rc.3/web/no-auth.mjs](upstream/0.2.2-rc.3/web/no-auth.mjs)），
只放宽 Connection service 上的两个「门」：`authorizeIndex`（index 的 401）和
`admit`（`/api` 的凭据校验 + Host/Origin 围栏）。`/api` 的 HTTP 请求和
`/api/remote.mux` 的 WebSocket 升级都走 `admit`，所以一处改动就够；放行用的是
上游登录成功后浏览器拿到的同一个 owner Peer。插件装在 harness home 里、和渲染出来
的 patch 放在一起，patch 用相对路径 `./no-auth.mjs` 引用它——路径与版本无关，
agent 升级后已渲染的配置依然有效。

> **注意**：`trusted-proxy` 模式下 dsh 不再校验请求的 Host，所以**能访问到
> 8080 端口的一方就等于拥有这个 agent**（默认只监听 loopback，端口靠平台的
> 代理暴露，代理是唯一的信任边界）。`none` 模式保留 dsh 自带的围栏，适合
> 想在代理之外再加一道限制的部署——但注意它要求请求的 Origin 等于它发的 Host，
> **代理改写 Host 的部署在 `none` 下会 403**，那种部署请用 `trusted-proxy`。

## 版本

| 版本 | channel | 说明 |
|---|---|---|
| 0.2.2-rc.3 | beta | 2026-11-13 发布，npm `next` 标签，当前最新 |
