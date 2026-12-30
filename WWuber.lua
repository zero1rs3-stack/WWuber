-- WWuber: Warlocks offer summons to where they stand; players see them on the
-- world map with their price and ask with a click. The Warlock has one button:
-- Invite -> Summon -> Trade.
--
-- Chat:  /wwuber            what is on
--        /wwuber 10g        offer summons at 10g (Warlocks only)
--        /wwuber on | off   offer at the saved price, or stop
--        /wwuber cancel     drop the customer (Warlock) or your request
--
-- Addon messages (prefix WWuber, fields joined by "|"):
--   A|price|map|x|y   advert on the WWuber channel (x, y as 0..1000)
--   RQ                whispered to a Warlock: please summon me
--   AR                whispered back: I have been summoned (the trade is next)

local ADDON, ns = ...

local PREFIX = "WWuber"
local CHANNEL = "WWuber"
local RITUAL = "Ritual of Summoning"
local ICON = "Interface\\Icons\\Spell_Shadow_SummonVoidWalker"

local ADVERT_EVERY = 15   -- seconds between a Warlock's adverts
local LOCK_TTL = 45       -- seconds an advert of a Warlock is trusted
local MIN_PRICE = 5000    -- 50s: the lowest price a Warlock may ask
local PIN_MIN, PIN_MAX, PIN_DEFAULT = 1, 44, 24   -- map pin size in pixels
local PENDING_TTL = 180   -- seconds my request waits for the summon
local JOB_TTL = 300       -- seconds a Warlock keeps a customer
local INVITE_TTL = 60     -- seconds an invite waits for the customer to join
local WAIT_AGAIN = 25     -- seconds "Summoning..." re-arms the Summon button
local JUMP = 150          -- yards a single second moves me when I am summoned

-- Small helpers --------------------------------------------------------------

-- The game may hand a name, a text or a number over as a secret value: a value
-- that can be compared and stored, or nil.
local function plain(v)
  if issecretvalue and issecretvalue(v) then return nil end
  return v
end

-- Nothing automatic goes to the chat frame: the window's status line says it.
-- (say() below is only for what the player asked for with a /wwuber command.)
local news, newsAt = nil, 0
local refresh                  -- (with the window below)
local function tell(text)
  news, newsAt = text, GetTime()
  if refresh then refresh() end
end

local function say(text)
  local line = "|cff9d5cffWWuber|r " .. tostring(text)
  local f = DEFAULT_CHAT_FRAME
  if f and f.AddMessage then
    if not pcall(f.AddMessage, f, line) then print(line) end
  else
    print(line)
  end
end

