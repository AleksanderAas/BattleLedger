-- BattleLedger HonorPanel.lua
-- Session overview docked beside WoW: Forever's PvP tab (CharacterFrame > PVPRankFrame).

local BL = BattleLedger
if not BL then return end

local WIDTH = 320
local RECENT_COLUMNS = {
  name = { x = 12, width = 124, field = "label", align = "LEFT", title = "Battleground" },
  result = { x = 140, width = 38, field = "result", align = "LEFT", title = "Result" },
  honor = { x = 182, width = 60, field = "value", align = "RIGHT", title = "Honor" },
  rp = { x = 248, width = 60, field = "rp", align = "RIGHT", title = "RP" },
}
local MUTED = { 0.68, 0.62, 0.52 }
local GOLD = { 1.00, 0.78, 0.20 }
local panel, target, character
local watcher
local SUMMARY_ROWS = { "bgs", "record", "time", "honor", "hph", "rp", "rph" }
local refreshing = false

local function N(v)
  v = tonumber(v)
  return v or 0
end

local function Visible(f)
  if not f then return false end
  while f do
    if f.IsShown and not f:IsShown() then return false end
    if f == _G.UIParent then break end
    if not f.GetParent then break end
    f = f:GetParent()
  end
  return true
end

local function Backdrop(f, alpha)
  if f.SetBackdrop then
    f:SetBackdrop({
      bgFile = "Interface\\Buttons\\WHITE8X8",
      edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
      edgeSize = 12,
      insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    f:SetBackdropColor(0.07, 0.065, 0.06, alpha or 0.94)
    f:SetBackdropBorderColor(0.48, 0.40, 0.27, 1)
  else
    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(f)
    bg:SetColorTexture(0.07, 0.065, 0.06, alpha or 0.94)
  end
end

local function NewFrame(kind, name, parent)
  local ok, f = pcall(CreateFrame, kind, name, parent, "BackdropTemplate")
  if ok and f then return f end
  return CreateFrame(kind, name, parent)
end

local function Text(parent, font, align)
  local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
  fs:SetJustifyH(align or "LEFT")
  if fs.SetWordWrap then fs:SetWordWrap(false) end
  return fs
end

local function Place(fs, x, y, width)
  fs:ClearAllPoints()
  fs:SetPoint("TOPLEFT", panel, "TOPLEFT", x, -y)
  if width then fs:SetWidth(width) end
end

local function Row(label)
  local row = {}
  row.label = Text(panel, "GameFontHighlightSmall", "LEFT")
  row.label:SetText(label)
  row.label:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
  row.value = Text(panel, "GameFontHighlightSmall", "RIGHT")
  row.value:SetTextColor(1, 1, 1)
  return row
end

local function ShowRow(row, shown, y)
  if shown then row.label:Show(); row.value:Show()
  else row.label:Hide(); row.value:Hide() end
  if shown and y then
    Place(row.label, 12, y, 126)
    Place(row.value, 138, y, WIDTH - 150)
  end
end

local function Button(text, tip, onClick)
  local b = NewFrame("Button", nil, panel)
  Backdrop(b, 0.9)
  b.label = Text(b, "GameFontNormal", "CENTER")
  b.label:SetPoint("CENTER", b, "CENTER", 0, 0)
  b.label:SetText(text)
  b.label:SetTextColor(GOLD[1], GOLD[2], GOLD[3])
  b:SetScript("OnClick", onClick)
  b:SetScript("OnEnter", function(self)
    if self.SetBackdropBorderColor then self:SetBackdropBorderColor(1, 0.78, 0.20, 1) end
    if GameTooltip then
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText(text, 1, 0.82, 0)
      GameTooltip:AddLine(tip, 1, 1, 1, true)
      GameTooltip:Show()
    end
  end)
  b:SetScript("OnLeave", function(self)
    if self.SetBackdropBorderColor then self:SetBackdropBorderColor(0.48, 0.40, 0.27, 1) end
    if GameTooltip then GameTooltip:Hide() end
  end)
  return b
end

local function RecordedPoints(v)
  if type(v) ~= "number" or v ~= v or v == math.huge or v < 0 then return "-" end
  return BL.Thousands(v)
end

local function Rate(v)
  if not v then return "-" end
  return BL.Thousands(v)
end

local anchorPanel, anchorTarget, anchorPoint
local function Anchor()
  if not panel or not target then return end
  local ch = _G.CharacterFrame or character
  local tabs = (ch and ch.ModeTabs) or _G.CharacterFrameModeTabs
  local relative, point, x, y
  if tabs and tabs:IsShown() then
    -- The character window's side tabs extend 64 px beyond its right edge.
    relative, point, x, y = tabs, "TOPRIGHT", 4, 30
  elseif ch then
    relative, point, x, y = ch, "TOPRIGHT", 4, 0
  else
    relative, point, x, y = target, "TOPRIGHT", 4, 0
  end
  if anchorPanel == panel and anchorTarget == relative and anchorPoint == point then return end
  panel:ClearAllPoints()
  panel:SetPoint("TOPLEFT", relative, point, x, y)
  anchorPanel, anchorTarget, anchorPoint = panel, relative, point
end

function BL.RefreshHonorPanel()
  local t = panel
  if not t or refreshing or not t:IsShown() then return end
  local db = BL.db or BL.InitDB()
  refreshing = true
  local s = db.session or {}
  local honor, rp = BL.SessionTotals()
  local rep = BL.SessionReputation()
  local bgs = N(s.bgs)

  t.rows.bgs.value:SetText(tostring(bgs))
  t.rows.record.value:SetText(string.format("|cff40ff59%d W|r - |cffff5950%d L|r", N(s.wins), N(s.losses)))
  t.rows.time.value:SetText(BL.FormatDuration(BL.SessionElapsed()))
  t.rows.honor.value:SetText(BL.Thousands(honor))
  t.rows.hph.value:SetText(Rate(BL.SessionHonorPerHour()))
  t.rows.rp.value:SetText(BL.Thousands(rp))
  t.rows.rph.value:SetText(Rate(BL.SessionRPPerHour()))
  local repText = (rep > 0 and "+" or "") .. BL.Thousands(rep)
  local rpRate = nil
  if BL.SessionElapsed() >= 30 then rpRate = rep * 3600 / BL.SessionElapsed() end
  t.rows.rep.value:SetText(repText)
  t.rows.reph.value:SetText(Rate(rpRate))

  local y = 34
  for _, key in ipairs(SUMMARY_ROWS) do
    ShowRow(t.rows[key], true, y)
    y = y + 16
  end
  local hasRep = rep ~= 0
  ShowRow(t.rows.rep, hasRep, y)
  if hasRep then y = y + 16 end
  ShowRow(t.rows.reph, hasRep, y)
  if hasRep then y = y + 16 end

  y = y + 4
  t.line:ClearAllPoints()
  t.line:SetPoint("TOPLEFT", t, "TOPLEFT", 10, -y)
  t.line:SetPoint("TOPRIGHT", t, "TOPRIGHT", -10, -y)
  y = y + 9
  Place(t.recentTitle, 12, y, WIDTH - 24)
  y = y + 17

  local history = db.history or {}
  local hasHistory = #history > 0
  for key, col in pairs(RECENT_COLUMNS) do
    local header = t.recentHeaders[key]
    if hasHistory then
      Place(header, col.x, y, col.width)
      header:Show()
    else
      header:Hide()
    end
  end
  if hasHistory then y = y + 16 end
  for i = 1, 5 do
    local row = t.recent[i]
    local e = history[i]
    if type(e) == "table" then
      row.label:SetText(tostring(e.name or "Battleground"))
      local result
      if e.result == "W" then result = "|cff40ff59Win|r"
      elseif e.result == "L" then result = "|cffff5950Loss|r"
      else result = "|cffad9e85Left|r" end
      row.result:SetText(result)
      row.value:SetText(RecordedPoints(e.honor))
      row.rp:SetText(RecordedPoints(e.rp))
      for key, col in pairs(RECENT_COLUMNS) do
        local field = row[col.field]
        Place(field, col.x, y, col.width)
        field:Show()
      end
      y = y + 16
    else
      row.label:Hide()
      row.result:Hide()
      row.value:Hide()
      row.rp:Hide()
    end
  end
  if #history == 0 then
    Place(t.empty, 12, y, WIDTH - 24)
    t.empty:Show()
    y = y + 16
  else
    t.empty:Hide()
  end

  y = y + 8
  Place(t.reset, 10, y)
  t.reset:SetSize(147, 24)
  Place(t.showBox, 163, y)
  t.showBox:SetSize(147, 24)
  t:SetHeight(y + 34)
  BL.FlushUIWidgets()
  refreshing = false
end

local function Sync()
  if not panel or not target then return end
  if Visible(target) then
    Anchor()
    panel:Show()
    BL.RefreshHonorPanel()
  else
    panel:Hide()
  end
end

local function Build(owner)
  local t = NewFrame("Frame", "BattleLedgerHonorPanel", owner)
  panel = t
  BL.honorPanel = t
  t:SetSize(WIDTH, 300)
  Backdrop(t, 0.94)
  t:EnableMouse(true)
  t:SetClampedToScreen(true)
  if owner.GetFrameLevel then t:SetFrameLevel(owner:GetFrameLevel() + 5) end

  local icon = t:CreateTexture(nil, "ARTWORK")
  icon:SetTexture("Interface\\Icons\\INV_BannerPVP_02")
  icon:SetSize(18, 18)
  icon:SetPoint("TOPLEFT", t, "TOPLEFT", 10, -8)
  t.title = Text(t, "GameFontNormal", "LEFT")
  Place(t.title, 33, 11, WIDTH - 45)
  t.title:SetText("BattleLedger Session")
  t.title:SetTextColor(GOLD[1], GOLD[2], GOLD[3])

  t.rows = {
    bgs = Row("Battlegrounds"),
    record = Row("Wins - Losses"),
    time = Row("Session time"),
    honor = Row("Honor"),
    hph = Row("Honor/hr"),
    rp = Row("Rank Points"),
    rph = Row("RP/hr"),
    rep = Row("Reputation"),
    reph = Row("Rep/hr"),
  }

  -- Rates and recent history: hover for an explanation of the displayed values.
  t:SetScript("OnEnter", function(self)
    if not GameTooltip then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText("BattleLedger Session", 1, 0.82, 0)
    GameTooltip:AddLine("Session rates include time in Battlegrounds and in queue.", 1, 1, 1, true)
    GameTooltip:AddLine("New session after login or 30 minutes without Battleground or queue activity.", 1, 1, 1, true)
    GameTooltip:AddLine("Recent Battlegrounds show the result, Honor and Rank Points recorded for each match.", 1, 1, 1, true)
    GameTooltip:AddLine("RP is the actual change in PvP rank progression during that match. A dash means no value was recorded.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  t:SetScript("OnLeave", function()
    if GameTooltip then GameTooltip:Hide() end
  end)

  t.line = t:CreateTexture(nil, "ARTWORK")
  t.line:SetColorTexture(0.48, 0.40, 0.27, 0.8)
  t.line:SetHeight(1)
  t.recentTitle = Text(t, "GameFontNormal", "LEFT")
  t.recentTitle:SetText("Recent Battlegrounds")
  t.recentTitle:SetTextColor(GOLD[1], GOLD[2], GOLD[3])
  t.recentHeaders = {}
  for key, col in pairs(RECENT_COLUMNS) do
    local header = Text(t, "GameFontHighlightSmall", col.align)
    header:SetText(col.title)
    header:SetTextColor(MUTED[1], MUTED[2], MUTED[3])
    header:Hide()
    t.recentHeaders[key] = header
  end
  t.recent = {}
  for i = 1, 5 do
    local row = Row("")
    row.result = Text(t, "GameFontHighlightSmall", "LEFT")
    row.rp = Text(t, "GameFontHighlightSmall", "RIGHT")
    row.rp:SetTextColor(1, 1, 1)
    row.result:Hide()
    row.rp:Hide()
    t.recent[i] = row
  end
  t.empty = Text(t, "GameFontHighlightSmall", "LEFT")
  t.empty:SetText("No Battlegrounds recorded yet.")
  t.empty:SetTextColor(MUTED[1], MUTED[2], MUTED[3])

  t.reset = Button("Reset Session", "Reset session totals. Battleground history is kept.", function()
    BL.Slash("reset session")
    BL.RefreshHonorPanel()
  end)
  t.showBox = Button("Show BG Box", "Show the Battleground tracker window.", function()
    if BL.ShowWindow then BL.ShowWindow() end
  end)

  local cache = BL.CacheUIWidgets(t)
  for _, row in pairs(t.rows) do cache(row.label); cache(row.value) end
  for _, row in ipairs(t.recent) do
    cache(row.label); cache(row.result); cache(row.value); cache(row.rp)
  end
  for _, header in pairs(t.recentHeaders) do cache(header) end
  cache(t.recentTitle); cache(t.empty); cache(t.line)
  cache(t.reset); cache(t.showBox)
  local setHeight = t.SetHeight
  local lastHeight
  t.SetHeight = function(self, height)
    if lastHeight == height then return end
    lastHeight = height
    return setHeight(self, height)
  end
  BL.FlushUIWidgets()
  t:Hide()
  return t
end

function BL.AttachHonorPanel()
  local owner = _G.PVPRankFrame
  if not owner then return false end
  if panel and target == owner then
    Sync()
    return true
  end
  if panel then return true end
  target = owner
  character = _G.CharacterFrame
  Build(owner)
  local function Hook(f, script)
    if not f then return end
    if f.HookScript then f:HookScript(script, Sync) end
  end
  Hook(owner, "OnShow")
  Hook(owner, "OnHide")
  if character and character ~= owner then
    Hook(character, "OnShow")
    Hook(character, "OnHide")
  end
  Sync()
  return true
end

local watcherTimer
local function StopWatcher()
  if watcher then watcher:SetScript("OnUpdate", nil) end
  if watcherTimer then
    watcherTimer:Cancel()
    watcherTimer = nil
  end
end

local attachHonorPanel = BL.AttachHonorPanel
BL.AttachHonorPanel = function(...)
  local result = attachHonorPanel(...)
  if panel then StopWatcher() end
  return result
end

local previousRefresh = BL.RefreshUI
BL.RefreshUI = function(...)
  if previousRefresh then previousRefresh(...) end
  if not panel and BL.db then
    BL.AttachHonorPanel()
  elseif panel then
    Sync()
  end
end

watcher = CreateFrame("Frame", "BattleLedgerHonorPanelWatcher")
for _, event in ipairs({ "ADDON_LOADED", "PLAYER_LOGIN", "PLAYER_ENTERING_WORLD" }) do
  pcall(watcher.RegisterEvent, watcher, event)
end
watcher:SetScript("OnEvent", function(_, event, name)
  if event == "ADDON_LOADED" and not BL.db and name ~= "BattleLedger" then return end
  if not BL.db then return end
  if not panel then BL.AttachHonorPanel() else Sync() end
end)

-- Retry until a load-on-demand character interface becomes available.
local elapsedTotal = 0
local function FallbackWatch(self, elapsed)
  elapsedTotal = elapsedTotal + (elapsed or 0)
  if elapsedTotal < 0.5 then return end
  elapsedTotal = 0
  if BL.db and not panel and _G.PVPRankFrame then
    BL.AttachHonorPanel()
  end
  if panel then StopWatcher() end
end
if not panel then
  if type(C_Timer) == "table" and type(C_Timer.NewTicker) == "function" then
    local function CheckPanel(timer)
      if BL.db and not panel and _G.PVPRankFrame then
        BL.AttachHonorPanel()
      end
      if panel then
        timer:Cancel()
        StopWatcher()
      end
    end
    local ok, timer = pcall(C_Timer.NewTicker, 0.5, CheckPanel)
    if ok and timer then watcherTimer = timer end
  end
  if not watcherTimer then watcher:SetScript("OnUpdate", FallbackWatch) end
end
