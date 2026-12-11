# khuzur 开发说明

蒙古纸牌游戏 Muushig。客户端 Flutter（`app/`，竖屏），服务端 Skynet（`server/`）。

新服务器采用原生 MySQL 和 Redis 安装；部署、Agora 配置、开机启动及域名和 Web 发布步骤见 [新服务器部署](DEPLOY.md)。

## 目录

```
app/                    Flutter 客户端
  lib/rules/            Dart 规则引擎（纯 Dart，无 Flutter 依赖）
  lib/bot/              单机 AI
  lib/game/             GameController 接口 + 本地/远程实现
  lib/net/              WebSocket 客户端、会话（游客登录/token/重连）
  lib/online/           在线大厅、排行榜
  lib/play_session/     牌桌 UI（单机和联机共用）
  lib/l10n/             en/mn/zh 文本（mn 为机翻，需母语者校对）
server/
  skynet/               git submodule（已编译）
  lualib/rules/         Lua 规则引擎 + AI（与 Dart 版行为一致）
  lualib/json.lua       协议 JSON 编解码
  service/              main wsgate ws_agent hub match room db
  etc/config            正式配置（端口 9601，redis db1）
  etc/config.test       e2e 测试配置（端口 9611，redis db2，快速计时）
  test/                 规则用例运行器 + e2e 测试
testdata/rules/         共享规则用例（Dart/Lua 各跑一遍保持一致）
```

## 常用命令

```sh
# 全部单元测试（规则引擎 + 各服务逻辑，不需要数据库和网络）
server/test/run_unit.sh

# 服务端 e2e（登录/匹配/好友房/整场牌局/机器人房），需要本机 Redis 和 MySQL
# 注意：会清空 Redis db2 和 MySQL 的 khuzur 库，只能对本地测试库执行
MYSQL_ROOT_PASSWORD=本地root密码 server/test/run_e2e.sh

# 启动开发服（前台）
cd server && ./run.sh

# 客户端（在装有 Flutter 的机器上）
cd app && flutter test && flutter run
```

## 协议

WebSocket 文本帧，JSON。请求 `{seq, cmd, ...}`，响应 `{seq, cmd, err?, ...}`，
推送 `{push: "...", ...}`。命令与推送清单见 `server/service/ws_agent.lua`
和 `server/service/room.lua` 顶部注释。牌的字符串形如 `7C`/`TD`/`AH`。

## 环境依赖

- 服务器：lua5.4（跑规则用例）、redis（必须）、MySQL（可选，
  连不上时 db 服务自动降级为内存模式，重启丢数据）
- MySQL 8.4 注意：skynet 的 mysql 驱动只支持 mysql_native_password，
  需要在 mysqld 配置里开启 `mysql_native_password=ON` 并用该插件建账号
- 客户端联机默认地址在 `app/lib/net/session.dart`（可在设置页改）；
  AWS 安全组需放行 TCP 9601
- Android 清单已开 `usesCleartextTraffic`（开发用 ws://）；
  上线前需换成 nginx + wss 并移除该开关

## 金币与好友（2026-09-29 增补）

- 新用户 1000 金币；每日签到 +200；任务：3 场 +100、赢 1 场 +150、10 墩 +100
  （db.lua 的 TASKS 表，按乌兰巴托 UTC+8 日期重置，进度存 redis）
- 场次门票：0/100/500/2000。agent 在排队/进房时托管扣款，取消或离房退款；
  奖池 = 门票 × 真人数量，赢家平分，机器人赢的份额销毁；
  金币场至少 2 个真人才会补机器人开局
- 好友：申请/接受模型（friend 表双向行）；invite 命令把房间号推给在线好友
- 新增客户端页面：好友（/online/friends）、每日奖励弹层、门票选择弹层

## 观战与回放（2026-09-29 增补）

- 观战：好友列表中在局的好友显示"观战"；watch/unwatch 命令；
  观战者收到全部广播但永远拿不到手牌（snapshot you=-1）
- 回放：room 全程录像（每局发牌 + 每步动作），game_end 存 redis 30 天，
  每人保留最近 10 场；客户端用本地 Dart 规则引擎逐步重放（replay_controller.dart），
  录像格式的正确性由 e2e 用 Lua 引擎整场重放校验

## 大厅房间列表（2026-09-29 增补）

- 所有房间（快速场+好友房）统一分配 6 位房号并公开列出（room_list 命令）
- "坐下"：未开局补空位；已开局的免费场可顶替机器人入座（金币场不行，
  奖池已定）；顶替后全桌广播新快照，若正轮到该座位则计时器重开
