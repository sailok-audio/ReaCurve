-- ============================================================
--   DRAWLoad.lua
--   REAPER API integration for the DRAW tool: loads existing automation
--   into the canvas so it can be edited and written back.
--
--   Source priority (first match wins):
--     1. selected automation item (its whole content)
--     2. selected points (>= 2) on the selected / active envelope
--     3. time selection on the selected / active envelope
--
--   Exact points (with their shapes) are used when they can be read
--   reliably and are not too many; otherwise the envelope is sampled across
--   the range and reduced with Engine.shapeFit (this also covers looped or
--   rate-changed automation items, where the stored points do not describe
--   what is heard).
-- ============================================================

local M = {}

local S           = require("DRAWState")
local Cfg         = require("DRAWConfig")
local Engine      = require("DRAWEngine")
local Logger      = require("Logger")
local EnvUtils    = require("EnvelopeUtils")
local EnvConvert  = require("EnvConvert")
local ReaperUtils = require("ReaperUtils")

-- Clamps to [0, 1].
local function clamp01(x)
  return math.max(0.0, math.min(1.0, x))
end

-- Builds a raw-to-normalized value converter for env.
local function makeToLinear(env)
  local conv         = EnvUtils.detectConverter(env)
  local lo, hi, mode = EnvUtils.resolveRange(env)
  return function(v_raw)
    return clamp01(EnvConvert.fromEnvValue(v_raw, conv, lo, hi, mode))
  end
end

-- Evaluates env at time t (envelope time base) as a normalized value, or nil.
local function evalLinear(env, t, toLinear)
  local ok, val = reaper.Envelope_Evaluate(env, t, 0, 0)
  if ok and ok >= 0 and val then return toLinear(val) end
  return nil
end

-- Item position for take envelopes (their point times are item-relative), else 0.
local function envTimeOffset(env)
  local p_take = reaper.GetEnvelopeInfo_Value(env, "P_TAKE")
  if p_take and p_take ~= 0 then
    local item = reaper.GetMediaItemTake_Item(p_take)
    if item then return reaper.GetMediaItemInfo_Value(item, "D_POSITION") end
  end
  return 0
end