local function money(copper)
  copper = math.floor(tonumber(copper) or 0)
  local out = {}
  local g = math.floor(copper / 10000)
  local s = math.floor(copper % 10000 / 100)
  local c = copper % 100
  if g > 0 then out[#out + 1] = g .. "g" end
  if s > 0 then out[#out + 1] = s .. "s" end
  if c > 0 or #out == 0 then out[#out + 1] = c .. "c" end
  return table.concat(out, " ")
end
ns.Money = money

-- "10g", "10g 50s", "5s", "250c", or a plain number of gold: copper or nil.
local function parseMoney(text)
  local total, found = 0, false
  for num, unit in tostring(text):gmatch("(%d+)%s*([gGsScC])") do
    local n = tonumber(num)
    if n then
      found = true
      unit = unit:lower()
      total = total + n * (unit == "g" and 10000 or unit == "s" and 100 or 1)
    end
  end
  if not found then
    local n = tonumber(text)
    if n and n >= 0 then total, found = math.floor(n * 10000 + 0.5), true end
  end
  return found and total or nil
end

-- Saved data ----------------------------------------------------------------

local db
local function store()
  if type(WWuberDB) ~= "table" then WWuberDB = {} end
  db = WWuberDB
  if type(db.price) ~= "number" or db.price < MIN_PRICE then db.price = MIN_PRICE end
  if type(db.offering) ~= "boolean" then db.offering = false end
  if type(db.locks) ~= "table" then db.locks = {} end
  if type(db.reports) ~= "table" then db.reports = {} end
  if type(db.receipts) ~= "table" then db.receipts = {} end
  if type(db.pos) ~= "table" then db.pos = {} end
  if type(db.angle) ~= "number" then db.angle = 250 end
  if type(db.pinSize) ~= "number" then db.pinSize = PIN_DEFAULT end
  if db.pinSize < PIN_MIN then db.pinSize = PIN_MIN end
  if db.pinSize > PIN_MAX then db.pinSize = PIN_MAX end
  if type(db.minimapSize) ~= "number" then db.minimapSize = 31 end
  if type(db.greet) ~= "string" then db.greet = "Summoning you now - please click the portal." end
  return db
end

-- A whisper is one line: the line breaks of the message text box become spaces.
local function greetLine()
  local text = tostring(db and db.greet or "")
  text = text:gsub("%s*\n%s*", " ")
  return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local me
local function myName()
  local n = plain(UnitName("player"))
  if n then me = n end
  return me
end

local function isWarlock()
  local _, class = UnitClass("player")
  return plain(class) == "WARLOCK"
end

-- Where I stand: my map, and my place on it.
local function here()
  if not (C_Map and C_Map.GetBestMapForUnit) then return nil end
  local map = C_Map.GetBestMapForUnit("player")
  if type(map) ~= "number" or map == 0 then return nil end
  local pos = C_Map.GetPlayerMapPosition(map, "player")
  if not pos then return nil end
  local x, y = pos:GetXY()
  x, y = plain(x), plain(y)
  if not x or not y or (x == 0 and y == 0) then return nil end
  return map, x, y
end

-- Size of a map in yards: a step this long in a second is a summon, not a walk.
local function mapSize(map)
  if not (C_Map and C_Map.GetMapWorldSize) then return nil end
  local ok, w, h = pcall(C_Map.GetMapWorldSize, map)
  if ok and type(w) == "number" and w > 0 then return w, h end
end

local function inGroupWith(name)
  if type(name) ~= "string" then return false end
  local ok, yes = pcall(UnitInParty, name)
  if ok and yes then return true end
  ok, yes = pcall(UnitInRaid, name)
  return ok and yes and true or false
end

-- The WWuber channel and addon messages --------------------------------------
-- WWuber stays out of the default chat: the channel is joined late (so it never
-- takes the /1 the game's own channels have), it is taken out of the chat
-- frames, and the game's own lines about it are filtered away.

local online = { names = nil, at = 0, listing = false, list = {}, seen = {} }
local loginAt, joinAt = 0, 0
local JOIN_AFTER = 12    -- seconds after login before joining: the game joins General and Trade first

local function channelId()
  if type(GetChannelName) ~= "function" then return nil end
  local ok, id = pcall(GetChannelName, CHANNEL)
  return ok and type(id) == "number" and id > 0 and id or nil
end

-- Whether a channel line (the 4th field, the 9th field or the number) is ours.
local function isOurs(name4, number8, name9)
  if type(name4) == "string" and name4:find(CHANNEL, 1, true) then return true end
  if type(name9) == "string" and name9:find(CHANNEL, 1, true) then return true end
  return number8 ~= nil and tonumber(number8) == channelId()
end

-- Take the channel out of the chat frames (the player stays in the channel).
local function hideChannel()
  local n = plain(NUM_CHAT_WINDOWS) or 10
  for i = 1, n do
    local f = _G["ChatFrame" .. i]
    if f then
      if type(ChatFrame_RemoveChannel) == "function" then
        pcall(ChatFrame_RemoveChannel, f, CHANNEL)
      elseif type(ChatFrameUtil) == "table" and type(ChatFrameUtil.RemoveChannel) == "function" then
        pcall(ChatFrameUtil.RemoveChannel, f, CHANNEL)
      end
    end
  end
end

-- The game's own lines about our channel never reach the chat frame.
local addFilter = (ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter) or ChatFrame_AddMessageEventFilter
if type(addFilter) == "function" then
  pcall(addFilter, "CHAT_MSG_CHANNEL_LIST", function(_, _, _, _, _, name4, _, _, _, number8, name9)
    return online.listing and isOurs(plain(name4), plain(number8), plain(name9)) or false
  end)
  local function notice(_, _, _, _, _, name4, _, _, _, _, name9)
    return isOurs(plain(name4), nil, plain(name9))
  end
  pcall(addFilter, "CHAT_MSG_CHANNEL_NOTICE", notice)
  pcall(addFilter, "CHAT_MSG_CHANNEL_NOTICE_USER", notice)
end

local function joinChannel()
  if channelId() then return end
  if loginAt == 0 or GetTime() - loginAt < JOIN_AFTER then return end
  local join = JoinChannelByName or JoinTemporaryChannel
  if type(join) ~= "function" then return end
  pcall(join, CHANNEL)
  C_Timer.After(1, hideChannel)
  -- never hold /1: if the game gave our channel the first slot, give it back and try again later
  C_Timer.After(2, function()
    if channelId() == 1 then
      if type(LeaveChannelByName) == "function" then pcall(LeaveChannelByName, CHANNEL) end
      joinAt = GetTime()
    end
  end)
end

local function send(text, chatType, target)
  local CI = C_ChatInfo
  if type(CI) ~= "table" or type(CI.SendAddonMessage) ~= "function" then return end
  pcall(CI.SendAddonMessage, PREFIX, text, chatType, target)
end

-- Say something on the WWuber channel every WWuber client is in.
local function broadcast(text)
  local id = channelId()
  if not id then joinChannel() return end
  send(text, "CHANNEL", id)
end

local prefixRegistered = false
local function registerPrefix()
  if prefixRegistered then return end
  local CI = C_ChatInfo
  if type(CI) == "table" and type(CI.RegisterAddonMessagePrefix) == "function" then
    pcall(CI.RegisterAddonMessagePrefix, PREFIX)
    prefixRegistered = true
  end
end

-- State ---------------------------------------------------------------------

local job          -- the Warlock's customer: { name, stage, at }
local pending      -- my own request: { name, at, map, x, y }
local panel, button
local dirty        -- the button's attributes wait for the fight to end
local windowOpen = false   -- the WWuber window is open
local rows, ROWS = {}, 7   -- the list of Warlocks offering a summon
local advertAt = 0
local refreshList          -- (with the window below: fills the list)
local toggleWindow         -- (with the window below: opens or closes it)
local toggleOptions        -- (with the options below: opens or closes them)
local options              -- the options window
local stopOffering         -- (with the advert below: stops offering, tells the others)
local openJob              -- the customer's side of a job: { name, id, price, at } (for the receipt)
local trade                -- the trade window being watched: { side, job, got, gave, both, at }
local tradeReady           -- (with the trade below: the gold in the window covers the price)

-- Standing: short-payment reports and payment receipts -----------------------
-- A customer is blocked only by the game's own trade window: a trade that
-- completed with less gold than the price the customer was shown. A Warlock
-- cannot mark anyone by hand (there is no such button or command), and it takes
-- BLOCK_REPORTS different Warlocks to block a customer. A receipt the
-- customer's own client sends for that job ("I paid the price") cancels a
-- report, and reports expire after REPORT_TTL.

local BLOCK_REPORTS = 3
local REPORT_TTL = 14 * 24 * 3600   -- seconds a report counts
local PAY_WAIT = 240                -- seconds to pay once the trade window has opened

local function epoch()
  if type(time) ~= "function" then return 0 end
  local ok, t = pcall(time)
  if ok and type(t) == "number" then return t end
  return 0
end

function ns.AddReport(customer, id, rec)
  if not db or type(customer) ~= "string" or customer == "" or type(id) ~= "string" then return end
  if not (type(rec) == "table" and rec.by) then return end
  db.reports[customer] = db.reports[customer] or {}
  if db.reports[customer][id] then return end
  db.reports[customer][id] = rec
end

local function addReceipt(customer, id, paid)
  if not db or type(customer) ~= "string" or type(id) ~= "string" then return end
  db.receipts[customer] = db.receipts[customer] or {}
  db.receipts[customer][id] = tonumber(paid) or 0
end

-- The reports against a customer that still count: none older than REPORT_TTL,
-- each Warlock once, and none the customer's own receipt shows was paid.
local function validReports(customer, nowT)
  local out, seen = {}, {}
  if not (db and customer) then return out end
  local reports = db.reports[customer]
  if not reports then return out end
  local receipts = db.receipts[customer] or {}
  for id, r in pairs(reports) do
    local owed = tonumber(r.owed) or 0
    local claim = tonumber(receipts[id])
    local fresh = nowT - (tonumber(r.at) or 0) <= REPORT_TTL
    if fresh and not (claim and claim >= owed) and not seen[r.by] then
      seen[r.by] = true
      out[#out + 1] = r
    end
  end
  return out
end

local function reportCount(customer)
  return #validReports(customer, epoch())
end

local function isBlocked(customer)
  return reportCount(customer) >= BLOCK_REPORTS
end

-- Record a short payment (or no payment) for a job and tell the other clients.
local function sendReport(j, paid)
  if not (j and j.name) or j.name == myName() then return end
  local rec = { by = myName(), paid = math.max(tonumber(paid) or 0, 0), owed = math.max(tonumber(j.price) or 0, 0), at = epoch() }
  local id = tostring(j.id or rec.at)
  ns.AddReport(j.name, id, rec)
  broadcast(string.format("RP|%s|%s|%d|%d|%d", j.name, id, rec.paid, rec.owed, rec.at))
end

-- What the game says about the trade window (never what another addon says).
local function coins(fn)
  if type(fn) ~= "function" then return 0 end
  local ok, m = pcall(fn)
  if not ok then return 0 end
  return tonumber(plain(m)) or 0
end

local function readTrade()
  if not trade then return end
  trade.got = coins(GetTargetTradeMoney)   -- what the other side put in
  trade.gave = coins(GetPlayerTradeMoney)  -- what I put in
end

-- The Warlock's button -------------------------------------------------------
-- One secure button, three things it does: invite (a plain call), summon (the
-- macro /target + /cast Ritual of Summoning) and trade (a plain call).

local function applyButton()
  if not button then return end
  if InCombatLockdown and InCombatLockdown() then dirty = true return end
  dirty = false
  if job and job.stage == "summon" then
    button:SetAttribute("type", "macro")
    button:SetAttribute("macrotext", "/target " .. job.name .. "\n/cast " .. RITUAL)
  else
    button:SetAttribute("type", nil)
    button:SetAttribute("macrotext", nil)
  end
end

refresh = function()
  if not panel or not db then return end
  local warlock = isWarlock()

  -- the Warlock's customer: the button's text and its secure attributes
  local status, text = "", "No customer"
  if job then
    if job.stage == "invite" or job.stage == "invited" then
      status = job.name .. " wants a summon" .. (db.price > 0 and (" (" .. money(db.price) .. ")") or " (free)")
      text = (job.stage == "invited" and "Re-invite " or "Invite ") .. job.name
    elseif job.stage == "summon" then
      status = job.name .. " is in the group: click to target them and cast the ritual"
      text = "Summon " .. job.name
    elseif job.stage == "waiting" then
      status = job.name .. " is being summoned..."
      text = "Summoning..."
    elseif job.stage == "trade" then
      local mine = trade and trade.side == "driver" and trade.job == job
      local got = mine and math.max((trade.got or 0) - (trade.gave or 0), 0) or nil
      if tradeReady(job) then
        status = job.name .. " put in " .. money(got) .. ": click to accept the trade"
        text = "Accept trade (" .. money(got) .. ")"
      elseif got then
        status = job.name .. " has the trade window open: " .. money(got) .. " of " .. money(job.price or 0)
        text = "Trade " .. job.name
      else
        status = job.name .. " has arrived: click to open the trade"
        text = "Trade " .. job.name
      end
    end
  end
  button:SetText(text)
  applyButton()

  -- the Warlock's own controls: the Offer summons checkbox, the price, Set
  if warlock then
    panel.offer:Show()
    panel.offer.check:SetShown(db.offering)
    panel.price:Show()
    panel.setPrice:Show()
    if not panel.price:HasFocus() then panel.price:SetText(db.price > 0 and money(db.price) or "") end
  else
    panel.offer:Hide()
    panel.price:Hide()
    panel.setPrice:Hide()
  end
  if warlock and job then button:Show() else button:Hide() end

  -- the list of Warlocks offering a summon
  local n = refreshList()

  if not job then
    local reports = me and reportCount(me) or 0
    if pending then
      status = "Waiting for " .. pending.name .. " to summon you..."
    elseif warlock then
      status = db.offering and ("Your pin is on the map, " .. (db.price > 0 and money(db.price) or "free") .. ".")
        or "Offering is off: nobody sees you on the map."
    elseif reports >= BLOCK_REPORTS then
      status = "Blocked for unpaid summons: " .. reports .. " reports."
    elseif reports > 0 then
      status = "Unpaid summons reported: " .. reports .. " of " .. BLOCK_REPORTS .. "."
    elseif n == 0 then
      status = "No Warlock is offering a summon right now."
    else
      status = "Click a Warlock below to ask for a summon."
    end
  end
  if news and not job and GetTime() - newsAt < 12 then status = news end
  panel.status:SetText(status)

  -- where the list sits: under the Warlock's own controls, or at the top
  if warlock then
    panel.status:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -70)
    panel.listTitle:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -132)
    panel:SetHeight(326)
  else
    panel.status:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -42)
    panel.listTitle:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -74)
    panel:SetHeight(268)
  end

  if windowOpen then panel:Show() else panel:Hide() end
