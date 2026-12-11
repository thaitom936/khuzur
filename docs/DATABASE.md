# 数据库结构

MySQL 表结构统一定义在 `server/lualib/schema.lua`，服务启动时自动建表和升级，不需要手工执行 SQL。当前结构版本为 2，共 11 张业务表，另有一张 `schema_version` 记录版本号。

## MySQL

### 账号

| 表 | 主键 | 字段 | 说明 |
| --- | --- | --- | --- |
| `user` | `uid` 自增 | `name`、`lang`、`coins`、`games`、`wins`、`rating`、`created_at` | 用户资料、金币、场次、胜场、等级积分 |
| `user_auth` | `(provider, open_id)` | `uid` | 登录方式，目前只有 `guest`（设备 ID） |
| `friend` | `(uid, fuid)` | `status`、`created_at` | `pending` 为 uid 申请 fuid；接受后双向各一行 `accepted` |
| `rtc_charge` | `charge_key` | `uid`、`coins`、`created_at` | 视频扣费流水，同一个 key 只扣一次 |

### 俱乐部与聊天

| 表 | 主键 | 字段 | 说明 |
| --- | --- | --- | --- |
| `chat_clubs` | `id` 自增 | `name`、`owner_id`、`description`、`status`、`created_at` | 俱乐部 |
| `chat_members` | `uid` | `club_id`、`role`、`joined_at` | 成员；每人最多加入一个俱乐部 |
| `chat_club_invites` | `token` | `club_id`、`inviter_uid`、`expires_at` | 邀请码，7 天有效 |
| `chat_media` | `id` | `uid`、`channel`、`object_key`、`kind`、`mime`、`size`、`status`、`metadata`、`created_at`、`expires_at` | 附件记录，文件在 R2 |
| `chat_blocks` | `(uid, target_uid)` | | 拉黑 |
| `chat_mutes` | `(channel, uid)` | `until_at` | 禁言到期时间 |
| `chat_reports` | `id` 自增 | `message_id`、`uid`、`reason`、`status`、`created_at`、`channel`、`sender_uid`、`sender_name`、`body`、`media_id` | 举报，自带被举报消息的副本 |

聊天消息本身不在 MySQL：服务端只在内存保留每频道最近 100 条，俱乐部聊天另存在客户端本地。俱乐部成员变动、禁言、删除消息记在服务日志里（`journalctl -u khuzur | grep '\[chat\]'`）。

## Redis（线上 db 1）

| Key | 类型 | 说明 | 过期 |
| --- | --- | --- | --- |
| `sess:<token>` | 字符串 | 登录 token 对应的 uid | 30 天 |
| `sessname:<uid>` | 字符串 | 昵称，排行榜显示用 | 不过期 |
| `rank:rating` | 有序集合 | 积分排行榜 | 不过期 |
| `daily:<uid>:<日期>` | 哈希 | 当日签到、任务进度和领取状态 | 3 天 |
| `replay:<id>`、`replaymeta:<id>` | 字符串 | 回放内容和摘要 | 30 天 |
| `replays:<uid>` | 列表 | 每人最近 10 场回放 | 30 天 |
| `replay:seq` | 计数器 | 回放 ID | 不过期 |

## 修改表结构

1. 改 `schema.lua` 里的 `TABLES`（新库直接按它建表）。
2. 在 `MIGRATIONS` 末尾追加一步，把上一版结构变成新结构。每个操作先判断是否还需要做（`db.hasTable`、`db.hasColumn`），因为 MySQL 的表结构变更不能回滚，中断后要能重跑。
3. 启动时服务按 `schema_version` 依次执行还没跑过的步骤。升级失败时服务会停止而不是降级到内存模式，日志里有 `database upgrade failed`；修复原因后重启会从失败处继续。

## 版本 2 的升级（2026-12-11）

从旧结构（16 张表）升级时自动执行：

- `user_stat` 的 `games`、`wins`、`rating` 并入 `user`，然后删除 `user_stat`
- 已有举报对应的消息内容拷入 `chat_reports`，然后删除 `chat_messages`
- 删除只写不读的 `match_record`、`chat_member_events`、`chat_moderation`

删表不可恢复，旧版代码也不能运行在新结构上。**升级前先备份**，回滚只能靠备份恢复：

```bash
mysqldump --single-transaction -u khuzur -p khuzur > ~/khuzur-before-v2-$(date +%F).sql
```
