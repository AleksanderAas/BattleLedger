-- BattleLedger Core.lua
-- Battleground tracking logic for WoW: Forever (Classic-based client).
-- Tracks time, honor, reputation, honorable kills, killing blows and deaths per battleground,
-- keeps the last 25 runs and session totals. UI lives in UI.lua.

local ADDON = "BattleLedger"
local type, tonumber, tostring, pcall = type, tonumber, tostring, pcall
local pairs, ipairs, math, string = pairs, ipairs, math, string
BattleLedger = BattleLedger or {}
local BL = BattleLedger

local HISTORY_MAX = 25
local SCORE_INTERVAL = 10      -- seconds between scoreboard requests while in a BG
local LEAVE_GRACE = 3          -- seconds to wait after leaving before closing a run (winner may arrive late)
local RELOAD_GRACE = 180       -- a run saved this recently is resumed after /reload or disconnect
local SESSION_IDLE_TIMEOUT = 30 * 60 -- seconds without Battleground or queue activity
BL.SESSION_IDLE_TIMEOUT = SESSION_IDLE_TIMEOUT

BL.HISTORY_MAX = HISTORY_MAX

----------------------------------------------------------------------
-- Safe helpers
----------------------------------------------------------------------

local function Now()
  if type(GetTime) == "function" then
    local ok, t = pcall(GetTime)
    if ok and type(t) == "number" then return t end
  end
  return 0
end
BL.Now = Now

local function WallClock()
  if type(time) == "function" then
    local ok, t = pcall(time)
    if ok and type(t) == "number" then return t end
  end
  return 0
end

local function Num(v)
  v = tonumber(v)
  if not v or v ~= v then return 0 end
  return v
end

local function SafeCall(fn, ...)
  if type(fn) ~= "function" then return nil end
  local ok, a, b, c, d, e = pcall(fn, ...)
  if not ok then return nil end
  return a, b, c, d, e
end

function BL.Print(msg)
  local line = "|cffffc733BattleLedger|r: " .. tostring(msg)
  if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
    DEFAULT_CHAT_FRAME:AddMessage(line)
  elseif type(print) == "function" then
    print(line)
  end
end

local numberText, numberTextCount = {}, 0
function BL.Thousands(n)
  n = math.floor(Num(n) + 0.5)
  local cached = numberText[n]
  if cached then return cached end
  local sign = n < 0 and "-" or ""
  local s = tostring(math.abs(n))
  local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  local result = sign .. (out:gsub("^,", ""))
  if numberTextCount >= 512 then
    numberText, numberTextCount = {}, 0
  end
  numberText[n] = result
  numberTextCount = numberTextCount + 1
  return result
end

function BL.FormatDuration(sec)
  sec = math.max(0, math.floor(Num(sec)))
  local h, m, s = math.floor(sec / 3600), math.floor(sec % 3600 / 60), sec % 60
  if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
  return string.format("%02d:%02d", m, s)
end