end

local function invite(name)
  local inviteUnit = (C_PartyInfo and C_PartyInfo.InviteUnit) or InviteUnit
  if type(inviteUnit) ~= "function" then tell("This client cannot invite from an addon.") return false end
  local ok, err = pcall(inviteUnit, name)
  if not ok then tell("Invite failed: " .. tostring(err)) end
  return ok
end

-- The unit the game knows the customer by: their party or raid token, or their name.
local function unitOf(name)
  if type(name) ~= "string" then return nil end
  if plain(UnitName("player")) == name then return "player" end
  for i = 1, 4 do
    local u = "party" .. i
    if type(UnitExists) == "function" and UnitExists(u) and plain(UnitName(u)) == name then return u end
  end
  for i = 1, 40 do
    local u = "raid" .. i
    if type(UnitExists) == "function" and UnitExists(u) and plain(UnitName(u)) == name then return u end
  end
  return name
end

local function startTrade(name)
  if type(InitiateTrade) ~= "function" then tell("This client cannot trade from an addon.") return end
  local unit = unitOf(name)
  if type(CheckInteractDistance) == "function" and unit then
    local ok, near = pcall(CheckInteractDistance, unit, 2) -- 2 = trade distance
    if ok and plain(near) == false then
      tell(name .. " is too far to trade. Wait until they stand next to you.")
      return
    end
  end
  local ok, err = pcall(InitiateTrade, unit)
  if not ok then tell("Trade failed: " .. tostring(err)) end
end

-- A click on the button: the state moves on, the button follows next frame
-- (its attributes must not change while the game is still running this click).
local function preClick()
  if not job then return end
  if job.stage == "invite" then
    if invite(job.name) then job.stage, job.at = "invited", GetTime() end
  elseif job.stage == "invited" then
    invite(job.name)
  elseif job.stage == "summon" then
    job.stage, job.at = "waiting", GetTime()
    -- the Warlock's own word to the customer (Options): said as the summon starts
    local text = greetLine()
    if text ~= "" and type(SendChatMessage) == "function" then
      pcall(SendChatMessage, text, "WHISPER", nil, job.name)
    end
  elseif job.stage == "trade" then
    if tradeReady(job) then
      if type(AcceptTrade) == "function" then
        local ok, err = pcall(AcceptTrade)
        if not ok then tell("Accept failed: " .. tostring(err)) end
      end
    else
      startTrade(job.name)
    end
  end
  C_Timer.After(0, refresh)
end

local function dropJob(why)
  local name = job and job.name
  if not name then return end
  job = nil
  refresh()
  if why then tell(why:format(name)) end
end

local function watchJob(now)
  if not job then return end
  if now - job.at > JOB_TTL then dropJob("%s took too long; dropped.") return end
  if job.stage == "invited" then
    if inGroupWith(job.name) then
      job.stage, job.at = "summon", now
      refresh()
    elseif now - job.at > INVITE_TTL then
      dropJob("%s did not accept the invite.")
    end
  elseif job.stage == "summon" or job.stage == "waiting" then
    if not inGroupWith(job.name) then
      dropJob("%s is no longer in the group.")
    elseif job.stage == "waiting" and now - job.at > WAIT_AGAIN then
      job.stage, job.at = "summon", now
      refresh()
    end
  elseif job.stage == "trade" then
    -- the trade window has been open a while and no payment came: a report
    if job.tradeOpenedAt and now - job.tradeOpenedAt > PAY_WAIT then
      sendReport(job, 0)
      tell(job.name .. " did not pay.")
      job = nil
      refresh()
    end
  end
end

-- A request from a player who clicked this Warlock's pin.
-- The price is the one the customer was shown when they asked: that is the
-- price they owe, whatever the Warlock has set since.
local function acceptRequest(name, id, price)
  if not isWarlock() or type(name) ~= "string" or name == "" then return end
  if job then
    if job.name ~= name then tell("Busy with " .. job.name .. ". /wwuber cancel to drop them.") end
    return
  end
  if isBlocked(name) then
    local n = reportCount(name)
    send("BL|" .. n, "WHISPER", name)
    tell(name .. " is blocked from WWuber (" .. n .. " unpaid summons reported).")
    return
  end
  local owed = tonumber(price)
  if not owed or owed < 0 then owed = db.price end
  job = { name = name, stage = "invite", at = GetTime(), id = id or tostring(epoch()), price = owed }
  toggleWindow(true)   -- the Warlock sees the button at once
end


-- The customer's side --------------------------------------------------------

-- Being summoned moves me a long way at once (usually through a loading screen).
local function arrived()
  local name = pending and pending.name
  pending = nil
  if not name then return end
  send("AR", "WHISPER", name)
  tell("Summoned! " .. name .. " will open the trade window.")
end

local sampleAt = 0
local function watchPending(now)
  if not pending then return end
  if now - pending.at > PENDING_TTL then
    local name = pending.name
    pending = nil
    tell("No summon came from " .. name .. ".")
    return
  end
  if now < sampleAt + 1 then return end
  sampleAt = now
  local map, x, y = here()
  if not map then return end
  if pending.map then
    local moved = false
    if pending.map ~= map then
      moved = now - pending.at > 5
    else
      local w, h = mapSize(map)
      if w and pending.x then
        local dx, dy = (x - pending.x) * w, (y - pending.y) * h
        moved = dx * dx + dy * dy > JUMP * JUMP
      end
    end
    if moved then arrived() return end
  end
  pending.map, pending.x, pending.y = map, x, y
end

-- Hover a Warlock on the map and click: ask them for a summon.
function ns.Request(name)
  name = plain(name)
  if type(name) ~= "string" or name == "" or name == myName() then return end
  if pending and pending.name == name and GetTime() - pending.at < 10 then return end
  if job and job.name == name then return end
  local w = db.locks[name]
  local price = (w and tonumber(w.price)) or db.price or 0
  local id = tostring(epoch())
  pending = { name = name, at = GetTime(), id = id }
  openJob = { name = name, id = id, price = price, at = epoch() }
  local map, x, y = here()
  if map then pending.map, pending.x, pending.y = map, x, y end
  send(string.format("RQ|%s|%d", id, price), "WHISPER", name)
