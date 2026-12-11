--- MySQL structure, in one place.
---
--- TABLES is the current structure; a new, empty database gets exactly this.
--- A database created by an older server is brought up to date by running,
--- in order, every entry of MIGRATIONS it has not run yet (its position is
--- kept in schema_version). To change the structure: edit TABLES and append
--- a migration that turns the previous structure into the new one.
local M = {}

M.TABLES = {
  -- Accounts. games/wins/rating are the player's record; the level shown to
  -- players is derived from rating (db.lua LEVELS).
  [[CREATE TABLE IF NOT EXISTS user (
      uid INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
      name VARCHAR(32) NOT NULL,
      lang VARCHAR(8) NOT NULL DEFAULT 'en',
      coins INT NOT NULL DEFAULT 1000,
      games INT NOT NULL DEFAULT 0,
      wins INT NOT NULL DEFAULT 0,
      rating INT NOT NULL DEFAULT 0,
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
    ) CHARSET=utf8mb4]],
  -- How an account signs in; today only provider 'guest' (a device id).
  [[CREATE TABLE IF NOT EXISTS user_auth (
      provider VARCHAR(16) NOT NULL,
      open_id VARCHAR(128) NOT NULL,
      uid INT UNSIGNED NOT NULL,
      PRIMARY KEY (provider, open_id)
    ) CHARSET=utf8mb4]],
  -- status: pending (uid asked fuid) | accepted (one row in each direction).
  [[CREATE TABLE IF NOT EXISTS friend (
      uid INT UNSIGNED NOT NULL,
      fuid INT UNSIGNED NOT NULL,
      status VARCHAR(8) NOT NULL,
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY (uid, fuid)
    ) CHARSET=utf8mb4]],
  -- One row per video-call debit; the key makes a retried debit free.
  [[CREATE TABLE IF NOT EXISTS rtc_charge (
      charge_key VARCHAR(96) CHARACTER SET ascii PRIMARY KEY,
      uid INT UNSIGNED NOT NULL,
      coins INT NOT NULL,
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
      INDEX (uid, created_at)
    ) ENGINE=InnoDB]],

  [[CREATE TABLE IF NOT EXISTS chat_clubs (
      id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
      name VARCHAR(40) NOT NULL,
      owner_id INT UNSIGNED NOT NULL,
      description VARCHAR(300) NOT NULL DEFAULT '',
      status VARCHAR(12) NOT NULL DEFAULT 'active',
      created_at BIGINT NOT NULL
    ) CHARSET=utf8mb4]],
  -- uid is the key: a player belongs to at most one club.
  [[CREATE TABLE IF NOT EXISTS chat_members (
      uid INT UNSIGNED PRIMARY KEY,
      club_id BIGINT UNSIGNED NOT NULL,
      role VARCHAR(12) NOT NULL DEFAULT 'member',
      joined_at BIGINT NOT NULL,
      INDEX (club_id)
    ) CHARSET=utf8mb4]],
  [[CREATE TABLE IF NOT EXISTS chat_club_invites (
      token CHAR(32) CHARACTER SET ascii PRIMARY KEY,
      club_id BIGINT UNSIGNED NOT NULL,
      inviter_uid INT UNSIGNED NOT NULL,
      expires_at BIGINT NOT NULL,
      INDEX (club_id),
      INDEX (expires_at)
    )]],
  -- Uploaded attachments; the files themselves are in R2.
  [[CREATE TABLE IF NOT EXISTS chat_media (
      id CHAR(32) CHARACTER SET ascii PRIMARY KEY,
      uid INT UNSIGNED NOT NULL,
      channel VARCHAR(100) CHARACTER SET ascii NOT NULL,
      object_key VARCHAR(100) CHARACTER SET ascii NOT NULL,
      kind VARCHAR(8) NOT NULL,
      mime VARCHAR(40) NOT NULL,
      size INT NOT NULL,
      created_at BIGINT NOT NULL,
      expires_at BIGINT NOT NULL,
      status VARCHAR(12) NOT NULL DEFAULT 'pending',
      metadata TEXT,
      INDEX (uid, created_at)
    ) CHARSET=utf8mb4]],
  [[CREATE TABLE IF NOT EXISTS chat_blocks (
      uid INT UNSIGNED NOT NULL,
      target_uid INT UNSIGNED NOT NULL,
      PRIMARY KEY (uid, target_uid)
    )]],
  [[CREATE TABLE IF NOT EXISTS chat_mutes (
      channel VARCHAR(100) CHARACTER SET ascii NOT NULL,
      uid INT UNSIGNED NOT NULL,
      until_at BIGINT NOT NULL,
      PRIMARY KEY (channel, uid)
    )]],
  -- A report carries its own copy of the message (channel .. media_id):
  -- chat messages are not stored anywhere else on the server.
  [[CREATE TABLE IF NOT EXISTS chat_reports (
      id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
      message_id BIGINT UNSIGNED NOT NULL,
      uid INT UNSIGNED NOT NULL,
      reason VARCHAR(300) NOT NULL,
      created_at BIGINT NOT NULL,
      status VARCHAR(12) NOT NULL DEFAULT 'pending',
      channel VARCHAR(100) CHARACTER SET ascii NOT NULL DEFAULT '',
      sender_uid INT UNSIGNED NOT NULL DEFAULT 0,
      sender_name VARCHAR(32) NOT NULL DEFAULT '',
      body VARCHAR(2000) NOT NULL DEFAULT '',
      media_id CHAR(32) CHARACTER SET ascii,
      UNIQUE (message_id, uid)
    ) CHARSET=utf8mb4]],
}