- "观战"支持按房号（watch {code}），与按好友 uid 并存
- 注意：好友房目前也是公开可见的；上锁房间留给 Pro 订阅做

## 房间玩法调整（2026-09-29 第二批）

- 金币场暂停：`stakes_enabled = "false"`（服务端拒绝带门票请求，
  客户端撤掉了门票选择和快速匹配入口）；金币/签到/任务系统保留
- 好友房可选"私密"（locked）：不在大厅列表显示，仅凭房号或邀请进入
- 常驻机器人房：`bot_rooms = 5`，服务器保持 5 个全机器人 5 人桌全天候
  开打，大厅可观战或坐下顶替；一场结束由 hub 自动补新房
- 验证：`./skynet/skynet etc/config.botrooms`（保活/坐下/观战/禁门票）

## 局的边界与等级积分（2026-09-30）

- 一局 = 15 分打到 0；开局后不可再坐下（join 一律 already_started）
- 中途离开 = 弃局：确认弹窗后座位永久转机器人（保留昵称）、立即解绑
  可加入新游戏、记一场败局并按等级扣积分；门票不退（金币场开启时）
- 断线≠弃局：仍是临时托管+重连回桌
- 等级积分：user.rating，5 档（0/100/300/700/1500 起），胜 +20/16/12/10/8，
  负 -0/2/4/6/8（见 db.lua LEVELS）；排行榜改按积分（redis rank:rating）
- 客户端：好友入口暂时隐藏（代码保留）；资料与排行显示 Lv/积分

## 用户数据内存化（2026-12-10）

- `service/db.lua` 把用户（昵称、语言、金币、场次、胜场、积分）放在内存：首次用到时从
  MySQL 读一次，之后读写都在内存，改动每 `db_flush_interval`（默认 5 秒）批量写回，
  `db_cache_idle`（默认 300 秒）没人用到的用户从内存移除
- 进程崩溃或被杀最多丢最近一个间隔的改动；计划内重启前可先执行
  `echo 'call .db "flush"' | nc 127.0.0.1 9600` 立即写回
- 例外：新建账号、视频扣费（`rtc_charge` 的流水和余额）仍然立即写库
- 不要直接改 MySQL 里在线用户的 `user` 行，下一次写回会覆盖；
  要改先让用户下线超过 5 分钟，或停服后再改
- 好友关系仍然直接读写 MySQL（入口目前隐藏）；排行榜昵称改为一次 `MGET`
- 注意：`server/test/*_wss_test.py` 和 `rtc_billing_e2e.py` 写死连接线上
  `kzur.sdg8888.com`，本地验证不要直接运行

## 连接与大厅（2026-12-11）

- `ws_host`：监听地址，默认 `0.0.0.0`；线上由 nginx 转发 WSS 时改成 `127.0.0.1`，
  外部就只能经 nginx 连接（改之前确认没有客户端还在用 `ws://IP:9601` 直连）
- `ws_idle_timeout`（默认 90 秒）：这么久没收到任何消息的连接由 agent 关闭并标记离线；
  客户端每 20 秒 ping 一次。`ws_rate_max`（默认 100）：一秒内请求数超过即断开
- 非法 JSON 返回 `bad_request` 不断线；超大帧等库内部错误断线后会补做离线清理
- 大厅 `room_list` 由 hub 缓存 1 秒，房间创建、关闭、进出时立即失效；
  好友在线状态改为一次 `presence` 批量查询
- 客户端 `net_client.dart`：ping 超时即视为断线并进入重连（此前会一直挂在死连接上）
- 好友、建号的 SQL 出错现在会报错并记日志，不再静默当作成功
- 表结构见 [数据库结构](DATABASE.md)，定义和升级步骤集中在 `server/lualib/schema.lua`

## 测试与 CI（2026-12-11）

- `.github/workflows/ci.yml`：推送到 main 或提 PR 时运行。server 任务编译 skynet，
  跑 `run_unit.sh` 和 `run_e2e.sh`（Redis、MySQL 用任务内的临时容器）；
  app 任务跑 `flutter analyze`（暂时只有 error 才失败）和 `flutter test`
- `test_e2e.lua` 的测试客户端已适配"同时表态"：deciding 阶段每局表态一次，
  不再只在 `turn.seat` 是自己时才行动
- `*_wss_test.py` 连的是线上服务器，不进 CI，只在部署后手动执行
- 俱乐部聊天记录存在客户端本地（`chat_history_store.dart`，每频道最近 300 条，
  用 shared_preferences）；大厅和牌桌聊天不存。打开频道时先显示本地记录，
  再向服务端补最近 100 条范围内的新消息和删除状态；退出或被踢出俱乐部、
  切换服务器地址时清除
