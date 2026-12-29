-- BGTracker Core.lua
-- Battleground tracking logic for WoW: Forever (Classic-based client).
-- Tracks time, honor, reputation, honorable kills, killing blows and deaths per battleground,
-- keeps the last 25 runs and session totals. UI lives in UI.lua.

local ADDON = "BGTracker"
BGTracker = BGTracker or {}
local BGT = BGTracker

local HISTORY_MAX = 25
local SCORE_INTERVAL = 10      -- seconds between scoreboard requests while in a BG
local LEAVE_GRACE = 3          -- seconds to wait after leaving before closing a run (winner may arrive late)
local RELOAD_GRACE = 180       -- a run saved this recently is resumed after /reload or disconnect

BGT.HISTORY_MAX = HISTORY_MAX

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
BGT.Now = Now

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

function BGT.Print(msg)
  local line = "|cffffc733BGTracker|r: " .. tostring(msg)
  if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
    DEFAULT_CHAT_FRAME:AddMessage(line)
  elseif type(print) == "function" then
    print(line)
  end
end

function BGT.Thousands(n)
  n = math.floor(Num(n) + 0.5)
  local sign = n < 0 and "-" or ""
  local s = tostring(math.abs(n))
  local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return sign .. (out:gsub("^,", ""))
end

function BGT.FormatDuration(sec)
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
BGT.FormatToPattern = FormatToPattern

local function MatchFormat(fmt, msg)
  local pat, caps = FormatToPattern(fmt)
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
  if type(BGTrackerDB) ~= "table" then BGTrackerDB = {} end
  local db = BGTrackerDB
  for k, v in pairs(defaults) do
    if db[k] == nil then db[k] = v end
  end
  if type(db.history) ~= "table" then db.history = {} end
  if type(db.session) ~= "table" then db.session = { bgs = 0, wins = 0, losses = 0, honor = 0, rep = 0 } end
  for _, k in ipairs({ "bgs", "wins", "losses", "honor", "rep", "rp", "outsideRP" }) do
    db.session[k] = Num(db.session[k])
  end
  if db.honorRateMode ~= "session" then db.honorRateMode = "bg" end
  if db.rpRateMode ~= "session" then db.rpRateMode = "bg" end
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
  BGT.db = db
  return db
end
BGT.InitDB = InitDB

----------------------------------------------------------------------
-- State
----------------------------------------------------------------------

