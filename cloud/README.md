# Tito KPW Board 云端同步

Kindle 休眠时，Cloudflare Worker 把备忘和设置变更写入 D1。Kindle 唤醒后按游标拉取事件，回传进度、电量和最后在线时间。只使用本地看板时可以跳过整个目录。

## 本地运行

在本目录使用 Node.js 22 或更高版本和 npm。

```sh
npm ci
npm run typecheck
cp -n wrangler.example.jsonc wrangler.jsonc
cp -n .dev.vars.example .dev.vars
```

`typecheck` 会用示例配置生成 `worker-configuration.d.ts`。在本机的 `.dev.vars` 里填写两枚独立的随机密钥。用密码管理器分别生成并保存，管理网页使用 `ADMIN_TOKEN`，Kindle 使用 `DEVICE_TOKEN`。密钥为空时对应接口拒绝访问。

```sh
npm run db:local
npm run dev
```

打开终端显示的本地地址，填入管理密钥。设置地点、坐标、时区和焦点规则，保存后检查页面预览。数据库、密钥和本机 Wrangler 配置均已忽略。

## 在自己的 Cloudflare 账号部署

1. 在 `wrangler.jsonc` 把 `name` 和 `d1_databases[0].database_name` 改为自己的名称。保留绑定名 `DB`。默认设备标识为 `kpw2`，修改 `vars.DEVICE_ID` 时请同步修改 Kindle 配置。
2. 运行 `npx wrangler login`，再用 `npx wrangler d1 create my-kpw-board-db` 创建数据库。将命令中的示例名称替换为上一步的数据库名，将返回的 ID 填到现有绑定的 `database_id`。
3. 核对账号、Worker 和数据库后依次运行以下命令。按提示输入专用于线上环境的两枚不同密钥。首次配置密钥时，如 Wrangler 提示创建 Worker，先核对名称。

```sh
npm run db:remote
npx wrangler secret put ADMIN_TOKEN
npx wrangler secret put DEVICE_TOKEN
npm run deploy
```

4. 打开部署结果中的 HTTPS 地址，访问 `/api/v1/health` 检查服务，再从首页用管理密钥连接。把 HTTPS 根地址和设备密钥填入 Kindle 的同步配置。设备主动请求云端，无需给 Kindle 开放公网端口。

## Telegram 可选接入

在自己的 Telegram Bot 上配置以下三个 Worker Secrets。聊天 ID 用于限定可发指令的会话，Webhook 密钥请另行随机生成，只用字母、数字、下划线和短横线，最多 256 个字符。

```sh
npx wrangler secret put TELEGRAM_BOT_TOKEN
npx wrangler secret put TELEGRAM_CHAT_ID
npx wrangler secret put TELEGRAM_WEBHOOK_SECRET
```

在准备接收 Telegram 请求的 HTTPS 域名上，通过管理接口发送 `POST /api/v1/integrations/telegram/webhook`。Worker 会根据请求来源注册回调。用 `GET /api/v1/integrations/telegram` 查看状态，用 `DELETE /api/v1/integrations/telegram/webhook` 取消。

Bot 支持 `/memo`、`/important`、`/urgent`、`/remind`、`/focus`、`/board` 和 `/help`。设备上报电量低于 15% 且未充电时提醒一次，充电或电量恢复后重置。未配置 Telegram 时，网页与设备同步仍可使用。

## 同步接口

请求使用 `Authorization: Bearer <token>`。管理接口只能用管理密钥，设备接口使用设备密钥。

| 用途 | 方法与路径 |
| --- | --- |
| 查看配置、备忘和最近设备状态 | `GET /api/v1/state` |
| 新增或删除备忘 | `POST /api/v1/message`、`DELETE /api/v1/memos/:id` |
| 更新设置和焦点规则 | `POST /api/v1/config` |
| 设备按游标拉取，每页最多 100 条 | `GET /api/v1/device/sync?device_id=kpw2&after=0` |
| 设备确认游标并上报状态 | `POST /api/v1/device/ack` |

`GET /api/v1/health` 无需登录。Telegram 回调 `POST /api/v1/telegram/webhook` 单独校验 Webhook 密钥和聊天 ID。
