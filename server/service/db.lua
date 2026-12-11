--- Persistence: users and stats in MySQL, sessions and leaderboard in Redis.
--- Users are served from an in-memory cache and written back to MySQL in
--- batches (see "user cache" below). If MySQL is unreachable at startup the
--- cache is the only store (dev mode; a warning is logged).
local skynet = require "skynet"
require "skynet.manager" -- for skynet.register
local crypt = require "skynet.crypt"

local mysql -- nil in memory mode
local red

-- memory-mode fallback store for friends
local mem = { friends = {} }

local CMD = {}
local serialize = require "skynet.queue"()

local function quote(s)
  return "'" .. tostring(s):gsub("[\\']", "\\%0") .. "'"
end

--- Runs a statement and raises on a MySQL error instead of returning it,
--- so a failed write is never mistaken for success.
local function sql(statement)
  local r = mysql:query(statement)
  if r.err then error(r.err) end
  return r
end

local SCHEMA = {
  [[CREATE TABLE IF NOT EXISTS rtc_charge (
      charge_key VARCHAR(96) CHARACTER SET ascii PRIMARY KEY,
      uid INT UNSIGNED NOT NULL,
      coins INT NOT NULL,
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
      INDEX (uid, created_at)
    ) ENGINE=InnoDB]],
  [[CREATE TABLE IF NOT EXISTS user (
      uid INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
      name VARCHAR(32) NOT NULL,
      lang VARCHAR(8) NOT NULL DEFAULT 'en',
      coins INT NOT NULL DEFAULT 1000,
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
    ) CHARSET=utf8mb4]],
  [[CREATE TABLE IF NOT EXISTS friend (
      uid INT UNSIGNED NOT NULL,
      fuid INT UNSIGNED NOT NULL,
      status VARCHAR(8) NOT NULL, -- pending (uid asked fuid) | accepted
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY (uid, fuid)
    ) CHARSET=utf8mb4]],
  [[CREATE TABLE IF NOT EXISTS user_auth (
      provider VARCHAR(16) NOT NULL,
      open_id VARCHAR(128) NOT NULL,
      uid INT UNSIGNED NOT NULL,
      PRIMARY KEY (provider, open_id)
    ) CHARSET=utf8mb4]],
  [[CREATE TABLE IF NOT EXISTS user_stat (
      uid INT UNSIGNED PRIMARY KEY,
      games INT NOT NULL DEFAULT 0,
      wins INT NOT NULL DEFAULT 0,
      rating INT NOT NULL DEFAULT 0
    ) CHARSET=utf8mb4]],
  [[CREATE TABLE IF NOT EXISTS match_record (
      id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
      mode VARCHAR(16) NOT NULL,
      players JSON NOT NULL,
      ended_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
    ) CHARSET=utf8mb4]],
}

