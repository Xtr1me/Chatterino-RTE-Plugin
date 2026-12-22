-- ReYohoho for Chatterino 7TV. MIT. OpenAI Codex.
local json = require("chatterino.json")
local base = "https://ext.rte.net.ru:8443"
local badges,staff,styles,assigned,images = {},{},{},{},{}
local seen, busy, pending = {},0,{}
local tick=0
-- Share one request slot between the RTE catalogue, paints and image probes.
local httpQueue={}
local networkActive=false
local nextNetworkTick=0
local function beginNetwork()
    if networkActive or tick<nextNetworkTick then return false end
    networkActive=true
    return true
end
local function endNetwork(ok)
    networkActive=false
    nextNetworkTick=tick+(ok and 1 or 15)
end
local function get(path,cb)
    httpQueue[#httpQueue+1]={path=path,callback=cb}
end
local function pumpGet()
    if #httpQueue==0 or not beginNetwork() then return end
    local item=table.remove(httpQueue,1)
    local completed=false
    local function finish(data)
        if completed then return end
        completed=true
        endNetwork(data~=nil)
        local ok,err=pcall(item.callback,data)
        if not ok then print("RTE request:",err) end
    end
    local started=pcall(function()
        local r=c2.HTTPRequest.create(c2.HTTPMethod.Get,base..item.path)
        r:set_timeout(8000)
        r:on_success(function(res)
            local ok,data=pcall(json.parse,res:data())
            finish(ok and data or nil)
        end)
        r:on_error(function() finish(nil) end)
        r:execute()
    end)
    if not started then finish(nil) end
end
local function catalog(path,target)
    get("/api/"..path,function(data)
        if not data then return end
        for k in pairs(target) do target[k]=nil end
        for _,v in ipairs(data) do
            local url=v.badgeUrl
            if type(url)=="string" and url:sub(1,#base+1)==base.."/" then
                target[tostring(v.userId)]=url
            end
        end
    end)
end
local palettes=require("palettes")
local okAnimations, animations=pcall(require,"animations")
if not okAnimations or type(animations)~="table" then animations={} end
local function paletteStops(hex)
    if type(hex)~="string" or #hex<6 or #hex%6~=0 then return nil end
    local stops={}
    for i=1,#hex,6 do
        local rgb=tonumber(hex:sub(i,i+5),16)
        if not rgb then return nil end
        stops[#stops+1]={at=(i-1)/math.max(1,#hex-6),color=rgb*256+255}
    end
    return stops
end
local function applyPalette(v)
    local hex=palettes[v.id] or (animations[v.id] and animations[v.id].frames[1])
    if not hex then
        local s=type(v.shadows)=="table" and v.shadows[1]
        if s and s.color then v.stops={{at=0,color=s.color},{at=1,color=0xffffffff}} end
        return
    end
    v.stops=paletteStops(hex)
end
local function refresh()
    catalog("badge-users",badges)
    catalog("staff-users",staff)
    get("/api/paints",function(data)
        if not data or not data.paints then return end
        styles={}
        for _,v in ipairs(data.paints) do
            if v["function"]=="URL" then applyPalette(v) end
            if type(v.stops)=="table" and #v.stops>0 then styles[v.id]=v end
        end
    end)
end
local function color(stops,x)
    local a,b=stops[1],stops[1]
    for _,v in ipairs(stops) do
        b=v
        if x<=v.at then break end
        a=v
    end
    local f=math.max(0,math.min(1,(x-a.at)/math.max(0.00001,b.at-a.at)))
    local function mix(shift)
        local l,h=(a.color>>shift)&255,(b.color>>shift)&255
        return math.floor(l+(h-l)*f+0.5)
    end
    return string.format("#%02x%02x%02x",mix(24),mix(16),mix(8))
end
-- Read actual image dimensions before choosing the display scale.
local iconPending, iconQueue = {}, {}
local iconQueueHead, iconQueueTail, iconQueued = 1, 0, 0
local iconActive = 0
local iconMaxActive, iconMaxQueued, iconCacheLimit = 1, 8, 256
local iconCacheOrder, iconGeneration = {}, 0

local function u16le(data, pos)
    local a, b = data:byte(pos, pos + 1)
    if not b then return nil end
    return a + b * 256
end

local function u24le(data, pos)
    local a, b, c = data:byte(pos, pos + 2)
    if not c then return nil end
    return a + b * 256 + c * 65536
end

local function u32be(data, pos)
    local a, b, c, d = data:byte(pos, pos + 3)
    if not d then return nil end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

local function u32le(data, pos)
    local a, b, c, d = data:byte(pos, pos + 3)
    if not d then return nil end
    return a + b * 256 + c * 65536 + d * 16777216
end

local function imageDimensions(data)
    if type(data) ~= "string" then return nil end

    if data:sub(1, 8) == "\137PNG\r\n\26\n" and data:sub(13, 16) == "IHDR" then
        return u32be(data, 17), u32be(data, 21)
    end

    local gif = data:sub(1, 6)
    if gif == "GIF87a" or gif == "GIF89a" then
        return u16le(data, 7), u16le(data, 9)
    end

    if data:sub(1, 4) ~= "RIFF" or data:sub(9, 12) ~= "WEBP" then
        return nil
    end

    local pos = 13
    while pos + 7 <= #data and pos <= 1048576 do
        local kind = data:sub(pos, pos + 3)
        local size = u32le(data, pos + 4)
        local payload = pos + 8
        if not size or size > #data - payload + 1 then break end

        if kind == "VP8X" and size >= 10 then
            return u24le(data, payload + 4) + 1,
                   u24le(data, payload + 7) + 1
        elseif kind == "VP8L" and size >= 5 and data:byte(payload) == 0x2f then
            local bits = u32le(data, payload + 1)
            return 1 + (bits & 0x3fff), 1 + ((bits >> 14) & 0x3fff)
        elseif kind == "VP8 " and size >= 10 and
               data:sub(payload + 3, payload + 5) == "\157\001\042" then
            return u16le(data, payload + 6) & 0x3fff,
                   u16le(data, payload + 8) & 0x3fff
        end

        pos = payload + size + (size % 2)
    end
    return nil
end

local function storeIcon(url, entry)
    iconGeneration = iconGeneration + 1
    entry.generation = iconGeneration
    images[url] = entry
    iconCacheOrder[#iconCacheOrder + 1] = {url=url, generation=iconGeneration}
    while #iconCacheOrder > iconCacheLimit do
        local oldest = table.remove(iconCacheOrder, 1)
        local current = images[oldest.url]
        if current and current.generation == oldest.generation then
            images[oldest.url] = nil
        end
    end
end

local pumpIcons
local function finishIcon(url, width, height, success)
    if not iconPending[url] then return end
    if success and (not width or not height) then width=iconPending[url]; height=width end
    iconPending[url] = nil
    iconActive = math.max(0, iconActive - 1)
    endNetwork(success)

    local entry = {ready=true, width=width, height=height, retryAt=not success and tick+30 or nil}
    if width and height and width > 0 and height > 0 and
       width <= 16384 and height <= 16384 then
        local scale = 18 / math.max(width, height)
        local ok, image = pcall(c2.Image.from_url, url, scale, {width, height})
        if ok then entry.image = image end
    end
    storeIcon(url, entry)
end

pumpIcons = function()
    while iconActive < iconMaxActive and iconQueued > 0 and #httpQueue==0 and beginNetwork() do
        local url = iconQueue[iconQueueHead]
        iconQueue[iconQueueHead] = nil
        iconQueueHead = iconQueueHead + 1
        iconQueued = iconQueued - 1
        if iconQueueHead > iconQueueTail then
            iconQueue, iconQueueHead, iconQueueTail = {}, 1, 0
        end

        if iconPending[url] then
            iconActive = iconActive + 1
            local ok, request = pcall(c2.HTTPRequest.create, c2.HTTPMethod.Get, url)
            if not ok then
                finishIcon(url)
            else
                request:set_timeout(10000)
                request:on_success(function(response)
                    local parsed, width, height = pcall(function()
                        local w, h = imageDimensions(response:data())
                        return w, h
                    end)
                    if parsed then
                        finishIcon(url, width, height, true)
                    else
                        finishIcon(url,nil,nil,true)
                    end
                end)
                request:on_error(function() finishIcon(url) end)
                local started = pcall(function() request:execute() end)
                if not started then finishIcon(url) end
            end
        else
            endNetwork(false)
        end
    end
end

local function prepareIcon(url, isStaff)
    if type(url) ~= "string" or url == "" then return true end
    if images[url] and images[url].ready then
        if not images[url].retryAt or images[url].retryAt>tick then return true end
        images[url]=nil
    end
    if iconPending[url] then return false end
    if not url:match("^https://") then
        storeIcon(url, {ready=true})
        return true
    end
    if iconQueued >= iconMaxQueued then return false end

    iconPending[url] = isStaff and 640 or (url:find('/badge.webp',1,true) and 108 or 48)
    iconQueueTail = iconQueueTail + 1
    iconQueue[iconQueueTail] = url
    iconQueued = iconQueued + 1
    return false
end

local function iconReady(url)
    if type(url) ~= "string" or url == "" then return true end
    local entry = images[url]
    return entry ~= nil and entry.ready == true
end

local function icon(m, url, isStaff)
    if type(url) ~= "string" or url == "" then return false end
    local entry = images[url]
    if not entry or not entry.ready or not entry.image then return false end
    m:append_element({type="image",flags=c2.MessageElementFlag.BadgeVanity,
      image=entry.image,tooltip=isStaff and "ReYohoho Staff" or "ReYohoho"})
    return true
end


-- Mark generated glyphs. Links are retained so native 7TV effects and
-- username interaction continue to work.
local paintMarker="ReYohoho Paint"

local function usernameRun(es)
    local hasStaff,hasBadge=false,false
    for i=1,#es do
        local e=es[i]
        if e.tooltip=="ReYohoho Staff" then hasStaff=true end
        if e.tooltip=="ReYohoho" then hasBadge=true end
        if e.type=="text" and e.flags==c2.MessageElementFlag.Username then
            local last=i
            local marked=e.tooltip==paintMarker
            if marked then
                while last<#es and es[last+1].tooltip==paintMarker and
                      es[last+1].flags==c2.MessageElementFlag.Username do
                    last=last+1
                end
            elseif i<#es and es[i+1].flags==c2.MessageElementFlag.Username then
                return nil
            end
            return i,last,marked,hasStaff,hasBadge
        end
    end
end

local function usernameChars(es,first,last,marked)
    local parts={}
    for i=first,last do
        local words={}
        for _,word in pairs(es[i].words) do words[#words+1]=word end
        local text=table.concat(words," ")
        if marked and text=="" then text=" " end
        parts[#parts+1]=text
    end
    local chars={}
    for c in table.concat(parts):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        chars[#chars+1]=c
    end
    return chars
end

local function appendPaint(copy,nick,chars,trailing,p,stops)
    for i,c in ipairs(chars) do
        local x=(i-1)/math.max(1,#chars-1)
        if p["function"]=="RADIAL_GRADIENT" then x=math.abs(2*x-1)
        elseif (p.angle or 90)%360>180 then x=1-x end
        copy:append_element({
            type="text",text=c,style=nick.style,flags=nick.flags,
            color=color(stops,x),link=(nick.link and nick.link.value~="" and nick.link or nil),
            trailing_space=i==#chars and trailing
        })
        -- Chatterino's API clears the initial tooltip when a link is set.
        local dst=copy:elements()
        dst[#dst].tooltip=paintMarker
    end
end

-- Older forks expose a message constructor but no clone method.
local function prefixCopy(message, elements, first)
    if type(message.clone)=="function" then
        local copy=message:clone()
        local dst=copy:elements()
        for i=#dst,first,-1 do dst:erase(i) end
        return copy
    end
    -- Reconstruct regular chat messages from the exposed fields.
    -- Special messages can have internal data unavailable to Lua.
    local flags=message.flags
    local excluded={"ReplyMessage","SubscribedThread","RedeemedChannelPointReward",
                    "Subscription","SharedMessage","CheerMessage","AutoMod",
                    "System","Timeout","ModerationAction"}
    for _,name in ipairs(excluded) do
        local flag=c2.MessageFlag[name]
        if type(flags)=="number" and type(flag)=="number" and (flags & flag)~=0 then
            return nil
        end
    end
    local init={}
    for _,key in ipairs({"flags","id","search_text","message_text","login_name",
                         "display_name","localized_name","user_id","channel_name",
                         "username_color","timestamp","parse_time","server_received_time",
                         "highlight_color"}) do
        local ok,value=pcall(function() return message[key] end)
        if ok and value~=nil then init[key]=value end
    end
    -- The older constructor can copy native element references, while its
    -- append_element method accepts only initialization tables.
    init.elements={}
    for i=1,first-1 do init.elements[i]=elements[i] end
    return {
        rteInit=init,
        append_element=function(self,element)
            self.rteInit.elements[#self.rteInit.elements+1]=element
        end,
        elements=function(self) return self.rteInit.elements end
    }
end

local function finishCopy(copy)
    if type(copy)~="table" or not copy.rteInit then return copy end
    local source=copy.rteInit.elements
    local result=c2.Message.new(copy.rteInit)
    local actual=result:elements()
    if #actual~=#source then error("Message element count changed") end
    for i,e in ipairs(source) do
        if actual[i].type~=e.type then error("Message element type changed") end
        if type(e)=="table" and e.tooltip==paintMarker then
            actual[i].tooltip=paintMarker
        end
    end
    return result
end

local reportedBadge,reportedPaint=false,false
local function decorate(ch,m,id,p)
    local es=m:elements()
    local first,last,marked,hasStaff,hasBadge=usernameRun(es)
    if not first then return end
    local addStaff=staff[id] and not hasStaff
    local addBadge=badges[id] and not hasBadge
    local addPaint=p and not marked
    if not addStaff and not addBadge and not addPaint then return end

    local chars=addPaint and usernameChars(es,first,last,marked)
    if addPaint and #chars==0 then return end
    local copy=prefixCopy(m,es,first)
    if not copy then return end
    local addedIcon=false
    if addStaff then addedIcon=icon(copy,staff[id],true) or addedIcon end
    if addBadge then addedIcon=icon(copy,badges[id],false) or addedIcon end
    if not addedIcon and not addPaint then return false end
    if addPaint then
        appendPaint(copy,es[first],chars,es[last].trailing_space,p,p.stops)
    else
        for i=first,last do copy:append_element(es[i]) end
    end
    for i=last+1,#es do copy:append_element(es[i]) end
    ch:replace_message(m,finishCopy(copy))
    if addedIcon and not reportedBadge then
        reportedBadge=true
        print("RTE: badge applied")
    end
    if addPaint and not reportedPaint then
        reportedPaint=true
        print("RTE: paint applied")
    end
    return true
end

local maxAnimatedMessages=6
local animationSnapshot=40
local animationInterval=200
local frameCache={}
local lastFrames={}
local animationChannel

local function frameFor(id,now)
    local a=animations[id]
    if type(a)~="table" or type(a.frames)~="table" or #a.frames<2 or
       type(a.period)~="number" or a.period<=0 then return nil end
    local index=math.floor((now%a.period)/a.period*#a.frames)+1
    local hex=a.frames[index]
    local cached=frameCache[id]
    if not cached or cached.hex~=hex then
        cached={hex=hex,stops=paletteStops(hex)}
        frameCache[id]=cached
    end
    return hex,cached.stops
end

local function animate(ch,now)
    local name=ch:get_name()
    if name~=animationChannel then
        animationChannel=name
        lastFrames={}
    end
    local messages=ch:message_snapshot(animationSnapshot)
    local nextFrames={}
    local count=0
    for i=#messages,1,-1 do
        local m=messages[i]
        local paintId=assigned[m.user_id]
        local p=styles[paintId]
        if m.id~="" and p and p["function"]=="URL" and animations[paintId] then
            local hex,stops=frameFor(paintId,now)
            if stops then
                local es=m:elements()
                local first,last,marked=usernameRun(es)
                if first and marked then
                    count=count+1
                    local frameKey=paintId..":"..hex
                    if lastFrames[m.id]~=frameKey then
                        local chars=usernameChars(es,first,last,true)
                        if #chars>0 then
                            local copy=prefixCopy(m,es,first)
                            if copy then
                                appendPaint(copy,es[first],chars,
                                            es[last].trailing_space,p,stops)
                                for j=last+1,#es do copy:append_element(es[j]) end
                                ch:replace_message(m,finishCopy(copy))
                                nextFrames[m.id]=frameKey
                            end
                        end
                    else
                        nextFrames[m.id]=frameKey
                    end
                    if count>=maxAnimatedMessages then break end
                end
            end
        end
    end
    lastFrames=nextFrames
end

local function animateSelectedChannel(now)
    local window=c2.windows.last_selected_window
    local page=window and window.notebook.selected_page
    local split=page and (page.selected_split or page:splits()[1])
    local ch=split and split.channel
    if ch and ch:is_twitch_channel() then
        animate(ch,now)
    else
        animationChannel=nil
        lastFrames={}
    end
end
local function requestPaint(id)
    busy=busy+1
    pending[id]=true
    get("/api/paint/"..id,function(d)
        busy=busy-1
        pending[id]=nil
        if d then assigned[id]=(d.has_paint and d.paint_id) or "-"
        else pending[id]=tick+40 end
    end)
end
-- Keep startup and the GUI responsive. Chat connection has priority.
local seenOrder={}
local function markSeen(key)
    if seen[key] then return end
    seen[key]=true
    seenOrder[#seenOrder+1]=key
    if #seenOrder>1200 then seen[table.remove(seenOrder,1)]=nil end
end
local function selectedChannel()
    local window=c2.windows.last_selected_window
    local page=window and window.notebook.selected_page
    local split=page and (page.selected_split or page:splits()[1])
    local channel=split and split.channel
    if channel and channel:is_twitch_channel() then return channel end
end
local function scan(ch,messages,background)
    local replacements=0
    local name=ch:get_name()
    for pass=1,2 do
        for i=#messages,1,-1 do
            local m=messages[i]
            local id=m.user_id
            local holder=badges[id] or staff[id]
            local key=name..":"..m.id
            if (pass==1 and holder or pass==2 and not holder and not background and i>#messages-10)
               and id:match("^%d+$") and m.id~="" and not seen[key] then
                local a=assigned[id]
                if type(pending[id])=="number" and tick>=pending[id] then pending[id]=nil end
                if holder then
                    prepareIcon(staff[id],true)
                    prepareIcon(badges[id],false)
                end
                if next(styles) and not a and not pending[id] and busy==0 and #httpQueue==0
                   and iconQueued==0 and not networkActive and tick>=nextNetworkTick then
                    requestPaint(id)
                end
                if not holder or (iconReady(staff[id]) and iconReady(badges[id])) then
                    if holder or styles[a] then
                        local ok,changed=pcall(decorate,ch,m,id,styles[a])
                        if not ok then
                            print("RTE message:",changed)
                            markSeen(key)
                        elseif changed then
                            replacements=replacements+1
                        end
                    end
                    if a=="-" or styles[a] then markSeen(key) end
                end
                if replacements>=(background and 1 or 2) then return end
            end
        end
    end
end
local backgroundIndex=0
local function scanBackground(active)
    local channels={}
    local activeName=active:get_name()
    local included={[activeName]=true}
    for _,window in pairs(c2.windows:all()) do
        local nb=window.notebook
        for i=0,nb.page_count-1 do
            local page=nb:page_at(i)
            if page then
                for _,split in pairs(page:splits()) do
                    local ch=split.channel
                    if ch:is_twitch_channel() and not included[ch:get_name()] then
                        channels[#channels+1]=ch
                        included[ch:get_name()]=true
                    end
                end
            end
        end
    end
    if #channels>0 then
        backgroundIndex=backgroundIndex%#channels+1
        local ch=channels[backgroundIndex]
        scan(ch,ch:message_snapshot(20),true)
    end
end
local nextRefresh=5
local function loop()
    tick=tick+1
    local ch=selectedChannel()
    local messages=ch and ch:message_snapshot(30) or {}
    -- No RTE traffic before a chat message has arrived.
    local hasChat=false
    for i=#messages,1,-1 do
        if messages[i].user_id:match("^%d+$") then hasChat=true;break end
    end
    if not hasChat then return end
    if tick>=nextRefresh and not networkActive and #httpQueue==0 then
        nextRefresh=tick+(next(badges) and next(styles) and 900 or 30)
        assigned={}; pending={}; busy=0; seen={}; seenOrder={}
        refresh()
    end
    if next(badges) or next(staff) then
        scan(ch,messages)
        if tick%2==0 then scanBackground(ch) end
    end
    pumpGet()
    pumpIcons()
end
-- Keep the slow network scanner and animation on a shared timer.
local timerTime=0
local nextScan=2000
local function run()
    timerTime=timerTime+animationInterval
    if timerTime>=nextScan then
        nextScan=timerTime+2000
        local ok,err=pcall(loop)
        if not ok then print("RTE:",err) end
    end
    if next(assigned) then
        local ok,err=pcall(animateSelectedChannel,timerTime)
        if not ok then print("RTE animation:",err) end
    end
    c2.later(run,animationInterval)
end
c2.later(run,animationInterval)