end


-- The map --------------------------------------------------------------------

-- A Warlock's place on the map shown: translated when the map shown is a
-- parent of the Warlock's zone, nil when the map shown does not hold it.
local function translate(fromMap, x, y, toMap)
  if not fromMap or not toMap or not x or not y then return nil end
  if fromMap == toMap then return x, y end
  local ok, minX, maxX, minY, maxY = pcall(C_Map.GetMapRectOnMap, fromMap, toMap)
  if not ok or not minX or maxX == minX then return nil end
  return minX + x * (maxX - minX), minY + y * (maxY - minY)
end

-- Every pin to draw on one map: the Warlocks whose advert is still fresh.
function ns.PinsFor(mapID)
  local out, now = {}, GetTime()
  for name, w in pairs(db.locks) do
    if now - (w.at or 0) > LOCK_TTL then
      db.locks[name] = nil
    else
      local x, y = translate(w.map, w.x, w.y, mapID)
      if x then out[#out + 1] = { name = name, price = w.price, x = x, y = y } end
    end
  end
  return out
end

local TEMPLATE = "WWuberPinTemplate"
local provider = CreateFromMixins(MapCanvasDataProviderMixin)

function provider:RemoveAllData()
  self:GetMap():RemoveAllPinsByTemplate(TEMPLATE)
end

function provider:RefreshAllData()
  self:RemoveAllData()
  local map = self:GetMap()
  local mapID = map and map:GetMapID()
  if not mapID then return end
  for _, w in ipairs(ns.PinsFor(mapID)) do map:AcquirePin(TEMPLATE, w) end
end

local installed = false
function ns.InstallMap()
  if installed or not WorldMapFrame or type(WorldMapFrame.AddDataProvider) ~= "function" then return end
  installed = true
  pcall(WorldMapFrame.AddDataProvider, WorldMapFrame, provider)
end

function ns.RefreshMap()
  if not (WorldMapFrame and WorldMapFrame.IsShown and WorldMapFrame:IsShown()) then return end
  if provider.GetMap and provider:GetMap() then pcall(provider.RefreshAllData, provider) end
end

-- The pin: a Warlock's icon on the map; hover for the price, click to ask.
WWuberPinMixin = CreateFromMixins(MapCanvasPinMixin)

function WWuberPinMixin:OnLoad()
  self:SetScalingLimits(1, 1.0, 1.4)
  self:UseFrameLevelType("PIN_FRAME_LEVEL_AREA_POI")
  if self.Icon then
    self.Icon:SetTexture(ICON)
    self.Icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    -- a circle, not a square: the game's own round alpha mask, put on as a mask texture
    local MASK = "Interface\\CharacterFrame\\TempPortraitAlphaMask"
    local ok, mask = false, nil
    if self.CreateMaskTexture and self.Icon.AddMaskTexture then
      ok, mask = pcall(self.CreateMaskTexture, self)
    end
    if ok and mask then
      mask:SetTexture(MASK, "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
      mask:SetAllPoints(self.Icon)
      pcall(self.Icon.AddMaskTexture, self.Icon, mask)
      self.mask = mask
    elseif self.Icon.SetMask then
      pcall(self.Icon.SetMask, self.Icon, MASK)
    end
  end
end

-- These call protected setters; an addon pin running them in combat taints
-- the world map (the same workaround as HereBeDragons-Pins).
function WWuberPinMixin:SetPassThroughButtons() end
function WWuberPinMixin:CheckMouseButtonPassthrough() end

function WWuberPinMixin:OnAcquired(data)
  self.data = data
  self:SetPosition(data.x, data.y)
  local size = math.max((db and db.pinSize) or PIN_DEFAULT, 1)
  self:SetSize(size, size)
  self:SetAlpha(1)
end

function WWuberPinMixin:OnMouseEnter()
  local d = self.data
  if not d then return end
  local tip = GameTooltip
  tip:SetOwner(self, "ANCHOR_RIGHT")
  tip:AddLine(d.name, 1, 1, 1)
  tip:AddLine(d.price and d.price > 0 and ("Summon: " .. money(d.price)) or "Summon: free", 1, 0.82, 0)
  tip:AddLine("Click to ask for a summon", 0.6, 0.6, 0.6)
  tip:Show()
end

function WWuberPinMixin:OnMouseLeave()
  if not GameTooltip.IsOwned or GameTooltip:IsOwned(self) then GameTooltip:Hide() end
end

function WWuberPinMixin:OnMouseClickAction(button)
  local d = self.data
  if not d or button ~= "LeftButton" then return end
  GameTooltip:Hide()
  ns.Request(d.name)
end


-- The window ------------------------------------------------------------------
-- One window for everyone: a Warlock turns offering on and types a price; a
-- player picks a Warlock from the list and asks for a summon. The Warlock's
-- one button (Invite -> Summon -> Trade) sits in it too.

-- The Warlocks whose advert is still fresh, nearest first: the ones on this
-- map by distance, then the rest by name.
local function currentLocks()
  local out, now = {}, GetTime()
  local map, x, y = here()
  local w, h = map and mapSize(map)
  for name, l in pairs(db.locks) do
    if now - (l.at or 0) <= LOCK_TTL and name ~= me then
      local dist
      if map and l.map == map and w and h then
        local dx, dy = (l.x - x) * w, (l.y - y) * h
        dist = math.sqrt(dx * dx + dy * dy)
      end
      out[#out + 1] = { name = name, price = l.price, map = l.map, dist = dist }
    end
  end
  table.sort(out, function(a, b)
    if a.dist and b.dist then
      if a.dist ~= b.dist then return a.dist < b.dist end
    elseif a.dist or b.dist then
      return a.dist ~= nil
    end
    return a.name < b.name
  end)
  return out
end

local function zoneName(mapID)
  local ok, info = pcall(C_Map.GetMapInfo, mapID)
  if ok and type(info) == "table" and info.name then return info.name end
end

-- One row of the list: a Warlock's name, their price, a click to ask.
local function buildRow(i)
  local row = CreateFrame("Button", "WWuberRow" .. i, panel)
  row:SetSize(276, 22)
  row:SetPoint("TOPLEFT", panel.listTitle, "BOTTOMLEFT", 0, -6 - (i - 1) * 24)
  row.bg = row:CreateTexture(nil, "BACKGROUND")
  row.bg:SetAllPoints()
  row.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.035 or 0.015)
  local hl = row:CreateTexture(nil, "HIGHLIGHT")
  hl:SetAllPoints()
  hl:SetColorTexture(0.62, 0.45, 0.95, 0.25)
  row.label = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.label:SetPoint("LEFT", 8, 0)
  row.label:SetJustifyH("LEFT")
  row.info = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.info:SetPoint("RIGHT", -8, 0)
  row.info:SetJustifyH("RIGHT")
  row:SetScript("OnClick", function(self)
    local d = self.data
    if d then ns.Request(d.name) end
  end)
  row:SetScript("OnEnter", function(self)
    local d = self.data
    if not d then return end
    local tip = GameTooltip
    tip:SetOwner(self, "ANCHOR_RIGHT")
    tip:AddLine(d.name, 1, 1, 1)
    tip:AddLine(d.price > 0 and ("Summon: " .. money(d.price)) or "Summon: free", 1, 0.82, 0)
    local zone = zoneName(d.map)
    if zone then tip:AddLine(zone, 0.8, 0.8, 0.8) end
    tip:AddLine("Click to ask for a summon", 0.6, 0.6, 0.6)
    tip:Show()
  end)
  row:SetScript("OnLeave", function() GameTooltip:Hide() end)
  return row
end

-- Fill the list of Warlocks offering a summon; returns how many there are.
refreshList = function(list)
  if not panel then return 0 end      -- a window asked for in a fight is built after it
  list = list or currentLocks()
  for i = 1, ROWS do
    local row, d = rows[i], list[i]
    if d then
      row.data = d
      row.label:SetText(d.name)
      local dist = d.dist and ("   " .. math.floor(d.dist + 0.5) .. " yd") or ""
      if d.price > 0 then
        row.info:SetText(money(d.price) .. dist)
        row.info:SetTextColor(1, 0.82, 0)
      else
        row.info:SetText("free" .. dist)
        row.info:SetTextColor(0.35, 1, 0.45)
      end
      row:Show()
    else
      row.data = nil
      row:Hide()
    end
  end
  panel.listTitle:SetText(#list > 0 and ("Warlocks offering a summon (" .. #list .. ")") or "Warlocks offering a summon")
  return #list
end

-- Type a price and press Enter (or Set): the Warlock offers at that price.
local function applyPrice()
  local text = panel.price:GetText() or ""
  local price = parseMoney(text)
  news = nil
  if not price then
    if not text:match("^%s*$") then tell("Type a price like 10g or 5g 50s.") end
    panel.price:SetText(db.price > 0 and money(db.price) or "")
    return
  end
  if not isWarlock() then return end
  if price < MIN_PRICE then
    price = MIN_PRICE
    tell("The lowest price is 50s.")
  end
  panel.price:SetText(money(price))
  if price == db.price and db.offering then return end   -- nothing new
  db.price, db.offering, advertAt = price, true, 0
  refresh()
end

-- The window's look: a dark plate with a thin violet border.
local function skin(f, alpha)
  if not f.SetBackdrop then return end
  f:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    edgeSize = 12,
    insets = { left = 3, right = 3, top = 3, bottom = 3 },
  })
  f:SetBackdropColor(0.045, 0.04, 0.075, alpha or 0.92)
  if f.SetBackdropBorderColor then f:SetBackdropBorderColor(0.55, 0.42, 0.8, 0.95) end
end

-- The window itself: built once, out of combat (the action button is secure).
local function buildPanel()
  if panel or not db then return end
  if InCombatLockdown and InCombatLockdown() then return end
  panel = CreateFrame("Frame", "WWuberPanel", UIParent, "BackdropTemplate")
  panel:SetSize(300, 268)
  -- where it was left last time: the anchor the game itself left on the drop
  if db.pos.point and type(db.pos.x) == "number" and type(db.pos.y) == "number" then
    panel:SetPoint(db.pos.point, UIParent, db.pos.relPoint or db.pos.point, db.pos.x, db.pos.y)
  else
    panel:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
  end
  panel:SetMovable(true)
  panel:SetClampedToScreen(true)
  panel:EnableMouse(true)
  panel:RegisterForDrag("LeftButton")
  panel:SetFrameStrata("MEDIUM")
  skin(panel, 0.92)
  panel:SetScript("OnDragStart", function(self) self:StartMoving() end)
  panel:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    -- StopMovingOrSizing leaves the frame anchored exactly where the mouse let go: keep that point as it is
    local point, _, relPoint, x, y = self:GetPoint(1)
    if point and type(x) == "number" and type(y) == "number" then
      db.pos.point, db.pos.relPoint, db.pos.x, db.pos.y = point, relPoint or point, x, y
    end
  end)

  -- the header: the icon, the name, Options and Close
  panel.icon = panel:CreateTexture(nil, "ARTWORK")
  panel.icon:SetTexture(ICON)
  panel.icon:SetSize(20, 20)
  panel.icon:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -7)
  panel.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)

  panel.title = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  panel.title:SetPoint("LEFT", panel.icon, "RIGHT", 7, 0)
  panel.title:SetText("WWuber")
  panel.title:SetTextColor(0.78, 0.62, 1)

  panel.options = CreateFrame("Button", "WWuberOptionsButton", panel, "UIPanelButtonTemplate")
  panel.options:SetSize(62, 20)
  panel.options:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -30, -6)
  panel.options:SetText("Options")
  panel.options:SetScript("OnClick", function() toggleOptions() end)

  local close = CreateFrame("Button", "WWuberClose", panel, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", panel, "TOPRIGHT", 2, 2)
  close:SetScript("OnClick", function() toggleWindow(false) end)

  -- a thin violet line under the header
  local rule = panel:CreateTexture(nil, "ARTWORK")
  rule:SetColorTexture(0.55, 0.42, 0.8, 0.45)
  rule:SetSize(272, 1)
  rule:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -34)

  -- the Warlock's own controls: the Offer summons checkbox, the price, Set
  panel.offer = CreateFrame("Button", "WWuberOffer", panel)
  panel.offer:SetSize(126, 20)
  panel.offer:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -42)
  panel.offer.box = panel.offer:CreateTexture(nil, "ARTWORK")
  panel.offer.box:SetTexture("Interface\\Buttons\\UI-CheckBox-Up")
  panel.offer.box:SetSize(20, 20)
  panel.offer.box:SetPoint("LEFT", 0, 0)
  panel.offer.check = panel.offer:CreateTexture(nil, "OVERLAY")
  panel.offer.check:SetTexture("Interface\\Buttons\\UI-CheckBox-Check")
  panel.offer.check:SetSize(20, 20)
  panel.offer.check:SetPoint("LEFT", 0, 0)
  panel.offer.label = panel.offer:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  panel.offer.label:SetPoint("LEFT", 26, 0)
  panel.offer.label:SetText("Offer summons")
  panel.offer:SetScript("OnClick", function()
    if not isWarlock() then return end
    news = nil
    if db.offering then
      stopOffering()
    else
      db.offering, advertAt = true, 0
      refresh()
    end
  end)

  panel.price = CreateFrame("EditBox", "WWuberPrice", panel, "InputBoxTemplate")
  panel.price:SetSize(80, 22)
  panel.price:SetPoint("TOPLEFT", panel, "TOPLEFT", 146, -42)
  panel.price:SetAutoFocus(false)
  panel.price:SetMaxLetters(12)
  panel.price:SetJustifyH("CENTER")
  panel.price:SetScript("OnEnterPressed", function(self) applyPrice() self:ClearFocus() end)
  panel.price:SetScript("OnEditFocusLost", function() applyPrice() end)

  panel.setPrice = CreateFrame("Button", "WWuberSetPrice", panel, "UIPanelButtonTemplate")
  panel.setPrice:SetSize(56, 22)
  panel.setPrice:SetPoint("TOPLEFT", panel, "TOPLEFT", 232, -42)
  panel.setPrice:SetText("Set")
  panel.setPrice:SetScript("OnClick", function() applyPrice() end)

  panel.status = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  panel.status:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -70)
  panel.status:SetWidth(276)
  panel.status:SetJustifyH("LEFT")
  panel.status:SetTextColor(0.86, 0.86, 0.92)

  button = CreateFrame("Button", "WWuberActionButton", panel, "UIPanelButtonTemplate, SecureActionButtonTemplate")
  button:SetSize(276, 26)
  button:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -98)
  button:RegisterForClicks("LeftButtonUp")
  button:SetAttribute("useOnKeyDown", false)
  button:SetScript("PreClick", function(_, mouseButton, down)
    if down then return end
    local ok, err = pcall(preClick)
    if not ok then tell("error: " .. tostring(err)) end
  end)

  panel.listTitle = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  panel.listTitle:SetPoint("TOPLEFT", panel, "TOPLEFT", 12, -132)
  panel.listTitle:SetTextColor(0.78, 0.62, 1)
  panel.listTitle:SetText("Warlocks offering a summon")

  for i = 1, ROWS do rows[i] = buildRow(i) end
  refresh()
