# Tito KPW Board

把 Kindle Paperwhite 2 变成桌面墨水屏。KOReader 插件显示天气、备忘、定时提醒，也能用 [Agent Screen](https://github.com/Tito-XD/agent-screen) 查看 Mac 上的编程任务。只用看板时，无需 Mac 常驻或 Cloudflare 账号。

| 工作中 | 等待回答 | 空闲 |
| --- | --- | --- |
| ![任务与主机负载](docs/images/work.png) | ![问题反色显示](docs/images/question.png) | ![空闲时显示月历](docs/images/idle.png) |

以上为 KOReader 用示例数据绘制的 Agent 页面。点任务看详情，再点正文返回。审批和回答在电脑上完成。

## 选用功能

| 想做什么 | 需要什么 |
| --- | --- |
| 在 Kindle 上看天气、写备忘、设置定时提示 | [看板服务和 KOReader 插件](#安装看板)。天气需要联网 |
| 从手机或电脑推送备忘 | Kindle 醒着时，在同一可信局域网打开看板网页 |
| 在 Kindle 上看 Agent 的工作状态 | [Agent Screen 和 Mac 同步工具](#接入-agent-screen)，通过 SSH 传输 |
| Kindle 休眠时也能添加备忘，或接收低电量提醒 | 可选的 [Cloudflare Worker、D1 和 Telegram 配置](cloud/README.md) |

## 安装看板

适用于已能运行 KOReader 和自定义启动脚本的 Kindle Paperwhite 2。先备份现有插件和配置。以下命令在电脑端的仓库根目录执行，需要 Go 1.23 或更高版本。

```sh
mkdir -p build
CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 go build -trimpath -o build/kpw-board ./cmd/kpw-board
```

首次安装时生成独立的局域网口令。升级时保留已有文件。下面的命令不会覆盖同名口令文件。

```sh
mkdir -p ~/.config/kpw2-board
(umask 077 && set -C && openssl rand -hex 32 > ~/.config/kpw2-board/token)
```

通过 USB 复制以下文件，表中是 Kindle 的系统路径，USB 可见根目录对应 `/mnt/us/`。

| 电脑上的文件 | Kindle 上的目标 |
| --- | --- |
| `build/kpw-board` | `/mnt/us/kpw-board/kpw-board`，需能执行 |
| `device/KPW_BOARD_SERVICE.sh` | `/mnt/us/kpw-board/start-service.sh` |
| `~/.config/kpw2-board/token` | `/mnt/us/kpw-board/board.token`，单行口令 |
| `koreader/kpwboard.koplugin/` 整个目录 | `/mnt/us/koreader/plugins/kpwboard.koplugin/` |

1. 通过设备现有脚本启动器运行 [Start Tito KPW Board Services](device/KPW_BOARD_START.sh)，或在设备上执行 `sh /mnt/us/kpw-board/start-service.sh`。这个入口只启动服务。
2. 在 KOReader 菜单中打开 **Tito KPW Board**。也可用 [Start Tito KPW Board](device/KPW_DASHBOARD_START.sh) 直接进入全屏看板。如果 75 秒内看板没启动，看门狗会尝试恢复 Kindle 界面。
3. 首次打开默认显示 **Agent**。只用看板时，在右上角 **···** 把首页改成看板。底栏可以切换到天气和备忘。需要停用时运行 [Stop Tito KPW Board](device/KPW_BOARD_STOP.sh)。

局域网页面使用 HTTP。请在可信网络中打开 `http://<Kindle 的局域网地址>:8787`，输入刚才生成的看板口令。不要把 8787 或 2222 端口映射到公网。

也可以从电脑直接推送。先将下方占位地址换成 Kindle 的局域网 IPv4 地址。优先级 0 为普通，1 为重要，2 为紧急。

```sh
export KPW2_HOST="你的 Kindle 地址"
./tools/kpw2-push.sh "晚上记得关窗" 1
```

## 接入 Agent Screen

[Agent Screen](https://github.com/Tito-XD/agent-screen) 在 Mac 上采集会话状态。本仓库提供 Mac 同步脚本和 Kindle 的 Agent 页面。脚本只读本机状态桥的 `/v1/status`，挑选显示字段，经 SSH 将快照送到 Kindle 的临时目录。任务内容不进入看板云同步，也不需要给 Kindle 配置 Mac 的桥接令牌。

1. 先打开[打包好的 Agent Screen](https://github.com/Tito-XD/agent-screen#从源码打包或安装)，让它安装后台。若本机还没有运行状态桥，在单独的终端执行 `"$HOME/Library/Application Support/Agent Screen/agent-screen" android-bridge` 并保持运行。已有 Android 连接可共用该桥。
2. 将 Mac 上 `~/.ssh/kpw2_board_ed25519` 对应的**公钥**追加到 Kindle 的 `/mnt/us/koreader/settings/SSH/authorized_keys`，保留其他已有公钥。看板启动脚本会在 KOReader 自带 Dropbear 和公钥文件就绪时启用 2222 端口，只接受密钥登录。私钥保留在 Mac 上，后台服务需要能无交互使用它。
3. 在仓库根目录创建 `state/kpw2_known_hosts`，仅写入**已通过可信渠道核对**的 Kindle SSH 主机公钥。每行格式为 `kpw2-board <密钥类型> <主机公钥>`。这里使用固定别名，设备换 IP 时仍验证同一把主机密钥。
4. 按上文设置 `KPW2_HOST` 后执行以下命令，先测试连接，再安装当前用户的登录同步服务。

```sh
./tools/kpw2-ssh.sh true
/usr/bin/python3 -B tools/kpw2-ink-service.py install --host "$KPW2_HOST"
```

换 IP 后更新 `KPW2_HOST` 并再次执行安装命令。暂停到下次登录使用 `/usr/bin/python3 -B tools/kpw2-ink-service.py stop`，卸载使用 `/usr/bin/python3 -B tools/kpw2-ink-service.py uninstall`。

Agent 页约每 5 秒检查一次任务，统计按分钟更新。等待回答或审批时，问题区反色，前灯每 1.5 秒交替亮灭。请求结束、切页或休眠后恢复亮度。超过 25 秒没有新数据时，下次检查会隐藏任务，显示月历。页面默认常醒，使用电池时也一样。在 **···** 中选 **允许自动休眠** 可恢复省电。

## 可选的云同步

按 [cloud/README.md](cloud/README.md) 配置自己的 Worker 和 D1。将 [设备配置模板](device/cloud.env.example) 复制到 Kindle 的 `/mnt/us/kpw-board/cloud.env`，填入自己的 HTTPS 地址和设备令牌，重启看板服务生效。管理员令牌和 Telegram 凭据不要放进 Kindle。普通看板可按约 30 分钟的周期唤醒拉取事件，定时提示的开始和结束时间可以提前触发巡检。点顶部同步可以立即刷新。

## 本地验证

```sh
go test ./...
python3 -B -m unittest discover -s tools -p 'test_kpw2*.py'
lua tools/test_kpw2_alert.lua
```

Go 测试用本机回环端口模拟云端。Python 和 Lua 测试覆盖快照过滤、传输、前灯和休眠恢复。要在阅读器上离线检查排版，将 [预览脚本](tools/kpw2-ink-preview.lua) 复制到 Kindle 的 `/tmp/`，在 `/mnt/us/koreader/` 运行 `LD_LIBRARY_PATH=./libs ./luajit /tmp/kpw2-ink-preview.lua`。示例画面输出到 `/tmp/kpw-preview-*.png`。