-- Turn a global format string ("%s dies, honorable kill Rank: %s (%d Honor Points)")
-- into a Lua pattern that captures %s / %d in order.
local function FormatToPattern(fmt)
  if type(fmt) ~= "string" or fmt == "" then return nil end
  local parts, captures = {}, {}
  local i = 1
  while i <= #fmt do
    local s, e, idx, kind = fmt:find("%%(%d)%$([sd])", i)
    if not s then s, e, kind = fmt:find("%%([sd])", i) idx = nil end
    if not s then
      local rest = fmt:sub(i):gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
      parts[#parts + 1] = rest
      break
    end
    local lit = fmt:sub(i, s - 1):gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
    parts[#parts + 1] = lit
    parts[#parts + 1] = (kind == "d") and "(%-?[%d%.,]+)" or "(.+)"
    captures[#captures + 1] = { pos = idx and tonumber(idx) or (#captures + 1), kind = kind }
    i = e + 1
  end
  return "^" .. table.concat(parts) .. "$", captures
end
BL.FormatToPattern = FormatToPattern

local compiledFormats, compiledCount = {}, 0
local function MatchFormat(fmt, msg)
  local pat, caps
  local compiled = type(fmt) == "string" and compiledFormats[fmt] or nil
  if compiled then
    pat, caps = compiled.pat, compiled.caps
  else
    pat, caps = FormatToPattern(fmt)
    if not pat then return nil end
    if compiledCount >= 32 then compiledFormats, compiledCount = {}, 0 end
    compiledFormats[fmt] = { pat = pat, caps = caps }
    compiledCount = compiledCount + 1
  end
  if not pat then return nil end
  local res = { pcall(string.match, msg, pat) }
  if not res[1] or res[2] == nil then return nil end
  local out = {}
  for k, c in ipairs(caps) do
    out[c.pos] = res[k + 1]
  end
  return out
end

local function ToNumber(s)
  if type(s) == "number" then return s end
  if type(s) ~= "string" then return nil end
  -- strip thousands separators (comma, dot or space followed by exactly 3 digits)
  local cleaned = s:gsub("(%d)[,%.' ](%d%d%d)", "%1%2")
  cleaned = cleaned:gsub("(%d)[,%.' ](%d%d%d)", "%1%2")
  return tonumber(cleaned)
end

----------------------------------------------------------------------
-- Database
----------------------------------------------------------------------

local defaults = {
  locked = false,
  collapsed = false,
  autoShow = true,
  showSession = true,
  hideWhenClosed = false,
  honorRateMode = "bg",
  rpRateMode = "bg",
  combatStatsMode = "session",
}

local function AddFactionRep(map, source, multiplier)
  if type(source) ~= "table" then return end
  for faction, amount in pairs(source) do
    local value = Num(map[faction]) + Num(amount) * (multiplier or 1)
    if value == 0 then map[faction] = nil else map[faction] = value end
  end
end

local function CopyFactionRep(map)
  local out = {}
  if type(map) == "table" then
    for faction, amount in pairs(map) do out[faction] = Num(amount) end
  end
  return out
end

local function HistoryFactionRep(h)
  local out = {}
  if type(h) == "table" and type(h.repList) == "table" then
    for _, r in ipairs(h.repList) do
      if type(r) == "table" and r.faction then
        out[r.faction] = Num(out[r.faction]) + Num(r.amount)
      end
    end
  end
  return out
end

local function SumFactionRep(map)
  local total = 0
  for _, v in pairs(map or {}) do total = total + Num(v) end
  return total
end

-- Reconstruct faction totals once for sessions saved before this breakdown existed.
local function MigrateSessionReputation(db)
  local s = db.session
  if type(s.reputation) == "table" then return end
  s.reputation = {}

  local byID = {}
  for _, h in ipairs(db.history) do
    if type(h) == "table" and h.id then byID[h.id] = h end
  end
  if type(db.last) == "table" and db.last.id and not byID[db.last.id] then
    byID[db.last.id] = { rep = 0, repList = {} }
    local total = 0
    for faction, amount in pairs(db.last.rep or {}) do
      table.insert(byID[db.last.id].repList, { faction = faction, amount = amount })
      total = total + Num(amount)
    end
    byID[db.last.id].rep = total
  end

  for _, id in ipairs(db.recordedOrder or {}) do
    local c = db.recordedRuns and db.recordedRuns[id]
    local h = byID[id]
    if type(c) == "table" and h then
      local factions = HistoryFactionRep(h)
      if Num(c.rep) == SumFactionRep(factions) then
        c.repFactions = CopyFactionRep(factions)
      end
    end
  end

  local rebuilt = {}
  for i = 1, math.min(Num(s.bgs), #db.history) do
    local h = db.history[i]
    if type(h) == "table" then
      local c = h.id and db.recordedRuns and db.recordedRuns[h.id]
      if type(c) == "table" then
        if Num(c.sessionSeq) == Num(s.seq) and c.repFactions then
          AddFactionRep(rebuilt, c.repFactions)
        end
      else
        AddFactionRep(rebuilt, HistoryFactionRep(h))
      end
    end
  end

  -- Only attribute old reputation to factions when the reconstructed total agrees.
  if SumFactionRep(rebuilt) == Num(s.rep) then
    s.reputation = rebuilt
  else
    -- Try the recorded ledger directly, which also covers runs no longer in history.
    local ledger = {}
    for _, id in ipairs(db.recordedOrder or {}) do
      local c = db.recordedRuns and db.recordedRuns[id]
      if type(c) == "table" and Num(c.sessionSeq) == Num(s.seq) and c.repFactions then
        AddFactionRep(ledger, c.repFactions)
      end
    end
    if SumFactionRep(ledger) == Num(s.rep) then s.reputation = ledger end
  end
end

local function InitDB()
  if type(BattleLedgerDB) ~= "table" then BattleLedgerDB = {} end
  local db = BattleLedgerDB
  for k, v in pairs(defaults) do
    if db[k] == nil then db[k] = v end
  end
  if type(db.history) ~= "table" then db.history = {} end
  -- Normal saves already keep 25 matches. Only unusually large loaded histories
  -- are trimmed here; histories of up to 500 entries remain untouched on load.
  while #db.history > 500 do table.remove(db.history) end
  if type(db.session) ~= "table" then db.session = { bgs = 0, wins = 0, losses = 0, honor = 0, rep = 0 } end
  for _, k in ipairs({ "bgs", "wins", "losses", "honor", "rep", "rp", "outsideRP" }) do
    db.session[k] = Num(db.session[k])
  end
  if db.honorRateMode ~= "session" then db.honorRateMode = "bg" end
  if db.rpRateMode ~= "session" then db.rpRateMode = "bg" end
  if db.combatStatsMode ~= "match" then db.combatStatsMode = "session" end
  if type(db.rankTrack) ~= "table" then db.rankTrack = {} end
  if type(db.recordedRuns) ~= "table" then db.recordedRuns = {} end
  if type(db.recordedOrder) ~= "table" then db.recordedOrder = {} end
  -- Older sessions had no timer. Estimate their start from the saved runs.
  if type(db.session.startedAt) ~= "number" and db.session.bgs > 0 then
    local now = WallClock()
    local idx = math.min(db.session.bgs, #db.history)
    local h = db.history[idx]
    local start = now
    if type(h) == "table" and type(h.date) == "number" and h.date > 0 then
      start = math.min(now, h.date - Num(h.elapsed))
    end
    db.session.startedAt = start
  end
  MigrateSessionReputation(db)
  BL.InitSessionActivity(db)
  BL.db = db
  return db
end
BL.InitDB = InitDB

----------------------------------------------------------------------
-- State
----------------------------------------------------------------------

BL.state = {
  run = nil,          -- active or last run shown
  inBG = false,
  test = false,
  leftAt = nil,
  lastScoreRequest = -1000,
  scoreRequested = false,
}

local function PlayerName()
  local name = SafeCall(UnitName, "player")
  return type(name) == "string" and name or nil
end

local function PlayerFactionIndex()
  local f = SafeCall(UnitFactionGroup, "player")
  if f == "Horde" then return 0 end
  if f == "Alliance" then return 1 end
  return nil
end

function BL.IsInBattleground()
  local inInstance, instanceType = SafeCall(IsInInstance)
  if inInstance and instanceType == "pvp" then return true end
  return false
end

local function InstanceID()
  if type(GetInstanceInfo) == "function" then
    local res = { pcall(GetInstanceInfo) }
    if res[1] and type(res[9]) == "number" then return res[9] end
  end
  local id = SafeCall(GetInstanceID)
  if type(id) == "number" then return id end
  return nil
end

local function BGName()
  if BL.IsInBattleground() then
    local name, kind = SafeCall(GetInstanceInfo)
    if kind == "pvp" and type(name) == "string" and name ~= "" then return name end
  end
  local n = SafeCall(GetRealZoneText)
  if type(n) ~= "string" or n == "" then n = SafeCall(GetZoneText) end
  if type(n) ~= "string" or n == "" then n = "Battleground" end
  return n
end

local function SameBG(run)
  if not run then return false end
  local id = InstanceID()
  if run.instanceID and id then return run.instanceID == id end
  local name = BGName()
  return run.name == name or run.name == "Battleground" or name == "Battleground"
end

local function EnsureRunID(run)
  if run.id then return run.id end
  local db = BL.db
  if db then
    db.runSeq = Num(db.runSeq) + 1
    run.id = tostring(WallClock()) .. "-" .. tostring(db.runSeq)
  else
    run.id = tostring(WallClock()) .. "-" .. tostring(Now())
  end
  return run.id
end

local function SessionHK()
  local hk = SafeCall(GetPVPSessionStats)
  if type(issecretvalue) == "function" and issecretvalue(hk) then return nil end
  return tonumber(hk)
end

local function InstanceRuntime()
  -- milliseconds since the battleground started (Classic API)
  local ms = SafeCall(GetBattlefieldInstanceRunTime)
  ms = tonumber(ms)
  if ms and ms > 0 then return ms / 1000 end
  return nil
end

local function NewRun(name)
  local t = Now()
  return {
    name = name or BGName(),
    startedAt = t,
    elapsed = 0,
    baseElapsed = 0,
    baseAt = t,
    honorChat = 0,
    honorBoard = nil,
    honorSess = 0,
    honorSessBase = nil,
    hkBoard = nil, kbBoard = nil, deathsBoard = nil,
    hkSessBase = SessionHK(),
    hkSess = 0,
    deathsLocal = 0,
    rep = {},
    repOrder = {},
    active = true,
    ended = false,
    result = nil,
    winner = nil,
    saved = false,
    wallStart = WallClock(),
  }
end

----------------------------------------------------------------------
-- Derived values
----------------------------------------------------------------------

function BL.RunElapsed(run)
  if not run then return 0 end
  if not run.active then return Num(run.elapsed) end
  return math.max(0, Num(run.baseElapsed) + (Now() - Num(run.baseAt)))
end

function BL.RunHonor(run)
  if not run then return 0 end
  return math.max(Num(run.honorChat), Num(run.honorBoard), Num(run.honorSess))
end

function BL.RunHK(run)
  if not run then return 0 end
  if run.hkBoard ~= nil then return Num(run.hkBoard) end
  return Num(run.hkSess)
end

function BL.RunKB(run)
  return run and Num(run.kbBoard) or 0
end

function BL.RunDeaths(run)
  if not run then return 0 end
  if run.deathsBoard ~= nil then return Num(run.deathsBoard) end
  return Num(run.deathsLocal)
end

function BL.RunRepTotal(run)
  if not run or type(run.rep) ~= "table" then return 0 end
  local total = 0
  for _, v in pairs(run.rep) do total = total + Num(v) end
  return total
end

function BL.RunRepList(run)
  local list = {}
  if not run or type(run.repOrder) ~= "table" then return list end
  for _, faction in ipairs(run.repOrder) do
    list[#list + 1] = { faction = faction, amount = Num(run.rep[faction]) }
  end
  return list
end

function BL.HonorPerHour(run)
  local e = BL.RunElapsed(run)
  if e < 30 then return nil end
  return BL.RunHonor(run) * 3600 / e
end

function BL.RepPerHour(run)
  local e = BL.RunElapsed(run)
  if e < 30 then return nil end
  return BL.RunRepTotal(run) * 3600 / e
end

----------------------------------------------------------------------
-- Session time and WoW: Forever Rank Points
----------------------------------------------------------------------

-- Forever stores PvP rank progression in major faction 2800.
-- Total = points required to reach the current rank + progress within that rank.
local RANK_FACTION = 2800

local function PlainRank(v)
  if type(issecretvalue) == "function" and issecretvalue(v) then return nil end
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return nil end
  return v
end

local function CharacterKey()
  local guid = SafeCall(UnitGUID, "player")
  if type(issecretvalue) == "function" and issecretvalue(guid) then guid = nil end
  if type(guid) == "string" and guid ~= "" then return guid end
  local realm = SafeCall(GetRealmName)
  if type(issecretvalue) == "function" and issecretvalue(realm) then realm = nil end
  return tostring(PlayerName() or "player") .. "-" .. tostring(type(realm) == "string" and realm or "")
end

function BL.ReadRankPoints()
  local mf = C_MajorFactions
  if type(mf) ~= "table" or type(mf.GetMajorFactionProgressionInfo) ~= "function" then return nil end
  local info = SafeCall(mf.GetMajorFactionProgressionInfo, RANK_FACTION)
  if type(info) ~= "table" then return nil end
  local level = PlainRank(info.renownLevel)
  local earned = PlainRank(info.renownReputationEarned)
  if not level or level < 0 then return nil end
  if earned == nil then
    -- Do not turn a temporarily restricted value into a false zero.
    if info.renownReputationEarned ~= nil then return nil end
    earned = 0
  end
  local base = 0
  if level > 0 then
    base = PlainRank(SafeCall(mf.GetTotalReputationForRenownLevel, RANK_FACTION, level))
    if base == nil then return nil end
  end
  return base + earned, level, earned, PlainRank(info.renownLevelThreshold)
end
BL.RANK_FACTION = RANK_FACTION

local function NewSession()
  return { bgs = 0, wins = 0, losses = 0, honor = 0, rep = 0, reputation = {}, rp = 0, outsideRP = 0 }
end

local function EnsureSessionStarted()
  local db = BL.db
  if db and type(db.session.startedAt) ~= "number" then
    db.session.startedAt = WallClock()
    db.session.lastActivity = WallClock()
    db.session.autoCleared = nil
  end
end

function BL.PollRankPoints()
  local db = BL.db
  if not db then return false end
  local st = BL.state
  local total, level = BL.ReadRankPoints()
  st.rankAvailable = total ~= nil
  if total == nil then return false end
  local key = CharacterKey()
  local prev = db.rankTrack[key]
  local previousTotal, previousWasTable
  if type(prev) == "table" then
    previousWasTable = true
    previousTotal = prev.total
    prev.total, prev.level = total, level
  else
    db.rankTrack[key] = { total = total, level = level }
  end
  local run = st.run
  local attributable = run and not run.saved and not run.test and
    (st.inBG or st.leftAt ~= nil) and (not run.character or run.character == key)

  if attributable then run.rpTracked = true end
  if not previousWasTable or type(previousTotal) ~= "number" then return false end
  local delta = total - previousTotal
  -- A decrease (for example a season reset) only rebases the tracker.
  if delta <= 0 then return false end

  if attributable then
    run.rp = Num(run.rp) + delta
  elseif type(db.session.startedAt) == "number" then
    db.session.rp = Num(db.session.rp) + delta
    db.session.outsideRP = Num(db.session.outsideRP) + delta
  end
  return true
end

function BL.RunRP(run)
  return run and Num(run.rp) or 0
end

function BL.RPPerHour(run)
  local e = BL.RunElapsed(run)
  if e < 30 then return nil end
  return BL.RunRP(run) * 3600 / e
end

function BL.SessionElapsed()
  local db = BL.db
  local start = db and db.session and db.session.startedAt
  if type(start) ~= "number" then return 0 end
  return math.max(0, WallClock() - start)
end

local function Contribution(run, kind)
  if kind == "rp" then return math.max(0, BL.RunRP(run) - Num(run.sessionRPBase)) end
  if kind == "rep" then return BL.RunRepTotal(run) - Num(run.sessionRepBase) end
  return math.max(0, BL.RunHonor(run) - Num(run.sessionHonorBase))
end

-- Live totals include the current Battleground before it is saved to history.
-- A resumed, previously recorded run only adds what changed since it was recorded.
local function LiveContribution(run, kind)
  local c = Contribution(run, kind)
  if run.recorded then
    local db = BL.db
    local previous = db and run.id and db.recordedRuns[run.id]
    if type(previous) ~= "table" or Num(previous.sessionSeq) ~= Num(db.session.seq) then return 0 end
    return c - Num(previous[kind])
  end
  return c
end

function BL.SessionTotals()
  local db = BL.db
  local s = db and db.session or NewSession()
  local honor, rp = Num(s.honor), Num(s.rp)
  local run = BL.state.run
  if run and not run.saved and not run.test then
    honor = honor + LiveContribution(run, "honor")
    rp = rp + LiveContribution(run, "rp")
  end
  return honor, rp
end

function BL.SessionHonorPerHour()
  local e = BL.SessionElapsed()
  if e < 30 then return nil end
  local honor = BL.SessionTotals()
  return honor * 3600 / e
end

function BL.SessionRPPerHour()
  local e = BL.SessionElapsed()
  if e < 30 then return nil end
  local _, rp = BL.SessionTotals()
  return rp * 3600 / e
end

function BL.SampleSession()
  return {
    bgs = 3, wins = 2, losses = 1, honor = 4820, rep = 850, rp = 325,
    outsideRP = 0, elapsed = 3600,
    reputation = { ["Silverwing Sentinels"] = 610, ["Stormpike Guard"] = 240 },
  }
end

function BL.ToggleRate(kind)
  local db = BL.db or InitDB()
  local key = kind == "rp" and "rpRateMode" or "honorRateMode"
  db[key] = db[key] == "session" and "bg" or "session"
  BL.RefreshUI()
end

do
-- Session totals for HK, KB and Deaths. Existing sessions are rebuilt once
-- from the matches still available in history.
local function N(v) return tonumber(v) or 0 end

local function CombatContribution(run)
  local hk = math.max(0, BL.RunHK(run) - N(run.sessionHKBase))
  local kb = math.max(0, BL.RunKB(run) - N(run.sessionKBBase))
  local deaths = math.max(0, BL.RunDeaths(run) - N(run.sessionDeathsBase))
  return hk, kb, deaths
end

local function EnsureCombat(db)
  local s = db.session
  if type(s.combat) == "table" then return s.combat end
  local c = { hk = 0, kb = 0, deaths = 0, kbKnown = false }
  local history = {}
  for _, h in ipairs(db.history or {}) do
    if type(h) == "table" and h.id then history[h.id] = h end
  end
  for _, id in ipairs(db.recordedOrder or {}) do
    local r = db.recordedRuns and db.recordedRuns[id]
    if type(r) == "table" and N(r.sessionSeq) == N(s.seq) then
      local h = history[id]
      local last = db.last
      local source, isRun = h, false
      if type(last) == "table" and last.id == id then source, isRun = last, true end
      if type(db.active) == "table" and db.active.id == id then source, isRun = db.active, true end
      if source then
        local hk, kb, deaths, known
        if isRun then
          hk, kb, deaths = CombatContribution(source)
          known = source.kbBoard ~= nil
        else
          hk, kb, deaths = N(h.hk), N(h.kb), N(h.deaths)
          known = h.kbBoardSeen == true or N(h.kb) > 0
        end
        r.hk, r.kb, r.deaths, r.kbKnown = hk, kb, deaths, known
        c.hk, c.kb, c.deaths = c.hk + hk, c.kb + kb, c.deaths + deaths
        c.kbKnown = c.kbKnown or known
      end
    end
  end
  s.combat = c
  return c
end
BL.EnsureCombat = EnsureCombat

function BL.SessionCombat()
  local db = BL.db
  if not db then return 0, 0, 0, false end
  local c = EnsureCombat(db)
  local hk, kb, deaths, known = N(c.hk), N(c.kb), N(c.deaths), c.kbKnown == true
  local run = BL.state.run
  if run and not run.saved and not run.test then
    local rh, rk, rd = CombatContribution(run)
    if run.recorded then
      local previous = run.id and db.recordedRuns[run.id]
      if type(previous) == "table" and N(previous.sessionSeq) == N(db.session.seq) then
        hk = hk + rh - N(previous.hk)
        kb = kb + rk - N(previous.kb)
        deaths = deaths + rd - N(previous.deaths)
        known = known or run.kbBoard ~= nil
      end
    elseif not run.sessionExcluded then
      hk, kb, deaths = hk + rh, kb + rk, deaths + rd
      known = known or run.kbBoard ~= nil
    end
  end
  return math.max(0, hk), math.max(0, kb), math.max(0, deaths), known
end

function BL.SessionKBIsCurrentRun()
  local db = BL.db
  local run = BL.state.run
  if not db or not run or run.test then return false end
  if run.sessionExcluded or (tonumber(run.sessionKBBase) or 0) ~= 0 then return false end
  local c = EnsureCombat(db)
  if run.saved or run.recorded then
    local r = run.id and db.recordedRuns[run.id]
    if type(r) ~= "table" or N(r.sessionSeq) ~= N(db.session.seq) then return false end
    return N(c.kb) == N(r.kb) and (tonumber(db.session.bgs) or 0) == 1
  end
  return N(c.kb) == 0 and (tonumber(db.session.bgs) or 0) == 0
end

function BL.ToggleCombatStats()
  local db = BL.db or InitDB()
  db.combatStatsMode = db.combatStatsMode == "match" and "session" or "match"
  BL.RefreshUI()
end

-- These are called only when a match is saved or its final score changes.
BL.RecordCombat = function(db, run, contribution, previous)
  local c = EnsureCombat(db)
  local hk, kb, deaths = CombatContribution(run)
  contribution.hk, contribution.kb, contribution.deaths = hk, kb, deaths
  contribution.kbKnown = run.kbBoard ~= nil
  if N(contribution.sessionSeq) ~= N(db.session.seq) then return end
  if previous then
    if type(previous) ~= "table" or N(previous.sessionSeq) ~= N(db.session.seq) then return end
    hk = hk - N(previous.hk)
    kb = kb - N(previous.kb)
    deaths = deaths - N(previous.deaths)
  end
  c.hk = math.max(0, N(c.hk) + hk)
  c.kb = math.max(0, N(c.kb) + kb)
  c.deaths = math.max(0, N(c.deaths) + deaths)
  c.kbKnown = c.kbKnown or contribution.kbKnown
end

BL.UpdateLateCombat = function(db, run)
  local c = EnsureCombat(db)
  local previous = run.id and db.recordedRuns[run.id]
  if type(previous) ~= "table" or N(previous.sessionSeq) ~= N(db.session.seq) then return end
  local hk, kb, deaths = CombatContribution(run)
  c.hk = math.max(0, N(c.hk) + hk - N(previous.hk))
  c.kb = math.max(0, N(c.kb) + kb - N(previous.kb))
  c.deaths = math.max(0, N(c.deaths) + deaths - N(previous.deaths))
  previous.hk, previous.kb, previous.deaths = hk, kb, deaths
  previous.kbKnown = run.kbBoard ~= nil
  c.kbKnown = c.kbKnown or previous.kbKnown
end

BL.CombatContribution = CombatContribution
end

local function ResetSession()
  local db = BL.db or InitDB()
  BL.PollRankPoints()
  db.sessionSeq = Num(db.sessionSeq) + 1
  db.session = NewSession()
  db.session.seq = db.sessionSeq
  local run = BL.state.run
  if run and not run.saved then
    -- Only gains after this reset belong to the new session.
    run.sessionHKBase = BL.RunHK(run)
    run.sessionKBBase = BL.RunKB(run)
    run.sessionDeathsBase = BL.RunDeaths(run)
    run.sessionHonorBase = BL.RunHonor(run)
    run.sessionRPBase = BL.RunRP(run)
    run.sessionRepBase = BL.RunRepTotal(run)
    run.sessionRepFactionBase = CopyFactionRep(run.rep)
    if BL.state.inBG then
      db.session.startedAt = WallClock()
      db.session.lastActivity = WallClock()
    end
  end
end

-- Derive the last activity for sessions saved before automatic resets existed.
function BL.InitSessionActivity(db)
  local s = db.session
  if type(s.startedAt) ~= "number" or type(s.lastActivity) == "number" then return end
  local last = s.startedAt
  local function consider(v)
    if type(v) == "number" and v == v and v > last then last = v end
  end
  for _, h in ipairs(db.history or {}) do
    if type(h) == "table" then consider(h.date) end
  end
  if type(db.last) == "table" then consider(db.last.savedWall) consider(db.last.wallSaved) end
  if type(db.active) == "table" then consider(db.active.wallSaved) end
  s.lastActivity = last
end

local function BaseSessionRun(run)
  run.sessionHKBase = BL.RunHK(run)
  run.sessionKBBase = BL.RunKB(run)
  run.sessionDeathsBase = BL.RunDeaths(run)
  run.sessionHonorBase = BL.RunHonor(run)
  run.sessionRPBase = BL.RunRP(run)
  run.sessionRepBase = BL.RunRepTotal(run)
  run.sessionRepFactionBase = CopyFactionRep(run.rep)
  run.sessionExcluded = nil
end

function BL.TouchSession()
  local db = BL.db
  if db and type(db.session.startedAt) == "number" then
    db.session.lastActivity = WallClock()
    db.session.autoCleared = nil
  end
end

function BL.IsBattleGroundQueued()
  if type(GetBattlefieldStatus) ~= "function" then return false end
  local maxID = 3
  local n = SafeCall(GetMaxBattlefieldID)
  if type(issecretvalue) == "function" and issecretvalue(n) then n = nil end
  if type(n) == "number" and n > maxID then maxID = n end
  for i = 1, maxID do
    local status = SafeCall(GetBattlefieldStatus, i)
    if type(issecretvalue) == "function" and issecretvalue(status) then status = nil end
    if status == "queued" or status == "confirm" then return true end
  end
  return false
end

-- Keep history, but do not carry an earlier unfinished match into the new session.
function BL.AutoResetSession(freshLogin)
  local db = BL.db or InitDB()
  local st = BL.state
  local run = st.run
  local current = st.inBG and run and run.active and not run.saved and not run.test and run or nil

  BL.PollRankPoints()
  db.sessionSeq = Num(db.sessionSeq) + 1
  db.session = NewSession()
  db.session.seq = db.sessionSeq

  if current then
    if not (freshLogin and st.newRunBeforeEntry == current) then
      BaseSessionRun(current)
    end
  end
  local function exclude(old)
    if type(old) == "table" and old ~= current and not old.saved and not old.test then
      old.sessionExcluded = true
    end
  end
  exclude(st.run)
  exclude(db.active)
  exclude(st.pendingLogin)

  if st.inBG and run and not run.active then
    -- Still viewing a finished match: start the timer with the next Battleground.
    db.session.autoCleared = true
  elseif st.inBG then
    local start = WallClock()
    if freshLogin and current and st.newRunBeforeEntry == current
       and type(current.wallStart) == "number" and current.wallStart <= start then
      start = current.wallStart
    end
    db.session.startedAt = start
    BL.TouchSession()
  else
    db.session.autoCleared = true
  end
end

function BL.CheckSessionExpiry(ignoreCurrentBG)
  local db = BL.db
  if not db or type(db.session) ~= "table" then return false end
  local s = db.session
  if type(s.startedAt) ~= "number" then return false end
  BL.InitSessionActivity(db)
  local now = WallClock()
  local last = s.lastActivity
  if type(last) ~= "number" then return false end
  if now < last then
    s.lastActivity = now
    return false
  end
  if now - last < SESSION_IDLE_TIMEOUT then return false end
  if not ignoreCurrentBG and BL.state.inBG and BL.IsInBattleground() then
    local run = BL.state.run
    if not run or run.active then return false end
  end
  BL.AutoResetSession(false)
  return true
end

function BL.UpdateSessionActivity()
  local db = BL.db
  if not db then return end
  if type(db.session.startedAt) ~= "number" then return end
  local st = BL.state
  BL.CheckSessionExpiry(false)
  if st.inBG and BL.IsInBattleground() then
    local run = st.run
    if not run or run.active then BL.TouchSession() end
  elseif BL.IsBattleGroundQueued() then
    BL.TouchSession()
  end
end

function BL.SessionReputation()
  local db = BL.db
  local rep = db and Num(db.session.rep) or 0
  local run = BL.state.run
  if run and not run.saved and not run.test then
    rep = rep + LiveContribution(run, "rep")
  end
  return rep
end

local function RunFactionContribution(run)
  local out = CopyFactionRep(run.rep)
  AddFactionRep(out, run.sessionRepFactionBase, -1)
  return out
end

function BL.ActiveRepFaction(run)
  if not run or type(run.rep) ~= "table" then return nil, 0 end
  local faction = run.lastRepFaction
  if not faction or run.rep[faction] == nil then
    faction = nil
    if type(run.repOrder) == "table" then
      for i = #run.repOrder, 1, -1 do
        local f = run.repOrder[i]
        if run.rep[f] ~= nil then faction = f break end
      end
    end
  end
  if not faction then return nil, 0 end
  return faction, Num(run.rep[faction])
end

local CompareReputation = function(a, b)
    if a.amount ~= b.amount then return a.amount > b.amount end
    return tostring(a.faction) < tostring(b.faction)
  end

function BL.SessionReputationBreakdown(sample)
  local db = BL.db
  local map, total = {}, 0
  if sample then
    map = CopyFactionRep(BL.SampleSession().reputation)
    total = BL.SampleSession().rep
  elseif db then
    map = CopyFactionRep(db.session.reputation)
    total = BL.SessionReputation()
    local run = BL.state.run
    if run and not run.saved and not run.test then
      if not run.recorded then
        -- A legacy run reset mid-session has no per-faction baseline.
        if run.sessionRepFactionBase or not run.sessionRepBase then
          AddFactionRep(map, RunFactionContribution(run))
        end
      elseif run.id then
        local previous = db.recordedRuns[run.id]
        if type(previous) == "table" and Num(previous.sessionSeq) == Num(db.session.seq) then
          if previous.repFactions and (run.sessionRepFactionBase or not run.sessionRepBase) then
            AddFactionRep(map, RunFactionContribution(run))
            AddFactionRep(map, previous.repFactions, -1)
          end
        end
      end
    end
  end
  local list = {}
  for faction, amount in pairs(map) do
    if Num(amount) ~= 0 then list[#list + 1] = { faction = faction, amount = Num(amount) } end
  end
  table.sort(list, CompareReputation)
  return list, total, total - SumFactionRep(map)
end

-- The run the window should display (test run wins while previewing).
function BL.DisplayRun()
  if BL.state.test and BL.testRun then return BL.testRun end
  return BL.state.run or (BL.db and BL.db.last) or nil
end

----------------------------------------------------------------------
-- Scoreboard
----------------------------------------------------------------------

local function ScoreValue(v)
  if type(issecretvalue) == "function" and issecretvalue(v) then return nil end
  return v
end

local function ScoreNumber(v)
  v = ScoreValue(v)
  if type(v) ~= "number" and type(v) ~= "string" then return nil end
  local n = tonumber(v)
  if not n or n ~= n or n < 0 or n == math.huge then return nil end
  return n
end

local function NormalizeRealm(v)
  v = ScoreValue(v)
  if type(v) ~= "string" then return nil end
  v = v:gsub("%s", "")
  if v == "" then return nil end
  return v:lower()
end

-- Forever characters have a first name and a surname, joined by a space on
-- the scoreboard. Older clients append a realm after a hyphen.
local function ScoreNamePriority(scoreName, player, second)
  scoreName = ScoreValue(scoreName)
  if type(scoreName) ~= "string" or type(player) ~= "string" or player == "" then return 0 end

  local realm = NormalizeRealm(SafeCall(GetNormalizedRealmName))
             or NormalizeRealm(SafeCall(GetRealmName))
  local forever = (WOW_PROJECT_CAMELOT ~= nil and WOW_PROJECT_ID == WOW_PROJECT_CAMELOT)
  if not forever and type(C_NameUtil) == "table"
     and type(C_NameUtil.ReplaceSurnameSeparatorWithLinkSeparator) == "function" then
    local buildRealm = NormalizeRealm(second)
    forever = buildRealm ~= nil and buildRealm ~= realm
  end

  if type(second) == "string" and second ~= "" then
    local full = player .. " " .. second
    if scoreName == full then return 2 end
    local firstBase, secondBase = full, player .. "-" .. second
    for index = 1, 2 do
      local base = index == 1 and firstBase or secondBase
      if base == player .. "-" .. second and scoreName == base then return 2 end
      if scoreName:sub(1, #base + 1) == base .. "-" then
        local suffix = NormalizeRealm(scoreName:sub(#base + 2))
        if suffix and (suffix == realm or (realm == nil and forever)) then return 2 end
      end
    end
    if scoreName == player then return 1 end
  end

  if scoreName == player then return 2 end
  if not forever then
    if scoreName:sub(1, #player + 1) == player .. "-" then return 1 end
  elseif (type(second) ~= "string" or second == "") and realm then
    if scoreName:sub(1, #player + 1) == player .. "-"
       and NormalizeRealm(scoreName:sub(#player + 2)) == realm then return 2 end
  end
  return 0
end

local modernRows = { {}, {}, {}, {}, {} }
-- Restricted values are kept only for display and are never saved or calculated with.
local kbDisplay = {}
function BL.RestrictedKBDisplay(run)
  if run and kbDisplay.run == run and kbDisplay.active then
    return true, kbDisplay.value
  end
  return false, nil
end
function BL.ClearRestrictedKBDisplay()
  kbDisplay.run, kbDisplay.value, kbDisplay.active = nil, nil, false
end

local function ModernScore(info, scratch)
  info = ScoreValue(info)
  if type(info) ~= "table" then return nil end
  if type(canaccesstable) == "function" and not canaccesstable(info) then return nil end
  local row = scratch
  row.name = ScoreValue(info.name)
  row.guid = ScoreValue(info.guid)
  row.kb = ScoreNumber(info.killingBlows)
  row.hk = ScoreNumber(info.honorableKills)
  row.deaths = ScoreNumber(info.deaths)
  row.honor = ScoreNumber(info.honorGained)
  row.secretKB, row.hasSecretKB = nil, false
  if row.kb == nil then
    local raw = info.killingBlows
    if type(issecretvalue) == "function" and issecretvalue(raw) and type(raw) == "number" then
      row.secretKB, row.hasSecretKB = raw, true
    end
  end
  if row.kb == nil and row.hk == nil and row.deaths == nil and row.honor == nil
     and not row.hasSecretKB then return nil end
  return row
end

local mergedScore = {}
local SCORE_FIELDS = { "kb", "hk", "deaths", "honor" }
function BL.ReadScoreboard()
  local st = BL.state
  local run = st.run
  if not run or run.test then return false end

  -- Accept a late final score only while still inside the same Battleground.
  local late = false
  if run.saved then
    if st.inBG and BL.IsInBattleground() and BL.db and BL.db.last == run
       and run.ended and SameBG(run) then
      late = true
    else
      return false
    end
  end

  local n = ScoreNumber(SafeCall(GetNumBattlefieldScores)) or 0
  local player, second = SafeCall(UnitName, "player")
  player, second = ScoreValue(player), ScoreValue(second)
  if type(player) ~= "string" then player = nil end
  local guid = ScoreValue(SafeCall(UnitGUID, "player"))
  if type(guid) ~= "string" or guid == "" then guid = nil end
  if run.character and guid and run.character:match("^Player%-") and run.character ~= guid then
    return false
  end

  local modern, legacy
  modernRows.direct = false
  local pvp = type(C_PvP) == "table" and C_PvP or nil
  if pvp then
    if guid then
      local direct = ModernScore(SafeCall(pvp.GetScoreInfoByPlayerGuid, guid), modernRows[1])
      -- The GUID field itself can be restricted during an active match;
      -- a successful lookup by the player's GUID still identifies the row.
      if direct and (direct.guid == nil or direct.guid == guid) then
        modern = direct
        modernRows.direct = true
      end
    end
    if not modern and type(pvp.GetScoreInfo) == "function" then
      local best = 0
      for i = 1, n do
        local scratch = modern == modernRows[1] and modernRows[2] or modernRows[1]
        local row = ModernScore(SafeCall(pvp.GetScoreInfo, i), scratch)
        if row then
          local priority = 0
          if guid and type(row.guid) == "string" and row.guid ~= "" then
            if row.guid == guid then priority = 3 end
          else
            priority = ScoreNamePriority(row.name, player, second)
          end
          if priority > best then modern, best = row, priority end
          if best == 3 then break end
        end
      end
    end
  end

  -- Blizzard draws its scoreboard from the indexed rows. Use the same player's
  -- indexed row to fill values missing from the direct GUID lookup.
  if modern and (modern.kb == nil or modern.hk == nil or modern.deaths == nil)
     and type(pvp.GetScoreInfo) == "function" and modernRows.direct then
    local best = 0
    local found = modernRows[5]
    for i = 1, n do
      local row = ModernScore(SafeCall(pvp.GetScoreInfo, i), modernRows[4])
      if row then
        local priority
        if guid and type(row.guid) == "string" and row.guid ~= "" then
          priority = row.guid == guid and 3 or 0
        else
          priority = ScoreNamePriority(row.name, player, second)
        end
        if priority > best then
          best = priority
          found.kb, found.hk, found.deaths, found.honor = row.kb, row.hk, row.deaths, row.honor
          found.secretKB, found.hasSecretKB = row.secretKB, row.hasSecretKB
        end
      end
      if best == 3 then break end
    end
    if best > 0 then
      for _, key in ipairs(SCORE_FIELDS) do
        if modern[key] == nil and found[key] ~= nil then modern[key] = found[key] end
      end
      if modern.kb ~= nil then
        modern.secretKB, modern.hasSecretKB = nil, false
      elseif not modern.hasSecretKB and found.hasSecretKB then
        modern.secretKB, modern.hasSecretKB = found.secretKB, true
      end
    end
  end

  if (not modern or modern.kb == nil or modern.deaths == nil or modern.hk == nil or modern.honor == nil)
     and type(GetBattlefieldScore) == "function" then
    local best = 0
    local row = modernRows[3]
    for i = 1, n do
      local ok, name, kb, hk, deaths, honor = pcall(GetBattlefieldScore, i)
      if ok then
        local priority = ScoreNamePriority(name, player, second)
        if priority > best then
          name, kb, hk = ScoreValue(name), ScoreNumber(kb), ScoreNumber(hk)
          deaths, honor = ScoreNumber(deaths), ScoreNumber(honor)
          if kb ~= nil or hk ~= nil or deaths ~= nil or honor ~= nil then
            row.name, row.kb, row.hk, row.deaths, row.honor = name, kb, hk, deaths, honor
            legacy, best = row, priority
          end
        end
      end
      if best == 2 then break end
    end
  end

  if not modern and not legacy then return false end
  local score = mergedScore
  for _, key in ipairs(SCORE_FIELDS) do
    local value = modern and modern[key]
    if value == nil and legacy then value = legacy[key] end
    score[key] = value
  end
  local kb, hk, deaths, honor = score.kb, score.hk, score.deaths, score.honor

  local sg = run.scoreGuard
  if sg then
    -- Still showing the previous battleground's scoreboard: ignore until it changes.
    if Num(honor) == sg.honor and Num(hk) == sg.hk and Num(kb) == sg.kb and Num(deaths) == sg.deaths then
      return false
    end
    run.scoreGuard = nil
  end

  -- A restricted killing blow count can still be shown by a FontString.
  if kb ~= nil then
    if kbDisplay.run ~= nil then BL.ClearRestrictedKBDisplay(); kbDisplay.changed = true end
  elseif modern and modern.hasSecretKB then
    kbDisplay.changed = kbDisplay.changed or kbDisplay.run ~= run or not kbDisplay.active
    kbDisplay.run, kbDisplay.value, kbDisplay.active = run, modern.secretKB, true
  end

  -- The scoreboard is authoritative for honorable kills, killing blows and deaths,
  -- including pets, damage over time and the priest's Spirit of Redemption.
  local oldHonor, oldHK, oldKB, oldDeaths = run.honorBoard, run.hkBoard, run.kbBoard, run.deathsBoard
  if honor ~= nil and not late then run.honorBoard = math.max(Num(run.honorBoard), honor) end
  if hk ~= nil then run.hkBoard = hk end
  if kb ~= nil then run.kbBoard = kb end
  if deaths ~= nil then run.deathsBoard = deaths end
  local seen = run.scoreSeen
  if type(seen) ~= "table" or seen == run.scoreGuard then seen = {}; run.scoreSeen = seen end
  seen.honor, seen.hk, seen.kb, seen.deaths = Num(honor), Num(hk), Num(kb), Num(deaths)

  local historyChanged = false
  if late then
    for _, h in ipairs(BL.db.history or {}) do
      if type(h) == "table" and run.id and h.id == run.id then
        if hk ~= nil and h.hk ~= hk then h.hk = hk; historyChanged = true end
        if kb ~= nil and h.kb ~= kb then h.kb = kb; historyChanged = true end
        if deaths ~= nil and h.deaths ~= deaths then h.deaths = deaths; historyChanged = true end
        break
      end
    end
  end
  if late and (oldHK ~= run.hkBoard or oldKB ~= run.kbBoard or oldDeaths ~= run.deathsBoard) then
    BL.UpdateLateCombat(BL.db, run)
  end
  local displayChanged = kbDisplay.changed
  kbDisplay.changed = false
  if historyChanged or displayChanged or oldHonor ~= run.honorBoard or oldHK ~= run.hkBoard
     or oldKB ~= run.kbBoard or oldDeaths ~= run.deathsBoard then
    BL.RefreshUI()
  end
  return true
end

function BL.RequestScore(force)
  if not BL.state.inBG then return end
  local t = Now()
  if not force and (t - BL.state.lastScoreRequest) < SCORE_INTERVAL then return end
  BL.state.lastScoreRequest = t
  if type(RequestBattlefieldScoreData) == "function" then
    pcall(RequestBattlefieldScoreData)
    BL.state.scoreRequested = true
  elseif type(SetBattlefieldScoreFaction) == "function" then
    -- Classic fallback: asking for "all factions" refreshes the score data.
    pcall(SetBattlefieldScoreFaction, nil)
  end
end

----------------------------------------------------------------------
-- Run lifecycle
----------------------------------------------------------------------

local function PersistActive()
  local db = BL.db
  if not db then return end
  if BL.state.pendingLogin and not BL.state.run then
    db.active = BL.state.pendingLogin
    return
  end
  local run = BL.state.run
  if run and not run.saved and (BL.state.inBG or BL.state.leftAt ~= nil) then
    if run.active then run.elapsed = BL.RunElapsed(run) end
    run.wallSaved = WallClock()
    db.active = run
  elseif not run and not BL.state.zoneChecked and db.active then
    -- Keep the saved run until the first location check after login.
  else
    db.active = nil
  end
end
BL.PersistActive = PersistActive

function BL.StartRun(resumed)
  local st = BL.state
  st.test = false
  BL.CheckSessionExpiry(true)
  -- Attribute any pending rank change before opening a new run.
  if not resumed then BL.PollRankPoints() end
  local finishedAfterClear = type(resumed) == "table" and (resumed.saved or resumed.ended)
    and BL.db and BL.db.session.autoCleared
  if not finishedAfterClear then EnsureSessionStarted() end
  if resumed and type(resumed) == "table" then
    st.run = resumed
    if resumed.sessionExcluded and not resumed.saved and not resumed.ended then
      BaseSessionRun(resumed)
    end
    if resumed.saved then
      -- The completed match was already recorded; only show its existing summary.
      resumed.active = false
    else
      resumed.active = not (resumed.ended and resumed.winner ~= nil)
    end
    resumed.baseElapsed = Num(resumed.elapsed)
    resumed.baseAt = Now()
  else
    if st.run and st.run.active then BL.FinishRun("left") end
    local prev = st.run
    st.run = NewRun(BGName())
    if not st.sessionEntryChecked then st.newRunBeforeEntry = st.run end
    if prev and prev.scoreSeen then
      local seen = prev.scoreSeen
      st.run.scoreGuard = { honor = seen.honor, hk = seen.hk, kb = seen.kb, deaths = seen.deaths }
    end
    local rt = InstanceRuntime()
    if rt and rt < 3 * 3600 then
      st.run.baseElapsed = rt
    end
    if rt then st.run.matchStart = WallClock() - rt end
  end
  st.inBG = true
  if st.run.active then BL.TouchSession() end
  st.leftAt = nil
  st.closedByUser = false
  st.run.interrupted = nil
  st.run.leaving = nil
  EnsureRunID(st.run)
  st.run.instanceID = st.run.instanceID or InstanceID()
  if st.run.name == "Battleground" then st.run.name = BGName() end
  st.run.character = st.run.character or CharacterKey()
  if st.run.rp == nil then st.run.rp = 0 end
  BL.PollRankPoints()
  BL.state.lastScoreRequest = -1000
  BL.RequestScore(true)
  BL.ReadScoreboard()
  PersistActive()
  if BL.db and BL.db.autoShow and BL.ShowWindow then BL.ShowWindow() end
  BL.RefreshUI()
end

local function DetermineResult(run, winner)
  if winner == nil then return nil end
  local mine = PlayerFactionIndex()
  if mine == nil then return nil end
  return (tonumber(winner) == mine) and "W" or "L"
end

local RecoverRecorded

function BL.CheckWinner()
  local run = BL.state.run
  if not run or not run.active then return end
  local winner = SafeCall(GetBattlefieldWinner)
  if winner == nil then return end
  -- The winner can arrive after a reload or a brief loading transition.
  -- Reattach to the already recorded match instead of recording it again.
  if run.recoveryCandidate then
    local candidate = run.recoveryCandidate
    run.recoveryCandidate = nil
    local prev = BL.db and BL.db.last
    if prev and prev.id == candidate and prev.saved and prev.winner ~= nil
       and tonumber(prev.winner) == tonumber(winner)
       and (WallClock() - Num(run.wallStart)) <= LEAVE_GRACE
       and BL.RunHonor(run) == 0 and BL.RunRP(run) == 0 and BL.RunRepTotal(run) == 0
       and not (run.matchStart and prev.matchStart and math.abs(run.matchStart - prev.matchStart) > 10) then
      BL.state.run = prev
      prev.active = false
      if BL.db.active == run then BL.db.active = nil end
      BL.RefreshUI()
      return
    end
  end
  if not run.sessionExcluded then BL.TouchSession() end
  run.winner = tonumber(winner)
  run.result = DetermineResult(run, winner) or run.result
  if not run.ended then
    run.ended = true
    run.elapsed = BL.RunElapsed(run)
    run.active = false
    if BL.state.inBG then run.endRuntime = InstanceRuntime() end
    BL.PollRankPoints()
    BL.RequestScore(true)
    BL.ReadScoreboard()
  end
  BL.RefreshUI()
end

function BL.FinishRun(reason)
  local st = BL.state
  local run = st.run
  if not run or run.test then return end
  if run.saved or run.finalizing then return end
  run.finalizing = true
  if run.active then
    run.elapsed = BL.RunElapsed(run)
    run.active = false
  end
  -- one last scoreboard and rank read if data is still around
  if not run.closingPrevious then
    pcall(BL.ReadScoreboard)
    if BL.state.inBG then BL.PollRankPoints() end
  end
  run.closingPrevious = nil
  run.saved = true
  run.ended = true
  run.finalizing = nil
  run.savedWall = WallClock()
  if not run.result then run.result = "-" end

  local db = BL.db
  if db then
    local id = EnsureRunID(run)
    BL.EnsureCombat(db)
    local previous = db.recordedRuns[id]
    local contribution = {
      result = run.result,
      honor = Contribution(run, "honor"),
      rep = Contribution(run, "rep"),
      repFactions = RunFactionContribution(run),
      rp = Contribution(run, "rp"),
      sessionSeq = Num(db.session.seq),
    }
    local entry = {
      id = id,
      name = run.name,
      result = run.result,
      elapsed = math.floor(Num(run.elapsed)),
      honor = BL.RunHonor(run),
      rp = run.rpTracked and BL.RunRP(run) or nil,
      rep = BL.RunRepTotal(run),
      repList = BL.RunRepList(run),
      hk = BL.RunHK(run),
      kb = BL.RunKB(run),
      deaths = BL.RunDeaths(run),
      date = WallClock(),
      reason = reason,
    }
    local s = db.session
    if previous or run.recorded then
      -- A previously recorded match was resumed after a temporary transition.
      -- Update its existing entry instead of counting another Battleground.
      for i, old in ipairs(db.history) do
        if old.id == id then db.history[i] = entry break end
      end
      if type(previous) == "table" and Num(previous.sessionSeq) == Num(s.seq) then
        if previous.result == "W" then s.wins = math.max(0, s.wins - 1)
        elseif previous.result == "L" then s.losses = math.max(0, s.losses - 1) end
        if run.result == "W" then s.wins = s.wins + 1 elseif run.result == "L" then s.losses = s.losses + 1 end
        s.honor = s.honor + contribution.honor - Num(previous.honor)
        s.rep = s.rep + contribution.rep - Num(previous.rep)
        s.reputation = type(s.reputation) == "table" and s.reputation or {}
        if previous.repFactions then
          AddFactionRep(s.reputation, previous.repFactions, -1)
          AddFactionRep(s.reputation, contribution.repFactions)
        end
        s.rp = Num(s.rp) + contribution.rp - Num(previous.rp)
        db.recordedRuns[id] = contribution
      end
    else
      run.recorded = true
      if run.sessionExcluded then contribution.sessionSeq = -1 end
      db.recordedRuns[id] = contribution
      table.insert(db.recordedOrder, id)
      while #db.recordedOrder > 100 do
        local old = table.remove(db.recordedOrder, 1)
        db.recordedRuns[old] = nil
      end
      table.insert(db.history, 1, entry)
      while #db.history > HISTORY_MAX do table.remove(db.history) end
      if not run.sessionExcluded then
        s.bgs = s.bgs + 1
        if run.result == "W" then s.wins = s.wins + 1 elseif run.result == "L" then s.losses = s.losses + 1 end
        s.honor = s.honor + contribution.honor
        s.rep = s.rep + contribution.rep
        s.reputation = type(s.reputation) == "table" and s.reputation or {}
        if run.sessionRepFactionBase or not run.sessionRepBase then
          AddFactionRep(s.reputation, contribution.repFactions)
        else
          contribution.repFactions = nil
        end
        s.rp = Num(s.rp) + contribution.rp
      end
    end
    BL.RecordCombat(db, run, contribution, previous)
    run.recorded = true
    db.last = run
    if db.active == run or (type(db.active) == "table" and db.active.id == id) then db.active = nil end
  end
  BL.RefreshUI()
end

-- Find a previously recorded match if a loading screen or reload made the
-- client briefly report that the player had left the same Battleground.
RecoverRecorded = function()
  local db = BL.db
  local prev = db and db.last
  if type(prev) ~= "table" or not prev.saved or not SameBG(prev) then return nil end
  if prev.character and prev.character ~= CharacterKey() then return nil end
  local age = WallClock() - Num(prev.savedWall or 0)
  if not prev.savedWall or age < 0 or age > 600 then return nil end

  local rt = InstanceRuntime()
  local runtimeMatch = false
  if rt and type(prev.matchStart) == "number" then
    if math.abs((WallClock() - rt) - prev.matchStart) > 10 then
      -- The client may stop advancing the runtime when the Battleground ends.
      -- Accept the frozen end-of-match value for that same completed match.
      if not (prev.winner ~= nil and type(prev.endRuntime) == "number"
              and math.abs(rt - prev.endRuntime) <= 3) then
        return nil
      end
    end
    runtimeMatch = true
  end
  local winner = SafeCall(GetBattlefieldWinner)
  if prev.winner ~= nil then
    if winner ~= nil and tonumber(winner) == tonumber(prev.winner) then return prev end
    -- Winner data can also arrive late after a reload.
    if winner == nil and runtimeMatch then return prev end
    return nil
  end
  if runtimeMatch then return prev end
  return nil
end

-- Called on zone changes / login.
function BL.CheckZone()
  local st = BL.state
  local db = BL.db
  local inBG = BL.IsInBattleground()
  local firstCheck = not st.zoneChecked
  if db and not (inBG and st.inBG) then
    BL.CheckSessionExpiry(firstCheck)
  end
  st.zoneChecked = true

  -- A restorable run from before /reload can only be unresolved on the first check.
  if firstCheck and not inBG and not st.run and db and type(db.active) == "table" then
    st.pendingLogin = db.active
  end

  if inBG then
    local id = InstanceID()
    local current = st.run
    if st.inBG and current then
      local differentInstance = current.instanceID and id and current.instanceID ~= id
      local winner = SafeCall(GetBattlefieldWinner)
      local sameFinishedMatch = not current.active and current.winner ~= nil and winner ~= nil
        and tonumber(winner) == tonumber(current.winner)
      local differentName = not (current.instanceID and id) and not current.active
        and not SameBG(current) and not sameFinishedMatch
      if not differentInstance and not differentName then
        st.leftAt = nil
        current.instanceID = current.instanceID or id
        if current.name == "Battleground" then current.name = BGName() end
        return
      end
    end

    -- Returned during the short grace period after leaving: keep the same run.
    if not st.inBG and st.leftAt and st.run and not st.run.saved and SameBG(st.run) then
      local previous = st.run
      local rt = InstanceRuntime()
      local consistent = not (rt and previous.matchStart) or math.abs(WallClock() - rt - previous.matchStart) <= 10
      if consistent then
        BL.StartRun(previous)
        return
      end
    end

    -- entering a (new) BG
    if st.run and not st.run.saved then BL.FinishRun("left") end
    st.leftAt = nil
    local resume = nil
    local saved = db and db.active
    if type(saved) ~= "table" then saved = st.pendingLogin end
    if type(saved) == "table" and SameBG(saved) and (not saved.character or saved.character == CharacterKey()) then
      local age = WallClock() - Num(saved.wallSaved)
      if age >= 0 and age <= RELOAD_GRACE then
        if saved.saved or (saved.id and db.recordedRuns[saved.id]) then
          saved.saved = true
          saved.active = false
        end
        resume = saved
      elseif not saved.saved then
        -- Too old to resume: preserve it once in history before starting fresh.
        st.run = saved
        saved.active = false
        saved.closingPrevious = true
        BL.FinishRun("left")
        st.run = nil
      end
    elseif type(saved) == "table" and not saved.saved then
      -- Logged back in on a different Battleground: preserve the earlier run once.
      if not saved.character or saved.character == CharacterKey() then
        st.run = saved
        saved.active = false
        saved.closingPrevious = true
        BL.FinishRun("left")
        st.run = nil
      end
    end
    st.pendingLogin = nil
    if db then db.active = nil end

    local recoveryCandidate = nil
    if not resume then
      local recovered = RecoverRecorded()
      local prev = db and db.last
      if not recovered and type(prev) == "table" and prev.saved and SameBG(prev)
         and prev.winner ~= nil and SafeCall(GetBattlefieldWinner) == nil
         and (not prev.character or prev.character == CharacterKey())
         and prev.savedWall and WallClock() >= prev.savedWall
         and WallClock() - prev.savedWall <= RELOAD_GRACE then
        recoveryCandidate = prev.id
      end
      if recovered then
        resume = recovered
        local winner = SafeCall(GetBattlefieldWinner)
        if recovered.winner == nil then
          -- Continue the same unfinished match; its final save updates the original entry.
          recovered.saved = false
          recovered.ended = false
          recovered.active = true
          recovered.result = nil
        elseif winner ~= nil then
          recovered.active = false
        end
      end
    end
    BL.StartRun(resume)
    if not resume and recoveryCandidate and BL.state.run then
      BL.state.run.recoveryCandidate = recoveryCandidate
    end
  else
    if st.pendingLogin then
      -- Allow the login loading sequence to settle before closing a restored run.
      local pending = st.pendingLogin
      if firstCheck then
        if db then db.active = pending end
      end
    end
    if st.inBG then
      BL.PollRankPoints()
      local leaving = st.run
      if leaving and leaving.active then BL.TouchSession() end
      st.inBG = false
      st.leftAt = Now()
      local run = st.run
      if run and run.active then run.interrupted = true end
      if run and not run.saved then run.leaving = true end
      PersistActive()
      -- finish right away if the result is known, otherwise give the winner a moment to arrive
      if run and (not run.active or run.result) then
        BL.FinishRun("left")
        st.leftAt = nil
        if BL.db then BL.db.active = nil end
        if BL.db and BL.db.hideWhenClosed and BL.HideWindow then BL.HideWindow() end
      end
      BL.RefreshUI()
    end
  end
end

-- periodic housekeeping (called about once per second)
function BL.Tick()
  local st = BL.state
  BL.UpdateSessionActivity()
  if st.pendingLogin and BL.IsInBattleground() then
    BL.CheckZone()
  end
  if st.pendingLogin then
    st.pendingLoginTicks = (st.pendingLoginTicks or 0) + 1
    if st.pendingLoginTicks >= LEAVE_GRACE then
      local pending = st.pendingLogin
      st.pendingLogin = nil
      if not st.run and type(pending) == "table" and not pending.saved then
        st.run = pending
        -- Preserve a delayed result only if this run was already in its leave grace period.
        if pending.leaving then BL.CheckWinner() end
        BL.FinishRun("left")
      end
    end
  end
  if st.inBG then
    local current = st.run
    if not current or current.active then
      EnsureSessionStarted()
      BL.TouchSession()
    elseif not (BL.db and BL.db.session.autoCleared) then
      EnsureSessionStarted()
    end
    if current and not current.matchStart then
      local rt = InstanceRuntime()
      if rt then current.matchStart = WallClock() - rt end
    end
  end
  BL.PollRankPoints()
  if st.inBG then
    BL.CheckWinner()
    local run = st.run
    if run and run.active then
      BL.RequestScore(false)
      -- session HK safety net
      local hk = SessionHK()
      if hk and run.hkSessBase then
        if hk < run.hkSessBase then run.hkSessBase = hk end
        run.hkSess = math.max(Num(run.hkSess), hk - run.hkSessBase)
      end
      -- Read available scores even if no scoreboard update event was received.
      if not run.test and BL.IsInBattleground() then BL.ReadScoreboard() end
    end
    if run and not run.active and not run.test and BL.IsInBattleground() then
      -- The final scoreboard may arrive after the winner is announced.
      BL.RequestScore(false)
      BL.ReadScoreboard()
    end
  elseif st.leftAt then
    if Now() - st.leftAt >= LEAVE_GRACE then
      st.leftAt = nil
      BL.CheckWinner()
      BL.FinishRun("left")
      if BL.db and BL.db.hideWhenClosed and BL.HideWindow then BL.HideWindow() end
    end
  end
  if not st.pendingLogin then PersistActive() end
  if BL.SyncBattleEvents then BL.SyncBattleEvents() end
  BL.RefreshUI()
end

----------------------------------------------------------------------
-- Chat parsing
----------------------------------------------------------------------

function BL.ParseHonorMessage(msg)
  if type(msg) ~= "string" then return 0 end
  for _, fmt in ipairs({ _G.COMBATLOG_HONORGAIN, _G.COMBATLOG_HONORAWARD }) do
    local caps = MatchFormat(fmt, msg)
    if caps then
      for i = #caps, 1, -1 do
        local n = ToNumber(caps[i])
        if n and tostring(caps[i]):match("%d") and not tostring(caps[i]):match("%a%a") then
          return n
        end
      end
    end
  end
  -- English fallback: "(32 Honor Points)" or "awarded 100 honor"
  local n = msg:match("%(([%d%.,]+) Honor") or msg:match("(%d[%d%.,]*) honor")
  return ToNumber(n) or 0
end

function BL.ParseRepMessage(msg)
  if type(msg) ~= "string" then return nil end
  local caps = MatchFormat(_G.FACTION_STANDING_INCREASED, msg)
  if caps and caps[1] and ToNumber(caps[2]) then return caps[1], ToNumber(caps[2]) end
  caps = MatchFormat(_G.FACTION_STANDING_DECREASED, msg)
  if caps and caps[1] and ToNumber(caps[2]) then return caps[1], -ToNumber(caps[2]) end
  local f, n = msg:match("^Reputation with (.+) increased by ([%d%.,]+)%.?$")
  if f then return f, ToNumber(n) or 0 end
  f, n = msg:match("^Reputation with (.+) decreased by ([%d%.,]+)%.?$")
  if f then return f, -(ToNumber(n) or 0) end
  return nil
end

local function AddRep(run, faction, amount)
  if type(faction) ~= "string" or faction == "" or not amount or amount == 0 then return end
  if run.rep[faction] == nil then
    run.repOrder[#run.repOrder + 1] = faction
    run.rep[faction] = 0
  end
  run.rep[faction] = run.rep[faction] + amount
  run.lastRepFaction = faction
end

----------------------------------------------------------------------
-- Events
----------------------------------------------------------------------

local handlers = {}

handlers.ADDON_LOADED = function(name)
  if name ~= ADDON then return end
  InitDB()
end

handlers.PLAYER_LOGIN = function()
  if not BL.db then InitDB() end
  if BL.CreateUI then BL.CreateUI() end
  BL.CheckZone()
  if not BL.state.inBG and BL.db.last and BL.db.autoShow and BL.ShowWindow and BL.db.lastShown then
    BL.ShowWindow()
  end
end

handlers.PLAYER_ENTERING_WORLD = function(isInitialLogin, isReloadingUi)
  if not BL.db then InitDB() end
  local st = BL.state
  BL.CheckZone()
  if not st.sessionEntryChecked then
    st.sessionEntryChecked = true
    if type(issecretvalue) == "function" then
      if issecretvalue(isInitialLogin) then isInitialLogin = nil end
      if issecretvalue(isReloadingUi) then isReloadingUi = nil end
    end
    -- PLAYER_LOGIN also fires after /reload; this event distinguishes a fresh login.
    if isInitialLogin == true and isReloadingUi ~= true then
      BL.AutoResetSession(true)
    else
      BL.CheckSessionExpiry(false)
    end
    st.newRunBeforeEntry = nil
    BL.RefreshUI()
  end
end
handlers.ZONE_CHANGED_NEW_AREA = function() BL.CheckZone() end

handlers.UPDATE_BATTLEFIELD_STATUS = function()
  BL.CheckZone()
  BL.CheckWinner()
  BL.UpdateSessionActivity()
end

handlers.UPDATE_BATTLEFIELD_SCORE = function()
  BL.CheckWinner()
  BL.ReadScoreboard()
end

handlers.PLAYER_LOGOUT = function()
  BL.PollRankPoints()
  BL.UpdateSessionActivity()
  PersistActive()
end

local function RankChanged()
  if not BL.db then return end
  BL.CheckSessionExpiry(false)
  BL.CheckWinner()
  if BL.PollRankPoints() then
    PersistActive()
    BL.RefreshUI()
  end
end
handlers.UPDATE_FACTION = RankChanged
handlers.MAJOR_FACTION_RENOWN_LEVEL_CHANGED = RankChanged

handlers.CHAT_MSG_COMBAT_HONOR_GAIN = function(msg)
  local run = BL.state.run
  if not run or not run.active then return end
  local n = BL.ParseHonorMessage(msg)
  if n and n > 0 then
    run.honorChat = Num(run.honorChat) + n
    BL.RefreshUI()
  end
end

handlers.CHAT_MSG_COMBAT_FACTION_CHANGE = function(msg)
  local run = BL.state.run
  if not run or not run.active then return end
  local faction, amount = BL.ParseRepMessage(msg)
  if faction and amount then
    AddRep(run, faction, amount)
    BL.RefreshUI()
  end
end

handlers.PLAYER_DEAD = function()
  local run = BL.state.run
  if run and run.active and BL.state.inBG then
    run.deathsLocal = Num(run.deathsLocal) + 1
    BL.RefreshUI()
  end
end

BL.handlers = handlers

function BL.OnEvent(event, ...)
  local h = handlers[event]
  if h then h(...) end
end

----------------------------------------------------------------------
-- Slash commands
----------------------------------------------------------------------

local function ResultText(r)
  if r == "W" then return "Win" elseif r == "L" then return "Loss" end
  return "?"
end
BL.ResultText = ResultText

function BL.MakeTestRun()
  local run = NewRun("Warsong Gulch")
  run.active = false
  run.ended = true
  run.elapsed = 11 * 60 + 42
  run.honorBoard = 1284
  run.hkBoard = 14
  run.kbBoard = 5
  run.deathsBoard = 3
  run.result = "W"
  run.rp = 150
  run.rpTracked = true
  run.rep = { ["Silverwing Sentinels"] = 310, ["Stormpike Guard"] = 50 }
  run.repOrder = { "Stormpike Guard", "Silverwing Sentinels" }
  run.lastRepFaction = "Silverwing Sentinels"
  run.test = true
  BL.testRun = run
  return run
end

function BL.Slash(input)
  input = tostring(input or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local cmd = input:lower():match("^(%S*)") or ""
  local db = BL.db or InitDB()
  if cmd == "" then
    if BL.ToggleWindow then BL.ToggleWindow() end
  elseif cmd == "test" then
    if BL.state.test then
      BL.state.test = false
      BL.Print("Test preview off.")
    else
      BL.MakeTestRun()
      BL.state.test = true
      if db.collapsed then db.collapsed = false end
      if BL.ShowWindow then BL.ShowWindow() end
      BL.Print("Showing sample Battleground data. Type /bl test again to leave preview.")
    end
    BL.RefreshUI()
  elseif cmd == "lock" then
    db.locked = not db.locked
    BL.Print(db.locked and "Window locked." or "Window unlocked.")
    BL.RefreshUI()
  elseif cmd == "reset" then
    local what = input:lower():match("^%S+%s+(%S+)")
    if what == "session" then
      ResetSession()
      BL.Print("Session totals reset.")
    elseif what == "history" then
      db.history = {}
      BL.Print("History cleared.")
    else
      local run = BL.state.run
      if run and run.active then
        run.honorChat, run.honorBoard, run.honorSess = 0, nil, 0
        run.hkBoard, run.kbBoard, run.deathsBoard = nil, nil, nil
        if BL.ClearRestrictedKBDisplay then BL.ClearRestrictedKBDisplay() end
        run.hkSessBase, run.hkSess = SessionHK(), 0
        run.deathsLocal = 0
        run.rep, run.repOrder = {}, {}
        run.lastRepFaction = nil
        run.sessionRepFactionBase = nil
        BL.PollRankPoints()
        run.rp = 0
        run.sessionHonorBase, run.sessionRPBase, run.sessionRepBase = nil, nil, nil
        run.sessionHKBase, run.sessionKBBase, run.sessionDeathsBase = nil, nil, nil
        run.baseElapsed, run.baseAt = 0, Now()
        BL.Print("Current Battleground stats reset.")
      else
        ResetSession()
        BL.Print("Session totals reset.")
      end
    end
    BL.RefreshUI()
  elseif cmd == "history" then
    if #db.history == 0 then
      BL.Print("No Battlegrounds recorded yet.")
    else
      BL.Print("Recent Battlegrounds:")
      for i, e in ipairs(db.history) do
        local repTxt = ""
        if type(e.repList) == "table" and #e.repList > 0 then
          local parts = {}
          for _, r in ipairs(e.repList) do parts[#parts + 1] = string.format("%s %+d", tostring(r.faction), Num(r.amount)) end
          repTxt = " | " .. table.concat(parts, ", ")
        end
        local rpTxt = e.rp and (" | " .. BL.Thousands(e.rp) .. " RP") or ""
    BL.Print(string.format("%d. %s [%s] %s | %s Honor%s%s | HK %d / KB %d / D %d",
          i, tostring(e.name), ResultText(e.result), BL.FormatDuration(e.elapsed),
          BL.Thousands(e.honor), rpTxt, repTxt, Num(e.hk), Num(e.kb), Num(e.deaths)))
      end
    end
  elseif cmd == "honor" then
    BL.ToggleRate("honor")
  elseif cmd == "rp" then
    BL.ToggleRate("rp")
  elseif cmd == "session" then
    db.showSession = not db.showSession
    BL.Print(db.showSession and "Session footer shown." or "Session footer hidden.")
    BL.RefreshUI()
  elseif cmd == "auto" or cmd == "autoshow" then
    db.autoShow = not db.autoShow
    BL.Print(db.autoShow and "Auto-show in Battlegrounds: on." or "Auto-show in Battlegrounds: off.")
  elseif cmd == "show" then
    if BL.ShowWindow then BL.ShowWindow() end
  elseif cmd == "hide" then
    if BL.HideWindow then BL.HideWindow() end
  elseif cmd == "help" then
    BL.Print("Commands:")
    BL.Print("/bl - toggle window")
    BL.Print("/bl test - preview with sample data")
    BL.Print("/bl lock - lock/unlock dragging")
    BL.Print("/bl reset - reset current BG stats (or session totals outside a BG)")
    BL.Print("/bl reset session | history - reset session totals or clear history")
    BL.Print("/bl history - list recent Battlegrounds")
    BL.Print("/bl session - show/hide session footer")
    BL.Print("/bl honor | rp - switch that hourly rate between BG and Session (or click it)")
    BL.Print("/bl auto - toggle auto-show in Battlegrounds")
    BL.Print("/bl show | hide - show or hide the window")
  else
    BL.Print("Unknown command. Type /bl help.")
  end
end

SLASH_BATTLELEDGER1 = "/battleledger"
SLASH_BATTLELEDGER2 = "/bl"
SLASH_BATTLELEDGER3 = "/bgt"
-- Register only this addon's command. Reassigning the SlashCmdList global itself
-- would taint Blizzard's shared parser for both chat messages and macros.
SlashCmdList["BATTLELEDGER"] = function(msg) BL.Slash(msg) end

-- default no-op UI hooks (UI.lua overrides)
BL.RefreshUI = BL.RefreshUI or function() end

local f = CreateFrame("Frame", "BattleLedgerEventFrame")

f:SetScript("OnEvent", function(_, event, ...) BL.OnEvent(event, ...) end)
BL.eventFrame = f

-- Avoid repeated writes to widgets whose displayed values have not changed.
do
  local unpackArgs = unpack or table.unpack
  local pending, pendingCount = {}, 0

  function BL.FlushUIWidgets()
    for i = 1, pendingCount do
      local c = pending[i]
      pending[i] = nil
      local changed = not c.anchorsKnown or c.count ~= c.nextCount
      if not changed then
        for p = 1, c.count do
          local a, b = c.points[p], c.nextPoints[p]
          if a.n ~= b.n then changed = true break end
          for j = 1, a.n do
            if a[j] ~= b[j] then changed = true break end
          end
          if changed then break end
        end
      end
      if changed then
        local o = c.obj
        c.clear(o)
        for p = 1, c.nextCount do
          local point = c.nextPoints[p]
          c.setPoint(o, unpackArgs(point, 1, point.n))
        end
      end
      c.points, c.nextPoints = c.nextPoints, c.points
      c.count = c.nextCount
      c.anchorsKnown = true
      c.pending = false
    end
    pendingCount = 0
  end

  function BL.CacheUIWidgets(root)
    local seen = {}
    local function attach(o)
      local c = { obj = o, values = {}, points = {}, nextPoints = {}, count = 0, nextCount = 0 }
      local function scalar(method, key)
        local original = o[method]
        local setKey = key .. "Set"
        if not original then return end
        o[method] = function(self, value)
          local normalized = value
          if key == "text" and type(issecretvalue) == "function" and issecretvalue(value) then
            -- Display only; invalidate the cache so the next readable value is drawn.
            c.values[setKey] = nil
            c.values[key] = nil
            return original(self, value)
          end
          if key == "text" and value ~= nil then normalized = tostring(value) end
          if c.values[setKey] and c.values[key] == normalized then return end
          c.values[setKey] = true
          c.values[key] = normalized
          return original(self, value)
        end
      end
      scalar("SetText", "text")
      scalar("SetWidth", "width")
      scalar("SetHeight", "height")
      scalar("SetTexture", "texture")
      scalar("SetWordWrap", "wrap")

      local setSize = o.SetSize
      if setSize then
        o.SetSize = function(self, w, h)
          if c.values.widthSet and c.values.heightSet and c.values.width == w and c.values.height == h then return end
          c.values.widthSet, c.values.heightSet = true, true
          c.values.width, c.values.height = w, h
          return setSize(self, w, h)
        end
      end
      local setColor = o.SetTextColor
      if setColor then
        o.SetTextColor = function(self, r, g, b, a)
          if c.colorSet and c.r == r and c.g == g and c.b == b and c.a == a then return end
          c.colorSet, c.r, c.g, c.b, c.a = true, r, g, b, a
          return setColor(self, r, g, b, a)
        end
      end

      if o ~= root and o.IsShown and o.Show and o.Hide then
        local show, hide = o.Show, o.Hide
        o.Show = function(self)
          if not self:IsShown() then return show(self) end
        end
        o.Hide = function(self)
          if self:IsShown() then return hide(self) end
        end
      end

      if o ~= root and o.ClearAllPoints and o.SetPoint then
        c.clear, c.setPoint = o.ClearAllPoints, o.SetPoint
        o.ClearAllPoints = function(self)
          if not c.pending then
            c.pending = true
            pendingCount = pendingCount + 1
            pending[pendingCount] = c
          end
          c.nextCount = 0
        end
        o.SetPoint = function(self, ...)
          if not c.pending then
            c.anchorsKnown = false
            return c.setPoint(self, ...)
          end
          local i = c.nextCount + 1
          c.nextCount = i
          local point = c.nextPoints[i]
          if not point then point = {}; c.nextPoints[i] = point end
          local n = select("#", ...)
          for j = 1, math.max(n, point.n or 0) do point[j] = nil end
          for j = 1, n do point[j] = select(j, ...) end
          point.n = n
        end
      end
    end


    local function visit(o)
      if type(o) == "table" and not seen[o] then
        seen[o] = true
        attach(o)
        if type(o.Icon) == "table" and not seen[o.Icon] then
          seen[o.Icon] = true
          attach(o.Icon)
        end
      end
    end
    return visit
  end
end


-- These events are needed only during a Battleground or while finishing one.
do
  local registered = {}
  local combat = {
    CHAT_MSG_COMBAT_HONOR_GAIN = true,
    CHAT_MSG_COMBAT_FACTION_CHANGE = true,
    UPDATE_BATTLEFIELD_SCORE = true,
    PLAYER_DEAD = true,
  }

  function BL.SyncBattleEvents()
    local st = BL.state
    local tracking = st.inBG or st.leftAt ~= nil or st.pendingLogin ~= nil
    for event in pairs(combat) do
      local wanted = tracking and true or false
      if event == "PLAYER_DEAD" then wanted = st.inBG and true or false end
      if registered[event] ~= wanted then
        local ok
        if wanted then
          ok = pcall(f.RegisterEvent, f, event)
        else
          ok = pcall(f.UnregisterEvent, f, event)
        end
        if ok then registered[event] = wanted end
      end
    end
  end
  for event in pairs(handlers) do
    if not combat[event] then pcall(f.RegisterEvent, f, event) end
  end

  local originalEvent = BL.OnEvent
  BL.OnEvent = function(event, ...)
    originalEvent(event, ...)
    BL.SyncBattleEvents()
  end
  local function bind(name)
    local original = BL[name]
    BL[name] = function(...)
      local result = original(...)
      BL.SyncBattleEvents()
      return result
    end
  end
  bind("CheckZone")
  bind("StartRun")
  bind("FinishRun")
  BL.SyncBattleEvents()
end

-- One periodic driver for both visible and hidden tracker windows.
function BL.StartTicker()
  if BL.tickerStarted then return end
  BL.tickerStarted = true
  local callback = function() BL.Tick() end
  if type(C_Timer) == "table" and type(C_Timer.NewTicker) == "function" then
    local ok, timer = pcall(C_Timer.NewTicker, 1, callback)
    if ok and timer then
      BL.tickerTimer = timer
      return
    end
  end
  local ticker = CreateFrame("Frame", "BattleLedgerTicker")
  local acc = 0
  ticker:SetScript("OnUpdate", function(_, elapsed)
    acc = acc + (elapsed or 0)
    if acc < 1 then return end
    acc = 0
    BL.Tick()
  end)
end

