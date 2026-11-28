-- ============================================================
--   CommonFunction/EnvWriter.lua
--   Shared envelope-writing utilities used by RAND, LFO, MORPH.
--
--   Exports:
--     getEffectiveRange()                      → ts_s, ts_e, time_offset, has_item
--     resolveTarget()                          → env, ts_s, ts_e, time_offset
--     insertPoints(env, pts, ts_s, ts_len, target_idx)
--     finalizeAutomationItem(env, ts_s, ts_e)  → ai_idx
--     commitAutomationItem(env, pts, ts_s, ts_e) → ai_idx
--     getSelectedAITargets()                   → list of AI targets or nil
--     prepareAIRewrite(env, ai_idx)            → pos, len
--     rewriteAutomationItem(env, ai_idx, pts)
-- ============================================================

local M = {}

local Logger      = require("Logger")
local EnvUtils    = require("EnvelopeUtils")
local EnvConvert  = require("EnvConvert")
local ReaperUtils = require("ReaperUtils")

local toEnvValue = EnvConvert.toEnvValue

-- ── Multi-envelope override ───────────────────────────────────
-- Set by the envelope-selection popup in Widgets before calling the
-- generate callback; consumed (and cleared) by resolveTarget().
local _ov_env, _ov_ts_s, _ov_ts_e, _ov_offset   = nil, nil, nil, nil
local _ov_parent_item, _ov_parent_take           = nil, nil

-- Stores an explicit envelope + time range for the next resolveTarget() call.
-- Called by Widgets when the user picks an envelope from the multi-lane popup.
function M.setEnvOverride(env, ts_s, ts_e, time_offset, parent_item, parent_take)
  _ov_env         = env
  _ov_ts_s        = ts_s
  _ov_ts_e        = ts_e
  _ov_offset      = time_offset or 0
  _ov_parent_item = parent_item
  _ov_parent_take = parent_take
end

-- Returns the current override tuple (env, ts_s, ts_e, offset, parent_item, parent_take)
-- or nil when no override is set.
function M.getEnvOverride()
  if not _ov_env then return nil end
  return _ov_env, _ov_ts_s, _ov_ts_e, _ov_offset, _ov_parent_item, _ov_parent_take
end

-- Clears the envelope override after it has been consumed.
function M.clearEnvOverride()
  _ov_env = nil ; _ov_ts_s = nil ; _ov_ts_e = nil ; _ov_offset = nil
  _ov_parent_item = nil ; _ov_parent_take = nil
end

-- ── Effective range ──────────────────────────────────────────
-- Priority:
--   1. Item selected → time_offset = item_s
--      a. Time selection fully inside item bounds → use TS as-is
--      b. Otherwise (no TS, partial overlap, or TS outside) → full item bounds
--   2. No item → time selection only (time_offset = 0)
--
-- Returns: ts_s, ts_e, time_offset, has_item
-- Returns nil when no item and no valid time selection.
function M.getEffectiveRange()
  if reaper.CountSelectedMediaItems(0) > 0 then
    local item   = reaper.GetSelectedMediaItem(0, 0)
    local item_s = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_e = item_s + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")

    local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
    local has_ts     = (ts_e - ts_s) >= 0.01

    -- Use TS only when it is entirely contained within the item.
    -- A partial overlap or a TS extending outside the item falls back to
    -- the full item bounds so the whole item is always covered.
    if has_ts and ts_s >= item_s and ts_e <= item_e then
      return ts_s, ts_e, item_s, true
    end

    if item_e - item_s >= 0.01 then
      return item_s, item_e, item_s, true
    end
    return nil
  end

  local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  if ts_e - ts_s < 0.01 then return nil end
  return ts_s, ts_e, 0, false
end

