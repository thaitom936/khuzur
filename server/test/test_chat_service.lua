package.path='./lualib/?.lua;'..package.path
-- Fake clock: lets the test step past the five-messages-per-five-seconds limit.
local clock=os.time();os.time=function()return clock end
local dispatch,answer;local sent={};local dbCalls=0;local reported={}
local memberships={[1]={club_id=1,role='owner'},[2]={club_id=1,role='member'}}
local blocked,mutes={},{};local current={[1]=true,[2]=true,[3]=true,[4]=true}
package.preload['skynet.manager']=function()return {}end
package.preload['skynet.queue']=function()return function()return function(fn,...)return fn(...)end end end
package.preload['chat_media']=function()return {call=function()return nil,'media_unavailable'end}end
package.preload['skynet']=function()return {
 start=function(fn)fn()end,register=function()end,dispatch=function(_,fn)dispatch=fn end,
 retpack=function(...)answer=table.pack(...)end,
 send=function(_,_,cmd,uid,msg)if cmd=='push_to' or cmd=='push' then sent[#sent+1]={uid=uid,msg=msg}end end,
 call=function(service,_,cmd,...)
  local a=table.pack(...)
  if service=='.hub' then
   if cmd=='chat_current' then return current[a[1]] and a[2]==11 and a[3]==a[1] end
   if cmd=='chat_table' then return a[4]=='table:test' and {write=a[1]==1,moderator=a[1]==1} or nil end
  end
  dbCalls=dbCalls+1
  if cmd=='chat_member' then return memberships[a[1]] end
  if cmd=='chat_mute_until' then return mutes[a[2]..a[1]] and os.time()+3600 or 0 end
  if cmd=='chat_block_list' then
   local out={};for key,on in pairs(blocked)do local uid,target=key:match('^(%d+):(%d+)$');if on and tonumber(uid)==a[1] then out[#out+1]=tonumber(target)end end
   return out
  end
  if cmd=='chat_block' then blocked[a[1]..':'..a[2]]=a[3];return {ok=true} end
  if cmd=='chat_mute' then mutes[a[2]..a[3]]=true;return {ok=true} end
  if cmd=='chat_delete_log' then return true end
  if cmd=='chat_report' then reported[#reported+1]=a[2];return {ok=true} end
  if cmd=='club_leave' then local m=memberships[a[1]];memberships[a[1]]=nil;return {club_id=m.club_id}end
  if cmd=='chat_media_quota' then return true end
  error('unexpected '..cmd)
 end,
}end
dofile('service/chat.lua')
local function call(uid,cmd,args)
 local msg=args or {};msg.cmd=cmd;dispatch(0,0,cmd:match('^chat_media_') and 'media' or 'request',uid,'Test',11,uid,msg)
 return table.unpack(answer,1,answer.n)
end
local function reject(uid,cmd,args,err)local r,e=call(uid,cmd,args);assert(not r and e==err,tostring(e))end
local r=call(1,'chat_open',{channel='club:1'});assert(r.capabilities.moderator and r.capabilities.write)
assert(call(2,'chat_open',{channel='club:1'}))
reject(3,'chat_open',{channel='club:1'},'club_not_member')
reject(1,'chat_open',{channel='club:01'},'chat_bad_channel')
reject(1,'chat_open',{channel='club:1e0'},'chat_bad_channel')
local before=#sent
local sentMsg=call(1,'chat_send',{channel='club:1',nonce='abcdefgh',body='Hello'});local firstId=sentMsg.message.id;assert(firstId>=1000 and #sent==before+2)
assert(call(1,'chat_send',{channel='club:1',nonce='abcdefgh',body='Hello'}).duplicate);assert(#sent==before+2)
assert(call(2,'chat_block',{target=1,on=true}));before=#sent
assert(call(1,'chat_send',{channel='club:1',nonce='abcdefgi',body='blocked'}));assert(#sent==before+1)
reject(1,'chat_send',{channel='club:1',nonce='abcdefgh',body='Changed'},'chat_nonce_conflict')
reject(1,'chat_send',{channel='club:1',nonce='abcdefgz',body='   '},'chat_bad_message')
-- History comes from memory: the blocker does not see the blocked sender; others do.
assert(#call(2,'chat_history',{channel='club:1'}).messages==0)
local history=call(1,'chat_history',{channel='club:1'}).messages
assert(#history==2 and history[1].id==firstId and history[2].body=='blocked')
assert(#call(1,'chat_history',{channel='club:1',after=firstId}).messages==1)
assert(#call(1,'chat_history',{channel='club:1',before=firstId}).messages==0)
reject(1,'chat_history',{channel='club:1',before='x'},'bad_request')
clock=clock+10
-- Once permissions are cached a message costs no database round trips.
assert(call(2,'chat_block',{target=1,on=false}))
assert(call(1,'chat_send',{channel='club:1',nonce='abcdefg1',body='warm'}))
dbCalls=0;before=#sent
assert(call(1,'chat_send',{channel='club:1',nonce='abcdefg2',body='cached'}));assert(#sent==before+2 and dbCalls==0,dbCalls)
assert(#call(2,'chat_history',{channel='club:1'}).messages==4 and dbCalls==0)
reject(2,'chat_delete',{channel='club:1',id=firstId},'chat_forbidden')
reject(1,'chat_delete',{channel='lobby:en',id=firstId},'chat_not_found')
-- A deleted message stays as an empty tombstone, and a report still archives its content.
assert(call(1,'chat_delete',{channel='club:1',id=firstId}).id==firstId)
local tombstone=call(1,'chat_history',{channel='club:1'}).messages[1];assert(tombstone.deleted and tombstone.body=='')
assert(call(2,'chat_report',{channel='club:1',id=firstId,reason='spam'}));assert(reported[1].body=='Hello' and reported[1].uid==1)
assert(call(1,'chat_mute',{channel='club:1',target=2,seconds=3600}))
reject(2,'chat_send',{channel='club:1',nonce='abcdefgj',body='muted'},'chat_muted')
assert(call(2,'club_leave',{}))
reject(2,'chat_history',{channel='club:1'},'club_not_member')
-- Only the newest messages per channel are kept; closing a channel drops them.
local buffer=require 'chat_buffer'.new(3,500)
for i=1,5 do buffer.add(1,'A','c','nonce-'..i,'m'..i) end
local kept=buffer.history('c',nil,nil,{}).messages
assert(#kept==3 and kept[1].id==502 and kept[3].body=='m5' and not buffer.get(500) and not buffer.find(1,'c','nonce-1','m1'))
assert(buffer.find(1,'c','nonce-5','m5').id==504 and select(2,buffer.find(1,'c','nonce-5','other')))
buffer.close('c');assert(#buffer.history('c',nil,nil,{}).messages==0 and not buffer.get(504))
clock=clock+10
assert(call(1,'chat_open',{channel='table:test'}).capabilities.write)
assert(call(2,'chat_open',{channel='table:test'}).capabilities.write==false)
reject(2,'chat_send',{channel='table:test',nonce='abcdefgk',body='spectator'},'chat_read_only')
for uid,lang in ipairs({'en','mn','zh','ru'}) do
 local scope='lobby:'..lang
 local lobby=call(uid,'chat_open',{channel=scope});assert(lobby.capabilities.media and lobby.capabilities.write)
 for _,mime in ipairs({'image/jpeg','audio/mp4','video/mp4'}) do
  reject(uid,'chat_media_prepare',{channel=scope,mime=mime,size=100},'media_unavailable')
 end
end
reject(3,'chat_open',{channel='lobby:invalid'},'chat_bad_channel')
reject(2,'chat_media_prepare',{channel='table:test',mime='image/jpeg',size=100},'chat_read_only')
reject(1,'chat_mute',{channel='lobby:en',target=3,seconds=3600},'chat_forbidden')
mutes['lobby:en'..3]=true
reject(3,'chat_media_prepare',{channel='lobby:en',mime='image/jpeg',size=100},'chat_muted')
reject(1,'chat_media_prepare',{channel='club:1',mime='image/jpeg',size=100},'media_unavailable')
current[1]=false
reject(1,'chat_send',{channel='club:1',nonce='abcdefgl',body='stale session'},'chat_forbidden')
print('Chat actor PASS: memory history, cached permissions, membership, canonical channel IDs, spectators, moderation, blocked delivery, deduplication, leave and session binding')
