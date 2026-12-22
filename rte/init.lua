-- ReYohoho for Chatterino 7TV. MIT. OpenAI Codex.
local json = require("chatterino.json")
local base = "https://ext.rte.net.ru:8443"
local badges,staff,styles,assigned,images = {},{},{},{},{}
local seen, busy, pending = {},0,{}
local tick=0
local function get(path,cb)
    local r=c2.HTTPRequest.create(c2.HTTPMethod.Get,base..path)
    r:set_timeout(10000)
    r:on_success(function(res)
        local ok,data=pcall(json.parse,res:data())
        cb(ok and data or nil)
    end)
    r:on_error(function() cb(nil) end)
    r:execute()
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
local function applyPalette(v)
    local hex=palettes[v.id]
    if not hex then
        local s=type(v.shadows)=="table" and v.shadows[1]
        if s and s.color then v.stops={{at=0,color=s.color},{at=1,color=0xffffffff}} end
        return
    end
    v.stops={}
    for i=1,#hex,6 do
        v.stops[#v.stops+1]={at=(i-1)/(#hex-6),color=tonumber(hex:sub(i,i+5),16)*256+255}
    end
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
local iconMaxActive, iconMaxQueued, iconCacheLimit = 4, 128, 256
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
local function finishIcon(url, width, height)
    if not iconPending[url] then return end
    if not width or not height then width=iconPending[url]; height=width end
    iconPending[url] = nil
    iconActive = math.max(0, iconActive - 1)

    local entry = {ready=true, width=width, height=height}
    if width and height and width > 0 and height > 0 and
       width <= 16384 and height <= 16384 then
        local scale = 18 / math.max(width, height)
        local ok, image = pcall(c2.Image.from_url, url, scale, {width, height})
        if ok then entry.image = image end
    end
    storeIcon(url, entry)
    pumpIcons()
end

pumpIcons = function()
    while iconActive < iconMaxActive and iconQueued > 0 do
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
                        finishIcon(url, width, height)
                    else
                        finishIcon(url)
                    end
                end)
                request:on_error(function() finishIcon(url) end)
                local started = pcall(function() request:execute() end)
                if not started then finishIcon(url) end
            end
        end
    end
end

local function prepareIcon(url, isStaff)
    if type(url) ~= "string" or url == "" then return true end
    if images[url] and images[url].ready then return true end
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
    pumpIcons()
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


local function decorate(ch,m,id,p)
    local es=m:elements()
    local pos,hasBadge
    for i=1,#es do
        local e=es[i]
        if e.tooltip=="ReYohoho" or e.tooltip=="ReYohoho Staff" then hasBadge=true; if not p then return end end
        if e.type=="text" and e.flags==c2.MessageElementFlag.Username then pos=i;break end
    end
    if not pos then return end
    if pos<#es and es[pos+1].flags==c2.MessageElementFlag.Username then return end
    local nick=es[pos]
    local copy=m:clone()
    local dst=copy:elements()
    for i=#dst,pos,-1 do dst:erase(i) end
    if not hasBadge then
        icon(copy,staff[id],true)
        icon(copy,badges[id],false)
    end
    if p then
        local parts={}
        for _,word in pairs(nick.words) do parts[#parts+1]=word end
        local text=table.concat(parts," ")
        local chars={}
        for c in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do chars[#chars+1]=c end
        if #chars==0 then return end
        for i,c in ipairs(chars) do
            local x=(i-1)/math.max(1,#chars-1)
            if p["function"]=="RADIAL_GRADIENT" then x=math.abs(2*x-1)
            elseif (p.angle or 90)%360>180 then x=1-x end
            copy:append_element({type="text",text=c,style=nick.style,flags=nick.flags,
                color=color(p.stops,x),link=nick.link,trailing_space=i==#chars and nick.trailing_space})
        end
    else copy:append_element(nick) end
    for i=pos+1,#es do copy:append_element(es[i]) end
    ch:replace_message(m,copy)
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
local function scan(ch,active)
    if not ch:is_twitch_channel() then return end
    local messages=ch:message_snapshot(active and 120 or 30)
    for i=#messages,1,-1 do
        local m=messages[i]
        local id=m.user_id
        if id:match("^%d+$") and m.id~="" and not seen[m.id] then
            local holder=badges[id] or staff[id]
            local a=assigned[id]
            if type(pending[id])=="number" and tick>=pending[id] then pending[id]=nil end
            if holder then
                prepareIcon(staff[id],true)
                prepareIcon(badges[id],false)
            end
            if not a and not pending[id] and busy<(holder and 8 or 2) and (holder or (active and i>#messages-20)) then
                requestPaint(id)
            end
            if not holder or (iconReady(staff[id]) and iconReady(badges[id])) then
                if holder or styles[a] then decorate(ch,m,id,styles[a]) end
                if a=="-" or styles[a] then seen[m.id]=true end
            end
        end
    end
end
local function loop()
    tick=tick+1
    if tick%1800==0 then assigned={};images={};refresh()
    elseif tick%60==0 and (not next(badges) or not next(styles)) then refresh() end
    if tick%600==0 then seen={} end
    if not next(badges) then return end
    for _,w in pairs(c2.windows:all()) do
        local nb=w.notebook
        local function page(pg,active)
            if pg then
                for _,s in pairs(pg:splits()) do scan(s.channel,active) end
            end
        end
        page(nb.selected_page,true)
        if tick%4==0 then
            for i=0,nb.page_count-1 do page(nb:page_at(i),false) end
        end
    end
end
local function run()
    local ok,err=pcall(loop)
    if not ok then print("RTE:",err) end
    c2.later(run,500)
end
refresh()
c2.later(run,500)