--- Each migration gets `db`: db.run(sql) raises on error, db.hasTable(name)
--- and db.hasColumn(table, column) look at the live database. MySQL cannot
--- roll back table changes, so every step first checks whether it is still
--- needed; a migration interrupted halfway can simply run again.
M.MIGRATIONS = {
  -- 1: the structure every pre-versioning server converges on.
  function(db)
    for _, statement in ipairs {
      [[CREATE TABLE IF NOT EXISTS user (uid INT UNSIGNED AUTO_INCREMENT PRIMARY KEY, name VARCHAR(32) NOT NULL, lang VARCHAR(8) NOT NULL DEFAULT 'en', coins INT NOT NULL DEFAULT 1000, created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP) CHARSET=utf8mb4]],
      [[CREATE TABLE IF NOT EXISTS user_stat (uid INT UNSIGNED PRIMARY KEY, games INT NOT NULL DEFAULT 0, wins INT NOT NULL DEFAULT 0, rating INT NOT NULL DEFAULT 0) CHARSET=utf8mb4]],
      [[CREATE TABLE IF NOT EXISTS chat_reports (id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, message_id BIGINT UNSIGNED NOT NULL, uid INT UNSIGNED NOT NULL, reason VARCHAR(300) NOT NULL, created_at BIGINT NOT NULL, status VARCHAR(12) NOT NULL DEFAULT 'pending', UNIQUE(message_id,uid)) CHARSET=utf8mb4]],
    } do db.run(statement) end
    if not db.hasColumn("user", "coins") then
      db.run("ALTER TABLE user ADD COLUMN coins INT NOT NULL DEFAULT 1000")
    end
    if not db.hasColumn("user_stat", "rating") then
      db.run("ALTER TABLE user_stat ADD COLUMN rating INT NOT NULL DEFAULT 0")
    end
  end,

  -- 2: sixteen tables become eleven. user_stat folds into user, a report
  -- keeps the reported message itself, and the write-only logs go away.
  function(db)
    if db.hasTable("user_stat") then
      if not db.hasColumn("user", "rating") then
        db.run("ALTER TABLE user" ..
          " ADD COLUMN games INT NOT NULL DEFAULT 0 AFTER coins," ..
          " ADD COLUMN wins INT NOT NULL DEFAULT 0 AFTER games," ..
          " ADD COLUMN rating INT NOT NULL DEFAULT 0 AFTER wins")
      end
      db.run("UPDATE user u JOIN user_stat s ON s.uid = u.uid" ..
        " SET u.games = s.games, u.wins = s.wins, u.rating = s.rating")
      db.run("DROP TABLE user_stat")
    end
    if not db.hasColumn("chat_reports", "body") then
      db.run("ALTER TABLE chat_reports" ..
        " ADD COLUMN channel VARCHAR(100) CHARACTER SET ascii NOT NULL DEFAULT ''," ..
        " ADD COLUMN sender_uid INT UNSIGNED NOT NULL DEFAULT 0," ..
        " ADD COLUMN sender_name VARCHAR(32) NOT NULL DEFAULT ''," ..
        " ADD COLUMN body VARCHAR(2000) NOT NULL DEFAULT ''," ..
        " ADD COLUMN media_id CHAR(32) CHARACTER SET ascii")
    end
    if db.hasTable("chat_messages") then
      db.run("UPDATE chat_reports r JOIN chat_messages m ON m.id = r.message_id" ..
        " SET r.channel = m.channel, r.sender_uid = m.uid, r.sender_name = m.name," ..
        " r.body = m.body, r.media_id = m.media_id")
      db.run("DROP TABLE chat_messages")
    end
    db.run("DROP TABLE IF EXISTS match_record, chat_member_events, chat_moderation")
  end,
}

--- Brings the connected database to the current structure. `log` receives
--- one line per step taken. Raises on any MySQL error.
function M.migrate(mysql, log)
  local db = {}
  function db.run(statement)
    local r = mysql:query(statement)
    if r.err then error(r.err .. " in: " .. statement:sub(1, 80)) end
    return r
  end
  function db.hasTable(name)
    return db.run("SHOW TABLES LIKE '" .. name .. "'")[1] ~= nil
  end
  function db.hasColumn(tbl, column)
    return db.run("SHOW COLUMNS FROM " .. tbl .. " LIKE '" .. column .. "'")[1] ~= nil
  end

  local latest = #M.MIGRATIONS
  local version
  if db.hasTable("schema_version") then
    local row = db.run("SELECT version FROM schema_version WHERE id = 1")[1]
    version = row and row.version
  end
  if not version then
    db.run("CREATE TABLE IF NOT EXISTS schema_version" ..
      " (id TINYINT PRIMARY KEY, version INT NOT NULL)")
    -- No version yet: either an empty database, or one from before versioning.
    version = db.hasTable("user") and 0 or latest
    db.run("REPLACE INTO schema_version (id, version) VALUES (1, " .. version .. ")")
    if version == latest then log("new database, structure version " .. latest) end
  end
  if version > latest then
    error("database is at structure version " .. version ..
      ", newer than this server (" .. latest .. ")")
  end
  for i = version + 1, latest do
    M.MIGRATIONS[i](db)
    db.run("UPDATE schema_version SET version = " .. i .. " WHERE id = 1")
    log("migrated structure to version " .. i)
  end
  for _, statement in ipairs(M.TABLES) do db.run(statement) end
end

return M