-- ── Sampling + fit ────────────────────────────────────────────
-- Samples the envelope across [t0, t1] (envelope time base) and reduces the
-- samples to control points. Overlapping automation items other than
-- keep_ai_idx are moved away during sampling so they do not sum into the
-- reading (same trick as MORPH). Returns a tn-sorted flat list.
local function sampleAndFit(env, t0, t1, toLinear, keep_ai_idx)
  local N   = Cfg.CAPTURE_SAMPLES
  local len = t1 - t0

  local displaced = {}
  for idx = 0, reaper.CountAutomationItems(env) - 1 do
    if idx ~= keep_ai_idx then
      local o_pos = reaper.GetSetAutomationItemInfo(env, idx, "D_POSITION", 0, false)
      local o_len = reaper.GetSetAutomationItemInfo(env, idx, "D_LENGTH",   0, false)
      if o_pos < t1 and o_pos + o_len > t0 then
        displaced[#displaced + 1] = { idx = idx, pos = o_pos }
        reaper.GetSetAutomationItemInfo(env, idx, "D_POSITION", -10000 - idx * 1000, true)
      end
    end
  end

  local samples = {}
  for i = 0, N - 1 do
    local tn = i / (N - 1)
    -- Stay a hair inside the range so the last sample reads the item, not what follows.
    local t  = t0 + math.min(tn * len, len - 1e-5)
    local v  = evalLinear(env, t, toLinear)
    if v then samples[#samples + 1] = { tn = tn, v = v } end
  end

  for _, d in ipairs(displaced) do
    reaper.GetSetAutomationItemInfo(env, d.idx, "D_POSITION", d.pos, true)
  end

  -- Steps show up as two samples one step apart: fold them into jumps.
  return Engine.shapeFit(samples, Cfg.CAPTURE_FIT_TOL,
    { step_gap = 1.5 / (N - 1), step_min_dv = 0.05 })
end

-- Replaces the canvas content with a tn-sorted flat list [{tn, v, shape, tension}].
local function applyList(list, what)
  if #list < 1 then
    Logger.error("⚠  Nothing to load from " .. what)
    return false
  end
  table.sort(list, function(a, b) return a.tn < b.tn end)
  S.pushUndo()
  local pts, segs = Engine.fromEnvPts(list)
  S.applyPts(pts, segs)
  Logger.ok(string.format("✔ Loaded %s  → %d pts", what, #S.pts))
  return true
end

-- ── Source 1: selected automation item ───────────────────────
-- Reads the exact points of the item when it is plain (not looped, rate 1,
-- not too many points) and their time base can be identified; otherwise
-- samples what the item actually plays and fits it.
local function readAIExact(env, ai, toLinear)
  local n = reaper.CountEnvelopePointsEx(env, ai.ai_idx)
  if not n or n < 2 or n > Cfg.CAPTURE_MAX_PTS then return nil end
  local loop   = reaper.GetSetAutomationItemInfo(env, ai.ai_idx, "D_LOOPSRC",     0, false)
  local rate   = reaper.GetSetAutomationItemInfo(env, ai.ai_idx, "D_PLAYRATE",    0, false)
  local srclen = reaper.GetSetAutomationItemInfo(env, ai.ai_idx, "D_POOL_SRCLEN", 0, false)
  local offs   = reaper.GetSetAutomationItemInfo(env, ai.ai_idx, "D_STARTOFFS",   0, false)
  if math.abs((rate or 1) - 1) > 1e-6 then return nil end
  -- REAPER enables "loop source" on every new item: the points still describe
  -- what is heard as long as the item is not longer than its source and
  -- starts at its beginning. Only a really repeating item has to be sampled.
  if (loop or 0) ~= 0 then
    local repeats = (offs or 0) > 1e-6 or ((srclen or 0) > 0 and ai.len > srclen + 1e-6)
    if repeats then return nil end
  end

  local raw = {}
  for i = 0, n - 1 do
    local ok, t, v, sh, ten = reaper.GetEnvelopePointEx(env, ai.ai_idx, i)
    if ok then raw[#raw + 1] = { t = t, v = v, shape = sh or 0, tension = ten or 0.0 } end
  end
  if #raw < 2 then return nil end

  -- Time base: absolute project time (A) or item-relative (B)? Keep the
  -- hypotheses whose tn all fall inside the item; when both do, pick the
  -- one whose values agree with what the envelope plays at those times.
  local eps = 1e-4
  local function hyp(offset)
    local lo_ok, list = true, {}
    for _, p in ipairs(raw) do
      local tn = (p.t - offset) / ai.len
      if tn < -eps or tn > 1 + eps then lo_ok = false ; break end
      list[#list + 1] = { tn = clamp01(tn), v = toLinear(p.v), shape = p.shape, tension = p.tension }
    end
    return lo_ok and list or nil
  end
  local A, B = hyp(ai.pos), hyp(0)
  if A and B then
    local function score(list)
      local err, cnt = 0, 0
      for k = 1, #list, math.max(1, math.floor(#list / 6)) do
        local p = list[k]
        if p.tn < 1 - eps then
          local v = evalLinear(env, ai.pos + p.tn * ai.len + 1e-6, toLinear)
          if v then err = err + math.abs(v - p.v) ; cnt = cnt + 1 end
        end
      end
      return cnt > 0 and err / cnt or math.huge
    end
    return (score(A) <= score(B)) and A or B
  end
  return A or B
end

local function loadFromAI(ai)
  local env = ReaperUtils.getFreshEnv(ai)
  if not env then
    Logger.error("⚠  Automation item envelope not found")
    return false
  end
  local toLinear = makeToLinear(env)
  local list     = readAIExact(env, ai, toLinear)
  local how      = "exact"
  if not list then
    list = sampleAndFit(env, ai.pos, ai.pos + ai.len, toLinear, ai.ai_idx)
    how  = "fitted"
  end
  if #list == 0 then
    Logger.error("⚠  Automation item has no readable content")
    return false
  end
  -- Make sure the end value is the one the item reaches.
  if list[#list].tn < 1.0 - Engine.EPS_TN then
    local v_end = evalLinear(env, ai.pos + ai.len - 1e-5, toLinear) or list[#list].v
    list[#list + 1] = { tn = 1.0, v = v_end, shape = 0, tension = 0.0 }
  end
  local label = string.format("%s › %s  [AI %d]", ai.tname or "", ai.ename or "", ai.ai_idx)
  if applyList(list, string.format("AI %s (%s)", ai.ename or "", how)) then
    S.edit_target = { kind = "ai", env = env, ai_idx = ai.ai_idx, label = label }
    return true
  end
  return false
end

-- ── Sources 2 / 3: envelope points ────────────────────────────
local function loadFromEnvelope(env)
  local _, ename   = reaper.GetEnvelopeName(env)
  local toLinear   = makeToLinear(env)
  local offset     = envTimeOffset(env)

  -- Collect every point once; keep the selected ones apart.
  local all, sel = {}, {}
  local n = reaper.CountEnvelopePointsEx(env, -1)
  for i = 0, n - 1 do
    local ok, t, v, sh, ten, selected = reaper.GetEnvelopePointEx(env, -1, i)
    if ok then
      local e = { t = t, v = v, shape = sh or 0, tension = ten or 0.0 }
      all[#all + 1] = e
      if selected then sel[#sel + 1] = e end
    end
  end

  local t0, t1, src, what
  if #sel >= 2 then
    table.sort(sel, function(a, b) return a.t < b.t end)
    t0, t1 = sel[1].t, sel[#sel].t
    src    = sel
    what   = string.format("%d selected pts (%s)", #sel, ename or "")
  else
    local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
    if ts_e - ts_s < 0.01 then
      Logger.error("⚠  Select an automation item, 2+ envelope points, or set a time selection")
      return false
    end
    t0, t1 = ts_s - offset, ts_e - offset
    src = {}
    for _, e in ipairs(all) do
      if e.t >= t0 - 1e-6 and e.t <= t1 + 1e-6 then src[#src + 1] = e end
    end
    what = string.format("time selection (%s)", ename or "")
  end

  local len = t1 - t0
  if len < 1e-6 then
    Logger.error("⚠  Selected range is too short")
    return false
  end

  local list
  if #src > Cfg.CAPTURE_MAX_PTS then
    -- Too dense to edit point by point: capture what it plays and fit it.
    list = sampleAndFit(env, t0, t1, toLinear, nil)
    what = what .. " (fitted)"
  else
    list = {}
    for _, e in ipairs(src) do
      list[#list + 1] = {
        tn = clamp01((e.t - t0) / len), v = toLinear(e.v),
        shape = e.shape, tension = e.tension,
      }
    end
    table.sort(list, function(a, b) return a.tn < b.tn end)
  end

  -- Boundary values: what the envelope actually does at the range edges.
  if #list == 0 or list[1].tn > Engine.EPS_TN then
    local v0 = evalLinear(env, t0, toLinear)
    if v0 then table.insert(list, 1, { tn = 0.0, v = v0, shape = 0, tension = 0.0 }) end
  end
  if #list == 0 or list[#list].tn < 1.0 - Engine.EPS_TN then
    local v1 = evalLinear(env, t1, toLinear)
    if v1 then list[#list + 1] = { tn = 1.0, v = v1, shape = 0, tension = 0.0 } end
  end

  if applyList(list, what) then
    S.edit_target = {
      kind = "env", env = env, t0 = t0, t1 = t1,
      label = string.format("%s  [%.2fs – %.2fs]", ename or "", t0 + offset, t1 + offset),
    }
    return true
  end
  return false
end

-- ── Selected envelope points ──────────────────────────────────
-- The span of the 2+ selected points of env (default: the active envelope)
-- as a write / capture target:
--   { kind = "env", env, t0, t1, offset, n_sel, label }  (t0/t1 in envelope time base)
-- or nil, reason. Used by the capture (before the time selection) and, as
-- DRAW's own last-resort write target, by the Envelope points button when
-- there is neither a razor edit nor a time selection.
function M.resolvePointsSelection(env)
  env = env or ReaperUtils.getActiveEnvelope()
  if not env then return nil, "Select envelope points" end
  local _, ename = reaper.GetEnvelopeName(env)
  local offset   = envTimeOffset(env)
  local t_lo, t_hi, n_sel = math.huge, -math.huge, 0
  for i = 0, reaper.CountEnvelopePointsEx(env, -1) - 1 do
    local ok, t, _, _, _, selected = reaper.GetEnvelopePointEx(env, -1, i)
    if ok and selected then
      n_sel = n_sel + 1
      if t < t_lo then t_lo = t end
      if t > t_hi then t_hi = t end
    end
  end
  if n_sel < 2 or t_hi - t_lo <= 1e-6 then return nil, "Select 2+ envelope points" end
  return {
    kind = "env", env = env, t0 = t_lo, t1 = t_hi, offset = offset, n_sel = n_sel,
    label = string.format("%s  %d pts [%.2fs – %.2fs]", ename or "", n_sel, t_lo + offset, t_hi + offset),
  }
end

-- ── Selection resolution (capture) ────────────────────────────
-- Describes what the current REAPER selection designates, with the same
-- priority as the capture: selected automation item > 2+ selected envelope
-- points > time selection on the active envelope.
-- Returns { kind = "ai", env, ai, ai_idx, label }
--      or { kind = "env", env, t0, t1, offset, n_sel, label }   (t0/t1 in envelope time base)
--      or nil, reason.
function M.resolveSelection()
  local ai = ReaperUtils.getSelectedAI()
  if ai then
    local env = ReaperUtils.getFreshEnv(ai)
    if not env then return nil, "Automation item envelope not found" end
    return {
      kind = "ai", env = env, ai = ai, ai_idx = ai.ai_idx,
      label = string.format("%s › %s  [AI %d]", ai.tname or "", ai.ename or "", ai.ai_idx),
    }
  end

  local env = ReaperUtils.getActiveEnvelope()
  if not env then
    return nil, "Select an automation item, an envelope lane, or a track with a visible envelope"
  end
  local _, ename = reaper.GetEnvelopeName(env)
  local offset   = envTimeOffset(env)

  local pts_tgt = M.resolvePointsSelection(env)
  if pts_tgt then return pts_tgt end

  local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  if ts_e - ts_s >= 0.01 then
    return {
      kind = "env", env = env, t0 = ts_s - offset, t1 = ts_e - offset, offset = offset, n_sel = 0,
      label = string.format("%s  time sel [%.2fs – %.2fs]", ename or "", ts_s, ts_e),
    }
  end
  return nil, "Select an automation item, 2+ envelope points, or set a time selection"
end

-- ── Public entry point ────────────────────────────────────────
-- Loads the current REAPER selection into the canvas (see source priority above).
function M.loadFromSelection()
  local tgt, why = M.resolveSelection()
  if not tgt then
    Logger.error("⚠  " .. why)
    return false
  end
  if tgt.kind == "ai" then return loadFromAI(tgt.ai) end
  return loadFromEnvelope(tgt.env)
end

return M
