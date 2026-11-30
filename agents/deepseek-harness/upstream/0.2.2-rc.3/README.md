# dsh 0.2.2-rc.3 — DeepSeek Harness

DeepSeek 官方的 Agent Harness 运行时（npm 包 `@deepseek-ai/dsh`，MIT）。
它本身不是模型，而是一层把**模型 / 工具 / 技能 / 会话 / 工作区 / 权限 / UI**
组合起来的运行时——上游自己的说法是 "Model + Harness = Agent"。

- 上游：<https://github.com/deepseek-ai/deepseek-harness>
- npm：<https://www.npmjs.com/package/@deepseek-ai/dsh>
- 本版上游 tarball：`https://registry.npmjs.org/@deepseek-ai/dsh/-/dsh-0.2.2-rc.3.tgz`
  （sha256 `b8f5a72660270cdded0f4c4fa0cfdc0cf851c261f09bbcf5e2bb56019bab0873`）

> **版本说明**：截至打包日，DeepSeek Harness 从未发布过非预发布版本——npm 上 44 个
> 版本、GitHub 上全部 release 都是 `rc` / `alpha`。本包锁定的是其中最新的一条
> release candidate 线（`0.2.2-rc.3`，2026-11-13 发布，npm `next` 标签），
> channel 标为 `beta`。上游发布正式版后，用同样的流程加一个新版本目录即可。

---

## 运行要求

| 项目 | 要求 | 来源 |
|---|---|---|
| OS | Linux | 本仓库的打包约定 |
| 架构 | x86_64 | 同上（dsh 的 npm 树同时有 arm64 变体，但本仓库只打包 x86_64） |
| Node.js | **>= 24.9.0** | `@deepseek-ai/dsh` 的 `engines.node` |
| 系统包 | `ca-certificates` | Node 出站 TLS |

Node 的版本不是建议而是硬门槛：dsh 的 `package.json` 写死了
`"engines": { "node": ">=24.9.0" }`，而 npm 的 engines 检查只是提示性的——
用旧 Node 依然能把 `dsh` 拉起来，然后在某个懒加载的依赖里炸掉。`install.sh`
因此显式校验版本，不满足直接 exit 50。

---

## payload 是怎么构建的（重要）

`payload/dsh/` 是 **npm global-prefix 布局**：

```
payload/dsh/
├── bin/dsh -> ../lib/node_modules/@deepseek-ai/dsh/lib/bin.js   (符号链接)
└── lib/node_modules/@deepseek-ai/dsh/
    ├── lib/…                       # CLI 本体
    ├── docs/…                      # 上游文档（含 config-catalog.md）
    └── node_modules/…              # 全部传递依赖
```

构建命令（**必须在 linux/amd64 容器里跑**）：

```bash
docker run --rm --platform linux/amd64 \
  -v "$PWD:/out" -w /out -e HOME=/tmp/home -e npm_config_cache=/tmp/npm-cache \
  node:24-bookworm bash -c '
    mkdir -p /out/agents/deepseek-harness/upstream/0.2.2-rc.3/payload/dsh
    npm install --prefix /out/agents/deepseek-harness/upstream/0.2.2-rc.3/payload/dsh \
      --global --no-audit --no-fund "@deepseek-ai/dsh@0.2.2-rc.3"'
```

### 为什么必须在 Linux 里解析依赖

dsh 的依赖树里有 6 个**按平台分发的 optional dependency**：

| 包 | 平台变体 |
|---|---|
| `node-addon-require-builtin` | `linux-x64-gnu` / `linux-arm64-gnu` / `darwin-*` / `win32-*` |
| `sherpa-onnx-node` | `sherpa-onnx-linux-x64` / `linux-arm64` / `darwin-*` / `win-*` |
| `@img/sharp` (+ libvips) | `sharp-linux-x64` / `linux-arm64` / `darwin-*` … |
| `@vscode/ripgrep` | `ripgrep-linux-x64` / `linux-arm64` / `darwin-*` … |
| `@deepseek-ai/node-addon-system` | `node-addon-system-linux-x64` / `linux-arm64` / `darwin-*` |
| `koffi`（经 `libreoffice-kit`） | `@koromix/koffi-linux-x64` / `linux-arm64` / … |

npm 只安装与**当前执行环境**匹配的变体。在 macOS 构建机上跑 `npm install --global`，
装进去的是 `darwin-arm64` 的二进制；Linux 目标机上这些原生模块全部缺失——
**安装照样成功，只有 dsh 启动时才炸**。这是本仓库最隐蔽的一类坑，所以 payload
一律在 `linux/amd64` 容器里解析。

> 同理，`node-pty` 把所有平台的 prebuild 都打进同一个包里，所以它不是问题；
> 真正要命的是上表这些用 optional dependency 分发的。

---

## 配置

两个 slot，两个文件：

