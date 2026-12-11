-- Durable club membership, mutes, blocks, reports and media records. Called under the existing
-- DB queue; tables are defined in schema.lua. Messages themselves live in the chat service's
-- memory (chat_buffer). Membership changes and moderation go to the server log.
local json=require 'json'
local M={}
function M.new(getmysql,quote,log)
 local S={}
 local function q(sql)
  local db=getmysql();if not db then error('chat_unavailable') end
  local r=db:query(sql);if r.err then error('chat_database_failed') end;return r
 end
 local function text(s,max)
  return type(s)=='string' and #s<=max*4 and utf8.len(s) and utf8.len(s)<=max
 end
 local function integer(v) return type(v)=='number' and v%1==0 and v>=1 and v<=9007199254740991 end
 local function member(uid) return q(('SELECT * FROM chat_members WHERE uid=%d'):format(uid))[1] end
 function S.club_list(uid,search)
  local m=member(uid)
  local clubs=m and q(("SELECT c.*, (SELECT COUNT(*) FROM chat_members m WHERE m.club_id=c.id) AS members FROM chat_clubs c WHERE c.status='active' AND c.id=%d"):format(m.club_id)) or {}
  return {clubs=clubs,member=m}
 end
 function S.club_info(uid,id)
  if not integer(id) then return nil,'club_not_found' end
  local c=q(('SELECT * FROM chat_clubs WHERE id=%d AND status=\'active\''):format(id))[1]
  if not c then return nil,'club_not_found' end
  local m=member(uid);if not m or m.club_id~=id then return nil,'club_not_member' end
  local members=q(('SELECT m.uid,m.role,m.joined_at,u.name FROM chat_members m JOIN user u ON u.uid=m.uid WHERE club_id=%d ORDER BY m.joined_at,m.uid LIMIT 200'):format(id))
  return {club=c,members=members,member=member(uid)}
 end
 function S.club_create(uid,name,description)
  if not text(name,40) or name:match('^%s*$') or not text(description or '',300) then return nil,'club_bad_name' end
  if member(uid) then return nil,'club_already_joined' end
  q('START TRANSACTION')
  local ok,id=pcall(function()
   local r=q(('INSERT INTO chat_clubs(name,owner_id,description,created_at) VALUES(%s,%d,%s,%d)'):format(quote(name),uid,quote(description or ''),os.time()))
   q(('INSERT INTO chat_members(uid,club_id,role,joined_at) VALUES(%d,%d,\'owner\',%d)'):format(uid,r.insert_id,os.time()))
   return r.insert_id
  end)
  if not ok then q('ROLLBACK');return nil,'chat_database_failed' end
  q('COMMIT');log(('club %d created by %d'):format(id,uid));return S.club_info(uid,id)
 end
 function S.club_invite_create(uid,id,token)
  local m=member(uid)
  if not integer(id) or not m or m.club_id~=id or m.role~='owner' then return nil,'chat_forbidden' end
  local expires=os.time()+7*86400
  q(('DELETE FROM chat_club_invites WHERE expires_at<=%d'):format(os.time()))
  q(('INSERT INTO chat_club_invites(token,club_id,inviter_uid,expires_at) VALUES(%s,%d,%d,%d)'):format(quote(token),id,uid,expires))
  return {token=token,expires_at=expires}
 end
 function S.club_invite_info(uid,token)
  if type(token)~='string' or #token~=32 or not token:match('^[a-f0-9]+$') then return nil,'club_invite_required' end
  local r=q(('SELECT i.club_id,i.inviter_uid,i.expires_at,c.name,c.description,u.name AS inviter FROM chat_club_invites i JOIN chat_clubs c ON c.id=i.club_id JOIN chat_members m ON m.uid=i.inviter_uid AND m.club_id=c.id AND m.role=\'owner\' JOIN user u ON u.uid=i.inviter_uid WHERE i.token=%s AND i.expires_at>%d AND c.status=\'active\''):format(quote(token),os.time()))[1]
  if not r then return nil,'club_invite_expired' end
  return {club={id=r.club_id,name=r.name,description=r.description},inviter=r.inviter,expires_at=r.expires_at}
 end
 function S.club_join(uid,token)
  local info,err=S.club_invite_info(uid,token);if not info then return nil,err end
  local id=info.club.id;local m=member(uid)
  if m then if m.club_id==id then return S.club_info(uid,id) end;return nil,'club_already_joined' end
  local count=q(('SELECT COUNT(*) AS n FROM chat_members WHERE club_id=%d'):format(id))[1].n
  if count>=200 then return nil,'club_full' end
  q(('INSERT INTO chat_members(uid,club_id,joined_at) VALUES(%d,%d,%d)'):format(uid,id,os.time()))
  log(('club %d joined by %d'):format(id,uid));return S.club_info(uid,id)
 end
 function S.club_leave(uid)
  local m=member(uid);if not m then return nil,'club_not_member' end
  local count=q(('SELECT COUNT(*) AS n FROM chat_members WHERE club_id=%d'):format(m.club_id))[1].n
  if m.role=='owner' and count>1 then return nil,'club_transfer_first' end
  q('START TRANSACTION');q(('DELETE FROM chat_members WHERE uid=%d'):format(uid))
  if m.role=='owner' then q(('UPDATE chat_clubs SET status=\'closed\' WHERE id=%d'):format(m.club_id)) end
  q('COMMIT');log(('club %d left by %d'):format(m.club_id,uid));return {club_id=m.club_id}
 end
 function S.club_manage(uid,id,action,target,value)
  local m=member(uid);if not m or m.club_id~=id or m.role~='owner' then return nil,'chat_forbidden' end
  if action=='description' then
   if not text(value,300) then return nil,'bad_request' end
   q(('UPDATE chat_clubs SET description=%s WHERE id=%d'):format(quote(value),id))
  elseif action=='kick' or action=='transfer' then
   if not integer(target) or target==uid then return nil,'bad_request' end
   local t=member(target);if not t or t.club_id~=id then return nil,'club_not_member' end
   q('START TRANSACTION')
   if action=='kick' then q(('DELETE FROM chat_members WHERE uid=%d'):format(target))
   else
    q(('UPDATE chat_members SET role=\'member\' WHERE uid=%d'):format(uid))
    q(('UPDATE chat_members SET role=\'owner\' WHERE uid=%d'):format(target))
    q(('UPDATE chat_clubs SET owner_id=%d WHERE id=%d'):format(target,id))
   end
   q('COMMIT');log(('club %d %s of %d by %d'):format(id,action,target,uid))
  else return nil,'bad_request' end
  return S.club_info(uid,id)
 end
 function S.chat_member(uid) return member(uid) end
 function S.chat_block_list(uid)
  local out={}
  for _,row in ipairs(q(('SELECT target_uid FROM chat_blocks WHERE uid=%d'):format(uid))) do out[#out+1]=row.target_uid end
  return out
 end
 function S.chat_block(uid,target,on)
  if not integer(target) or target==uid or type(on)~='boolean' then return nil,'bad_request' end
  if on then q(('INSERT IGNORE INTO chat_blocks VALUES(%d,%d)'):format(uid,target))
  else q(('DELETE FROM chat_blocks WHERE uid=%d AND target_uid=%d'):format(uid,target)) end
  return {ok=true}
 end
 function S.chat_mute_until(uid,channel)
  local row=q(('SELECT until_at FROM chat_mutes WHERE uid=%d AND channel=%s'):format(uid,quote(channel)))[1]
  return row and row.until_at or 0
 end
 function S.chat_mute(actor,channel,target,seconds)
  if not integer(target) or target==actor or type(seconds)~='number' or seconds%1~=0 or seconds<0 or seconds>86400 then return nil,'bad_request' end
  q(('REPLACE INTO chat_mutes VALUES(%s,%d,%d)'):format(quote(channel),target,os.time()+seconds))
  log(('mute of %d in %s for %ds by %d'):format(target,channel,seconds,actor))
  return {ok=true}
 end
 local function media(id)
  if type(id)~='string' or not id:match('^%x+$') or #id~=32 then return nil end
  local row=q('SELECT * FROM chat_media WHERE id='..quote(id))[1]
  if row and row.metadata then row.details=json.decode(row.metadata);row.metadata=nil end
  return row
 end
 --- Binds a verified upload to the message being sent and returns its public description.
 function S.chat_media_attach(uid,channel,id)
  local f=media(id)
  if not f or f.uid~=uid or f.channel~=channel or f.status~='ready' or f.expires_at<=os.time() then return nil,'media_not_ready' end
  q('UPDATE chat_media SET status=\'attached\' WHERE id='..quote(id))
  local d=f.details or {}
  return {id=f.id,kind=f.kind,mime=f.mime,size=f.size,expires_at=f.expires_at,duration=d.duration,width=d.width,height=d.height,thumbnail=d.thumb_key~=nil}
 end
 function S.chat_delete_log(actor,channel,id,mediaId)
  if mediaId and media(mediaId) then q('UPDATE chat_media SET status=\'deleted\' WHERE id='..quote(mediaId)) end
  log(('message %d in %s deleted by %d'):format(id,channel,actor))
  return true
 end
 --- m is the reported message as the chat service holds it; the report keeps a copy of it.
 function S.chat_report(uid,m,reason)
  if type(m)~='table' or not integer(m.id) or not text(reason or '',300) then return nil,'bad_request' end
  local mediaId=m.media and m.media.id
  q(('INSERT IGNORE INTO chat_reports(message_id,uid,reason,created_at,channel,sender_uid,sender_name,body,media_id) VALUES(%d,%d,%s,%d,%s,%d,%s,%s,%s)'):format(
   m.id,uid,quote(reason or ''),os.time(),quote(m.channel),m.uid,quote(m.name),quote(m.body),mediaId and quote(mediaId) or 'NULL'))
  return {ok=true}
 end
 function S.chat_reports(uid)
  return {reports=q('SELECT * FROM chat_reports WHERE status=\'pending\' ORDER BY id LIMIT 100')}
 end
 function S.chat_report_resolve(uid,id)
  if not integer(id) then return nil,'bad_request' end
  q(('UPDATE chat_reports SET status=\'resolved\' WHERE id=%d'):format(id));return {ok=true}
 end
 function S.chat_media_get(id) return media(id) end
 function S.chat_media_quota(uid)
  local row=q(('SELECT COUNT(*) AS count,COALESCE(SUM(size),0) AS bytes FROM chat_media WHERE uid=%d AND created_at>%d'):format(uid,os.time()-86400))[1]
  return row.count<100 and row.bytes<200*1024*1024
 end
 function S.chat_media_save(uid,channel,f)
  local used=q(('SELECT COUNT(*) AS count,COALESCE(SUM(size),0) AS bytes FROM chat_media WHERE uid=%d AND created_at>%d'):format(uid,os.time()-86400))[1]
  if used.count>=100 or used.bytes+f.size>200*1024*1024 then return nil,'chat_rate_limit' end
  q(('INSERT INTO chat_media(id,uid,channel,object_key,kind,mime,size,created_at,expires_at) VALUES(%s,%d,%s,%s,%s,%s,%d,%d,%d)'):format(quote(f.id),uid,quote(channel),quote(f.key),quote(f.kind),quote(f.mime),f.size,f.created_at,f.expires_at))
  return true
 end
 function S.chat_media_ready(id,details)
  q(('UPDATE chat_media SET status=\'ready\',object_key=%s,metadata=%s WHERE id=%s AND status=\'verifying\' AND expires_at>%d'):format(quote(details.object_key),quote(json.encode(details)),quote(id),os.time()))
  return media(id)
 end
 function S.chat_media_claim(id)
  return q(('UPDATE chat_media SET status=\'verifying\' WHERE id=%s AND status=\'pending\' AND expires_at>%d'):format(quote(id),os.time())).affected_rows==1
 end
 function S.chat_media_release(id)
  q('UPDATE chat_media SET status=\'pending\' WHERE id='..quote(id)..' AND status=\'verifying\'');return true
 end
 return S
end
return M
