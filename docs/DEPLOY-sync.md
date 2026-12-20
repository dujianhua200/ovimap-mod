# 同步服务器部署（Cloudflare Worker + D1 + R2）

把 `cloudflare/` 下的同步后端部署到你自己的 Cloudflare 账号。部署后，手机和电脑填同一个服务器地址 + 同一个令牌即可远程同步（用法见 [sync-and-sharing.md](sync-and-sharing.md)）。

## 架构一句话

独立 Worker（`ovimap-sync`，不要与已有的反代 Worker 合并）：D1 存工程索引/版本号/版本元数据（条件更新做乐观并发），R2 存每版本完整快照。单用户共享令牌鉴权：所有请求带 `Authorization: Bearer <令牌>`，无令牌或令牌错误返回 401。

接口（统一响应 `{code,data,message}`）：

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/ping` | 连通性探测 |
| GET | `/index?since=<ms>` | 工程索引（比对用） |
| GET | `/project/:id?rev=<n>` | 取最新 / 指定版本快照 |
| PUT | `/project/:id` | 上传（`baseRev` 乐观并发；不匹配 → 409） |
| DELETE | `/project/:id` | 软删除（rev+1，可恢复） |
| GET | `/project/:id/history` | 版本历史 |
| POST | `/project/:id/restore` | 恢复到某版本（生成新 rev） |

每工程保留最近 10 个版本（`wrangler.toml` 的 `RETENTION` 变量，可在 Cloudflare 控制台改）。

## 前置

- Cloudflare 账号（免费版即可：Worker/D1/R2 都有免费额度）。
- 一个已接入 Cloudflare 的域名（zone），用来挂专属子域 `sync.<你的域名>`；没有域名也可先用 `workers.dev` 子域（`wrangler.toml` 已开 `workers_dev = true`，部署后地址形如 `https://ovimap-sync.<账号>.workers.dev`，此时删掉 routes 段）。
- 本机装 Node.js（用 `npx wrangler`，无需全局安装）。

## 部署步骤

```bash
cd cloudflare
npx wrangler login

# 1) 建 D1 数据库，把输出的 database_id 填进 wrangler.toml 的 [[d1_databases]].database_id
#    （替换占位符 REPLACE_WITH_D1_DATABASE_ID）
npx wrangler d1 create ovimap-sync

# 2) 建表（projects + snapshots 两张表，见 schema.sql）
npx wrangler d1 execute ovimap-sync --remote --file=schema.sql

# 3) 建 R2 快照桶（名字须与 wrangler.toml 的 bucket_name 一致）
npx wrangler r2 bucket create ovimap-snapshots

# 4) 设置同步令牌（自己想一串足够长的随机字符串；不要写进 wrangler.toml）
npx wrangler secret put SYNC_TOKEN

# 5) 改路由：编辑 wrangler.toml 的 routes，把 sync.example.com / example.com
#    换成 sync.<你的域名> / <你的域名>（专属子域，不与既有反代冲突）

# 6) 部署
npx wrangler deploy

# 7) 自测（返回 code 0 即通；令牌错应返回 401）
curl -s https://sync.<你的域名>/ping -H "Authorization: Bearer <令牌>"
```

## App 里填地址和令牌

- **手机/iPad**：⚙设置 →「云同步」组 →「同步设置（令牌 / 服务器 / 设备名）」，填三项：
  - 设备名（用于冲突提示，可自定义，如「安卓手机」）
  - 服务器地址（专属子域，如 `https://sync.example.com`，不要带路径）
  - 同步令牌（与 Worker Secret `SYNC_TOKEN` 一致）
- **桌面（Mac/Windows）**：菜单「同步 → 云同步面板（立即同步 / 设置）」→ 面板里点「同步设置」，填同样的三项（设备名建议写「Mac」/「Windows」以便区分）。
- 填完在「同步面板（状态 / 立即同步）」点「立即同步」验证：能看到设备名、服务器、最后同步时间、待上传项数。令牌错误时请求被服务端拒绝（401），面板会报错。

## 排障

| 现象 | 查什么 |
|---|---|
| 401 | App 里令牌与 `SYNC_TOKEN` 不一致；重跑 `npx wrangler secret put SYNC_TOKEN` 后 App 里同步改 |
| 404 / 连不上 | routes 子域没生效（DNS 未传播或 zone 名写错）；先用 workers.dev 地址验证 Worker 本身 |
| 上传 409 | 不是故障：两端都改了同一工程，App 会弹冲突三选一（见sync-and-sharing.md） |
| 查云端有哪些工程 | `npx wrangler d1 execute ovimap-sync --remote --command "SELECT project_key,name,rev,deleted FROM projects"` |
| Worker 报错日志 | `npx wrangler tail` 实时看；或 Cloudflare 控制台 Workers → ovimap-sync → Logs |

## 本地单测（无需 Cloudflare 账号）

```bash
node --test cloudflare/test/worker.test.mjs
```

覆盖乐观并发判定、版本保留修剪、令牌解析、路由解析等纯逻辑。
