-- ============================================================
--   MORPHWrite.lua
--   Writes the morphed result into REAPER:
--   envelope points in time selection, or a new automation item.
-- ============================================================

local M = {}

local State       = require("MORPHState")
local Logger      = require("Logger")
local EnvUtils    = require("EnvelopeUtils")
local MorphEngine = require("MORPHEngine")
local Capture     = require("MORPHCapture")
local ReaperUtils = require("ReaperUtils")
local EnvWriter   = require("EnvWriter")

-- ── Time range resolution ────────────────────────────────────

-- Returns (ts_s, ts_e, is_auto).
-- is_auto = true when no valid time selection exists (uses cursor + source length).
local function resolveTimeRange()
  local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  if ts_e - ts_s >= 0.01 then return ts_s, ts_e, false end
  local cursor = reaper.GetCursorPosition()
  local length = math.max(State.getSlotLen(1), State.getSlotLen(2), 0.1)
  return cursor, cursor + length, true
end

-- ── Neighbor value lookup ────────────────────────────────────

-- Reads the envelope value just before ts_s and at ts_e for edge continuity.
-- time_offset is the item's D_POSITION (0 for track envelopes).
-- Returns (v_prev, v_next) normalized to [0,1], either may be nil.
local function getNeighborValues(env, ts_s, ts_e, time_offset)
  if not env then return nil, nil end
  time_offset   = time_offset or 0
  local rel_s   = ts_s - time_offset
  local rel_e   = ts_e - time_offset

  local conv          = EnvUtils.detectConverter(env)
  local lo, hi, mode  = EnvUtils.resolveRange(env)
  local range         = hi - lo ; if math.abs(range) < 1e-9 then range = 1 end

  local function normalize(v_raw)
    if conv then
      if conv.type == "volume" then return conv:fromEnvelope(v_raw, mode)
      else                          return conv:fromNative(v_raw) end
    end
    local vf = reaper.ScaleFromEnvelopeMode(mode, v_raw)
    if mode == 1 then return vf end
    return (vf - lo) / range
  end

  local v_prev, t_prev_best = nil, -math.huge
  local n = reaper.CountEnvelopePointsEx(env, -1)
  if n and n > 0 then
    for i = 0, n - 1 do
      local ok, t, v = reaper.GetEnvelopePointEx(env, -1, i)
      if ok and t < rel_s - 0.0001 and t > t_prev_best then
        t_prev_best = t ; v_prev = normalize(v)
      end
    end
  end

  local v_next
  local ok2, val = reaper.Envelope_Evaluate(env, rel_e, 0, 0)
  if ok2 and ok2 >= 0 then v_next = normalize(val) end

  return v_prev, v_next
end

-- ── Take envelope lookup ─────────────────────────────────────

-- Returns the first visible take envelope on an item's active take.
-- Returns (env, ename, take) or (nil, nil, take_or_nil).
local function findVisibleTakeEnv(item)
  local take = reaper.GetActiveTake(item)
  if not take then return nil, nil, nil end
  for ei = 0, reaper.CountTakeEnvelopes(take) - 1 do
    local env = reaper.GetTakeEnvelope(take, ei)
    if EnvUtils.isVisible(env) then
      local _, ename = reaper.GetEnvelopeName(env)
      return env, ename, take
    end
  end
  return nil, nil, take
end

-- ── Target builder ───────────────────────────────────────────

-- Builds a complete target record for a single item/envelope.
-- Computes time_offset, clamps ts to item bounds, reads neighbor values,
-- and calls MorphEngine to produce the point list.
-- Returns (target_table, nil) or (nil, error_string).
local function buildItemTarget(env, ename, parent_item, parent_take, ts_s, ts_e, is_auto)
  local time_offset = reaper.GetMediaItemInfo_Value(parent_item, "D_POSITION")
  local item_len    = reaper.GetMediaItemInfo_Value(parent_item, "D_LENGTH")
  local item_end    = time_offset + item_len

  local my_ts_s, my_ts_e
  if is_auto then
    -- No time selection: use full item bounds
    my_ts_s = time_offset
    my_ts_e = item_end
  elseif ts_s >= time_offset and ts_e <= item_end then
    -- TS fully inside item: use as-is
    my_ts_s = ts_s
    my_ts_e = ts_e
  else
    -- TS outside or partially outside item: use full item bounds
    my_ts_s = time_offset
    my_ts_e = item_end
  end

  local v_prev, v_next = getNeighborValues(env, my_ts_s, my_ts_e, time_offset)
  local pts            = MorphEngine.buildMorphSamples(v_prev, v_next)

  local tr_num = 0
  local ptrack = reaper.GetMediaItemInfo_Value(parent_item, "P_TRACK")
  if ptrack and ptrack ~= 0 then
    tr_num = math.floor(reaper.GetMediaTrackInfo_Value(ptrack, "IP_TRACKNUMBER"))
  end

  return {
    env         = env,
    ename       = ename,
    parent_item = parent_item,
    parent_take = parent_take,
    time_offset = time_offset,
    ts_s        = my_ts_s,
    ts_e        = my_ts_e,
    rel_s       = my_ts_s - time_offset,
    rel_e       = my_ts_e - time_offset,
    ts_len      = my_ts_e - my_ts_s,
    pts         = pts,
    tr_num      = tr_num,
  }, nil