BGT.state = {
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

function BGT.IsInBattleground()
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
  if BGT.IsInBattleground() then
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
  local db = BGT.db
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

function BGT.RunElapsed(run)
  if not run then return 0 end
  if not run.active then return Num(run.elapsed) end
  return math.max(0, Num(run.baseElapsed) + (Now() - Num(run.baseAt)))
end

function BGT.RunHonor(run)
  if not run then return 0 end
  return math.max(Num(run.honorChat), Num(run.honorBoard), Num(run.honorSess))
end

function BGT.RunHK(run)
  if not run then return 0 end
  return math.max(Num(run.hkBoard), Num(run.hkSess))
end

function BGT.RunKB(run)
  return run and Num(run.kbBoard) or 0
end

function BGT.RunDeaths(run)
  if not run then return 0 end
  return math.max(Num(run.deathsBoard), Num(run.deathsLocal))
end

function BGT.RunRepTotal(run)
  if not run or type(run.rep) ~= "table" then return 0 end
  local total = 0
  for _, v in pairs(run.rep) do total = total + Num(v) end
  return total
end

function BGT.RunRepList(run)
  local list = {}
  if not run or type(run.repOrder) ~= "table" then return list end
  for _, faction in ipairs(run.repOrder) do
    list[#list + 1] = { faction = faction, amount = Num(run.rep[faction]) }
  end
  return list
end

function BGT.HonorPerHour(run)
  local e = BGT.RunElapsed(run)
  if e < 30 then return nil end
  return BGT.RunHonor(run) * 3600 / e
end

function BGT.RepPerHour(run)
  local e = BGT.RunElapsed(run)
  if e < 30 then return nil end
  return BGT.RunRepTotal(run) * 3600 / e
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

function BGT.ReadRankPoints()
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
BGT.RANK_FACTION = RANK_FACTION

local function NewSession()
  return { bgs = 0, wins = 0, losses = 0, honor = 0, rep = 0, reputation = {}, rp = 0, outsideRP = 0 }
end

local function EnsureSessionStarted()
  local db = BGT.db
  if db and type(db.session.startedAt) ~= "number" then
    db.session.startedAt = WallClock()
  end
end

function BGT.PollRankPoints()
  local db = BGT.db
  if not db then return false end
  local st = BGT.state
  local total, level = BGT.ReadRankPoints()
  st.rankAvailable = total ~= nil
  if total == nil then return false end
  local key = CharacterKey()
  local prev = db.rankTrack[key]
  db.rankTrack[key] = { total = total, level = level }
  local run = st.run
  local attributable = run and not run.saved and not run.test and
    (st.inBG or st.leftAt ~= nil) and (not run.character or run.character == key)

  if attributable then run.rpTracked = true end
  if type(prev) ~= "table" or type(prev.total) ~= "number" then return false end
  local delta = total - prev.total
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

function BGT.RunRP(run)
  return run and Num(run.rp) or 0
end

function BGT.RPPerHour(run)
  local e = BGT.RunElapsed(run)
  if e < 30 then return nil end
  return BGT.RunRP(run) * 3600 / e
end

function BGT.SessionElapsed()
  local db = BGT.db
  local start = db and db.session and db.session.startedAt
  if type(start) ~= "number" then return 0 end
  return math.max(0, WallClock() - start)
end

local function Contribution(run, kind)
  if kind == "rp" then return math.max(0, BGT.RunRP(run) - Num(run.sessionRPBase)) end
  if kind == "rep" then return BGT.RunRepTotal(run) - Num(run.sessionRepBase) end
  return math.max(0, BGT.RunHonor(run) - Num(run.sessionHonorBase))
end

-- Live totals include the current Battleground before it is saved to history.
-- A resumed, previously recorded run only adds what changed since it was recorded.
local function LiveContribution(run, kind)
  local c = Contribution(run, kind)
  if run.recorded then
    local db = BGT.db
    local previous = db and run.id and db.recordedRuns[run.id]
    if type(previous) ~= "table" or Num(previous.sessionSeq) ~= Num(db.session.seq) then return 0 end
    return c - Num(previous[kind])
  end
  return c
end

function BGT.SessionTotals()
  local db = BGT.db
  local s = db and db.session or NewSession()
  local honor, rp = Num(s.honor), Num(s.rp)
  local run = BGT.state.run
  if run and not run.saved and not run.test then
    honor = honor + LiveContribution(run, "honor")
    rp = rp + LiveContribution(run, "rp")
  end
  return honor, rp
end

function BGT.SessionHonorPerHour()
  local e = BGT.SessionElapsed()
  if e < 30 then return nil end
  local honor = BGT.SessionTotals()
  return honor * 3600 / e
end

function BGT.SessionRPPerHour()
  local e = BGT.SessionElapsed()
  if e < 30 then return nil end
  local _, rp = BGT.SessionTotals()
  return rp * 3600 / e
end

function BGT.SampleSession()
  return {
    bgs = 3, wins = 2, losses = 1, honor = 4820, rep = 850, rp = 325,
    outsideRP = 0, elapsed = 3600,
    reputation = { ["Silverwing Sentinels"] = 610, ["Stormpike Guard"] = 240 },
  }
end

function BGT.ToggleRate(kind)
  local db = BGT.db or InitDB()
  local key = kind == "rp" and "rpRateMode" or "honorRateMode"
  db[key] = db[key] == "session" and "bg" or "session"
  BGT.RefreshUI()
end

local function ResetSession()
  local db = BGT.db or InitDB()
  BGT.PollRankPoints()
  db.sessionSeq = Num(db.sessionSeq) + 1
  db.session = NewSession()
  db.session.seq = db.sessionSeq
  local run = BGT.state.run
  if run and not run.saved then
    -- Only gains after this reset belong to the new session.
    run.sessionHonorBase = BGT.RunHonor(run)
    run.sessionRPBase = BGT.RunRP(run)
    run.sessionRepBase = BGT.RunRepTotal(run)
    run.sessionRepFactionBase = CopyFactionRep(run.rep)
    if BGT.state.inBG then db.session.startedAt = WallClock() end
  end
end

function BGT.SessionReputation()
  local db = BGT.db
  local rep = db and Num(db.session.rep) or 0
  local run = BGT.state.run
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

function BGT.ActiveRepFaction(run)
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

function BGT.SessionReputationBreakdown(sample)
  local db = BGT.db
  local map, total = {}, 0
  if sample then
    map = CopyFactionRep(BGT.SampleSession().reputation)
    total = BGT.SampleSession().rep
  elseif db then
    map = CopyFactionRep(db.session.reputation)
    total = BGT.SessionReputation()
    local run = BGT.state.run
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
  table.sort(list, function(a, b)
    if a.amount ~= b.amount then return a.amount > b.amount end
    return tostring(a.faction) < tostring(b.faction)
  end)
  return list, total, total - SumFactionRep(map)
end

-- The run the window should display (test run wins while previewing).
function BGT.DisplayRun()
  if BGT.state.test and BGT.testRun then return BGT.testRun end
  return BGT.state.run or (BGT.db and BGT.db.last) or nil
end

----------------------------------------------------------------------
-- Scoreboard
----------------------------------------------------------------------

local function NameMatches(scoreName, player)
  if type(scoreName) ~= "string" or type(player) ~= "string" then return false end
  if scoreName == player then return true end
  local short = scoreName:match("^([^%-]+)")
  return short == player
end

function BGT.ReadScoreboard()
  local run = BGT.state.run
  if not run or run.saved then return false end
  local n = tonumber(SafeCall(GetNumBattlefieldScores)) or 0
  if n <= 0 or type(GetBattlefieldScore) ~= "function" then return false end
  local player = PlayerName()
  for i = 1, n do
    local ok, name, kb, hk, deaths, honor = pcall(GetBattlefieldScore, i)
    if ok and NameMatches(name, player) then
      local sg = run.scoreGuard
      if sg then
        -- Still showing the previous battleground's scoreboard: ignore until it changes.
        if Num(honor) == sg.honor and Num(hk) == sg.hk and Num(kb) == sg.kb and Num(deaths) == sg.deaths then
          return false
        end
        run.scoreGuard = nil
      end
      if tonumber(honor) then run.honorBoard = math.max(Num(run.honorBoard), tonumber(honor)) end
      if tonumber(hk) then run.hkBoard = math.max(Num(run.hkBoard), tonumber(hk)) end
      if tonumber(kb) then run.kbBoard = math.max(Num(run.kbBoard), tonumber(kb)) end
      if tonumber(deaths) then run.deathsBoard = math.max(Num(run.deathsBoard), tonumber(deaths)) end
      run.scoreSeen = { honor = Num(honor), hk = Num(hk), kb = Num(kb), deaths = Num(deaths) }
      BGT.RefreshUI()
      return true
    end
  end
  return false
end

function BGT.RequestScore(force)
  if not BGT.state.inBG then return end
  local t = Now()
  if not force and (t - BGT.state.lastScoreRequest) < SCORE_INTERVAL then return end
  BGT.state.lastScoreRequest = t
  if type(RequestBattlefieldScoreData) == "function" then
    pcall(RequestBattlefieldScoreData)
    BGT.state.scoreRequested = true
  elseif type(SetBattlefieldScoreFaction) == "function" then
    -- Classic fallback: asking for "all factions" refreshes the score data.
    pcall(SetBattlefieldScoreFaction, nil)
  end
end

----------------------------------------------------------------------
-- Run lifecycle
----------------------------------------------------------------------

local function PersistActive()
  local db = BGT.db
  if not db then return end
  if BGT.state.pendingLogin and not BGT.state.run then
    db.active = BGT.state.pendingLogin
    return
  end
  local run = BGT.state.run
  if run and not run.saved and (BGT.state.inBG or BGT.state.leftAt ~= nil) then
    if run.active then run.elapsed = BGT.RunElapsed(run) end
    run.wallSaved = WallClock()
    db.active = run
  elseif not run and not BGT.state.zoneChecked and db.active then
    -- Keep the saved run until the first location check after login.
  else
    db.active = nil
  end
end
BGT.PersistActive = PersistActive

function BGT.StartRun(resumed)
  local st = BGT.state
  st.test = false
  -- Attribute any pending rank change before opening a new run.
  if not resumed then BGT.PollRankPoints() end
  EnsureSessionStarted()
  if resumed and type(resumed) == "table" then
    st.run = resumed
    if resumed.saved then
      -- The completed match was already recorded; only show its existing summary.
      resumed.active = false
    else
      resumed.active = not (resumed.ended and resumed.winner ~= nil)
    end
    resumed.baseElapsed = Num(resumed.elapsed)
    resumed.baseAt = Now()
  else
    if st.run and st.run.active then BGT.FinishRun("left") end
    local prev = st.run
    st.run = NewRun(BGName())
    if prev and prev.scoreSeen then
      st.run.scoreGuard = prev.scoreSeen
    end
    local rt = InstanceRuntime()
    if rt and rt < 3 * 3600 then
      st.run.baseElapsed = rt
    end
    if rt then st.run.matchStart = WallClock() - rt end
  end
  st.inBG = true
  st.leftAt = nil
  st.closedByUser = false
  st.run.interrupted = nil
  st.run.leaving = nil
  EnsureRunID(st.run)
  st.run.instanceID = st.run.instanceID or InstanceID()
  if st.run.name == "Battleground" then st.run.name = BGName() end
  st.run.character = st.run.character or CharacterKey()
  if st.run.rp == nil then st.run.rp = 0 end
  BGT.PollRankPoints()
  BGT.state.lastScoreRequest = -1000
  BGT.RequestScore(true)
  BGT.ReadScoreboard()
  PersistActive()
  if BGT.db and BGT.db.autoShow and BGT.ShowWindow then BGT.ShowWindow() end
  BGT.RefreshUI()
end

local function DetermineResult(run, winner)
  if winner == nil then return nil end
  local mine = PlayerFactionIndex()
  if mine == nil then return nil end
  return (tonumber(winner) == mine) and "W" or "L"
end

local RecoverRecorded

function BGT.CheckWinner()
  local run = BGT.state.run
  if not run or not run.active then return end
  local winner = SafeCall(GetBattlefieldWinner)
  if winner == nil then return end
  -- The winner can arrive after a reload or a brief loading transition.
  -- Reattach to the already recorded match instead of recording it again.
  if run.recoveryCandidate then
    local candidate = run.recoveryCandidate
    run.recoveryCandidate = nil
    local prev = BGT.db and BGT.db.last
    if prev and prev.id == candidate and prev.saved and prev.winner ~= nil
       and tonumber(prev.winner) == tonumber(winner)
       and (WallClock() - Num(run.wallStart)) <= LEAVE_GRACE
       and BGT.RunHonor(run) == 0 and BGT.RunRP(run) == 0 and BGT.RunRepTotal(run) == 0
       and not (run.matchStart and prev.matchStart and math.abs(run.matchStart - prev.matchStart) > 10) then
      BGT.state.run = prev
      prev.active = false
      if BGT.db.active == run then BGT.db.active = nil end
      BGT.RefreshUI()
      return
    end
  end
  run.winner = tonumber(winner)
  run.result = DetermineResult(run, winner) or run.result
  if not run.ended then
    run.ended = true
    run.elapsed = BGT.RunElapsed(run)
    run.active = false
    if BGT.state.inBG then run.endRuntime = InstanceRuntime() end
    BGT.PollRankPoints()
    BGT.RequestScore(true)
    BGT.ReadScoreboard()
  end
  BGT.RefreshUI()
end

function BGT.FinishRun(reason)
  local st = BGT.state
  local run = st.run
  if not run or run.test then return end
  if run.saved or run.finalizing then return end
  run.finalizing = true
  if run.active then
    run.elapsed = BGT.RunElapsed(run)
    run.active = false
  end
  -- one last scoreboard and rank read if data is still around
  if not run.closingPrevious then
    pcall(BGT.ReadScoreboard)
    if BGT.state.inBG then BGT.PollRankPoints() end
  end
  run.closingPrevious = nil
  run.saved = true
  run.ended = true
  run.finalizing = nil
  run.savedWall = WallClock()
  if not run.result then run.result = "-" end

  local db = BGT.db
  if db then
    local id = EnsureRunID(run)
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
      honor = BGT.RunHonor(run),
      rp = run.rpTracked and BGT.RunRP(run) or nil,
      rep = BGT.RunRepTotal(run),
      repList = BGT.RunRepList(run),
      hk = BGT.RunHK(run),
      kb = BGT.RunKB(run),
      deaths = BGT.RunDeaths(run),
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
      db.recordedRuns[id] = contribution
      table.insert(db.recordedOrder, id)
      while #db.recordedOrder > 100 do
        local old = table.remove(db.recordedOrder, 1)
        db.recordedRuns[old] = nil
      end
      table.insert(db.history, 1, entry)
      while #db.history > HISTORY_MAX do table.remove(db.history) end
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
    run.recorded = true
    db.last = run
    if db.active == run or (type(db.active) == "table" and db.active.id == id) then db.active = nil end
  end
  BGT.RefreshUI()
end

-- Find a previously recorded match if a loading screen or reload made the
-- client briefly report that the player had left the same Battleground.
RecoverRecorded = function()
  local db = BGT.db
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
function BGT.CheckZone()
  local st = BGT.state
  local db = BGT.db
  local inBG = BGT.IsInBattleground()
  local firstCheck = not st.zoneChecked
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
        BGT.StartRun(previous)
        return
      end
    end

    -- entering a (new) BG
    if st.run and not st.run.saved then BGT.FinishRun("left") end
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
        BGT.FinishRun("left")
        st.run = nil
      end
    elseif type(saved) == "table" and not saved.saved then
      -- Logged back in on a different Battleground: preserve the earlier run once.
      if not saved.character or saved.character == CharacterKey() then
        st.run = saved
        saved.active = false
        saved.closingPrevious = true
        BGT.FinishRun("left")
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
    BGT.StartRun(resume)
    if not resume and recoveryCandidate and BGT.state.run then
      BGT.state.run.recoveryCandidate = recoveryCandidate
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
      BGT.PollRankPoints()
      st.inBG = false
      st.leftAt = Now()
      local run = st.run
      if run and run.active then run.interrupted = true end
      if run and not run.saved then run.leaving = true end
      PersistActive()
      -- finish right away if the result is known, otherwise give the winner a moment to arrive
      if run and (not run.active or run.result) then
        BGT.FinishRun("left")
        st.leftAt = nil
        if BGT.db then BGT.db.active = nil end
        if BGT.db and BGT.db.hideWhenClosed and BGT.HideWindow then BGT.HideWindow() end
      end
      BGT.RefreshUI()
    end
  end
end

-- periodic housekeeping (called about once per second)
function BGT.Tick()
  local st = BGT.state
  if st.pendingLogin and BGT.IsInBattleground() then
    BGT.CheckZone()
  end
  if st.pendingLogin then
    st.pendingLoginTicks = (st.pendingLoginTicks or 0) + 1
    if st.pendingLoginTicks >= LEAVE_GRACE then
      local pending = st.pendingLogin
      st.pendingLogin = nil
      if not st.run and type(pending) == "table" and not pending.saved then
        st.run = pending
        -- Preserve a delayed result only if this run was already in its leave grace period.
        if pending.leaving then BGT.CheckWinner() end
        BGT.FinishRun("left")
      end
    end
  end
  if st.inBG then
    EnsureSessionStarted()
    local current = st.run
    if current and not current.matchStart then
      local rt = InstanceRuntime()
      if rt then current.matchStart = WallClock() - rt end
    end
  end
  BGT.PollRankPoints()
  if st.inBG then
    BGT.CheckWinner()
    local run = st.run
    if run and run.active then
      BGT.RequestScore(false)
      -- session HK safety net
      local hk = SessionHK()
      if hk and run.hkSessBase then
        if hk < run.hkSessBase then run.hkSessBase = hk end
        run.hkSess = math.max(Num(run.hkSess), hk - run.hkSessBase)
      end
    end
  elseif st.leftAt then
    if Now() - st.leftAt >= LEAVE_GRACE then
      st.leftAt = nil
      BGT.CheckWinner()
      BGT.FinishRun("left")
      if BGT.db and BGT.db.hideWhenClosed and BGT.HideWindow then BGT.HideWindow() end
    end
  end
  if not st.pendingLogin then PersistActive() end
  BGT.RefreshUI()
end

----------------------------------------------------------------------
-- Chat parsing
----------------------------------------------------------------------

function BGT.ParseHonorMessage(msg)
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

function BGT.ParseRepMessage(msg)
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
  if not BGT.db then InitDB() end
  if BGT.CreateUI then BGT.CreateUI() end
  BGT.CheckZone()
  if not BGT.state.inBG and BGT.db.last and BGT.db.autoShow and BGT.ShowWindow and BGT.db.lastShown then
    BGT.ShowWindow()
  end
end

handlers.PLAYER_ENTERING_WORLD = function() BGT.CheckZone() end
handlers.ZONE_CHANGED_NEW_AREA = function() BGT.CheckZone() end

handlers.UPDATE_BATTLEFIELD_STATUS = function()
  BGT.CheckZone()
  BGT.CheckWinner()
end

handlers.UPDATE_BATTLEFIELD_SCORE = function()
  BGT.ReadScoreboard()
  BGT.CheckWinner()
end

handlers.PLAYER_LOGOUT = function()
  BGT.PollRankPoints()
  PersistActive()
end

local function RankChanged()
  if not BGT.db then return end
  BGT.CheckWinner()
  if BGT.PollRankPoints() then
    PersistActive()
    BGT.RefreshUI()
  end
end
handlers.UPDATE_FACTION = RankChanged
handlers.MAJOR_FACTION_RENOWN_LEVEL_CHANGED = RankChanged

handlers.CHAT_MSG_COMBAT_HONOR_GAIN = function(msg)
  local run = BGT.state.run
  if not run or not run.active then return end
  local n = BGT.ParseHonorMessage(msg)
  if n and n > 0 then
    run.honorChat = Num(run.honorChat) + n
    BGT.RefreshUI()
  end
end

handlers.CHAT_MSG_COMBAT_FACTION_CHANGE = function(msg)
  local run = BGT.state.run
  if not run or not run.active then return end
  local faction, amount = BGT.ParseRepMessage(msg)
  if faction and amount then
    AddRep(run, faction, amount)
    BGT.RefreshUI()
  end
end

handlers.PLAYER_DEAD = function()
  local run = BGT.state.run
  if run and run.active and BGT.state.inBG then
    run.deathsLocal = Num(run.deathsLocal) + 1
    BGT.RefreshUI()
  end
end

BGT.handlers = handlers

function BGT.OnEvent(event, ...)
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
BGT.ResultText = ResultText

function BGT.MakeTestRun()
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
  BGT.testRun = run
  return run
end

function BGT.Slash(input)
  input = tostring(input or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local cmd = input:lower():match("^(%S*)") or ""
  local db = BGT.db or InitDB()
  if cmd == "" then
    if BGT.ToggleWindow then BGT.ToggleWindow() end
  elseif cmd == "test" then
    if BGT.state.test then
      BGT.state.test = false
      BGT.Print("Test preview off.")
    else
      BGT.MakeTestRun()
      BGT.state.test = true
      if db.collapsed then db.collapsed = false end
      if BGT.ShowWindow then BGT.ShowWindow() end
      BGT.Print("Showing sample Battleground data. Type /bgt test again to leave preview.")
    end
    BGT.RefreshUI()
  elseif cmd == "lock" then
    db.locked = not db.locked
    BGT.Print(db.locked and "Window locked." or "Window unlocked.")
    BGT.RefreshUI()
  elseif cmd == "reset" then
    local what = input:lower():match("^%S+%s+(%S+)")
    if what == "session" then
      ResetSession()
      BGT.Print("Session totals reset.")
    elseif what == "history" then
      db.history = {}
      BGT.Print("History cleared.")
    else
      local run = BGT.state.run
      if run and run.active then
        run.honorChat, run.honorBoard, run.honorSess = 0, nil, 0
        run.hkBoard, run.kbBoard, run.deathsBoard = nil, nil, nil
        run.hkSessBase, run.hkSess = SessionHK(), 0
        run.deathsLocal = 0
        run.rep, run.repOrder = {}, {}
        run.lastRepFaction = nil
        run.sessionRepFactionBase = nil
        BGT.PollRankPoints()
        run.rp = 0
        run.sessionHonorBase, run.sessionRPBase, run.sessionRepBase = nil, nil, nil
        run.baseElapsed, run.baseAt = 0, Now()
        BGT.Print("Current Battleground stats reset.")
      else
        ResetSession()
        BGT.Print("Session totals reset.")
      end
    end
    BGT.RefreshUI()
  elseif cmd == "history" then
    if #db.history == 0 then
      BGT.Print("No Battlegrounds recorded yet.")
    else
      BGT.Print("Recent Battlegrounds:")
      for i, e in ipairs(db.history) do
        local repTxt = ""
        if type(e.repList) == "table" and #e.repList > 0 then
          local parts = {}
          for _, r in ipairs(e.repList) do parts[#parts + 1] = string.format("%s %+d", tostring(r.faction), Num(r.amount)) end
          repTxt = " | " .. table.concat(parts, ", ")
        end
        local rpTxt = e.rp and (" | " .. BGT.Thousands(e.rp) .. " RP") or ""
    BGT.Print(string.format("%d. %s [%s] %s | %s Honor%s%s | HK %d / KB %d / D %d",
          i, tostring(e.name), ResultText(e.result), BGT.FormatDuration(e.elapsed),
          BGT.Thousands(e.honor), rpTxt, repTxt, Num(e.hk), Num(e.kb), Num(e.deaths)))
      end
    end
  elseif cmd == "honor" then
    BGT.ToggleRate("honor")
  elseif cmd == "rp" then
    BGT.ToggleRate("rp")
  elseif cmd == "session" then
    db.showSession = not db.showSession
    BGT.Print(db.showSession and "Session footer shown." or "Session footer hidden.")
    BGT.RefreshUI()
  elseif cmd == "auto" or cmd == "autoshow" then
    db.autoShow = not db.autoShow
    BGT.Print(db.autoShow and "Auto-show in Battlegrounds: on." or "Auto-show in Battlegrounds: off.")
  elseif cmd == "show" then
    if BGT.ShowWindow then BGT.ShowWindow() end
  elseif cmd == "hide" then
    if BGT.HideWindow then BGT.HideWindow() end
  elseif cmd == "help" then
    BGT.Print("Commands:")
    BGT.Print("/bgt - toggle window")
    BGT.Print("/bgt test - preview with sample data")
    BGT.Print("/bgt lock - lock/unlock dragging")
    BGT.Print("/bgt reset - reset current BG stats (or session totals outside a BG)")
    BGT.Print("/bgt reset session | history - reset session totals or clear history")
    BGT.Print("/bgt history - list recent Battlegrounds")
    BGT.Print("/bgt session - show/hide session footer")
    BGT.Print("/bgt honor | rp - switch that hourly rate between BG and Session (or click it)")
    BGT.Print("/bgt auto - toggle auto-show in Battlegrounds")
    BGT.Print("/bgt show | hide - show or hide the window")
  else
    BGT.Print("Unknown command. Type /bgt help.")
  end
end

SLASH_BGTRACKER1 = "/bgt"
SLASH_BGTRACKER2 = "/bgtracker"
SlashCmdList = SlashCmdList or {}
SlashCmdList["BGTRACKER"] = function(msg) BGT.Slash(msg) end

-- default no-op UI hooks (UI.lua overrides)
BGT.RefreshUI = BGT.RefreshUI or function() end

local f = CreateFrame("Frame", "BGTrackerEventFrame")
for event in pairs(handlers) do
  pcall(f.RegisterEvent, f, event)
end
f:SetScript("OnEvent", function(_, event, ...) BGT.OnEvent(event, ...) end)
BGT.eventFrame = f