-- ── Target resolution ────────────────────────────────────────
-- Returns: env, ts_s, ts_e, time_offset
-- time_offset = item D_POSITION for take envelopes, 0 for track envelopes.
-- Points must be written at (t - time_offset) for take envelopes.
function M.resolveTarget()
  -- ── Priority 0: explicit override from multi-envelope popup ──
  if _ov_env then
    local env, ts_s, ts_e, offset = _ov_env, _ov_ts_s, _ov_ts_e, _ov_offset
    M.clearEnvOverride()
    return env, ts_s, ts_e, offset
  end

  -- ── Priority 1: explicitly selected TRACK envelope ───────────
  -- A selected track envelope always wins over any selected media item.
  -- Take envelopes (P_TAKE != 0) fall through to the item handling below.
  local sel_env = reaper.GetSelectedEnvelope(0)
  if sel_env then
    local p_take = reaper.GetEnvelopeInfo_Value(sel_env, "P_TAKE")
    if not p_take or p_take == 0 then
      if not EnvUtils.isVisible(sel_env) then
        local _, en = reaper.GetEnvelopeName(sel_env)
        Logger.error("⚠  Envelope '" .. en .. "' is not visible") ; return nil
      end
      local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
      if ts_e - ts_s < 0.01 then
        Logger.error("⚠  Select an envelope lane and set a time selection") ; return nil
      end
      return sel_env, ts_s, ts_e, 0
    end
    -- Take envelope selected → fall through to item handling
  end

  -- ── Case 1: selected media item ──────────────────────────────
  if reaper.CountSelectedMediaItems(0) > 0 then
    local item = reaper.GetSelectedMediaItem(0, 0)
    local take = reaper.GetActiveTake(item)
    if not take then
      Logger.error("⚠  Selected item has no active take") ; return nil
    end

    -- Collect all visible take envelopes on this item
    local vis_envs = {}
    for e = 0, reaper.CountTakeEnvelopes(take) - 1 do
      local env = reaper.GetTakeEnvelope(take, e)
      if EnvUtils.isVisible(env) then vis_envs[#vis_envs + 1] = env end
    end

    if #vis_envs == 0 then
      -- No visible take FX envelope → fall through to track envelope check below
    elseif #vis_envs == 1 then
      -- Exactly one visible take envelope → auto-select it, no click required
      local ts_s, ts_e, time_offset = M.getEffectiveRange()
      if not ts_s then Logger.error("⚠  Selected item is too short") ; return nil end
      return vis_envs[1], ts_s, ts_e, time_offset
    else
      -- Multiple visible take envelopes → require an explicit lane click
      -- (the multi-lane popup in drawInsertPanel sets an override before reaching here)
      for _, env in ipairs(vis_envs) do
        if env == sel_env then
          local ts_s, ts_e, time_offset = M.getEffectiveRange()
          if not ts_s then Logger.error("⚠  Selected item is too short") ; return nil end
          return env, ts_s, ts_e, time_offset
        end
      end
      Logger.error("⚠  Multiple FX lanes visible — click a lane to select it")
      return nil
    end
    -- #vis_envs == 0: fall through to track envelope check
  end

  -- ── Case 2: take FX envelope selected without item selected ──
  -- Apply item-bounds + TS-inside-item logic (same as when item is selected).
  if sel_env then
    if not EnvUtils.isVisible(sel_env) then
      local _, en = reaper.GetEnvelopeName(sel_env)
      Logger.error("⚠  Envelope '" .. en .. "' is not visible") ; return nil
    end
    local p_take = reaper.GetEnvelopeInfo_Value(sel_env, "P_TAKE")
    if p_take and p_take ~= 0 then
      local parent_item = reaper.GetMediaItemTake_Item(p_take)
      if parent_item then
        local item_s = reaper.GetMediaItemInfo_Value(parent_item, "D_POSITION")
        local item_e = item_s + reaper.GetMediaItemInfo_Value(parent_item, "D_LENGTH")
        local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
        local has_ts     = ts_e - ts_s >= 0.01
        local inside     = has_ts and ts_s >= item_s and ts_e <= item_e
        local eff_s      = inside and ts_s or item_s
        local eff_e      = inside and ts_e or item_e
        return sel_env, eff_s, eff_e, item_s
      end
    end
    -- Generic fallback (e.g. track envelope that escaped Priority 1 — shouldn't happen)
    local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
    if ts_e - ts_s < 0.01 then
      Logger.error("⚠  Select an envelope lane and set a time selection") ; return nil
    end
    return sel_env, ts_s, ts_e, 0
  end

  Logger.error("⚠  Select a media item + take FX lane, or set a time selection + envelope lane")
  return nil
end

-- ── Multi-target resolution ──────────────────────────────────

-- Pre-resolved target list injected by the multi-item popup flow in Widgets.
-- Consumed (and cleared) by the next resolveTargets() call.
local _resolved_targets = nil

-- Stores a pre-resolved list so the next resolveTargets() call returns it directly.
-- Used by Widgets after all sequential lane-selection popups have been confirmed,
-- so the entire multi-item operation lands in a single write pass / undo block.
function M.setResolvedTargets(list)
  _resolved_targets = list
end

-- Returns the pre-resolved list (nil when none) and clears it. For writers
-- that build their own targets instead of calling resolveTargets() (MORPH).
function M.takeResolvedTargets()
  local t = _resolved_targets
  _resolved_targets = nil
  return t
end

-- Returns a list of { env, ts_s, ts_e, time_offset } targets.
-- Priority:
--   1. Pre-resolved targets set by the popup flow (setResolvedTargets).
--      This covers both multi-item selection AND razor-edit scenarios where
--      Widgets already resolved every ambiguous lane via sequential popups.
--   2. Razor edit — direct path (no popup involved): returns only the direct
--      targets (items/envs already unambiguous). Ambiguous items are silently
--      skipped; they require the popup flow driven by getContextInfo/Widgets.
--   3. Single target from resolveTarget() wrapped in a one-element list.
-- Returns nil when no valid target can be determined.
function M.resolveTargets()
  -- Priority 1: popup-flow pre-resolved list (razor OR multi-item).
  if _resolved_targets then
    local t = _resolved_targets
    _resolved_targets = nil
    return (#t > 0) and t or nil
  end
  -- Priority 2: razor edit (direct, unambiguous targets only).
  local razor = ReaperUtils.getRazorEditTargets()
  if razor then
    return (#razor.direct_targets > 0) and razor.direct_targets or nil
  end
  -- Priority 3: standard single-target resolution.
  local env, ts_s, ts_e, offset = M.resolveTarget()
  if not env then return nil end
  return { { env=env, ts_s=ts_s, ts_e=ts_e, time_offset=offset or 0 } }
end

-- ── Point insertion ──────────────────────────────────────────
-- Converts a [{tn, v, shape, tension}] list to native envelope
-- values and inserts them. target_idx defaults to -1 (base env).
function M.insertPoints(env, pts, ts_s, ts_len, target_idx)
  target_idx = target_idx or -1
  local conv         = EnvUtils.detectConverter(env)
  local lo, hi, mode = EnvUtils.resolveRange(env)
  for _, p in ipairs(pts) do
    reaper.InsertEnvelopePointEx(env, target_idx,
      ts_s + p.tn * ts_len,
      toEnvValue(p.v, conv, lo, hi, mode),
      p.shape, p.tension, false, true)
  end
end

-- ── Automation item finalize ─────────────────────────────────
-- Call AFTER all points have been written to the base envelope.
-- Creates the automation item (absorbs base points), then deletes
-- any residual base-envelope points in the range.
-- Returns ai_idx (≥0 on success, <0 on failure).
function M.finalizeAutomationItem(env, ts_s, ts_e)
  reaper.Envelope_SortPointsEx(env, -1)
  local ai_idx = reaper.InsertAutomationItem(env, -1, ts_s, ts_e - ts_s)
  reaper.DeleteEnvelopePointRangeEx(env, -1, ts_s - 0.0001, ts_e + 0.0001)
  reaper.Envelope_SortPointsEx(env, -1)
  -- REAPER selects the AI it just created. Deselect it so that an AI is only
  -- ever selected because the user clicked it: the selection then reliably
  -- means "replace these" on the next generate (see pickAITargets).
  if ai_idx and ai_idx >= 0 then
    reaper.GetSetAutomationItemInfo(env, ai_idx, "D_UISEL", 0, true)
  end
  return ai_idx
end

-- ── Automation item commit ───────────────────────────────────
-- Convenience: insertPoints then finalizeAutomationItem.
-- Use when you have a pre-built pts list (RAND, MORPH).
-- For generators that write points themselves (LFO), call
-- finalizeAutomationItem directly after the write loop.
function M.commitAutomationItem(env, pts, ts_s, ts_e)
  M.insertPoints(env, pts, ts_s, ts_e - ts_s)
  return M.finalizeAutomationItem(env, ts_s, ts_e)
end

-- ── Selected automation items as write targets ───────────────
-- Returns a list of { env, ai_idx, ts_s, ts_e, time_offset=0, ename, track_num }
-- for every selected automation item, or nil when none is selected.
-- Used by generators that replace the content of selected AIs in place:
-- an AI selection takes priority over razor edits and time selection.
function M.getSelectedAITargets()
  local ais = ReaperUtils.getSelectedAIs()
  if #ais == 0 then return nil end
  local out = {}
  for _, ai in ipairs(ais) do
    out[#out + 1] = {
      env         = ai.env,
      ai_idx      = ai.ai_idx,
      ts_s        = ai.pos,
      ts_e        = ai.pos + ai.len,
      time_offset = 0,
      ename       = ai.ename,
      track_num   = ai.track_num,
    }
  end
  return out
end

-- ── Automation item rewrite (in place) ───────────────────────
-- Margin kept before the AI end when writing its last point: a point placed
-- exactly on the end boundary makes REAPER extend the item.
M.AI_END_MARGIN = 0.0005

-- Prepares an existing AI to receive new content: every existing point is
-- removed. The item itself is left untouched (position, length, pool id,
-- loop flag, play rate, start offset), so pooled instances follow the rewrite.
-- Returns pos, len.
function M.prepareAIRewrite(env, ai_idx)
  local pos = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_POSITION", 0, false)
  local len = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_LENGTH",   0, false)
  -- Remove every existing point (range delete, then sweep any leftovers).
  reaper.DeleteEnvelopePointRangeEx(env, ai_idx, pos - 1e6, pos + len + 1e6)
  for i = reaper.CountEnvelopePointsEx(env, ai_idx) - 1, 0, -1 do
    reaper.DeleteEnvelopePointEx(env, ai_idx, i)
  end
  return pos, len
end

-- Clamps a point time so it never reaches the AI end boundary.
function M.clampToAI(t, pos, len)
  return math.min(t, pos + len - M.AI_END_MARGIN)
end

-- Replaces the content of an existing automation item with a pre-built
-- [{tn, v, shape, tension}] list spanning the AI's full length.
function M.rewriteAutomationItem(env, ai_idx, pts)
  local pos, len     = M.prepareAIRewrite(env, ai_idx)
  local conv         = EnvUtils.detectConverter(env)
  local lo, hi, mode = EnvUtils.resolveRange(env)
  for _, p in ipairs(pts) do
    reaper.InsertEnvelopePointEx(env, ai_idx,
      M.clampToAI(pos + p.tn * len, pos, len),
      toEnvValue(p.v, conv, lo, hi, mode),
      p.shape, p.tension, false, true)
  end
  reaper.Envelope_SortPointsEx(env, ai_idx)
end

-- ── Range-based AI lookup ────────────────────────────────────
-- Tolerance (seconds) for matching an AI's bounds against a write range.
M.AI_MATCH_TOL = 0.001

-- Returns the index of the automation item on env whose bounds coincide with
-- [ts_s, ts_e] (within AI_MATCH_TOL), or nil. The topmost match wins.
-- Used so that re-generating over the same razor / time selection overwrites
-- the AI produced last time instead of stacking a new one on top.
function M.findAIAtRange(env, ts_s, ts_e)
  local tol = M.AI_MATCH_TOL
  for ai_idx = reaper.CountAutomationItems(env) - 1, 0, -1 do
    local pos = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_POSITION", 0, false)
    local len = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_LENGTH",   0, false)
    if math.abs(pos - ts_s) <= tol and math.abs(pos + len - ts_e) <= tol then
      return ai_idx
    end
  end
  return nil
end

-- Writes pts as an automation item on [ts_s, ts_e]: rewrites the existing AI
-- with those exact bounds when there is one, otherwise creates a new AI.
-- Returns ai_idx (<0 on failure), replaced (true when an AI was rewritten).
function M.commitOrReplaceAutomationItem(env, pts, ts_s, ts_e)
  local ai_idx = M.findAIAtRange(env, ts_s, ts_e)
  if ai_idx then
    M.rewriteAutomationItem(env, ai_idx, pts)
    return ai_idx, true
  end
  return M.commitAutomationItem(env, pts, ts_s, ts_e), false
end

-- Priority rule for selected automation items (pure, shared by write + UI):
--   razor edit     > selected AIs (any count) > time selection
-- A selected AI is a deliberate choice: AIs created by the generators are
-- deselected right away (see finalizeAutomationItem), so only an AI the user
-- clicked can be selected.
-- Returns the AI target list when the AIs are the write target, else nil.
function M.pickAITargets(ais, has_razor)
  if has_razor or not ais then return nil end
  return ais
end

-- Returns the selected-AI target list when, per pickAITargets, the AIs are
-- the write target; nil otherwise.
function M.getAIReplaceTargets()
  return M.pickAITargets(M.getSelectedAITargets(), ReaperUtils.getRazorEditTargets() ~= nil)
end

return M