end

toggleWindow = function(open)
  if open == nil then windowOpen = not windowOpen else windowOpen = open and true or false end
  if windowOpen and not panel then buildPanel() end
  if not windowOpen and options and options:IsShown() then options:Hide() end
  refresh()
end

-- The addons icon by the minimap (the toc's AddonCompartmentFunc*) and the key binding.

function WWuber_Toggle()
  toggleWindow()
end

function WWuber_OnAddonCompartmentClick()
  toggleWindow()
end

function WWuber_OnAddonCompartmentEnter(_, owner)
  local tip = GameTooltip
  tip:SetOwner(owner or UIParent, "ANCHOR_LEFT")
  tip:AddLine("WWuber", 1, 1, 1)
  tip:AddLine(isWarlock() and "Click: offer summons and set your price" or "Click: find a Warlock to summon you", 0.8, 0.8, 0.8)
  tip:Show()
end

function WWuber_OnAddonCompartmentLeave()
  GameTooltip:Hide()
end


-- The button on the minimap: a click opens or closes the window, a drag moves
-- it round the minimap. (The client shows no addons list by the minimap, so
-- this button is the way in that everyone can see.)

local minimapButton

-- The button is drawn at 31 pixels and scaled to the size the player picked.
local function applyMinimapSize()
  if minimapButton and db then
    minimapButton:SetScale(math.max(db.minimapSize or 31, 1) / 31)
  end
end

local function placeMinimapButton()
  if not (minimapButton and Minimap) then return end
  local angle = math.rad(db.angle or 250)
  local radius = Minimap:GetWidth() / 2 + 10
  minimapButton:ClearAllPoints()
  minimapButton:SetPoint("CENTER", Minimap, "CENTER", math.cos(angle) * radius, math.sin(angle) * radius)
end

local function buildMinimapButton()
  if minimapButton or not Minimap then return end
  local b = CreateFrame("Button", "WWuberMinimapButton", Minimap)
  minimapButton = b
  b:SetSize(31, 31)
  b:SetFrameStrata("MEDIUM")
  b:SetFrameLevel(8)
  b:RegisterForClicks("LeftButtonUp")
  b:RegisterForDrag("LeftButton")
  b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
  local icon = b:CreateTexture(nil, "BACKGROUND")
  icon:SetTexture(ICON)
  icon:SetSize(20, 20)
  icon:SetPoint("CENTER", 0, 1)
  local border = b:CreateTexture(nil, "OVERLAY")
  border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
  border:SetSize(53, 53)
  border:SetPoint("TOPLEFT")
  b:SetScript("OnClick", function() toggleWindow() end)
  b:SetScript("OnEnter", function(self)
    local tip = GameTooltip
    tip:SetOwner(self, "ANCHOR_LEFT")
    tip:AddLine("WWuber", 1, 1, 1)
    tip:AddLine(isWarlock() and "Click: offer summons and set your price" or "Click: find a Warlock to summon you", 0.8, 0.8, 0.8)
    tip:AddLine("Drag: move it round the minimap", 0.6, 0.6, 0.6)
    tip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  b:SetScript("OnDragStart", function(self)
    GameTooltip:Hide()
    self:SetScript("OnUpdate", function()
      local mx, my = Minimap:GetCenter()
      local cx, cy = GetCursorPosition()
      local scale = Minimap:GetEffectiveScale()
      if mx then
        local atan2 = math.atan2 or math.atan
        db.angle = math.deg(atan2(cy / scale - my, cx / scale - mx))
      end
      placeMinimapButton()
    end)
  end)
  b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
  placeMinimapButton()
  applyMinimapSize()
end

-- Who is online with WWuber -----------------------------------------------------
-- Every WWuber client joins the WWuber channel at login, so the game's member
-- list of that channel (what /chatlist asks for) is how many WWuber users are
-- online. The game only answers that on a click, so it is asked when Options is
-- opened, and the number is kept for a while.

local ONLINE_FRESH = 60   -- seconds before a fetched list is asked for again
local ONLINE_WAIT = 4     -- seconds to gather the list lines (the server can be slow)

local function refreshOnlineText()
  if not (options and options.online) then return end
  local offering, now = 0, GetTime()
  if db then
    for _, l in pairs(db.locks) do
      if now - (l.at or 0) <= LOCK_TTL then offering = offering + 1 end
    end
  end
  local n = online.names and #online.names or nil
  local text = n and ("Online: " .. n) or "Online: ..."
  if offering > 0 then text = text .. "   (" .. offering .. " offering)" end
  options.online:SetText(text)
end

-- Called on a click (Options opened): ask the game for the channel's members.
local function requestOnline()
  if type(ListChannelByName) ~= "function" or online.listing then return end
  if C_ChatInfo and C_ChatInfo.InChatMessagingLockdown and C_ChatInfo.InChatMessagingLockdown() then return end
  local now = GetTime()
  if online.names and now - online.at < ONLINE_FRESH then return end
  if not channelId() then joinChannel() return end
  online.listing, online.list, online.seen = true, {}, {}
  pcall(ListChannelByName, CHANNEL)
  C_Timer.After(ONLINE_WAIT, function()
    online.listing = false
    if #online.list > 0 then online.names, online.at = online.list, GetTime() end
    refreshOnlineText()
  end)
end

-- A line of the channel member list ("*Owner, Name, @Moderator"): names, once each.
local function channelList(text, name4, number8, name9)
  if not online.listing or type(text) ~= "string" then return end
  if not isOurs(name4, number8, name9) then return end
  for entry in text:gmatch("[^,]+") do
    local name = entry:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^[%*@]+", "")
    name = name:gsub("%-[^%-]+$", "")
    if name ~= "" and not online.seen[name] then
      online.seen[name] = true
      online.list[#online.list + 1] = name
    end
  end
end

-- Options: the size of the map pins and of the minimap button -----------------

-- The word a Warlock types in Options, whispered to the customer when Summon is pressed.
local function saveGreet()
  if not (options and options.greet and db) then return end
  local text = (options.greet:GetText() or ""):gsub("\r", "")
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  if text == db.greet then return end
  db.greet = text
end

local function buildOptions()
  if options or not panel then return end
  if InCombatLockdown and InCombatLockdown() then return end
  options = CreateFrame("Frame", "WWuberOptions", UIParent, "BackdropTemplate")
  options:SetSize(250, 240)
  options:SetPoint("TOPLEFT", panel, "TOPRIGHT", 8, 0)
  options:SetFrameStrata("MEDIUM")
  options:EnableMouse(true)
  skin(options, 0.94)
  options:Hide()

  options.title = options:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  options.title:SetPoint("TOPLEFT", options, "TOPLEFT", 12, -10)
  options.title:SetText("Options")
  options.title:SetTextColor(0.78, 0.62, 1)

  local close = CreateFrame("Button", "WWuberOptionsClose", options, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", options, "TOPRIGHT", 2, 2)
  close:SetScript("OnClick", function() toggleOptions(false) end)

  local rule = options:CreateTexture(nil, "ARTWORK")
  rule:SetColorTexture(0.55, 0.42, 0.8, 0.45)
  rule:SetSize(222, 1)
  rule:SetPoint("TOPLEFT", options, "TOPLEFT", 12, -32)

  local function slider(name, label, key, minV, maxV, y, onChange)
    local s = CreateFrame("Slider", name, options, "OptionsSliderTemplate")
    s:SetPoint("TOPLEFT", options, "TOPLEFT", 16, y)
    s:SetWidth(218)
    s:SetMinMaxValues(minV, maxV)
    s:SetValueStep(1)
    if s.SetObeyStepOnDrag then s:SetObeyStepOnDrag(true) end
    local txt, lo, hi = _G[name .. "Text"], _G[name .. "Low"], _G[name .. "High"]
    if lo then lo:SetText(tostring(minV)) end
    if hi then hi:SetText(tostring(maxV)) end
    local function show(v)
      if txt then txt:SetText(label .. ": " .. tostring(math.floor(v + 0.5))) end
    end
    s:SetScript("OnValueChanged", function(_, v)
      v = math.floor(v + 0.5)
      if db[key] == v then return end
      db[key] = v
      show(v)
      onChange()
    end)
    s:SetScript("OnShow", function(self)
      self:SetValue(db[key])
      show(db[key])
    end)
    return s
  end

  options.pinSlider = slider("WWuberPinSizeSlider", "Map pin size", "pinSize", PIN_MIN, PIN_MAX, -46, ns.RefreshMap)
  options.minimapSlider = slider("WWuberMinimapSizeSlider", "Minimap button size", "minimapSize", 20, 48, -96, applyMinimapSize)

  -- the Warlock's own word to the customer, said when Summon is pressed: a text box,
  -- a full sentence or two wrapped over several lines
  options.greetLabel = options:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  options.greetLabel:SetPoint("TOPLEFT", options, "TOPLEFT", 16, -140)
  options.greetLabel:SetText("Message to the customer when you press Summon:")
  options.greet = CreateFrame("EditBox", "WWuberGreet", options, "BackdropTemplate")
  options.greet:SetSize(218, 62)
  options.greet:SetPoint("TOPLEFT", options, "TOPLEFT", 16, -156)
  options.greet:SetMultiLine(true)
  options.greet:SetAutoFocus(false)
  options.greet:SetMaxLetters(255)
  options.greet:EnableMouse(true)
  options.greet:SetFontObject("ChatFontNormal")
  options.greet:SetTextInsets(6, 6, 5, 5)
  options.greet:SetJustifyH("LEFT")
  options.greet:SetJustifyV("TOP")
  if options.greet.SetBackdrop then
    options.greet:SetBackdrop({
      bgFile = "Interface\\Buttons\\WHITE8X8",
      edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
      edgeSize = 10,
      insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    options.greet:SetBackdropColor(0.02, 0.02, 0.035, 0.95)
    if options.greet.SetBackdropBorderColor then options.greet:SetBackdropBorderColor(0.4, 0.35, 0.55, 0.9) end
  end
  options.greet:SetScript("OnTextChanged", function() saveGreet() end)
  options.greet:SetScript("OnEditFocusLost", function() saveGreet() end)
  options.greet:SetScript("OnEscapePressed", function(self) saveGreet() self:ClearFocus() end)

  -- one short line: who is on the WWuber channel now
  options.online = options:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  options.online:SetPoint("TOPLEFT", options, "TOPLEFT", 16, -226)
  options.online:SetTextColor(0.78, 0.78, 0.84)
  options.online:SetText("Online: ...")
end

toggleOptions = function(open)
  if not options then buildOptions() end
  if not options then return end
  local show
  if open == nil then show = not options:IsShown() else show = open and true or false end
  if show then
    options:Show()
    if options.greet and db then options.greet:SetText(db.greet or "") end
    refreshOnlineText()
    requestOnline()
  else
    options:Hide()
  end
end


-- The Warlock's advert -------------------------------------------------------

-- A Warlock who stops offering says so: the others drop them at once instead of
-- waiting for the advert to go stale ("E" = the advert has ended).
stopOffering = function(quiet)
  local was = db.offering
  db.offering = false
  if was then broadcast("E") end
  refresh()
end

local function advertise()
  if not (db and db.offering and isWarlock()) then return end
  if InCombatLockdown and InCombatLockdown() then return end
  local map, x, y = here()
  if not map then return end
  broadcast(string.format("A|%d|%d|%d|%d", math.floor(db.price or 0), map,
    math.floor(x * 1000 + 0.5), math.floor(y * 1000 + 0.5)))
end

-- A message on the WWuber prefix, from another WWuber client -----------------

local function receive(msg, sender)
  if type(msg) ~= "string" or type(sender) ~= "string" then return end
  local kind, a, b, c, d, e = strsplit("|", msg)
  if kind == "A" then
    if sender == me then return end
    local price, map, x, y = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    if not (price and map and x and y) then return end
    if not db then return end
    db.locks[sender] = { price = price, map = map, x = x / 1000, y = y / 1000, at = GetTime() }
    ns.RefreshMap()
    if windowOpen then refresh() end
  elseif kind == "E" then
    if db and db.locks[sender] then
      db.locks[sender] = nil
      ns.RefreshMap()
      if windowOpen then refresh() end
    end
  elseif kind == "RQ" then
    acceptRequest(sender, a, tonumber(b))
  elseif kind == "AR" then
    if job and job.name == sender and (job.stage == "summon" or job.stage == "waiting") then
      job.stage, job.at = "trade", GetTime()
      refresh()
    end
  elseif kind == "RP" then
    -- a Warlock's report of a short payment: the sender is the Warlock
    if sender ~= a then
      ns.AddReport(a, b, { by = sender, paid = tonumber(c) or 0, owed = tonumber(d) or 0, at = tonumber(e) or epoch() })
      if windowOpen then refresh() end
    end
  elseif kind == "PY" then
    -- a customer's own receipt for a job: what they paid (the sender is the customer)
    addReceipt(sender, b, tonumber(c))
    if windowOpen then refresh() end
  elseif kind == "BL" then
    tell("You are blocked from WWuber: " .. tostring(tonumber(a) or "?") .. " unpaid summons reported.")
  end
end

-- The trade window: the only evidence a customer paid ---------------------------

local function tradeAmount(t)
  local net = t.side == "driver" and ((t.got or 0) - (t.gave or 0)) or ((t.gave or 0) - (t.got or 0))
  return math.max(net, 0)
end

-- The driver's side: the customer's gold in the open trade window covers the
-- price, so the button can accept the trade.
tradeReady = function(j)
  if not (j and trade) then return false end
  if trade.side ~= "driver" or trade.job ~= j then return false end
  local net = tradeAmount(trade)
  return net > 0 and net >= (j.price or 0)
end

-- The trade happened: paid in full, short, or (for the customer) a receipt.
local function tradeDone(t)
  local j, net = t.job, tradeAmount(t)
  if t.side == "driver" then
    if job == j then job = nil refresh() end
    if net >= (j.price or 0) then
      tell(j.name .. " paid " .. money(net) .. ".")
    else
      sendReport(j, net)
      tell(j.name .. " paid " .. money(net) .. " of " .. money(j.price or 0) .. ".")
    end
  else
    if openJob == j then openJob = nil end
    broadcast(string.format("PY|%s|%s|%d|%d", j.name, j.id, net, j.price or 0))
    if net >= (j.price or 0) then tell("Paid " .. money(net) .. " to " .. j.name .. ".") end
  end
end

local function tradeClosed()
  local t = trade
  trade = nil
  if t then
    if t.both or t.complete or tradeAmount(t) > 0 then
      tradeDone(t)
      return
    end
    -- the window closed without a completed trade: the job stays, they may pay in a second trade
    if t.side == "driver" then tell(t.name .. " closed the trade.") else tell("The trade closed without a payment.") end
    return
  end
  -- a trade we were not following
  if job and job.stage == "trade" then
    local name = job.name
    job = nil
    refresh()
    tell("Trade with " .. name .. " closed.")
  end
end

-- Tell the others the reports this Warlock made lately (for clients that were away).
local function gossipReports()
  if not (db and me) then return end
  local t, n = epoch(), 0
  for customer, list in pairs(db.reports) do
    for id, r in pairs(list) do
      if r.by == me and t - (tonumber(r.at) or 0) <= REPORT_TTL and n < 20 then
        n = n + 1
        broadcast(string.format("RP|%s|%s|%d|%d|%d", customer, id, r.paid or 0, r.owed or 0, r.at or 0))
      end
    end
  end
end


-- Events, adverts and the watcher -----------------------------------------------

local function handle(event, ...)
  if event == "ADDON_LOADED" then
    local name = plain(select(1, ...))
    if name == ADDON then
      store()
    elseif name == "Blizzard_WorldMap" then
      ns.InstallMap()
    end
  elseif event == "PLAYER_LOGIN" then
    store()
    myName()
    registerPrefix()
    loginAt, joinAt = GetTime(), GetTime()   -- joined a little later: after the game's own channels
    ns.InstallMap()
    buildPanel()
    buildMinimapButton()
    refresh()
    C_Timer.After(5, gossipReports)   -- reports this Warlock made, for clients that were away
  elseif event == "PLAYER_ENTERING_WORLD" then
    local isInitial, isReload = ...
    advertAt = 0   -- a new zone (or a login): the pin goes out at once
    if pending and not isInitial and not isReload then arrived() end
  elseif event == "PLAYER_LOGOUT" then
    if db and db.offering then broadcast("E") end
  elseif event == "CHAT_MSG_ADDON" then
    local prefix, msg, chatType, sender = ...
    if plain(prefix) ~= PREFIX then return end
    receive(plain(msg), plain(sender))
  elseif event == "PLAYER_REGEN_ENABLED" then
    if not panel then buildPanel() end
    if dirty then refresh() end
  elseif event == "TRADE_SHOW" then
    trade = nil
    local partner = plain(UnitName("NPC"))
    if job and job.stage == "trade" and partner == job.name then
      trade = { side = "driver", job = job, name = job.name, at = GetTime() }
      job.tradeOpenedAt = job.tradeOpenedAt or GetTime()
      readTrade()
      refresh()
    elseif openJob and partner == openJob.name then
      trade = { side = "customer", job = openJob, name = openJob.name, at = GetTime() }
      readTrade()
    end
  elseif event == "TRADE_MONEY_CHANGED" or event == "PLAYER_TRADE_MONEY" then
    readTrade()
    if trade and trade.side == "driver" then refresh() end
  elseif event == "TRADE_ACCEPT_UPDATE" then
    local mine, theirs = ...
    mine, theirs = tonumber(plain(mine)) or 0, tonumber(plain(theirs)) or 0
    if trade then
      trade.mine, trade.theirs = mine, theirs
      if mine == 1 and theirs == 1 then trade.both = true end
    end
    readTrade()
    if trade and trade.side == "driver" then refresh() end
  elseif event == "TRADE_CLOSED" then
    tradeClosed()
  elseif event == "UI_INFO_MESSAGE" then
    local _, text = ...
    if trade and type(ERR_TRADE_COMPLETE) == "string" and text == ERR_TRADE_COMPLETE then trade.complete = true end
  elseif event == "CHAT_MSG_CHANNEL_LIST" then
    local text, _, _, name4, _, _, _, number8, name9 = ...
    channelList(plain(text), plain(name4), plain(number8), plain(name9))
  elseif event == "GROUP_ROSTER_UPDATE" then
    if job then watchJob(GetTime()) end
  end
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_LOGIN")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("PLAYER_LOGOUT")
frame:RegisterEvent("CHAT_MSG_ADDON")
frame:RegisterEvent("PLAYER_REGEN_ENABLED")
frame:RegisterEvent("TRADE_SHOW")
frame:RegisterEvent("TRADE_MONEY_CHANGED")
frame:RegisterEvent("PLAYER_TRADE_MONEY")
frame:RegisterEvent("TRADE_ACCEPT_UPDATE")
frame:RegisterEvent("TRADE_CLOSED")
frame:RegisterEvent("UI_INFO_MESSAGE")
frame:RegisterEvent("CHAT_MSG_CHANNEL_LIST")
frame:RegisterEvent("GROUP_ROSTER_UPDATE")
frame:SetScript("OnEvent", function(_, event, ...)
  local ok, err = pcall(handle, event, ...)
  if not ok then print("|cff9d5cffWWuber|r error: " .. tostring(err)) end
end)

local driver = CreateFrame("Frame")
local elapsed = 0
local freshCount = -1
driver:SetScript("OnUpdate", function(_, dt)
  elapsed = elapsed + dt
  if elapsed < 0.5 then return end
  elapsed = 0
  local ok, err = pcall(function()
    if not db then return end
    local now = GetTime()
    watchJob(now)
    watchPending(now)
    -- an advert that has gone stale: the list, the status and the map pins drop it at once
    local fresh = 0
    for name, l in pairs(db.locks) do
      local age = now - (l.at or 0)
      if age > LOCK_TTL then
        db.locks[name] = nil
      else
        fresh = fresh + 1
      end
    end
    if fresh ~= freshCount then
      freshCount = fresh
      ns.RefreshMap()
      if windowOpen then refresh() end
    end
    if windowOpen then refreshList() end
    if options and options:IsShown() then refreshOnlineText() end
    -- the news in the status line goes after a while
    if news and now - newsAt >= 12 then
      news = nil
      if windowOpen then refresh() end
    end
    -- reports past their time no longer count: drop them
    local nowT = epoch()
    for customer, list in pairs(db.reports) do
      for id, r in pairs(list) do
        if nowT - (tonumber(r.at) or 0) > REPORT_TTL then list[id] = nil end
      end
      if next(list) == nil then db.reports[customer] = nil end
    end
    -- the channel (everyone): joined after login, and joined again if the game gave it /1
    if not channelId() and now - joinAt >= 15 then joinAt = now joinChannel() end
    if db.offering and isWarlock() then
      if now - advertAt >= ADVERT_EVERY then advertAt = now advertise() end
    end
  end)
  if not ok then print("|cff9d5cffWWuber|r error: " .. tostring(err)) end
end)

-- Chat ----------------------------------------------------------------------

local function status()
  if isWarlock() then
    say(db.offering and ("Offering summons" .. (db.price > 0 and (" for " .. money(db.price)) or " for free") .. ".")
      or "Not offering. Click the WWuber button on the minimap (or /wwuber) and set a price.")
  else
    say("Click the WWuber button on the minimap (or /wwuber): click a Warlock in the list or on the map.")
  end
  if job then say("Customer: " .. job.name .. " (" .. job.stage .. ")") end
  if pending then say("Waiting for " .. pending.name .. " to summon you.") end
  local n = 0
  for _, w in pairs(db.locks) do if GetTime() - (w.at or 0) <= LOCK_TTL then n = n + 1 end end
  if n > 0 then say(n == 1 and "1 Warlock is advertising." or (n .. " Warlocks are advertising.")) end
end

local function command(msg)
  local text = tostring(msg or ""):match("^%s*(.-)%s*$")
  local low = text:lower()
  news = nil   -- what the player just did comes before old news
  if low == "" then
    toggleWindow()
  elseif low == "status" then
    status()
  elseif low == "help" or low == "?" then
    say("/wwuber - open or close the WWuber window")
    say("/wwuber 10g - offer summons at 10g (Warlocks)")
    say("/wwuber on | off - offer at the saved price, or stop")
    say("/wwuber cancel - drop the customer or your request")
  elseif low == "on" then
    if not isWarlock() then say("Only Warlocks can offer a summon.") return end
    db.offering, advertAt = true, 0
    refresh()
    say("Offering summons" .. (db.price > 0 and (" for " .. money(db.price)) or " for free") .. ".")
  elseif low == "off" then
    stopOffering()
  elseif low == "cancel" then
    if job then say("Dropped " .. job.name .. ".") job = nil end
    if pending then say("Request to " .. pending.name .. " dropped.") pending = nil end
    refresh()
  else
    local price = parseMoney(text)
    if not price then say("Unknown command. /wwuber help") return end
    if not isWarlock() then say("Only Warlocks can offer a summon.") return end
    if price < MIN_PRICE then
      price = MIN_PRICE
      say("The lowest price is 50s.")
    end
    db.price, db.offering, advertAt = price, true, 0
    refresh()
    say("Offering summons for " .. money(price) .. ".")
  end
end

SLASH_WWUBER1 = "/wwuber"
SLASH_WWUBER2 = "/wwu"
if type(SlashCmdList) == "table" then
  SlashCmdList["WWUBER"] = function(msg)
    local ok, err = pcall(command, msg)
    if not ok then say("error: " .. tostring(err)) end
  end
end