| Slot | 落盘路径 | 内容 |
|---|---|---|
| `dsh` | `~/.dsh/cordis.patch.yml` | provider 路由 + 默认模型 + Web UI 的鉴权策略（Cordis patch 层） |
| `dsh-credentials` | `~/.dsh/.credentials.yaml` | 凭据存储（`{version: 1, refs: {…}}`） |

`~/.dsh/cordis.patch.yml` 落在 **harness home**（`$DSH_HOME`，默认 `~/.dsh`）。
dsh 的合成顺序是：bundle patch → profile 的 `cordis.patch.yml` → **harness home 的
`cordis.patch.yml`** → `--patch` 覆盖层。home 这一层排在 profile 之后，所以**我们
渲染的配置优先级高于 Web UI 在 Settings → Models 里写的东西**。

渲染出来的是 JSON（`.yml` 后缀但内容是 JSON）。这不是偷懒：

- dsh 用 `yaml.load(content, { schema: yaml.JSON_SCHEMA.extend(JsExpr) })` 解析
  用户 patch 层——js-yaml 的 **JSON schema**；
- 凭据文档用 `yaml` 包的 YAML 1.2 解析器读。

JSON 在这两种方言下都合法。好处是目标机上**不需要 YAML 生成器**（`jq` 已经是
必装工具），输出确定，且模型 id / endpoint URL 不会被引号规则坑到。

### 平台侧注入的两件事

| 位置 | 关键字 | 含义 |
|---|---|---|
| `dsh.provider.apiKeyEnv` | 普通字符串 | 凭据引用名（`[A-Z_][A-Z0-9_]*`），必须出现在 `dsh-credentials.refs` 里 |
| `dsh-credentials.refs.<NAME>` | `x-secret-source: virtual_key` | 平台在部署时把绑定的 virtual key 写进来 |

`refs` 里为每个内置 provider 声明了 `DEEPSEEK_API_KEY`、`OPENAI_API_KEY` 等条目；
`refs` 这个 map 的每个值都带 `x-secret-source: virtual_key`，所以引用名可以自定义
（比如指向平台网关的 `LITELLM_API_KEY`）。只有 `provider.apiKeyEnv` 指名的那一个
会被 dsh 读到，其余是惰性的。

---

## 服务

```
dsh web --no-open --port 8080
```

- `--port 8080`：本仓库的服务端口硬约束（systemd unit 是把 `command[]` 原样拼成
  `ExecStart=`，没有端口覆盖通道）。
- `--no-open`：无头服务器上不要去开浏览器。上游默认 `openBrowser: true`，
  失败时只打一行诊断然后继续跑。
- 默认监听 **loopback**（`127.0.0.1`）。dsh 明确拒绝通配地址（`--host` 只接受
  一个具体的本地 IPv4/IPv6），所以对外暴露需要宿主机上的反向代理——和
  openclaw 的部署形态一致。

**鉴权**：dsh 上游自带一套**浏览器**鉴权——启动 token + 签名 cookie。启动时会打印
一行带 token 的 `dsh web:` URL，浏览器带上它拿到 cookie，之后就不用 token 了；没有
合法 cookie 的请求会收到

```
401 dsh web authentication required; reopen the URL printed by dsh web.
```

这套机制**过不了反向代理**，所以本包默认把它关掉：

- token 是**每个进程现场生成**的，重启就变，代理无从得知，也没有一个可以改写的 URL；
- cookie 绑定在**浏览器发的 Host** 上，代理改写 Host 就会让刚签发的 cookie 立刻失效。

平台自己的认证代理已经在做鉴权了，dsh 再叠一层只会产生一个运维修不掉的 401。开关在
`dsh` slot 的 `web` 段：

| `web.auth.mode` | 行为 |
|---|---|
| `trusted-proxy`（默认） | 不查凭据，也不校验 Host/Origin 身份——上游代理就是信任边界。跨站浏览器请求（`sec-fetch-site`）仍然拒绝，所以公网上的页面没法借用户的浏览器驱动 agent。 |
| `none` | 不查凭据，但保留 dsh 自带的 Host/Origin 围栏：仍然只服务 loopback、自身 bind 地址和 `web.trustedHosts` 里声明的 authority。 |
| `token` | 完全走上游行为：启动 token + 签名 cookie，Host/Origin 围栏也原样保留。这时启动时打印的那行 URL 必须能透给浏览器。 |

`trusted-proxy` / `none` 由 `web/no-auth.mjs` 实现，`token` 模式下这个插件根本不会
被渲染进 patch。

### `trustedHosts` 的通配符

**dsh 自己没有通配符**：`trustedHosts` 的匹配是**字面精确比较**，而且 `*` 能通过
上游的校验（`new URL('http://*')` 不报错），所以写 `trustedHosts: ["*"]` 不会崩，
但**永远匹配不上任何请求**——是个静默失效的坑。

