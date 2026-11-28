-- ============================================================
--   DRAWWrite.lua
--   REAPER API integration for the DRAW tool.
--   Envelope point insertion and automation item creation / replacement.
-- ============================================================

local M = {}

local S          = require("DRAWState")
local Engine     = require("DRAWEngine")
local Logger     = require("Logger")
local EnvWriter  = require("EnvWriter")
local EnvUtils   = require("EnvelopeUtils")
local EnvConvert = require("EnvConvert")

-- ── Envelope range write that protects the outside ───────────
-- Replaces the points in [t0, t1] (envelope time base) with pts, without
-- altering the envelope outside the range:
--   * the values the envelope had at t0 and t1 are read first; when the
--     curve starts / ends with a different value, a boundary point carrying
--     the original value is written at the edge and the curve is squeezed
--     inside by a tiny guard, so the segments leading in and out keep their
--     original slope;
--   * the shape of the segment that was leaving t1 is kept for the last
--     written point, so the segment towards the next existing point does
--     not change type.
-- Written points stay selected so a re-capture / re-apply targets them.
local EPS_V = Engine.EPS_V

local function writeEnvRange(env, t0, t1, pts)
  local conv         = EnvUtils.detectConverter(env)
  local lo, hi, mode = EnvUtils.resolveRange(env)
  local len          = t1 - t0
  local function toLin(v_raw) return EnvConvert.fromEnvValue(v_raw, conv, lo, hi, mode) end
  local function toRaw(v)     return EnvConvert.toEnvValue(v, conv, lo, hi, mode) end

  -- Original boundary values.
  local ok0, v0_raw = reaper.Envelope_Evaluate(env, t0, 0, 0)
  local ok1, v1_raw = reaper.Envelope_Evaluate(env, t1, 0, 0)
  local v0_lin = (ok0 and ok0 >= 0 and v0_raw) and toLin(v0_raw) or nil
  local v1_lin = (ok1 and ok1 >= 0 and v1_raw) and toLin(v1_raw) or nil

  -- Shape of the segment that was leaving t1 (last original point at or before t1).
  local shape_after, ten_after = 0, 0.0
  for i = 0, reaper.CountEnvelopePointsEx(env, -1) - 1 do
    local ok, t, _, sh, ten = reaper.GetEnvelopePointEx(env, -1, i)
    if ok and t <= t1 + 1e-6 then shape_after, ten_after = sh or 0, ten or 0.0 end
  end

  reaper.DeleteEnvelopePointRangeEx(env, -1, t0 - 0.0001, t1 + 0.0001)

  local GUARD      = math.max(0.001, len * 0.001)
  local keep_start = v0_lin ~= nil and math.abs(v0_lin - pts[1].v)    > EPS_V
  local keep_end   = v1_lin ~= nil and math.abs(v1_lin - pts[#pts].v) > EPS_V
  local w_s = keep_start and (t0 + GUARD) or t0
  local w_e = keep_end   and (t1 - GUARD) or t1

  if keep_start then
    reaper.InsertEnvelopePointEx(env, -1, t0, v0_raw, 0, 0.0, true, true)
  end
  for k, p in ipairs(pts) do
    local sh, ten = p.shape, p.tension
    if k == #pts and not keep_end then sh, ten = shape_after, ten_after end
    reaper.InsertEnvelopePointEx(env, -1, w_s + p.tn * (w_e - w_s), toRaw(p.v), sh, ten, true, true)
  end
  if keep_end then
    reaper.InsertEnvelopePointEx(env, -1, t1, v1_raw, shape_after, ten_after, true, true)
  end
  reaper.Envelope_SortPointsEx(env, -1)
end

-- ── Write over the selected envelope points ───────────────────
-- DRAW's own last-resort target for the Envelope points button, used only
-- when the shared rule finds nothing (no razor edit, no time selection):
-- the span of the 2+ selected points of the active envelope, the envelope
-- outside it preserved. Returns true on success.
function M.applyToSelectedPoints(pts)
  if #pts < 1 then
    Logger.error("⚠  Nothing to write")
    return false
  end
  local DRAWLoad = require("DRAWLoad")
  local tgt, why = DRAWLoad.resolvePointsSelection()
  if not tgt then
    Logger.error("⚠  " .. why)
    return false
  end
  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)
  writeEnvRange(tgt.env, tgt.t0, tgt.t1, pts)
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("ReaCurve DRAW: Write over selected points", -1)
  Logger.ok(string.format("✔ Written over %s  (%d pts)", tgt.label or "selected points", #pts))
  return true
end

-- ── Insert as plain envelope points ──────────────────────────
-- Same targets as the other tools (EnvWriter.resolveTargets): razor edit
-- envelope-lane areas, else the time selection / item selection. Each range
-- is written with the envelope outside it preserved (writeEnvRange). Take
-- envelopes use item-relative time.
function M.insertEnvelope(pts)
  if #pts < 1 then
    Logger.error("⚠  Nothing to insert — draw some points first")
    return
  end
  local targets = EnvWriter.resolveTargets()
  if not targets then return end

  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)
  for _, tgt in ipairs(targets) do
    local time_offset = tgt.time_offset or 0
    writeEnvRange(tgt.env, tgt.ts_s - time_offset, tgt.ts_e - time_offset, pts)
  end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("ReaCurve DRAW: Insert Envelope", -1)
  Logger.ok(string.format("✔ Envelope inserted  (%d pts × %d target(s))", #pts, #targets))
end

-- ── Insert / replace automation items ─────────────────────────
-- Priority (EnvWriter.pickAITargets): razor edit > selected automation items
-- (replaced in place) > time selection / item selection. For razor / time
-- selection, an AI already sitting on the same bounds is overwritten instead
-- of stacking a new one on top.
function M.insertAutomationItem(pts)
  if #pts < 1 then
    Logger.error("⚠  Nothing to insert — draw some points first")
    return
  end

  -- Selected AIs: rewrite their content, keep position / length / pool.
  local ai_targets = EnvWriter.getAIReplaceTargets()
  if ai_targets then
    reaper.Undo_BeginBlock()
    reaper.PreventUIRefresh(1)
    for _, tgt in ipairs(ai_targets) do
      EnvWriter.rewriteAutomationItem(tgt.env, tgt.ai_idx, pts)
    end
    reaper.PreventUIRefresh(-1)
    reaper.UpdateArrange()
    reaper.Undo_EndBlock("ReaCurve DRAW: Replace Automation Item", -1)
    Logger.ok(string.format("✔ %d automation item(s) replaced — %d pts", #ai_targets, #pts))
    return
  end

  local targets = EnvWriter.resolveTargets()
  if not targets then return end

  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)
  local n_inserted, n_replaced = 0, 0
  for _, tgt in ipairs(targets) do
    local env, ts_s, ts_e = tgt.env, tgt.ts_s, tgt.ts_e
    local _, en = reaper.GetEnvelopeName(env)
    if (tgt.time_offset or 0) ~= 0 then
      Logger.error("⚠  Automation items not supported on take FX envelopes — use Envelope Points")
    elseif en == "Tempo map" then
      Logger.error("⚠  Automation items not supported on Tempo track")
    else
      local ai_idx, replaced = EnvWriter.commitOrReplaceAutomationItem(env, pts, ts_s, ts_e)
      if ai_idx >= 0 then
        if replaced then n_replaced = n_replaced + 1 else n_inserted = n_inserted + 1 end
      else
        Logger.error("⚠  InsertAutomationItem failed")
      end
    end
  end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("ReaCurve DRAW: Insert Automation Item", -1)
  if n_inserted + n_replaced > 0 then
    Logger.ok(string.format("✔ %d automation item(s) inserted, %d replaced — %d pts",
      n_inserted, n_replaced, #pts))
  end
end

return M
