# VoiceType 运维手册

只写需要人动手或做判断的事。价格、限制、默认值、接口格式以代码为准，由 `tests/test_stated_limits.py` 等测试锁定。

## 线上环境

- GCP 项目 `voicetype-y-dog-20260604`，`us-central1-a`，虚拟机 `voicetype-api`，静态 IP `34.10.43.168`，只开放 80/443。本机 gcloud 配置名 `voicetype-kq`。
- 虚拟机上用 Docker Compose 运行 `backend`、`postgres`、`caddy` 三个服务：`/opt/voicetype/app/deploy/gcp-vm/docker-compose.yml`。目录约定和恢复演练见 [deploy/gcp-vm/README.md](../deploy/gcp-vm/README.md)。
- API 域名 `voicetype.y.dog`（Cloudflare 只做 DNS，不代理）。公司页面与模型后台在 `apeonwheels.com/voicetype/`，发布方法见 [website/README.md](../website/README.md)。
- 环境变量在 `/opt/voicetype/env/backend.env`，全部可用项和默认值见 `backend/.env.example`。
- 磁盘每日快照 `voicetype-daily-snapshot`，保留 14 天。
- 后端只能运行一个进程：Live 会话、限流、后台登录都在进程内存里。

## 部署后端

1. 先看有没有正在进行的转写，等归零再动手（Live 一段最长 11 分钟）：

   ```sh
   cd /opt/voicetype/app
   sudo docker compose -f deploy/gcp-vm/docker-compose.yml exec postgres \
     psql -U voicetype -d voicetype -c "SELECT kind, count(*) FROM credit_reservations GROUP BY kind;"
   ```

2. 改了环境文件必须重新创建容器，`restart` 不会重新读取：

   ```sh
   sudo docker compose -f deploy/gcp-vm/docker-compose.yml up -d --no-deps --force-recreate backend
   ```

3. 检查 `https://voicetype.y.dog/health/ready`（全部为 true 才返回 200）和 `GET /v1/transcription/models`，再用不含私人内容的短录音确认：转写成功，只扣一次。
4. 先部署服务端，再发布 App。新 App 遇到旧服务端会退回上传；反过来旧 App 不受影响。
5. Caddy reload 会立即断开正在进行的 Live 连接（用户按已发送的音频被扣费后再上传），同样要避开使用时段。同一台机器上其他站点的改动也会触发 reload。
6. 回滚边界：不要用旧数据库备份覆盖更新的账本；不要回滚到没有幂等保护的旧后端，因为用户手机里保存的录音会重试。关闭 Live 只需设 `REALTIME_TRANSCRIPTION_ENABLED=false` 后重新创建 backend，App 自动改为上传。

尚未在线上验证的两点：停止容器应在几秒内以退出码 0 结束（镜像已改为 `exec uvicorn`，此前 SIGTERM 传不到）；Caddy 对事件流不缓冲、对 WebSocket 正常转发。下次部署时实测。

## 模型与供应商密钥（模型管理后台）

地址：`https://apeonwheels.com/voicetype/admin`，仅所有者使用。密码在本机 `~/.config/voicetype/admin-access.txt`，不放进仓库、App 或聊天。

1. 登录，选择模型；换密钥时填新的 key，留空保留原来的。
2. 点“测试转写”：只发送随软件附带的合成语音，会产生少量供应商费用。
3. 测试成功后“保存并生效”，对新请求立即生效，不需要重启或发版。测试结果 10 分钟内有效。
4. 恢复旧配置：在历史配置里选一个版本，“测试并准备恢复”，成功后确认。

注意：

- 后台保存过一次之后，`backend.env` 里的 `OPENAI_API_KEY` 和 `OPENAI_TRANSCRIBE_MODEL` 不再生效，换密钥只能在后台做。
- 加密配置在 `/opt/voicetype/data/provider/settings.enc`。`PROVIDER_CONFIG_ENCRYPTION_KEY` 丢失就无法解密。备份时两者要一起私密保存，恢复后先做一次测试转写。
- 换密钥前先在 OpenAI 后台核对余额、项目和权限；同一项目换 key 不会增加余额。换到另一个账户时同时改账户备注，方便以后区分成本。确认新 key 转写成功后再停用旧 key。
- OpenAI 账户余额和用户额度是两本账。`/health/ready` 只说明密钥存在，不说明还有余额；后台的“最近活动”只显示本次启动以来的事件，不是告警。目前没有余额或错误率告警。
- 除 `gpt-transcribe` 外，目录里的上传模型计划于 2027-02-26 停用（以 OpenAI 停用公告为准）。到期后服务端自动改用 `gpt-transcribe`，但后台仍显示旧配置，应提前切换保存。
- OpenAI 调整 Live 价格时，改 `backend/main.py` 的 `REALTIME_PRICING` 并重新部署。
- 接入其他供应商不是换个地址：要验证认证、接口字段、语言和词表提示、用量与价格，并更新隐私政策。

## 额度政策

- 新用户首次登录赠送一次额度，不过期、不按月刷新；删除账号重建不会再送。不要把它宣传成固定分钟数。`SIGNUP_GRANT_HMAC_SECRET` 永远不要更换或丢失。
- 沙盒购买（TestFlight、审核、沙盒账号）不向购买者收费，但转写仍由运营者付费，所以只有 `STOREKIT_SANDBOX_CREDIT_USERS` 列出的账号 ID 才入账；`*` 表示全部入账，只在审核期间使用，必须同时设 `STOREKIT_SANDBOX_CREDIT_ALL_UNTIL`（到期日，过期自动失效，`/health/ready` 会显示），通过后改回。
- 沙盒与正式购买写入同一本账，没有独立的测试钱包。
- 失败不收费；供应商已经处理的音频照常收费，包括静音和取消的 Live。Live 改为上传的同一段录音只收一次：取两者中较高的那个。这些是所有者的决定，写在设置页和隐私政策里。

## 排查

- 用户说预览要等转写结束才一次出现：检查代理是否缓冲或压缩了事件流。
- 账单里带 `(unfinished)` 的是没有完成、按已发送音频收费的 Live；`(interrupted)` 是服务端重启时结清的 Live。
- Live 日志事件：`realtime_completed`、`realtime_ended`、`realtime_provider_error`、`realtime_upstream_closed`、`realtime_failed`。日志只有 ID、模型、秒数和代码，没有文字和音频。
- 进程被强制杀掉后，同一段录音重试会先收到 409，处理租约过期后才重新转写；没有重试的预留会自行过期。
