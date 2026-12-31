-- BattleLedger UI.lua
-- Compact HUD styled after the Dungeon Journal "Dungeon Tracker" box:
-- same backdrop, border, colours, header icon/title, reset + close buttons and column layout.

local BL = BattleLedger
if not BL then return end

local WIDTH = 236
local BACKDROP = {
  bgFile = "Interface\\Buttons\\WHITE8X8",
  edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
  edgeSize = 12,
  insets = { left = 4, right = 4, top = 4, bottom = 4 },
}
local MUTED = { 0.68, 0.62, 0.52 }
local GOLD = { 1.00, 0.78, 0.20 }
local GREEN = { 0.25, 1.00, 0.35 }
local RED = { 1.00, 0.35, 0.30 }

local frame

local function DB()
  return BL.db or BL.InitDB()
end

local function ApplyBackdrop(f)
  if f.SetBackdrop then
    f:SetBackdrop(BACKDROP)
    f:SetBackdropColor(0.07, 0.065, 0.06, 0.88)
    f:SetBackdropBorderColor(0.48, 0.40, 0.27, 1)
    return
  end
  -- Fallback if BackdropTemplate is unavailable: plain dark background + thin border.
  local bg = f:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints(f)
  if bg.SetColorTexture then bg:SetColorTexture(0.07, 0.065, 0.06, 0.88) end
end

local function NewFrame(kind, name, parent, template)
  local ok, f = pcall(CreateFrame, kind, name, parent, template)
  if ok and f then return f end
  return CreateFrame(kind, name, parent)
end

local function Tip(owner, title, ...)
  if not GameTooltip then return end
  GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
  GameTooltip:SetText(title, 1, 0.82, 0)
  for i = 1, select("#", ...) do
    GameTooltip:AddLine(select(i, ...), 1, 1, 1, true)
  end
  GameTooltip:Show()
end

local function HideTip()
  if GameTooltip then GameTooltip:Hide() end
end

local function SavePosition()
  if not frame then return end
  local point, _, rel, x, y = frame:GetPoint(1)
  if point then DB().point = { point, rel, x, y } end
end

local function Draggable(handle)
  handle:RegisterForDrag("LeftButton")
  handle:SetScript("OnDragStart", function()
    if DB().locked or not frame then return end
    frame:StartMoving()
    frame.isMoving = true
  end)
  handle:SetScript("OnDragStop", function()
    if frame and frame.isMoving then
      frame:StopMovingOrSizing()
      frame.isMoving = false
      SavePosition()
    end
  end)
end

local function SquareButton(parent, icon, size)
  local b = CreateFrame("Button", nil, parent)
  b:SetSize(27, 27)
  b:SetNormalTexture("Interface\\Buttons\\UI-SquareButton-Up")
  b:SetPushedTexture("Interface\\Buttons\\UI-SquareButton-Down")
  b:SetDisabledTexture("Interface\\Buttons\\UI-SquareButton-Disabled")
  b:SetHighlightTexture("Interface\\Buttons\\UI-Common-MouseHilight", "ADD")
  b.Icon = b:CreateTexture(nil, "ARTWORK", nil, 5)
  b.Icon:SetTexture(icon)
  b.Icon:SetSize(size or 13, size or 13)
  b.Icon:SetPoint("CENTER", -0.5, 0)
  b:SetScript("OnMouseDown", function(self) self.Icon:SetPoint("CENTER", -1.5, -1) end)
  b:SetScript("OnMouseUp", function(self) self.Icon:SetPoint("CENTER", -0.5, 0) end)
  b:SetScript("OnLeave", HideTip)
  return b
end

local function Label(parent, font)
  local fs = parent:CreateFontString(nil, "OVERLAY", font)
  fs:SetJustifyH("LEFT")
  return fs
end

----------------------------------------------------------------------
-- Build
----------------------------------------------------------------------