end

-- ── Status tag builder ───────────────────────────────────────

local function makeTag(ctx_data)
  if ctx_data.n_items and ctx_data.n_items > 1 then
    return ctx_data.n_items .. " items"
  end
  if ctx_data.is_item_env then
    local idx = ctx_data.parent_item and ReaperUtils.getItemIndexOnTrack(ctx_data.parent_item)
    if idx then return string.format("TRK_%d·I%d", ctx_data.tr_num, idx) end
    return string.format("TRK_%d·Item", ctx_data.tr_num)
  end
  return string.format("TRK_%d", ctx_data.tr_num)
end

-- ── Write preparation ────────────────────────────────────────
-- Validates slots and resolves the target envelope(s).
-- Returns a ctx table or nil (sets Logger message on failure).
local function prepareWrite()
  if not State.slotReady(1) or not State.slotReady(2) then
    Logger.error("⚠  Capture Source 1 and Source 2") ; return nil
  end

  if State.slot1_type == "ai" then State.prev_key1 = nil end
  if State.slot2_type == "ai" then State.prev_key2 = nil end
  Capture.refreshCache()

  -- Lanes picked in the lane popup ("All lanes"): taken now so a list never
  -- outlives this write.
  local resolved = EnvWriter.takeResolvedTargets()

  -- Razor edit: highest priority — envelope lane areas override all selection-based paths.
  local razor = ReaperUtils.getRazorEditTargets()
  if razor then
    local targets      = {}
    local first_ename  = nil
    local mixed        = false
    local first_tr_num = 0

    for _, rtgt in ipairs(razor) do
      local _, ename = reaper.GetEnvelopeName(rtgt.env)
      local p_track  = reaper.GetEnvelopeInfo_Value(rtgt.env, "P_TRACK")
      local tr_num   = 0
      if p_track and p_track ~= 0 then
        tr_num = math.floor(reaper.GetMediaTrackInfo_Value(p_track, "IP_TRACKNUMBER"))
      end
      -- Read neighbor values so the morph blends smoothly at the range edges.
      local v_prev, v_next = getNeighborValues(rtgt.env, rtgt.ts_s, rtgt.ts_e, 0)
      local pts            = MorphEngine.buildMorphSamples(v_prev, v_next)
      targets[#targets + 1] = {
        env         = rtgt.env,
        ename       = ename,
        parent_item = nil,
        parent_take = nil,
        time_offset = 0,
        ts_s        = rtgt.ts_s,
        ts_e        = rtgt.ts_e,
        rel_s       = rtgt.ts_s,
        rel_e       = rtgt.ts_e,
        ts_len      = rtgt.ts_e - rtgt.ts_s,
        pts         = pts,
        tr_num      = tr_num,
      }
      if not first_ename then
        first_ename = ename ; first_tr_num = tr_num
      elseif ename ~= first_ename then
        mixed = true
      end
    end

    local common_ename = mixed and "mixed" or (first_ename or "?")
    return {
      targets     = targets,
      is_item_env = false,
      n_items     = #targets,
      ename       = common_ename,
      tr_num      = first_tr_num,
    }
  end

  local ts_s, ts_e, is_auto = resolveTimeRange()

  -- Path 0a: every lane of one item, picked with "All lanes" in the popup.
  if resolved and #resolved > 0 then
    local targets = {}
    for _, r in ipairs(resolved) do
      local _, ename = reaper.GetEnvelopeName(r.env)
      local tgt, err = buildItemTarget(r.env, ename, r.parent_item, r.parent_take, r.ts_s, r.ts_e, false)
      if not tgt then Logger.error("⚠  " .. err) ; return nil end
      targets[#targets + 1] = tgt
    end
    return { targets=targets, is_item_env=true, n_items=#targets,
             ename=(#targets > 1) and "mixed" or targets[1].ename, tr_num=targets[1].tr_num }
  end

  -- Path 0: explicit envelope override from multi-lane popup
  local ov_env, ov_ts_s, ov_ts_e, ov_offset, ov_item, ov_take = EnvWriter.getEnvOverride()
  if ov_env then
    EnvWriter.clearEnvOverride()
    local _, ename = reaper.GetEnvelopeName(ov_env)
    local tgt, err = buildItemTarget(ov_env, ename, ov_item, ov_take, ov_ts_s, ov_ts_e, false)
    if not tgt then Logger.error("⚠  " .. err) ; return nil end
    return { targets={tgt}, is_item_env=true, n_items=1, ename=ename, tr_num=tgt.tr_num }
  end

  -- Path A: explicitly selected envelope
  local sel_env = reaper.GetSelectedEnvelope(0)
  if sel_env then
    if not EnvUtils.isVisible(sel_env) then
      local _, en = reaper.GetEnvelopeName(sel_env)
      Logger.error("⚠  Envelope '" .. en .. "' is not visible or inactive — show it first")
      return nil
    end
    local _, ename = reaper.GetEnvelopeName(sel_env)
    local p_take   = reaper.GetEnvelopeInfo_Value(sel_env, "P_TAKE")
    local p_item_v = reaper.GetEnvelopeInfo_Value(sel_env, "P_ITEM")
    local p_track  = reaper.GetEnvelopeInfo_Value(sel_env, "P_TRACK")

    if p_take and p_take ~= 0 then
      local parent_item = reaper.GetMediaItemTake_Item(p_take)
      local tgt, err    = buildItemTarget(sel_env, ename, parent_item, p_take, ts_s, ts_e, is_auto)
      if not tgt then Logger.error("⚠  " .. err) ; return nil end
      return { targets={tgt}, is_item_env=true, n_items=1, ename=ename, tr_num=tgt.tr_num }

    elseif p_item_v and p_item_v ~= 0 then
      local tgt, err = buildItemTarget(sel_env, ename, p_item_v, nil, ts_s, ts_e, is_auto)
      if not tgt then Logger.error("⚠  " .. err) ; return nil end
      return { targets={tgt}, is_item_env=true, n_items=1, ename=ename, tr_num=tgt.tr_num }

    else
      local tr_num = 0
      if p_track and p_track ~= 0 then
        tr_num = math.floor(reaper.GetMediaTrackInfo_Value(p_track, "IP_TRACKNUMBER"))
      end
      local v_prev, v_next = getNeighborValues(sel_env, ts_s, ts_e, 0)
      local pts            = MorphEngine.buildMorphSamples(v_prev, v_next)
      local tgt = {
        env=sel_env, ename=ename, parent_item=nil, parent_take=nil,
        time_offset=0, ts_s=ts_s, ts_e=ts_e,
        rel_s=ts_s, rel_e=ts_e, ts_len=ts_e-ts_s,
        pts=pts, tr_num=tr_num,
      }
      return { targets={tgt}, is_item_env=false, n_items=1, ename=ename, tr_num=tr_num }
    end
  end

  -- Path B: selected media items
  local n_sel = reaper.CountSelectedMediaItems(0)
  if n_sel == 1 then
    local item             = reaper.GetSelectedMediaItem(0, 0)
    local env, ename, take = findVisibleTakeEnv(item)
    if env then
      -- Single item with a visible take envelope → write to it
      local tgt, err = buildItemTarget(env, ename, item, take, ts_s, ts_e, is_auto)
      if not tgt then Logger.error("⚠  " .. err) ; return nil end
      return { targets={tgt}, is_item_env=true, n_items=1, ename=ename, tr_num=tgt.tr_num }
    end
    -- No visible take envelope → fall through to Path C (track envelope)
  elseif n_sel > 1 then
    -- Multiple items: all must have a visible take FX envelope
    local targets      = {}
    local first_ename  = nil
    local mixed_ename  = false

    for i = 0, n_sel - 1 do
      local item             = reaper.GetSelectedMediaItem(0, i)
      local env, ename, take = findVisibleTakeEnv(item)
      if not env then
        local idx    = ReaperUtils.getItemIndexOnTrack(item)
        local ptrack = reaper.GetMediaItemInfo_Value(item, "P_TRACK")
        local tnum   = (ptrack and ptrack ~= 0)
          and math.floor(reaper.GetMediaTrackInfo_Value(ptrack, "IP_TRACKNUMBER")) or "?"
        Logger.error(string.format(
          "⚠  Item %s (TRK_%s) has no visible FX envelope — show one first",
          tostring(idx or "?"), tostring(tnum)))
        return nil
      end
      local tgt, err = buildItemTarget(env, ename, item, take, ts_s, ts_e, is_auto)
      if not tgt then Logger.error("⚠  " .. err) ; return nil end
      targets[#targets + 1] = tgt
      if not first_ename then first_ename = ename
      elseif ename ~= first_ename then mixed_ename = true end
    end

    local common_ename = mixed_ename and "mixed" or (first_ename or "?")
    return { targets=targets, is_item_env=true, n_items=n_sel,
             ename=common_ename, tr_num=0 }
  end

  -- Path C: track with no envelope selected
  if reaper.GetSelectedTrack(0, 0) then
    Logger.error("⚠  No env track selected (click on its lane)")
  else
    Logger.error("⚠  No track or media item selected")
  end
  return nil
end

-- ── Public API ───────────────────────────────────────────────

-- Writes morphed envelope points into the time selection (or cursor position).
function M.generateTimeSelection()
  local ctx = prepareWrite()
  if not ctx then return end

  reaper.PreventUIRefresh(1)
  local total_pts = 0
  for _, tgt in ipairs(ctx.targets) do
    reaper.DeleteEnvelopePointRangeEx(tgt.env, -1, tgt.rel_s - 0.0001, tgt.rel_e + 0.0001)
    EnvWriter.insertPoints(tgt.env, tgt.pts, tgt.rel_s, tgt.ts_len)
    reaper.Envelope_SortPointsEx(tgt.env, -1)
    if tgt.parent_item then reaper.UpdateItemInProject(tgt.parent_item) end
    total_pts = total_pts + #tgt.pts
  end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()

  local tag = makeTag({
    is_item_env = ctx.is_item_env,
    tr_num      = ctx.targets[1].tr_num,
    parent_item = ctx.targets[1].parent_item,
    n_items     = ctx.n_items,
  })
  Logger.ok(string.format("✔ [%s] %s | %.0f%%  %d pts",
    tag, ctx.ename, State.morph * 100, total_pts))
end

-- Replaces the content of every selected automation item with the morph.
local function replaceSelectedAIs(targets)
  if not State.slotReady(1) or not State.slotReady(2) then
    Logger.error("⚠  Capture Source 1 and Source 2") ; return
  end
  if State.slot1_type == "ai" then State.prev_key1 = nil end
  if State.slot2_type == "ai" then State.prev_key2 = nil end
  Capture.refreshCache()

  reaper.PreventUIRefresh(1)
  local total_pts = 0
  -- No neighbor values: AI containers don't need edge continuity.
  local pts = MorphEngine.buildMorphSamples(nil, nil)
  for _, tgt in ipairs(targets) do
    EnvWriter.rewriteAutomationItem(tgt.env, tgt.ai_idx, pts)
    total_pts = total_pts + #pts
  end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()

  local tag = makeTag({ is_item_env=false, tr_num=targets[1].track_num, n_items=#targets })
  Logger.ok(string.format("✔ [%s] %s – %d AI replaced | %.0f%%  %d pts",
    tag, targets[1].ename, #targets, State.morph * 100, total_pts))
end

-- Writes the morph as an automation item for each resolved target.
-- Priority (EnvWriter.pickAITargets): razor edit > selected automation items
-- (replaced in place) > time selection. For razor / time selection, an AI
-- already sitting on exactly the same bounds is overwritten instead of
-- stacking a new one on top. Not supported on take/item-FX envelopes or the
-- Tempo Map.
function M.generateAutomationItem()
  local ai_targets = EnvWriter.getAIReplaceTargets()
  if ai_targets then
    replaceSelectedAIs(ai_targets)
    return
  end

  local ctx = prepareWrite()
  if not ctx then return end

  if ctx.is_item_env then
    Logger.error("⚠  Automation items not supported on item envelopes — use Envelope Points")
    return
  end

  reaper.PreventUIRefresh(1)
  local total_pts  = 0
  local n_inserted = 0
  local n_replaced = 0

  for _, tgt in ipairs(ctx.targets) do
    local _, tgt_ename = reaper.GetEnvelopeName(tgt.env)
    if tgt_ename == "Tempo map" then
      Logger.error("⚠  Automation items not supported on Tempo track — use Envelope Points")
    else
      -- Rebuild pts without neighbor values: AI containers don't need edge continuity.
      tgt.pts = MorphEngine.buildMorphSamples(nil, nil)
      local ai_idx, replaced = EnvWriter.commitOrReplaceAutomationItem(tgt.env, tgt.pts, tgt.ts_s, tgt.ts_e)
      if ai_idx >= 0 then
        total_pts = total_pts + #tgt.pts
        if replaced then n_replaced = n_replaced + 1 else n_inserted = n_inserted + 1 end
      else
        Logger.error("⚠  InsertAutomationItem failed")
      end
    end
  end

  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()

  if n_inserted + n_replaced > 0 then
    local tag = makeTag({ is_item_env=false, tr_num=ctx.targets[1].tr_num, n_items=n_inserted + n_replaced })
    Logger.ok(string.format("✔ [%s] %s – %d AI inserted, %d replaced | %.0f%%  %d pts",
      tag, ctx.ename, n_inserted, n_replaced, State.morph * 100, total_pts))
  end
end

return M
