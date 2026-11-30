# 贡献指南 — 新增 (agent, version) 包

本 SOP 面向**新增一个现有 agent 的新版本**。要新增全新的 agent，请看末尾 [§ 新增 agent](#新增-agent)。

## 准备

打包主机需要：

- `bash ≥ 4`、`coreutils`、`findutils`、`grep`、`sed`、`awk`、`tar`、`gzip`、`sha256sum`、`curl`
- `node`（仅当打包 openclaw 时需要 `npm pack`）
- `python3 ≥ 3.11` + `pip`（仅当打包 hermes-agent 时）
- `docker`（仅当打包 deepseek-harness 时需要——它的依赖树必须在 linux/amd64 容器里解析，见步骤 3）
- 联网访问上游 registry（npm / PyPI / GitHub Releases）
- 已编译的 `agentpkg`：`make build-agentpkg`，产物在 `bin/agentpkg`

---

## 步骤 1 — 选 source 子树

- `upstream/`：1:1 镜像上游公开发布
- `ours/`：内部 fork / patch / 自定义构建

```bash
mkdir -p agents/<agent>/upstream/<version>
cd agents/<agent>/upstream/<version>
mkdir -p payload runtime files migrate
```

这个目录**就是**未来 tarball 的根——一切从这里打包。

---

## 步骤 2 — 拉上游 artifact

```bash
# opencode — GitHub Releases 上的 static binary
./tools/fetch.sh opencode upstream 1.18.9

# openclaw — npm tarball
./tools/fetch.sh openclaw upstream 2026.7.2

# hermes-agent — pip wheels (含所有传递依赖)
./tools/fetch.sh hermes-agent upstream 0.19.0

# deepseek-harness — npm 包 @deepseek-ai/dsh（只固定上游 artifact；payload 树另见步骤 3）
./tools/fetch.sh deepseek-harness upstream 0.2.2-rc.3
```

每个 `fetch.sh`：

1. 解析上游规范 URL（并 pin 上游 artifact 的 SHA256）
2. 下载到 `payload/`
3. 写一份带 `agent`/`source`/`version`/`upstream.sha256` 的 stub `manifest.json`

重复运行是安全的——会先比 SHA256，已分叉的 payload 拒绝覆盖。

---

## 步骤 3 — 离线预解析依赖

target 端装的时候**不能联网**。所以 payload 必须把所有依赖都打包好：

```bash
# openclaw：解析整棵 npm 树到 payload/openclaw/（global prefix 布局）
NPM_REGISTRY=https://registry.npmmirror.com/ \
  npm install --prefix agents/openclaw/upstream/<v>/payload/openclaw \
    --global --no-audit --no-fund \
    openclaw@<v>

# hermes-agent：下载全部传递 wheel（linux manylinux）
python3 -m pip download \
  --dest agents/hermes-agent/upstream/<v>/payload/wheels \
  --index-url https://mirrors.aliyun.com/pypi/simple/ \
  --python-version 3.12 \
  --platform manylinux2014_x86_64 \
  --only-binary=:all: \
  "hermes-agent==<v>"
```

**deepseek-harness 的依赖树必须在 linux/amd64 容器里解析。** 这一条没有例外：

```bash
docker run --rm --platform linux/amd64 \
  -v "$PWD:/out" -w /out -e HOME=/tmp/home -e npm_config_cache=/tmp/npm-cache \
  node:24-bookworm bash -c '
    mkdir -p /out/agents/deepseek-harness/upstream/<v>/payload/dsh
    npm install --prefix /out/agents/deepseek-harness/upstream/<v>/payload/dsh \
      --global --no-audit --no-fund "@deepseek-ai/dsh@<v>"'
```

原因是 dsh 的依赖树里有 6 个**按平台分发的 optional dependency**
（`node-addon-require-builtin`、`sherpa-onnx-node`、`@img/sharp` + libvips、
`@vscode/ripgrep`、`@deepseek-ai/node-addon-system`、`koffi`）。npm 只安装与
**当前执行环境**匹配的变体——在 macOS 构建机上解析，装进去的是 darwin 二进制。
目标机上的表现是：**安装成功，启动即崩**，因为原生模块是在运行时才被 require 的。

> 在 Apple Silicon 上跑容器时还要注意：默认镜像是 arm64，`uname -m` 可能报
> `x86_64`（Rosetta 翻译）而 `node -e "process.arch"` 仍是 `arm64`。
> **必须显式加 `--platform linux/amd64`**，并且装完后核对
> `payload/dsh/lib/node_modules/@deepseek-ai/dsh/node_modules/` 下装的是
> `*-linux-x64` 而不是 `*-linux-arm64`。

装完后把目录属主改回当前用户（容器以 root 跑会留下 root 拥有的文件）：

```bash
docker run --rm --platform linux/amd64 -v "$PWD:/out" -w /out node:24-bookworm \
  chown -R "$(id -u):$(id -g)" /out/agents/deepseek-harness/upstream/<v>/payload
```

`agentpkg package build` 把 `payload/` 整目录打进去。装的时候 install.sh 用 vendored tree：

- npm：`cp -a payload/openclaw/. $DEPLOY_ROOT/`
- Python：`uv pip install --no-index --find-links payload/wheels/`

**Runtime（Node / Python / uv）不打进 tarball**。这些在 target 机上用 `./tools/install-runtime.sh` 装，版本约束写在 `manifest.runtime_requirements` 里。

### 校验 payload 完整性（必做）

`payload/` 是 vendored 上去的目录，**不在 git 里**（`.gitignore` 忽略了 `dist/` 和
`node_modules/`），所以只有本地这一份。预解析过程一旦漏文件，没有任何东西会报错——
安装照样成功（缺的那个模块通常是通过 `await import(...)` 懒加载的），直到 agent 启动
时才炸：

```
Gateway failed to start: Cannot find module
'.../dist/server-node-session-runtime-jbxtNSFm.js' imported from
'.../dist/server.impl-qYPVZMND.js'
```

所以每次重新解析 payload 之后、打包之前，跑：

```bash
python3 tools/verify-payload.py agents/<agent>/upstream/<version>
```

它会检查 payload 里每个 JS 文件的相对 import 是否都指向真实存在的文件。
`tools/pack.sh` 和 `tools/verify.sh` 都已经接上了这一步——**payload 不完整就直接拒绝打包**。

更强的校验是把 payload 和上游 artifact 逐文件对比（npm 包可以拿
`registry.npmjs.org/<pkg>/-/<pkg>-<version>.tgz` 的 tarball 比），本仓库目前只做到了
import 可解析这一层。

### 符号链接必须保留（打包阶段）

`payload/` 里还有符号链接，其中最要命的是：

```
payload/openclaw/bin/openclaw -> ../lib/node_modules/openclaw/openclaw.mjs
```

**打包时绝不能解引用**。tar 的 `-h` / `--dereference` 会把链接换成目标文件的副本，
而 launcher 是靠 `import.meta.url` 找入口的：

```js
await import("./dist/entry.js")   // 相对 import.meta.url 解析
```

链接还在时，Node 把 `import.meta.url` 解析成 realpath
（`lib/node_modules/openclaw/openclaw.mjs`），`./dist/entry.js` 正好在旁边；
一旦被解引用成副本，`import.meta.url` 就指向 `bin/`，`bin/dist/entry.js` 不存在，
gateway 直接起不来：

```
Error: openclaw: missing dist/entry.(m)js (build output).
```

这个故障 `openclaw --version` 查不出来——`--version` 走 launcher 的 fast path，
根本不 import `dist/entry.js`。

所以打包后必须验证 tarball 是 bundle 的忠实副本：

```bash
python3 tools/verify-tarball.py agents/<agent>/upstream/<version> \
  dist/<agent>-<source>-<version>.tar.gz
```

它检查路径齐全、符号链接仍是符号链接（且 target 一致）、没有多出来的文件。
`tools/pack.sh` 和 `tools/verify.sh` 都接上了这一步。

> `tools/pack.sh` 早期版本用 `ln -s` 把版本目录链进临时目录再 `tar -h`，
> 这正是解引用的来源。现在改成两个 `-C` 参数（bsdtar 和 GNU tar 都支持），
> 不再需要 `-h`。**别加回去。**

---

## 步骤 4 — 写 manifest.json

参照 [docs/manifest-schema.md](docs/manifest-schema.md)。最少要填：

- `agent` / `source` / `version` / `channel`
- `upstream.sha256`（fetch.sh 已经填好）
- `runtime_requirements[]` —— target 自带的 runtime 列表，例如：
  ```json
  { "name": "node", "version": ">=22.22.3 <23", "verify_cmd": "node --version", "install_hint": "..." }
  ```
- `payload[]` —— 拷到 `$HOME/.local/<agent>/...` 的文件
- `requires.system_packages` / `requires.system_tools`
- `upgrade.compatible_from` / `upgrade.migrations`（参考 [docs/upgrade-protocol.md](docs/upgrade-protocol.md)）
- `services[]` / `configs[]`（schema 1.1+）—— [docs/manifest-schema.md#services](docs/manifest-schema.md) 有完整字段说明

`checksums` **不用手写**，但**必须先刷新**：`agentpkg package build` 只校验、不重算，
对不上时它会直接 fail（`checksum mismatch for install.sh`）。`tools/pack.sh`
在打包前会自动重算并回写 `manifest.json`；走 Go 那条路（`agentpkg package build`）
时得自己先重算——改过 `install.sh` / `uninstall.sh` 之后这一步不能省。

---

## 步骤 5 — 写 install.sh

按 [docs/install-protocol.md](docs/install-protocol.md) 的契约。最低要求：

1. 重新校验 tarball SHA256 对 `manifest.tarball.sha256`；不匹配立即 fail
2. 重算 `payload/` `runtime/` `files/` 下每个文件 SHA256 对 `manifest.checksums`
3. 检查 `requires.system_tools` 在 `PATH` 上；缺失 exit 40
4. **校验 runtime 要求**：检查 `manifest.runtime_requirements` 中声明的 runtime 是否在 target 上就位；缺失或版本不对，exit 50 并打印 `install_hint`
5. 读 `$HOME/.local/state/<agent>.state.json`（如存在），决定 fresh install 还是 upgrade
6. 部署 runtime + payload + files 到 `$HOME/.local/<agent>/...`（只走用户可写路径）
7. 写新的 `state.json`
8. 跑 `<agent> --version` 验证；成功时打印 `INSTALLED_VERSION=<output>`
9. exit 0

参考模板：`agents/opencode/upstream/1.18.9/install.sh`。

---

## 步骤 6 — 写 uninstall.sh

跟 install.sh 反过来：

- 读 `state.json`
- 按 `installed_files` 逐个 `rm -f`
- `rm -rf "$DEPLOY_ROOT"`
- 沿 `$TARGET_ROOT` 向上 rmdir 空目录，到 `$TARGET_ROOT` 为止
- `rm -f "$STATE_FILE"`

state 已不存在时 exit 0（幂等）。

---

## 步骤 7 — migrate/

**重大版本号变更**时，往 `migrate/` 里加迁移脚本：

- `migrate/from-<previous-major-minor>.x.sh` —— 同 major 同 minor 的所有老版本都会跑
- `migrate/from-<exact>.sh` —— 只有那个具体老版本跑

匹配顺序（[docs/upgrade-protocol.md § 优先级匹配](docs/upgrade-protocol.md)）：

1. 精确：`from-<installed-version>.sh`
2. major.minor 通配：`from-<major>.<minor>.x.sh`
3. major 通配：`from-<major>.x.x.sh`
4. 没匹配：跳过迁移（默认假设兼容）

迁移脚本**必须**幂等、可重跑、失败时只 WARN 不 abort。

---

## 步骤 8 — 校验

```bash
agentpkg package verify agents/<agent>/upstream/<version>
```

会做：

1. `meta.yaml` 字段校验
2. `manifest.json` schema 合规
3. 重算每个文件的 SHA256 对 `manifest.checksums`

不通过就 exit 非零。

---

## 步骤 9 — 打 tarball

```bash
agentpkg package build agents/<agent>/upstream/<version> --out dist
```

产物：

- `dist/<agent>-<source>-<version>.tar.gz`
- `dist/<agent>-<source>-<version>.tar.gz.sha256`

并且**自动** `agentpkg package reindex` 一次。

---

## 步骤 10 — 签名（强烈建议）

```bash
agentpkg package sign dist/<agent>-<source>-<version>.tar.gz --key <GPG_KEY_ID>
# 产物：dist/<agent>-<source>-<version>.tar.gz.asc
```

详见 [docs/publishing-model.md](docs/publishing-model.md)。

---

## 步骤 11 — 发布

```bash
# 自己写到 CDN / S3 / OSS
./tools/publish.sh dist/<agent>-<source>-<version>.tar.gz --target s3://my-cdn
./tools/publish.sh dist/<agent>-<source>-<version>.tar.gz.asc --target s3://my-cdn
./tools/publish.sh dist/index.json                                  --target s3://my-cdn

# 让市场 API 读到新 dist（bind-mount 是只读的，重启即可）
docker compose restart            # 或 docker restart / systemctl restart
```

---

## 新增 agent

加一个全新 agent：

1. 创建 `agents/<new-agent>/upstream/1.0.0/`（或合适的起始版本号）
2. 跑 `agentpkg package init <new-agent> --version 1.0.0` 一次性 scaffold
3. 在 `agents/<new-agent>/README.md` 里写 agent-specific 注意事项
4. 更新根 `README.md` 的「当前已打包的 agent」表
5. 在 manifest 里写明 runtime 约束；消费者用 `./tools/install-runtime.sh install --from-manifest <path>`（Ubuntu 24.04 only）预装

---

## 版本号约定

| Agent | Scheme | 例子 |
|---|---|---|
| opencode | `MAJOR.MINOR.PATCH` | `1.18.9` |
| openclaw | CalVer (`YYYY.M.P`) | `2026.7.2` |
| hermes-agent | `MAJOR.MINOR.PATCH` | `0.19.0` |
| deepseek-harness | semver + 预发布后缀 (`MAJOR.MINOR.PATCH-rc.N`) | `0.2.2-rc.3` |

**不要**自创版本号 scheme——用上游项目的，以便 `compatible_from` 匹配工作。

> dsh 的版本号带 `-rc.N` 后缀，是因为上游至今**从未发布过正式版**：npm 上 44 个
> 版本、GitHub 上全部 release 都是 `rc` / `alpha`。这类版本的 channel 用
> `beta`（`agentpkg install` 默认只取 `stable`，所以 beta 版本不会被自动选中，
> 必须显式 `--version`）。等上游出了正式版，加一个新版本目录、channel 改回
> `stable` 即可。