local function Build()
  if frame then return frame end
  local db = DB()
  local t = NewFrame("Frame", "BattleLedgerFrame", UIParent, "BackdropTemplate")
  frame = t
  BL.frame = t
  t:SetSize(WIDTH, 100)
  ApplyBackdrop(t)
  t:SetFrameStrata("MEDIUM")
  t:SetClampedToScreen(true)
  t:SetMovable(true)
  t:EnableMouse(true)

  local p = db.point
  if type(p) == "table" and p[1] then
    t:SetPoint(p[1], UIParent, p[2] or p[1], tonumber(p[3]) or 0, tonumber(p[4]) or 0)
  else
    t:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -260, -360)
  end

  local handle = CreateFrame("Frame", nil, t)
  handle:SetPoint("TOPLEFT", 0, 0)
  handle:SetPoint("TOPRIGHT", -26, 0)
  handle:SetHeight(28)
  handle:EnableMouse(true)
  Draggable(handle)
  t.handle = handle

  t.logo = t:CreateTexture(nil, "ARTWORK")
  t.logo:SetTexture("Interface\\Icons\\INV_BannerPVP_02")
  t.logo:SetTexCoord(0.08, 0.92, 0.08, 0.92)
  t.logo:SetSize(16, 16)
  t.logo:SetPoint("TOPLEFT", 9, -7)

  t.title = Label(t, "GameFontNormal")
  t.title:SetPoint("LEFT", t.logo, "RIGHT", 5, 0)
  t.title:SetWordWrap(false)
  t.title:SetTextColor(GOLD[1], GOLD[2], GOLD[3])

  -- reset
  local reset = SquareButton(t, "Interface\\Buttons\\UI-RefreshButton", 13)
  reset:SetFrameLevel(handle:GetFrameLevel() + 5)
  reset:SetScript("OnEnter", function(self)
    Tip(self, "Reset", "Resets the current Battleground stats.", "Outside a Battleground: resets session totals.")
  end)
  reset:HookScript("OnLeave", HideTip)
  reset:SetScript("OnClick", function() BL.Slash("reset") end)
  t.reset = reset

  -- lock
  local lock = SquareButton(t, "Interface\\Buttons\\LockButton-Locked-Up", 14)
  lock:SetFrameLevel(handle:GetFrameLevel() + 5)
  lock:SetScript("OnEnter", function(self)
    Tip(self, DB().locked and "Unlock" or "Lock", "Locks or unlocks dragging.")
  end)
  lock:HookScript("OnLeave", HideTip)
  lock:SetScript("OnClick", function() BL.Slash("lock") end)
  t.lock = lock

  -- collapse / expand
  local collapse = SquareButton(t, "Interface\\Buttons\\UI-MinusButton-Up", 12)
  collapse:SetFrameLevel(handle:GetFrameLevel() + 5)
  collapse:SetScript("OnEnter", function(self)
    Tip(self, DB().collapsed and "Expand" or "Minimize", "Collapses the tracker to its title bar.")
  end)
  collapse:HookScript("OnLeave", HideTip)
  collapse:SetScript("OnClick", function()
    DB().collapsed = not DB().collapsed
    BL.RefreshUI()
  end)
  t.collapse = collapse

  -- close
  local close = NewFrame("Button", nil, t, "UIPanelCloseButton")
  close:SetSize(22, 22)
  close:SetPoint("TOPRIGHT", -2, -2)
  close:SetFrameLevel(t:GetFrameLevel() + 5)
  close:SetScript("OnClick", function() BL.HideWindow() end)
  t.close = close

  -- row 1: Time | Honor | Honor/hr
  local function Column(labelText, x, y)
    local l = Label(t, "GameFontNormalSmall")
    l:SetPoint("TOPLEFT", x, y)
    l:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
    l:SetText(labelText)
    local v = Label(t, "GameFontHighlightLarge")
    v:SetPoint("TOPLEFT", l, "BOTTOMLEFT", 0, -3)
    v:SetTextColor(1, 1, 1)
    return l, v
  end
  t.timeLabel, t.time = Column("Time", 10, -30)
  t.honorLabel, t.honor = Column("Honor", 82, -30)
  -- Give the switchable hourly rate a little more room for its mode label.
  t.hphLabel, t.hph = Column("Honor/hr (BG)", 138, -30)
  t.hphLabel:SetWidth(88)
  t.hphLabel:SetWordWrap(false)

  t.line = t:CreateTexture(nil, "ARTWORK")
  t.line:SetColorTexture(0.54, 0.39, 0.17, 0.6)
  t.line:SetHeight(1)
  t.line:SetPoint("TOPLEFT", 8, -70)
  t.line:SetPoint("TOPRIGHT", -8, -70)

  -- row 2: HK | KB | Deaths
  t.hkLabel, t.hk = Column("HK", 10, -78)
  t.kbLabel, t.kb = Column("KB", 82, -78)
  t.deathsLabel, t.deaths = Column("Deaths", 152, -78)

  local combatBtn = CreateFrame("Button", nil, t)
  combatBtn:SetPoint("TOPLEFT", t, "TOPLEFT", 6, -73)
  combatBtn:SetSize(WIDTH - 12, 57)
  combatBtn:SetFrameLevel(handle:GetFrameLevel() + 6)
  combatBtn:EnableMouse(true)
  if combatBtn.RegisterForClicks then combatBtn:RegisterForClicks("LeftButtonUp") end
  combatBtn:SetHighlightTexture("Interface\\Buttons\\UI-Common-MouseHilight", "ADD")

  -- Create the scope label on the button so it remains visible above it.
  t.combatScope = Label(combatBtn, "GameFontNormalSmall")
  t.combatScope:SetPoint("TOPLEFT", t, "TOPLEFT", 10, -116)
  t.combatScope:SetWidth(WIDTH - 20)
  t.combatScope:SetTextColor(GOLD[1], GOLD[2], GOLD[3])
  t.combatScope:SetText("Session")

  combatBtn:SetScript("OnEnter", function(self)
    local scope = t.combatScope:GetText()
    Tip(self, "HK / KB / Deaths",
      "Showing: " .. tostring(scope),
      "Click to switch between Session and This match.",
      "Session: all Battlegrounds in this session, including the current one. Resets with the session.",
      "This match: the live Battleground. Between Battlegrounds, shows the last finished match.",
      "HK uses the Battleground tracker. KB and Deaths come from the scoreboard; Deaths uses the local count if the scoreboard has none.")
  end)
  combatBtn:SetScript("OnLeave", HideTip)
  combatBtn:SetScript("OnHide", function(self)
    if GameTooltip and GameTooltip.IsOwned and GameTooltip:IsOwned(self) then GameTooltip:Hide() end
  end)
  combatBtn:SetScript("OnClick", function(self, clicked)
    if clicked and clicked ~= "LeftButton" then return end
    BL.ToggleCombatStats()
    if GameTooltip and GameTooltip.IsOwned and GameTooltip:IsOwned(self) then
      self:GetScript("OnEnter")(self)
    end
  end)
  Draggable(combatBtn)
  t.combatBtn = combatBtn

  -- Rank Points, in the same compact style as the Reputation summary
  t.rpLabel = Label(t, "GameFontNormalSmall")
  t.rpLabel:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
  t.rpLabel:SetWidth(100)
  t.rpLabel:SetWordWrap(false)
  t.rpLabel:SetPoint("TOPLEFT", t, "TOPLEFT", 10, -132)
  t.rpLabel:SetText("Rank Points")
  t.rpRate = Label(t, "GameFontNormalSmall")
  t.rpRate:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
  t.rpRate:SetWidth(112)
  t.rpRate:SetJustifyH("RIGHT")
  t.rpRate:SetWordWrap(false)
  t.rpRate:SetPoint("TOPRIGHT", t, "TOPRIGHT", -10, -132)

  local function RateButton(kind, x, y, w, h)
    local b = CreateFrame("Button", nil, t)
    b:SetPoint("TOPLEFT", t, "TOPLEFT", x, y)
    b:SetSize(w, h)
    b:SetFrameLevel(handle:GetFrameLevel() + 6)
    b:EnableMouse(true)
    if b.RegisterForClicks then b:RegisterForClicks("LeftButtonUp") end
    b:SetHighlightTexture("Interface\\Buttons\\UI-Common-MouseHilight", "ADD")
    b:SetScript("OnEnter", function(self)
      local isRP = kind == "rp"
      local unit = isRP and "RP" or "Honor"
      local run = BL.DisplayRun()
      local mode = isRP and DB().rpRateMode or DB().honorRateMode
      local function rate(n) return n and BL.Thousands(n) or "-" end
      local lines = {}
      local function add(v) lines[#lines + 1] = v end
      add("Showing: " .. (mode == "session" and "Session rate" or "Battleground rate"))
      add("Click to switch between BG rate and Session rate (includes queue time).")
      if run then
        add("BG: " .. rate(isRP and BL.RPPerHour(run) or BL.HonorPerHour(run)) .. " " .. unit .. "/hr")
        if isRP then
          add("Rank Points this BG: " .. ((run.rpTracked or BL.RunRP(run) > 0) and BL.Thousands(BL.RunRP(run)) or "unavailable"))
        end
      end
      local elapsed, honor, rp, honorRate, rpRate, outside
      if BL.state.test then
        local sample = BL.SampleSession()
        elapsed, honor, rp, outside = sample.elapsed, sample.honor, sample.rp, 0
        honorRate, rpRate = honor * 3600 / elapsed, rp * 3600 / elapsed
      else
        elapsed = BL.SessionElapsed()
        honor, rp = BL.SessionTotals()
        honorRate, rpRate = BL.SessionHonorPerHour(), BL.SessionRPPerHour()
        outside = tonumber(DB().session.outsideRP) or 0
      end
      add("Session: " .. rate(isRP and rpRate or honorRate) .. " " .. unit .. "/hr")
      add("Session total: " .. BL.Thousands(isRP and rp or honor) .. " " .. unit .. " in " .. BL.FormatDuration(elapsed) .. ".")
      add("Session time starts with the first Battleground and includes queues, breaks and time outside Battlegrounds. Includes the current Battleground. Sessions reset automatically when you log in after logging out or restarting the game, and after 30 minutes without Battleground or queue activity. /reload preserves an active session. Battleground history is kept.")
      if isRP and outside > 0 then
        add("Includes " .. BL.Thousands(outside) .. " RP earned outside Battlegrounds during this session.")
      end
      if isRP and not BL.state.test then
        local total, level, earned, need = BL.ReadRankPoints()
        if total then
          if need and need > 0 then
            add("Current rank: " .. tostring(level) .. " (" .. BL.Thousands(earned) .. " / " .. BL.Thousands(need) .. " RP)")
          else
            add("Current rank: " .. tostring(level) .. " (" .. BL.Thousands(total) .. " total RP)")
          end
        else
          add("Rank Point data is not available from the game right now.")
        end
      end
      add("Reset with /bl reset session.")
      Tip(self, isRP and "Rank Points per hour" or "Honor per hour", unpack(lines))
    end)
    b:SetScript("OnLeave", HideTip)
    b:SetScript("OnClick", function(self, button)
      if button and button ~= "LeftButton" then return end
      BL.ToggleRate(kind)
      if GameTooltip and GameTooltip.IsOwned and GameTooltip:IsOwned(self) then
        self:GetScript("OnEnter")(self)
      end
    end)
    Draggable(b)
    return b
  end
  t.honorRateBtn = RateButton("honor", 136, -28, 92, 40)
  t.rpRateBtn = RateButton("rp", 6, -130, 224, 17)

  -- One reputation line: the faction whose reputation changed most recently.
  t.repLabel = Label(t, "GameFontNormalSmall")
  t.repLabel:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
  t.repLabel:SetText("Reputation +0")
  t.repLabel:SetWidth(108)
  t.repLabel:SetWordWrap(false)
  if t.repLabel.SetMaxLines then t.repLabel:SetMaxLines(1) end
  t.rph = Label(t, "GameFontNormalSmall")
  t.rph:SetWidth(102)
  t.rph:SetJustifyH("RIGHT")
  t.rph:SetWordWrap(false)
  if t.rph.SetMaxLines then t.rph:SetMaxLines(1) end
  t.rph:SetTextColor(MUTED[1], MUTED[2], MUTED[3])

  -- Unconstrained text used only to measure how much room each side needs.
  t.repMeasure = Label(t, "GameFontNormalSmall")
  t.repMeasure:SetPoint("TOPLEFT", t, "TOPLEFT", 0, 0)
  t.repMeasure:SetAlpha(0)

  local repHover = CreateFrame("Button", nil, t)
  repHover:SetFrameLevel(handle:GetFrameLevel() + 4)
  repHover:EnableMouse(true)
  repHover:SetScript("OnEnter", function(self)
    if BL.ShowReputationTooltip then BL.ShowReputationTooltip(self) end
  end)
  repHover:SetScript("OnLeave", HideTip)
  repHover:SetScript("OnHide", function(self)
    if GameTooltip and GameTooltip.IsOwned and GameTooltip:IsOwned(self) then GameTooltip:Hide() end
  end)
  Draggable(repHover)
  repHover:Hide()
  t.repHover = repHover

  -- result text (shown in title area when finished)
  t.result = Label(t, "GameFontNormalSmall")

  -- session footer
  t.line2 = t:CreateTexture(nil, "ARTWORK")
  t.line2:SetColorTexture(0.54, 0.39, 0.17, 0.6)
  t.line2:SetHeight(1)
  t.footer = Label(t, "GameFontNormalSmall")
  t.footer:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
  t.footerRP = Label(t, "GameFontNormalSmall")
  t.footerRP:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
  t.footerRP:SetWidth(108)
  t.footerRP:SetWordWrap(false)
  t.footerTime = Label(t, "GameFontNormalSmall")
  t.footerTime:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
  t.footerTime:SetWidth(104)
  t.footerTime:SetJustifyH("RIGHT")
  t.footerTime:SetWordWrap(false)
  local footerBtn = CreateFrame("Button", nil, t)
  footerBtn:SetFrameLevel(handle:GetFrameLevel() + 4)
  footerBtn:SetScript("OnEnter", function(self)
    Tip(self, "Session", "Battlegrounds finished this session, plus Rank Points earned outside Battlegrounds.", "Session time includes queues and time outside Battlegrounds.", "Click to hide (/bl session).")
  end)
  footerBtn:SetScript("OnLeave", HideTip)
  footerBtn:SetScript("OnClick", function() BL.Slash("session") end)
  Draggable(footerBtn)
  t.footerBtn = footerBtn

  t.body = {
    t.timeLabel, t.time, t.honorLabel, t.honor, t.hphLabel, t.hph, t.line,
    t.hkLabel, t.hk, t.kbLabel, t.kb, t.deathsLabel, t.deaths,
    t.combatBtn, t.combatScope,
    t.honorRateBtn, t.rpLabel, t.rpRate, t.rpRateBtn,
  }

  -- Keep ticking once per second even while the window is hidden.
  BL.StartTicker()
  local cache = BL.CacheUIWidgets(t)
  for _, key in ipairs({ "title", "close", "collapse", "lock", "reset", "time", "honor", "hph",
      "hk", "kb", "deaths", "hphLabel", "rpLabel", "rpRate", "repLabel", "rph", "repHover",
      "repMeasure", "line2", "footer", "footerRP", "footerTime", "footerBtn" }) do
    cache(t[key])
  end
  for _, o in ipairs(t.body) do cache(o) end
  local setHeight = t.SetHeight
  local lastHeight
  t.SetHeight = function(self, height)
    if lastHeight == height then return end
    lastHeight = height
    return setHeight(self, height)
  end

  t:Hide()
  return t
end

-- Keep extreme hourly rates on one line.
local function CompactRate(n, limit)
  local a = math.abs(n)
  if a >= limit then
    local sign = n < 0 and "-" or ""
    if a >= 1000000 then return string.format("%s%.1fM", sign, a / 1000000) end
    return string.format("%s%.1fk", sign, a / 1000)
  end
  return BL.Thousands(n)
end

local function RepChars(text)
  local chars, i = {}, 1
  while i <= #text do
    local b = text:byte(i)
    local len = 1
    if b >= 240 then len = 4 elseif b >= 224 then len = 3 elseif b >= 192 then len = 2 end
    chars[#chars + 1] = text:sub(i, i + len - 1)
    i = i + len
  end
  return chars
end

local function RepAmount(n, compact)
  n = tonumber(n) or 0
  local value = compact and CompactRate(n, 10000) or tostring(n < 0 and "-" or "") .. BL.Thousands(math.abs(n))
  local color = n < 0 and "|cffff5950" or (n > 0 and "|cff59ff59" or "|cffffffff")
  return color .. (n >= 0 and "+" or "") .. value .. "|r"
end

local function MeasureRep(t, text)
  local m = t.repMeasure
  if m then
    m:SetText(text)
    local w
    if m.GetUnboundedStringWidth then w = m:GetUnboundedStringWidth() end
    if (type(w) ~= "number" or w <= 0) and m.GetStringWidth then w = m:GetStringWidth() end
    if type(w) == "number" and w > 0 then return w end
  end
  local plain = tostring(text):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
  local width = 0
  for _, c in ipairs(RepChars(plain)) do
    if c:match("[MWmw]") then width = width + 8
    elseif c:match("[ilI1 .,:+%-]") then width = width + 3.5
    elseif c:match("%u") then width = width + 6.5
    else width = width + 5 end
  end
  return width
end

local function FitRep(t, name, amount, width)
  name = tostring(name):gsub("|", "||")
  local suffix = " " .. RepAmount(amount, true)
  if MeasureRep(t, name .. suffix) <= width then return name .. suffix end
  -- Escaped pipes are display markup; fall back to removing them when truncating.
  local chars = RepChars((tostring(name):gsub("||", "")))
  for n = #chars - 1, 0, -1 do
    local candidate = table.concat(chars, "", 1, n):gsub("%s+$", "") .. "..." .. suffix
    if MeasureRep(t, candidate) <= width then return candidate end
  end
  return "..." .. suffix
end

function BL.ShowReputationTooltip(owner)
  if not GameTooltip then return end
  local run = BL.DisplayRun()
  if not run then return end
  GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
  GameTooltip:SetText("Reputation", 1, 0.82, 0)

  local function Line(left, right)
    if GameTooltip.AddDoubleLine then
      GameTooltip:AddDoubleLine(left, right, 1, 1, 1, 1, 1, 1)
    else
      GameTooltip:AddLine(left .. "  " .. right, 1, 1, 1, true)
    end
  end

  GameTooltip:AddLine("Current Battleground: " .. tostring(run.name or "Battleground"), 1, 0.82, 0)
  local reps = BL.RunRepList(run)
  local count = 0
  for _, r in ipairs(reps) do
    Line("  " .. tostring(r.faction), RepAmount(r.amount, false))
    count = count + 1
  end
  local total = BL.RunRepTotal(run)
  if count == 0 then
    Line("Reputation gained", RepAmount(0, false))
  elseif count > 1 then
    Line("Total this Battleground", RepAmount(total, false))
  end
  local rate = BL.RepPerHour(run)
  Line("Rep/hr", rate and BL.Thousands(rate) or "-")
  if count > 1 then
    GameTooltip:AddLine("Rep/hr includes all factions in this Battleground.", 0.68, 0.62, 0.52, true)
  else
    GameTooltip:AddLine("Rep/hr is based on reputation gained in this Battleground.", 0.68, 0.62, 0.52, true)
  end

  GameTooltip:AddLine(" ")
  GameTooltip:AddLine("Session Reputation", 1, 0.82, 0)
  local list, sessionTotal, unallocated = BL.SessionReputationBreakdown(BL.state.test)
  for _, r in ipairs(list) do
    Line("  " .. tostring(r.faction), RepAmount(r.amount, false))
  end
  if unallocated ~= 0 then
    Line("  Earlier reputation", RepAmount(unallocated, false))
    GameTooltip:AddLine("Faction details are unavailable for some reputation recorded before this update.", 0.68, 0.62, 0.52, true)
  end
  if #list == 0 and unallocated == 0 then
    GameTooltip:AddLine("No reputation gained this session.", 0.68, 0.62, 0.52, true)
  end
  Line("Session total", RepAmount(sessionTotal, false))
  GameTooltip:Show()
end

----------------------------------------------------------------------
-- Refresh
----------------------------------------------------------------------

local combatText, combatTextCount = {}, 0
local function CombatText(n)
  n = tonumber(n) or 0
  local cached = combatText[n]
  if cached then return cached end
  if combatTextCount >= 512 then
    combatText, combatTextCount = {}, 0
  end
  local value = tostring(n)
  combatText[n] = value
  combatTextCount = combatTextCount + 1
  return value
end

local function SetShown(obj, shown)
  if not obj then return end
  if shown then obj:Show() else obj:Hide() end
end

local function RenderUI()
  local t = frame
  if not t then return end
  local db = DB()
  local run = BL.DisplayRun()
  local st = BL.state

  -- title
  local title
  if BL.state.test then
    title = (run and run.name or "Battleground") .. " (test)"
  elseif run then
    title = run.name or "Battleground"
  else
    title = "Battleground"
  end
  if run and not run.active and run.result and run.result ~= "-" and not run.active then
    title = title .. (run.result == "W" and "  |cff40ff59Victory|r" or "  |cffff5950Defeat|r")
  elseif run and run.active and st.inBG then
    title = title
  end
  t.title:SetText(title)

  local locked = db.locked and true or false
  SetShown(t.close, not locked)
  SetShown(t.lock, true)
  SetShown(t.collapse, not locked)
  t.lock.Icon:SetTexture(locked and "Interface\\Buttons\\LockButton-Locked-Up" or "Interface\\Buttons\\LockButton-Unlocked-Up")
  t.collapse.Icon:SetTexture(db.collapsed and "Interface\\Buttons\\UI-PlusButton-Up" or "Interface\\Buttons\\UI-MinusButton-Up")

  -- header buttons right to left: close, collapse, lock, reset
  t.collapse:ClearAllPoints()
  t.collapse:SetPoint("TOPRIGHT", t, "TOPRIGHT", -24, -1)
  t.lock:ClearAllPoints()
  if locked then
    t.lock:SetPoint("TOPRIGHT", t, "TOPRIGHT", -2, -1)
  else
    t.lock:SetPoint("TOPRIGHT", t.collapse, "TOPLEFT", 2, 0)
  end
  t.reset:ClearAllPoints()
  t.reset:SetPoint("TOPRIGHT", t.lock, "TOPLEFT", 2, 0)
  SetShown(t.reset, not locked)

  local titleRight = 26 * 3 + 30
  t.title:SetWidth(math.max(40, WIDTH - 30 - titleRight))

  if db.collapsed then
    for _, o in ipairs(t.body) do o:Hide() end
    t.repLabel:Hide()
    t.rph:Hide()
    t.repHover:Hide()
    t.line2:Hide()
    t.footer:Hide()
    t.footerRP:Hide()
    t.footerTime:Hide()
    t.footerBtn:Hide()
    t:SetHeight(30)
    return
  end
  for _, o in ipairs(t.body) do o:Show() end

  -- values
  local testMode = BL.state.test
  local sample = testMode and BL.SampleSession() or nil
  local sessionHonor = db.honorRateMode == "session"
  local sessionRP = db.rpRateMode == "session"
  local honorRate, rankRate
  if run then honorRate, rankRate = BL.HonorPerHour(run), BL.RPPerHour(run) end
  if sessionHonor then
    honorRate = sample and (sample.honor * 3600 / sample.elapsed) or BL.SessionHonorPerHour()
  end
  if sessionRP then
    rankRate = sample and (sample.rp * 3600 / sample.elapsed) or BL.SessionRPPerHour()
  end
  t.hphLabel:SetText(sessionHonor and "Honor/hr (Sess)" or "Honor/hr (BG)")
  local modeColor = sessionHonor and GOLD or MUTED
  t.hphLabel:SetTextColor(modeColor[1], modeColor[2], modeColor[3])

  if run and run.rpTracked then
    t.rpLabel:SetText("Rank Points |cff59ff59+" .. CompactRate(BL.RunRP(run), 10000) .. "|r")
  elseif run then
    t.rpLabel:SetText("Rank Points -")
  else
    t.rpLabel:SetText("Rank Points")
  end
  if run and not run.rpTracked and not sessionRP then rankRate = nil end
  if run or sessionRP then
    t.rpRate:SetText((sessionRP and "|cffffc733RP/hr (Sess)|r" or "RP/hr (BG)") .. ": |cffffffff" .. (rankRate and CompactRate(rankRate, 100000) or "-") .. "|r")
  else
    t.rpRate:SetText("RP/hr (BG): -")
  end

  if run then
    t.time:SetText(BL.FormatDuration(BL.RunElapsed(run)))
    if not run.active and run.ended then t.time:SetTextColor(GREEN[1], GREEN[2], GREEN[3]) else t.time:SetTextColor(1, 1, 1) end
    t.honor:SetText(BL.Thousands(BL.RunHonor(run)))
    t.hph:SetText(honorRate and BL.Thousands(honorRate) or "-")

  else
    t.time:SetText("00:00")
    t.time:SetTextColor(1, 1, 1)
    t.honor:SetText("0")
    t.hph:SetText(honorRate and BL.Thousands(honorRate) or "-")
  end

  if db.combatStatsMode == "match" then
    local m, status = nil, "This match"
    if BL.state.test and BL.testRun then
      m = BL.testRun
    elseif st.inBG and st.run then
      m = st.run
    else
      m = db.last
      if type(m) ~= "table" then m = nil end
      if m then status = "Last match" end
    end
    t.combatScope:SetText(status)
    if m then
      t.hk:SetText(CombatText(BL.RunHK(m)))
      local restricted, value = false, nil
      if BL.RestrictedKBDisplay then restricted, value = BL.RestrictedKBDisplay(m) end
      if restricted then
        t.kb:SetText(value)
      else
        t.kb:SetText(m.kbBoard ~= nil and CombatText(BL.RunKB(m)) or "-")
      end
      t.deaths:SetText(CombatText(BL.RunDeaths(m)))
    elseif not (BL.state.test and BL.testRun) and type(db.history[1]) == "table" then
      local h = db.history[1]
      t.combatScope:SetText("Last match")
      t.hk:SetText(h.hk ~= nil and CombatText(h.hk) or "-")
      t.kb:SetText((h.kb ~= nil and (h.kbBoardSeen or tonumber(h.kb) and tonumber(h.kb) > 0)) and CombatText(h.kb) or "-")
      t.deaths:SetText(h.deaths ~= nil and CombatText(h.deaths) or "-")
    else
      t.hk:SetText("-")
      t.kb:SetText("-")
      t.deaths:SetText("-")
    end
  else
    t.combatScope:SetText("Session")
    local hk, kb, deaths, known
    if BL.state.test and BL.testRun then
      hk, kb, deaths, known = 38, 12, 8, true
    else
      hk, kb, deaths, known = BL.SessionCombat()
    end
    t.hk:SetText(CombatText(hk))
    local restricted, value = false, nil
    if not BL.state.test and BL.RestrictedKBDisplay then
      restricted, value = BL.RestrictedKBDisplay(st.run)
    end
    if restricted and BL.SessionKBIsCurrentRun and BL.SessionKBIsCurrentRun() then
      t.kb:SetText(value)
    else
      t.kb:SetText(known and CombatText(kb) or "-")
    end
    t.deaths:SetText(CombatText(deaths))
  end

  local y = 152
  if run then
    local rph = BL.RepPerHour(run)
    local rateText = "Rep/hr: |cffffffff" .. (rph and CompactRate(rph, 100000) or "-") .. "|r"
    local rateWidth = math.ceil(MeasureRep(t, rateText)) + 2
    rateWidth = math.max(72, math.min(112, rateWidth))
    local leftWidth = WIDTH - 20 - 6 - rateWidth

    local faction, amount = BL.ActiveRepFaction(run)
    t.repLabel:SetWidth(leftWidth)
    t.repLabel:SetText(FitRep(t, faction or "Reputation", amount, leftWidth))
    t.repLabel:ClearAllPoints()
    t.repLabel:SetPoint("TOPLEFT", t, "TOPLEFT", 10, -y)
    t.repLabel:Show()

    t.rph:SetWidth(rateWidth)
    t.rph:ClearAllPoints()
    t.rph:SetPoint("TOPRIGHT", t, "TOPRIGHT", -10, -y)
    t.rph:SetText(rateText)
    t.rph:Show()

    t.repHover:ClearAllPoints()
    t.repHover:SetPoint("TOPLEFT", t, "TOPLEFT", 6, -(y - 1))
    t.repHover:SetSize(WIDTH - 12, 16)
    t.repHover:Show()
    if GameTooltip and GameTooltip.IsOwned and GameTooltip:IsOwned(t.repHover) then
      BL.ShowReputationTooltip(t.repHover)
    end
    y = y + 18
  else
    t.repLabel:Hide()
    t.rph:Hide()
    t.repHover:Hide()
  end

  if db.showSession then
    local s = sample or db.session or {}
    t.line2:ClearAllPoints()
    t.line2:SetPoint("TOPLEFT", 8, -y)
    t.line2:SetPoint("TOPRIGHT", -8, -y)
    t.line2:Show()
    t.footer:ClearAllPoints()
    t.footer:SetPoint("TOPLEFT", t, "TOPLEFT", 10, -(y + 6))
    t.footer:SetPoint("RIGHT", t, "RIGHT", -10, 0)
    t.footer:SetWordWrap(false)
    local n = tonumber(s.bgs) or 0
    t.footer:SetText(string.format("Session: %d BG%s | %dW-%dL | %s Honor", n, n == 1 and "" or "s",
      tonumber(s.wins) or 0, tonumber(s.losses) or 0, BL.Thousands(s.honor)))
    t.footer:Show()
    t.footerRP:ClearAllPoints()
    t.footerRP:SetPoint("TOPLEFT", t, "TOPLEFT", 10, -(y + 20))
    t.footerRP:SetText("RP: " .. BL.Thousands(s.rp))
    t.footerRP:Show()
    t.footerTime:ClearAllPoints()
    t.footerTime:SetPoint("TOPRIGHT", t, "TOPRIGHT", -10, -(y + 20))
    t.footerTime:SetText("Time: " .. BL.FormatDuration(sample and sample.elapsed or BL.SessionElapsed()))
    t.footerTime:Show()
    t.footerBtn:ClearAllPoints()
    t.footerBtn:SetPoint("TOPLEFT", t, "TOPLEFT", 6, -y)
    t.footerBtn:SetPoint("BOTTOMRIGHT", t, "BOTTOMRIGHT", -6, 4)
    t.footerBtn:Show()
    y = y + 38
  else
    t.line2:Hide()
    t.footer:Hide()
    t.footerRP:Hide()
    t.footerTime:Hide()
    t.footerBtn:Hide()
    y = y + 2
  end
  t:SetHeight(y + 4)
end

function BL.RefreshUI()
  local ok, err = pcall(RenderUI)
  BL.FlushUIWidgets()
  if not ok then error(err, 0) end
end

----------------------------------------------------------------------
-- Show / hide
----------------------------------------------------------------------

function BL.CreateUI()
  Build()
  BL.RefreshUI()
end

function BL.ShowWindow()
  local t = Build()
  DB().hidden = false
  t:Show()
  BL.RefreshUI()
end

function BL.HideWindow()
  if frame then frame:Hide() end
  DB().hidden = true
end

function BL.ToggleWindow()
  local t = Build()
  if t:IsShown() then BL.HideWindow() else BL.ShowWindow() end
end
