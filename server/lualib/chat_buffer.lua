-- In-memory chat history: the newest `limit` messages per channel. Nothing is
-- persisted, so a restart empties every channel. IDs keep increasing across
-- restarts when `firstId` is derived from the clock.
local M={}
function M.new(limit,firstId)
 local B={};local channels={};local byId={};local nextId=firstId
 -- Client view. Deleted rows keep their content privately so a report still has it.
 local function wire(row)
  local out={id=row.id,channel=row.channel,uid=row.uid,name=row.name,nonce=row.nonce,created_at=row.created_at,deleted=row.deleted or false,body=''}
  if row.deleted then return out end
  out.body=row.body
  local f=row.media
  if f then
   out.media_id=f.id
   out.media={id=f.id,kind=f.kind,mime=f.mime,size=f.size,expires_at=f.expires_at,expired=f.expires_at<=os.time(),
    duration=f.duration,width=f.width,height=f.height,thumbnail=f.thumbnail}
  end
  return out
 end
 B.wire=wire
 --- Returns the earlier message sent with this nonce, or nil,true when the
 --- nonce was already used for different content.
 function B.find(uid,channel,nonce,body,mediaId)
  local c=channels[channel];local old=c and c.nonces[uid..':'..nonce]
  if not old then return nil end
  if old.body~=body or (old.media and old.media.id)~=mediaId then return nil,true end
  return wire(old)
 end
 function B.add(uid,name,channel,nonce,body,media)
  local c=channels[channel]
  if not c then c={rows={},nonces={}};channels[channel]=c end
  local row={id=nextId,channel=channel,uid=uid,name=name,nonce=nonce,body=body,media=media,created_at=os.time()}
  nextId=nextId+1
  c.rows[#c.rows+1]=row;c.nonces[uid..':'..nonce]=row;byId[row.id]=row
  if #c.rows>limit then
   local dropped=table.remove(c.rows,1)
   byId[dropped.id]=nil;c.nonces[dropped.uid..':'..dropped.nonce]=nil
  end
  return wire(row)
 end
 --- Raw row, including the content of a deleted message.
 function B.get(id) return byId[id] end
 function B.delete(id)
  local row=byId[id];if row then row.deleted=true end
  return row
 end
 --- Up to 50 messages: the oldest after `after`, else the newest before
 --- `before`, else the newest. `hidden` is a set of sender uids to leave out.
 function B.history(channel,before,after,hidden)
  local c=channels[channel];local match={}
  for _,row in ipairs(c and c.rows or {}) do
   if not hidden[row.uid] and (not before or row.id<before) and (before or not after or row.id>after) then match[#match+1]=row end
  end
  local first=(after and not before) and 1 or math.max(1,#match-49)
  local out={}
  for i=first,math.min(#match,first+49) do out[#out+1]=wire(match[i]) end
  return {messages=out,has_more=#out==50}
 end
 function B.close(channel)
  local c=channels[channel];if not c then return end
  for _,row in ipairs(c.rows) do byId[row.id]=nil end
  channels[channel]=nil
 end
 return B
end
return M