-- Rating tiers: higher levels climb slower and risk more per loss.
local chatStore=require 'chat_store'
for _,sql in ipairs(chatStore.schema) do SCHEMA[#SCHEMA+1]=sql end
local chat=chatStore.new(function() return mysql end,quote)
for command,handler in pairs(chat) do
  CMD[command]=function(...)
    local ok,data,err=pcall(handler,...)
    if not ok then
      if mysql then pcall(function() mysql:query('ROLLBACK') end) end
      return nil,mysql and 'chat_database_failed' or 'chat_unavailable'
    end
    return data,err
  end
end

local LEVELS = {
  { min = 0,    win = 20, lose = 0 },
  { min = 100,  win = 16, lose = 2 },
  { min = 300,  win = 12, lose = 4 },
  { min = 700,  win = 10, lose = 6 },
  { min = 1500, win = 8,  lose = 8 },
}

local function levelOf(rating)
  local lv = 1
  for i, t in ipairs(LEVELS) do
    if rating >= t.min then lv = i end
  end
  return lv
end

local function newToken()
  return crypt.hexencode(crypt.randomkey()) .. crypt.hexencode(crypt.randomkey())
end

local function defaultName(uid)
  return "Player" .. uid
end

---------------------------------------------------------------- user cache
-- A user is loaded from MySQL on first use and then read and changed in
-- memory only. Changed users are written back every flushInterval; users
-- nobody touched for idleSeconds are dropped. A crash loses at most one
-- interval of changes. Rows of cached users must not be edited in MySQL
-- directly: the next write-back overwrites them.
local users = {}     -- uid -> {uid, name, lang, coins, games, wins, rating, level}
local seen = {}      -- uid -> os.time() of the last use
local dirty = {}     -- uid -> true while memory is ahead of MySQL
local by_device = {} -- guest device -> uid
local devices = {}   -- uid -> list of devices, to clean by_device on drop
local next_uid = 1   -- memory mode only
local flushInterval = 500 -- centiseconds
local idleSeconds = 300

local USER_SELECT = "SELECT u.uid, u.name, u.lang, u.coins, s.games, s.wins, s.rating" ..
  " FROM user u JOIN user_stat s ON s.uid = u.uid"

local function cache(u)
  u.level = levelOf(u.rating or 0)
  users[u.uid] = u
  seen[u.uid] = os.time()
  return u
end

local function getUser(uid)
  if type(uid) ~= "number" or uid % 1 ~= 0 then return nil end
  local u = users[uid]
  if u then
    seen[uid] = os.time()
    return u
  end
  if not mysql then return nil end
  local rows = mysql:query((USER_SELECT .. " WHERE u.uid = %d"):format(uid))
  if rows.err then error(rows.err) end
  return rows[1] and cache(rows[1])
end

local function touch(u)
  dirty[u.uid] = true
end

--- Writes changed users back, 200 per statement. Entries stay dirty when a
--- statement fails, so the next round retries them.
local function flush()
  if not mysql then return end
  local batch = {}
  for uid in pairs(dirty) do batch[#batch + 1] = uid end
  for i = 1, #batch, 200 do
    local last = math.min(i + 199, #batch)
    local account, stat = {}, {}
    for j = i, last do
      local u = users[batch[j]]
      account[#account + 1] = ("(%d,%s,%s,%d)"):format(u.uid, quote(u.name), quote(u.lang), u.coins)
      stat[#stat + 1] = ("(%d,%d,%d,%d)"):format(u.uid, u.games, u.wins, u.rating)
    end
    local r = mysql:query("INSERT INTO user (uid, name, lang, coins) VALUES " ..
      table.concat(account, ",") .. " ON DUPLICATE KEY UPDATE" ..
      " name = VALUES(name), lang = VALUES(lang), coins = VALUES(coins)")
    if r.err then error(r.err) end
    r = mysql:query("INSERT INTO user_stat (uid, games, wins, rating) VALUES " ..
      table.concat(stat, ",") .. " ON DUPLICATE KEY UPDATE" ..
      " games = VALUES(games), wins = VALUES(wins), rating = VALUES(rating)")
    if r.err then error(r.err) end
    for j = i, last do dirty[batch[j]] = nil end
  end
end

local function dropIdle()
  if not mysql then return end -- memory mode: the cache is the only copy
  local limit = os.time() - idleSeconds
  for uid, at in pairs(seen) do
    if at < limit and not dirty[uid] then
      users[uid], seen[uid] = nil, nil
      for _, device in ipairs(devices[uid] or {}) do by_device[device] = nil end
      devices[uid] = nil
    end
  end
end

-- Returns the stored row for a guest device, creating the account on
-- first login.
local function loginGuestSql(device, name, lang)
  local rows = mysql:query(
    "SELECT u.uid, u.name, u.lang, u.coins, s.games, s.wins, s.rating FROM user_auth a" ..
    " JOIN user u ON u.uid = a.uid JOIN user_stat s ON s.uid = u.uid" ..
    " WHERE a.provider = 'guest' AND a.open_id = " .. quote(device))
  if rows.err then error(rows.err) end
  if rows[1] then return rows[1] end

  local r = sql(("INSERT INTO user (name, lang) VALUES (%s, %s)")
    :format(quote(name or ""), quote(lang or "en")))
  local uid = r.insert_id
  if not name or name == "" then
    name = defaultName(uid)
    sql(("UPDATE user SET name = %s WHERE uid = %d"):format(quote(name), uid))
  end
  sql(("INSERT INTO user_auth (provider, open_id, uid) VALUES ('guest', %s, %d)")
    :format(quote(device), uid))
  sql(("INSERT INTO user_stat (uid) VALUES (%d)"):format(uid))
  return { uid = uid, name = name, lang = lang or "en", coins = 1000, games = 0, wins = 0, rating = 0 }
end

local function loginGuestMem(name, lang)
  local uid = next_uid
  next_uid = uid + 1
  return {
    uid = uid,
    name = (name and name ~= "") and name or defaultName(uid),
    lang = lang or "en",
    coins = 1000,
    games = 0,
    wins = 0,
    rating = 0,
  }
end

function CMD.login_guest(device, name, lang)
  local uid = by_device[device]
  local user = uid and getUser(uid)
  if not user then
    local row = mysql and loginGuestSql(device, name, lang) or loginGuestMem(name, lang)
    -- The account may already be cached through another path; memory wins.
    user = users[row.uid] or cache(row)
    by_device[device] = user.uid
    devices[user.uid] = devices[user.uid] or {}
    table.insert(devices[user.uid], device)
  end
  local token = newToken()
  red:setex("sess:" .. token, 30 * 86400, user.uid)
  red:set("sessname:" .. user.uid, user.name)
  return user, token
end

function CMD.auth_token(token)
  local uid = red:get("sess:" .. token)
  return uid and tonumber(uid) or nil
end

function CMD.get_user(uid)
  return getUser(uid)
end

function CMD.set_name(uid, name)
  red:set("sessname:" .. uid, name)
  local u = getUser(uid)
  if u then
    u.name = name
    touch(u)
  end
  return true
end

function CMD.set_lang(uid, lang)
  local u = getUser(uid)
  if u then
    u.lang = lang
    touch(u)
  end
  return true
end

--- Writes every pending change now (before a planned restart, and in tests).
function CMD.flush()
  flush()
  return true
end

local dailyProgress -- defined in the daily section below

--- results: list of {uid, win (bool), score, tricks}, humans only.
--- Rating moves by the player's own level tier (win gains shrink and
--- loss costs grow as the level rises); the leaderboard ranks by rating.
function CMD.game_result(mode, results)
  for _, r in ipairs(results) do
    dailyProgress(r.uid, r.win, r.tricks)
    local ok, u = pcall(getUser, r.uid)
    if not ok then
      skynet.error("[db] game result lost for uid " .. tostring(r.uid) .. ": " .. tostring(u))
    elseif u then
      local tier = LEVELS[levelOf(u.rating)]
      u.games = u.games + 1
      u.wins = u.wins + (r.win and 1 or 0)
      u.rating = math.max(0, u.rating + (r.win and tier.win or -tier.lose))
      u.level = levelOf(u.rating)
      touch(u)
      red:zadd("rank:rating", u.rating, r.uid)
    end
  end
  if mysql then
    local json = require "json"
    local ok, err = pcall(sql, ("INSERT INTO match_record (mode, players) VALUES (%s, %s)")
      :format(quote(mode), quote(json.encode(results))))
    if not ok then skynet.error("[db] match record not saved: " .. tostring(err)) end
  end
  return true
end

function CMD.rank_top(uid, count)
  local raw = red:zrevrange("rank:rating", 0, (count or 50) - 1, "WITHSCORES")
  local keys = {}
  for i = 1, #raw, 2 do keys[#keys + 1] = "sessname:" .. raw[i] end
  local names = #keys > 0 and red:mget(table.unpack(keys)) or {}
  local top = {}
  for i = 1, #raw, 2 do
    local id = tonumber(raw[i])
    local rating = tonumber(raw[i + 1])
    top[#top + 1] = {
      uid = id,
      rating = rating,
      level = levelOf(rating),
      name = names[(i + 1) // 2] or ("Player" .. id),
    }
  end
  local me
  if uid then
    local r = red:zrevrank("rank:rating", uid)
    if r then
      local rating = tonumber(red:zscore("rank:rating", uid))
      me = { rank = r + 1, rating = rating, level = levelOf(rating) }
    end
  end
  return { top = top, me = me }
end

---------------------------------------------------------------- coins

function CMD.coins_get(uid)
  local u = getUser(uid)
  return u and u.coins or 0
end

--- Adds delta (may be negative). Fails with "insufficient" instead of
--- going below zero. Returns the new balance.
function CMD.coins_add(uid, delta)
  local u = getUser(uid)
  if not u then return nil, "no_user" end
  delta = math.floor(delta)
  if u.coins + delta < 0 then return nil, "insufficient" end
  u.coins = u.coins + delta
  touch(u)
  return u.coins
end

-- Fail closed without durable MySQL; each six-second debit has a unique key.
-- The key row and the new balance are written before answering, so video
-- charges do not wait for the batched write-back.
function CMD.rtc_charge(uid, key)
  if not mysql then return nil, "rtc_billing_failed" end
  if type(uid) ~= "number" or uid < 1 or uid % 1 ~= 0
      or type(key) ~= "string" or #key > 96
      or not key:match("^kh_%x+:%d+$") then return nil, "bad_request" end
  local function query(sql)
    local r = mysql:query(sql)
    if r.err then error(r.err) end
    return r
  end
  local ok, balance, err = pcall(function()
    local u = getUser(uid)
    if not u then return nil, "insufficient" end
    if u.coins >= 1 then
      local inserted = query(("INSERT IGNORE INTO rtc_charge (charge_key,uid,coins) VALUES (%s,%d,1)")
        :format(quote(key), uid))
      if inserted.affected_rows == 1 then
        u.coins = u.coins - 1
        touch(u) -- stays pending if the write below fails
        query(("UPDATE user SET coins = %d WHERE uid = %d"):format(u.coins, uid))
        return u.coins
      end
    end
    -- Not charged now: either this key was charged before, or the wallet is empty.
    local old = query("SELECT uid FROM rtc_charge WHERE charge_key=" .. quote(key))
    if not old[1] then return nil, "insufficient" end
    if old[1].uid ~= uid then error("charge identity mismatch") end
    return u.coins
  end)
  if not ok then
    skynet.error("[rtc] wallet transaction failed")
    return nil, "rtc_billing_failed"
  end
  return balance, err
end

---------------------------------------------------------------- friends

local function friendStatus(uid, fuid)
  if not mysql then
    return mem.friends[uid] and mem.friends[uid][fuid]
  end
  local rows = sql(("SELECT status FROM friend" ..
    " WHERE uid = %d AND fuid = %d"):format(uid, fuid))
  return rows[1] and rows[1].status
end

local function friendSet(uid, fuid, status)
  if not mysql then
    mem.friends[uid] = mem.friends[uid] or {}
    mem.friends[uid][fuid] = status
    return
  end
  sql(("REPLACE INTO friend (uid, fuid, status) VALUES (%d, %d, %s)")
    :format(uid, fuid, quote(status)))
end

local function friendDel(uid, fuid)
  if not mysql then
    if mem.friends[uid] then mem.friends[uid][fuid] = nil end
    return
  end
  sql(("DELETE FROM friend WHERE uid = %d AND fuid = %d")
    :format(uid, fuid))
end

--- Finds a user by numeric uid or exact name.
function CMD.find_user(q)
  local n = tonumber(q)
  if n then
    local u = getUser(n)
    return u and { uid = u.uid, name = u.name }
  end
  -- Cached names may be newer than MySQL, so they are checked first.
  for uid, u in pairs(users) do
    if u.name == q then return { uid = uid, name = u.name } end
  end
  if not mysql then return nil end
  local rows = mysql:query("SELECT uid, name FROM user WHERE name = " .. quote(q)
    .. " LIMIT 1")
  return rows[1]
end

--- Sends (or auto-accepts, when the reverse request exists) a request.
function CMD.friend_add(uid, fuid)
  if uid == fuid then return nil, "bad_target" end
  if not CMD.get_user(fuid) then return nil, "no_user" end
  local mine = friendStatus(uid, fuid)
  if mine == "accepted" then return nil, "already_friends" end
  if mine == "pending" then return nil, "already_requested" end
  if friendStatus(fuid, uid) == "pending" then
    friendSet(uid, fuid, "accepted")
    friendSet(fuid, uid, "accepted")
    return "accepted"
  end
  friendSet(uid, fuid, "pending")
  return "requested"
end

function CMD.friend_respond(uid, fuid, accept)
  if friendStatus(fuid, uid) ~= "pending" then return nil, "no_request" end
  friendDel(fuid, uid)
  if accept then
    friendSet(uid, fuid, "accepted")
    friendSet(fuid, uid, "accepted")
  end
  return true
end

function CMD.friend_remove(uid, fuid)
  friendDel(uid, fuid)
  friendDel(fuid, uid)
  return true
end

--- Returns { friends = {{uid, name}...}, requests = {{uid, name}...} }.
function CMD.friend_list(uid)
  local friends, requests = {}, {}
  local function nameOf(id)
    local u = getUser(id)
    return u and u.name or ("Player" .. id)
  end
  if not mysql then
    for fuid, status in pairs(mem.friends[uid] or {}) do
      if status == "accepted" then
        friends[#friends + 1] = { uid = fuid, name = nameOf(fuid) }
      end
    end
    for ouid, t in pairs(mem.friends) do
      if t[uid] == "pending" then
        requests[#requests + 1] = { uid = ouid, name = nameOf(ouid) }
      end
    end
  else
    local rows = sql(("SELECT f.fuid AS uid, u.name FROM friend f" ..
      " JOIN user u ON u.uid = f.fuid" ..
      " WHERE f.uid = %d AND f.status = 'accepted'"):format(uid))
    for _, r in ipairs(rows) do friends[#friends + 1] = r end
    rows = sql(("SELECT f.uid AS uid, u.name FROM friend f" ..
      " JOIN user u ON u.uid = f.uid" ..
      " WHERE f.fuid = %d AND f.status = 'pending'"):format(uid))
    for _, r in ipairs(rows) do requests[#requests + 1] = r end
  end
  return { friends = friends, requests = requests }
end

---------------------------------------------------------------- daily

local DAILY_BONUS = 200

-- Fixed daily tasks: field in the daily hash, goal, coin reward.
local TASKS = {
  { id = "play3", field = "games", goal = 3, reward = 100 },
  { id = "win1", field = "wins", goal = 1, reward = 150 },
  { id = "tricks10", field = "tricks", goal = 10, reward = 100 },
}

-- Day key in UTC+8 (Ulaanbaatar).
local function today()
  return os.date("!%Y%m%d", os.time() + 8 * 3600)
end

local function dailyKey(uid)
  return "daily:" .. uid .. ":" .. today()
end

local function dailyHash(uid)
  local key = dailyKey(uid)
  local raw = red:hgetall(key)
  local h = {}
  for i = 1, #raw, 2 do h[raw[i]] = tonumber(raw[i + 1]) or raw[i + 1] end
  return h, key
end

function CMD.daily_state(uid)
  local h = dailyHash(uid)
  local tasks = {}
  for _, t in ipairs(TASKS) do
    tasks[#tasks + 1] = {
      id = t.id,
      goal = t.goal,
      reward = t.reward,
      progress = math.min(h[t.field] or 0, t.goal),
      claimed = h["claimed:" .. t.id] == 1,
    }
  end
  local user = getUser(uid)
  return {
    coins = user and user.coins or 0,
    rating = user and user.rating or 0,
    level = user and user.level or 1,
    bonus = DAILY_BONUS,
    bonus_claimed = h.bonus == 1,
    tasks = tasks,
  }
end

function CMD.daily_claim_bonus(uid)
  local h, key = dailyHash(uid)
  if h.bonus == 1 then return nil, "already_claimed" end
  red:hset(key, "bonus", 1)
  red:expire(key, 3 * 86400)
  return CMD.coins_add(uid, DAILY_BONUS)
end

function CMD.daily_claim_task(uid, id)
  for _, t in ipairs(TASKS) do
    if t.id == id then
      local h, key = dailyHash(uid)
      if h["claimed:" .. id] == 1 then return nil, "already_claimed" end
      if (h[t.field] or 0) < t.goal then return nil, "not_done" end
      red:hset(key, "claimed:" .. id, 1)
      red:expire(key, 3 * 86400)
      return CMD.coins_add(uid, t.reward)
    end
  end
  return nil, "bad_task"
end

---------------------------------------------------------------- replays

local REPLAY_TTL = 30 * 86400
local REPLAYS_PER_USER = 10

--- Stores a finished game's record and indexes it for its players.
function CMD.save_replay(uids, record)
  local json = require "json"
  local id = red:incr("replay:seq")
  record.id = id
  record.ts = os.time()
  red:setex("replay:" .. id, REPLAY_TTL, json.encode(record))
  local meta = json.encode {
    id = id,
    ts = record.ts,
    mode = record.mode,
    size = record.size,
    stake = record.stake,
    names = record.names,
    winners = record.winners,
  }
  red:setex("replaymeta:" .. id, REPLAY_TTL, meta)
  for _, uid in ipairs(uids) do
    local key = "replays:" .. uid
    red:lpush(key, id)
    red:ltrim(key, 0, REPLAYS_PER_USER - 1)
    red:expire(key, REPLAY_TTL)
  end
  return id
end

function CMD.replay_list(uid)
  local json = require "json"
  local ids = red:lrange("replays:" .. uid, 0, REPLAYS_PER_USER - 1)
  local out = {}
  for _, id in ipairs(ids) do
    local meta = red:get("replaymeta:" .. id)
    if meta then out[#out + 1] = json.decode(meta) end
  end
  return out
end

function CMD.replay_get(id)
  local raw = red:get("replay:" .. tonumber(id))
  if not raw then return nil, "replay_not_found" end
  return raw -- already JSON; forwarded verbatim
end

--- Bumps the daily counters after a game (humans only).
function dailyProgress(uid, win, tricks)
  local key = dailyKey(uid)
  red:hincrby(key, "games", 1)
  if win then red:hincrby(key, "wins", 1) end
  red:hincrby(key, "tricks", tricks or 0)
  red:expire(key, 3 * 86400)
end

skynet.start(function()
  local redis = require "skynet.db.redis"
  red = redis.connect {
    host = skynet.getenv "redis_host" or "127.0.0.1",
    port = tonumber(skynet.getenv "redis_port") or 6379,
    db = tonumber(skynet.getenv "redis_db") or 0,
  }

  local ok, err = pcall(function()
    local driver = require "skynet.db.mysql"
    mysql = driver.connect {
      host = os.getenv("DB_HOST") or skynet.getenv "mysql_host" or "127.0.0.1",
      port = tonumber(os.getenv("DB_PORT") or skynet.getenv "mysql_port") or 3306,
      database = os.getenv("DB_NAME") or skynet.getenv "mysql_db" or "khuzur",
      user = os.getenv("DB_USER") or skynet.getenv "mysql_user",
      password = os.getenv("DB_PASSWORD") or skynet.getenv "mysql_password",
      max_packet_size = 1024 * 1024,
      charset = 'utf8mb4',
    }
    for _, sql in ipairs(SCHEMA) do
      local r = mysql:query(sql)
      if r.err then error(r.err) end
    end
    -- CREATE TABLE IF NOT EXISTS does not upgrade existing user tables.
    local columns = mysql:query("SHOW COLUMNS FROM user LIKE 'coins'")
    if columns.err then error(columns.err) end
    if not columns[1] then
      local r = mysql:query(
        "ALTER TABLE user ADD COLUMN coins INT NOT NULL DEFAULT 1000")
      if r.err then error(r.err) end
      skynet.error("[db] migrated user.coins")
    end
    columns = mysql:query("SHOW COLUMNS FROM user_stat LIKE 'rating'")
    if columns.err then error(columns.err) end
    if not columns[1] then
      local r = mysql:query(
        "ALTER TABLE user_stat ADD COLUMN rating INT NOT NULL DEFAULT 0")
      if r.err then error(r.err) end
      skynet.error("[db] migrated user_stat.rating")
    end
  end)
  if not ok then
    mysql = nil
    skynet.error("[db] MySQL unavailable, using in-memory store: " .. tostring(err))
  else
    skynet.error("[db] MySQL connected")
  end

  flushInterval = tonumber(skynet.getenv "db_flush_interval") or flushInterval
  idleSeconds = tonumber(skynet.getenv "db_cache_idle") or idleSeconds
  skynet.fork(function()
    while true do
      skynet.sleep(flushInterval)
      -- Inside the queue: never lands in the middle of another command's transaction.
      local ok, err = pcall(serialize, function()
        flush()
        dropIdle()
      end)
      if not ok then skynet.error("[db] write-back failed, will retry: " .. tostring(err)) end
    end
  end)

  skynet.dispatch("lua", function(_, _, cmd, ...)
    skynet.retpack(serialize(CMD[cmd], ...))
  end)
  skynet.register ".db"
end)