本包把它补上了：`*`（任意 host）和 `*.suffix`（suffix 的任意子域，不含 suffix
本身）由 `web/no-auth.mjs` 兑现。做法是——请求的 Host 命中通配符时，把这个 Host
**临时**交给上游当成 trusted authority，让上游**重跑它自己整套围栏**：跨站标记
（`sec-fetch-site`）和 Origin 比对依然照旧。

所以通配符放弃的只是围栏里**认 Host 名字**那一半（DNS rebinding 的那道防线），
别的都没放弃。注意它比 `trusted-proxy` **更严**：通配符要求请求的 Origin 仍然等于
它自己发的 Host，所以**代理改写 Host 的那种部署在 `none` + 通配符下会 403**——
那种部署用 `trusted-proxy` 就对了。

`token` 模式下 dsh 用的是自己那套没有通配符的围栏，渲染时直接**报错**（exit 70），
不会闷声吞掉。

> dsh 启动时**仍然会打印**那行带 token 的 `dsh web:` URL——那是上游 `dsh web` 自己的
> 行为，和鉴权开关无关。关掉鉴权之后这行 URL 不再需要透给浏览器，直接用
> `http://<host>:8080/` 就行。

### 关闭自带鉴权是怎么做到的

`web/no-auth.mjs` 是一个几十行的 Cordis 插件，只动 Connection service 上的两个
「门」：

| 门 | 上游行为 | 关掉之后 |
|---|---|---|
| `authorizeIndex` | 没有合法 cookie 就 401 | 一律放行 |
| `admit` | 校验 cookie / API 凭据，再过 Host/Origin 围栏 | 按 `mode` 放行：`none` 只摘掉凭据校验、围栏原样保留；`trusted-proxy` 连 Host/Origin 身份校验一起摘掉，但仍拒绝跨站请求（`sec-fetch-site`） |

`/api` 的 HTTP 请求和 `/api/remote.mux` 的 WebSocket 升级**都**走 `admit`
（升级走 `admitConnection`，它内部调 `admit`），所以改这一处就够。放行用的是
`browserPeer`——和上游登录成功后浏览器拿到的是同一个 owner Peer，Web UI 的权限
一字不减。

插件装的每个成员在使用前都会先检查，所以上游改名之后这里会**响亮地失败**，而不是
悄悄把鉴权留在原地。

插件装在 **harness home**（`$DSH_HOME/no-auth.mjs`，默认 `~/.dsh/no-auth.mjs`），
和渲染出来的 patch 放在一起：patch 里用**相对路径** `./no-auth.mjs` 引用它，dsh
会相对 patch 文件自己解析。这个路径与版本无关，所以 agent 升级之后，已经渲染好的
配置依然指向同一个文件、依然有效。

---

## 已知限制

- **上游没有正式版**，本包是 release candidate。dsh 的插件契约在 rc 之间仍可能变。
- **npm CLI 不支持插件管理**。`dsh plugin` 需要 pnpm，且 npm 安装的 CLI 会直接
  拒绝插件管理请求。所以**离线部署无法装第三方插件**，只能用镜像里自带的 bundle。
- **payload 很大**：解包后 1.2 GB（主要是 `libreoffice-kit-wasm` 153 MB、
  Web 前端、以及 42 个 provider 的模型目录）。压缩后小得多，但仍然是本仓库
  目前最大的一个包。
- **`~/.dsh` 不会在卸载时删除**——里面可能有用户想保留的会话记录。
- `DSH_HOME` 若被设为非默认路径，`manifest.configs[].render_to` 里写死的
  `~/.dsh/...` 就不再成立，需要同步改 manifest。

---

## 打包 / 校验

```bash
# payload 完整性（npm 树的 import 可解析性）
python3 tools/verify-payload.py agents/deepseek-harness/upstream/0.2.2-rc.3

# tarball 与 bundle 逐文件一致（符号链接仍是符号链接）
python3 tools/verify-tarball.py agents/deepseek-harness/upstream/0.2.2-rc.3 \
  dist/deepseek-harness-upstream-0.2.2-rc.3.tar.gz

agentpkg package verify agents/deepseek-harness
agentpkg package build agents/deepseek-harness --version 0.2.2-rc.3 --out dist
```

> **`manifest.checksums` 要先刷新。** `agentpkg package build` 只**校验** checksums，
> 不重算——改过 `install.sh` / `uninstall.sh` 之后它会直接 fail：
> `checksum mismatch for install.sh`。`tools/pack.sh` 会在打包前自动重算并回写
> `manifest.json`；走 Go 那条路时得自己先重算这两个文件的 SHA256 再写回
> `manifest.checksums`。
>
> tarball 里内嵌的 `manifest.json` 的 `tarball.sha256` 恒为 `sha256:TBD`
> （自引用哈希不稳定），权威哈希在 `dist/*.tar.gz.sha256` 和 `dist/index.json` 两处。
