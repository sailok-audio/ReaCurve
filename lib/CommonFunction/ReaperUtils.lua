-- ============================================================
--   ReaperUtils.lua
--   REAPER API wrappers: AI selection, envelope lookup,
--   selection save/restore, context detection.
--   No morph business logic here.
-- ============================================================

local M = {}

local EnvUtils = require("EnvelopeUtils")

-- ── Envelope access ──────────────────────────────────────────

-- Returns a fresh envelope reference from an ai_obj { track_idx, env_idx }.
function M.getFreshEnv(ai_obj)
  local track = reaper.GetTrack(0, ai_obj.track_idx)
  if not track then return nil end
  return reaper.GetTrackEnvelope(track, ai_obj.env_idx)
end

-- Returns the selected envelope, or the first visible envelope on a fallback track.
function M.getActiveEnvelope(fallback_track)
  local env = reaper.GetSelectedEnvelope(0)
  if env then return env end
  local track = fallback_track or reaper.GetSelectedTrack(0, 0)
  if not track then return nil end
  for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
    local e = reaper.GetTrackEnvelope(track, ei)
    local h = reaper.GetEnvelopeInfo_Value(e, "I_TCPH")
    if h and h > 0 then return e end
  end
  return nil
end

-- ── Label formatting ─────────────────────────────────────────

-- Builds a short display label: "TRK_N › EnvName  · extra".
function M.formatSlotLabel(tname, ename, extra)
  local t = (tname or ""):gsub("^[Tt]rack%s*", "T"):gsub("^TRACK%s*", "T")
  if #t > 14 then t = t:sub(1, 13) .. "…" end
  local e = ename or ""
  if #e > 18 then e = e:sub(1, 17) .. "…" end
  if extra and extra ~= "" then
    return string.format("%s › %s  · %s", t, e, extra)
  end
  return string.format("%s › %s", t, e)
end

-- ── AI selection ─────────────────────────────────────────────

-- Deselects all automation items in the project.
function M.deselectAllAIs()
  for ti = 0, reaper.CountTracks(0) - 1 do
    local track = reaper.GetTrack(0, ti)
    for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
      local env = reaper.GetTrackEnvelope(track, ei)
      for ai = 0, reaper.CountAutomationItems(env) - 1 do
        reaper.GetSetAutomationItemInfo(env, ai, "D_UISEL", 0, true)
      end
    end
  end
end

-- Returns the first selected automation item (highest stack index wins),
-- or nil if none is selected.
function M.getSelectedAI()
  for ti = 0, reaper.CountTracks(0) - 1 do
    local track = reaper.GetTrack(0, ti)
    for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
      local env      = reaper.GetTrackEnvelope(track, ei)
      local ai_count = reaper.CountAutomationItems(env)
      -- Iterate in reverse to prefer the topmost AI in the stack.
      for ai_idx = ai_count - 1, 0, -1 do
        if reaper.GetSetAutomationItemInfo(env, ai_idx, "D_UISEL", 0, false) > 0 then
          local _, ename  = reaper.GetEnvelopeName(env)
          local track_num = math.floor(reaper.GetMediaTrackInfo_Value(track, "IP_TRACKNUMBER"))
          return {
            track_idx = ti,
            env_idx   = ei,
            ai_idx    = ai_idx,
            pos       = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_POSITION", 0, false),
            len       = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_LENGTH",   0, false),
            pool      = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_POOL_ID",  0, false),
            tname     = "TRK_" .. track_num,
            ename     = ename,
            label     = M.formatSlotLabel("TRK_"..track_num, ename, "AI "..ai_idx),
          }
        end
      end
    end
  end
  return nil
end

-- Returns every selected automation item across all track envelopes, in
-- track / envelope / stack order. Each entry: { env, ai_idx, pos, len,
-- ename, track_num }. Returns an empty table when none is selected.
function M.getSelectedAIs()
  local out = {}
  for ti = 0, reaper.CountTracks(0) - 1 do
    local track = reaper.GetTrack(0, ti)
    for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
      local env = reaper.GetTrackEnvelope(track, ei)
      for ai_idx = 0, reaper.CountAutomationItems(env) - 1 do
        if reaper.GetSetAutomationItemInfo(env, ai_idx, "D_UISEL", 0, false) > 0 then
          local _, ename = reaper.GetEnvelopeName(env)
          out[#out + 1] = {
            env       = env,
            ai_idx    = ai_idx,
            pos       = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_POSITION", 0, false),
            len       = reaper.GetSetAutomationItemInfo(env, ai_idx, "D_LENGTH",   0, false),
            ename     = ename,
            track_num = math.floor(reaper.GetMediaTrackInfo_Value(track, "IP_TRACKNUMBER")),
          }
        end
      end
    end
  end
  return out
end

-- ── Envelope point selection ─────────────────────────────────

-- Deselects all points on the currently active envelope.
function M.deselectAllEnvPoints()
  local env = reaper.GetSelectedEnvelope(0)
  if not env then
    local track = reaper.GetSelectedTrack(0, 0)
    if track then
      for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
        local e = reaper.GetTrackEnvelope(track, ei)
        if reaper.GetEnvelopeInfo_Value(e, "I_TCPH") > 0 then
          env = e ; break
        end
      end
    end
  end
  if not env then return end
  local n       = reaper.CountEnvelopePointsEx(env, -1)
  local changed = false
  for i = 0, n - 1 do
    local ok, t, v, sh, tn_val, sel_flag = reaper.GetEnvelopePointEx(env, -1, i)
    if ok and sel_flag then
      reaper.SetEnvelopePointEx(env, -1, i, t, v, sh, tn_val, false, true)
      changed = true
    end
  end
  if changed then
    reaper.Envelope_SortPointsEx(env, -1)
    reaper.UpdateArrange()
  end
end

-- ── Selection save / restore ─────────────────────────────────

-- Saves the current AI and envelope point selection before starting a capture.
-- Returns a saved_sel table usable with restoreSelection().
function M.saveSelection()
  local saved = { ais = {}, env_pts = nil }

  for ti = 0, reaper.CountTracks(0) - 1 do
    local track = reaper.GetTrack(0, ti)
    for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
      local env = reaper.GetTrackEnvelope(track, ei)
      for ai = 0, reaper.CountAutomationItems(env) - 1 do
        if reaper.GetSetAutomationItemInfo(env, ai, "D_UISEL", 0, false) == 1 then
          saved.ais[#saved.ais+1] = { track_idx=ti, env_idx=ei, ai_idx=ai }
        end
      end
    end
  end

  local env = M.getActiveEnvelope()
  if env then
    local indices = {}
    local n = reaper.CountEnvelopePointsEx(env, -1)
    for i = 0, n - 1 do
      local ok, _, _, _, _, sel_flag = reaper.GetEnvelopePointEx(env, -1, i)
      if ok and sel_flag then indices[#indices+1] = i end
    end
    if #indices > 0 then
      saved.env_pts = { env=env, indices=indices }
    end
  end

  return saved
end

-- Restores a selection previously saved with saveSelection().
function M.restoreSelection(saved)
  if not saved then return end

  for _, entry in ipairs(saved.ais) do
    local track = reaper.GetTrack(0, entry.track_idx)
    if track then
      local env = reaper.GetTrackEnvelope(track, entry.env_idx)
      if env and entry.ai_idx < reaper.CountAutomationItems(env) then
        reaper.GetSetAutomationItemInfo(env, entry.ai_idx, "D_UISEL", 1, true)
      end
    end
  end

  if saved.env_pts then
    local env     = saved.env_pts.env
    local n       = reaper.CountEnvelopePointsEx(env, -1)
    local changed = false
    for _, idx in ipairs(saved.env_pts.indices) do
      if idx < n then
        local ok, t, v, sh, tn_val = reaper.GetEnvelopePointEx(env, -1, idx)
        if ok then
          reaper.SetEnvelopePointEx(env, -1, idx, t, v, sh, tn_val, true, true)
          changed = true
        end
      end
    end
    if changed then
      reaper.Envelope_SortPointsEx(env, -1)
      reaper.UpdateArrange()
    end
  end
end

-- ── Item utilities ───────────────────────────────────────────

-- Returns the 1-based index of an item on its track, or nil.
function M.getItemIndexOnTrack(item)
  if not item then return nil end
  local track = reaper.GetMediaItemTrack(item)
  if not track then return nil end
  local n = reaper.CountTrackMediaItems(track)
  for i = 0, n - 1 do
    if reaper.GetTrackMediaItem(track, i) == item then
      return i + 1
    end
  end
  return nil
end

-- ── Razor edit ───────────────────────────────────────────────

-- Returns the best envelope target on a track when the razor edit area covers the
-- track lane (null GUID) rather than a specific envelope lane.
-- Priority: globally selected envelope belonging to this track → first visible envelope.
-- Returns nil if no usable envelope is found.
local function _findEnvOnTrack(track)
  local sel_env = reaper.GetSelectedEnvelope(0)
  if sel_env then
    local p_track = reaper.GetEnvelopeInfo_Value(sel_env, "P_TRACK")
    if p_track and p_track ~= 0 then
      -- Confirm the selected envelope actually belongs to this track.
      for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
        if reaper.GetTrackEnvelope(track, ei) == sel_env then
          return sel_env
        end
      end
    end
  end
  -- Fall back to the first visible envelope on the track.
  for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
    local env = reaper.GetTrackEnvelope(track, ei)
    if EnvUtils.isVisible(env) then return env end
  end
  return nil
end

-- Returns the GUID of a track envelope, normalized (no braces/quotes, uppercase).
-- Tries GetSetEnvelopeInfo_String("GUID") first; falls back to state-chunk parsing.
-- Returns "" on failure.
local function _getEnvGuid(env)
  local _, g = reaper.GetSetEnvelopeInfo_String(env, "GUID", "", false)
  if g and g ~= "" then return g:gsub('[{}"]', ""):upper() end
  local _, chunk = reaper.GetEnvelopeStateChunk(env, "", false)
  if chunk then
    local cg = chunk:match("GUID%s+(%S+)")
    if cg then return cg:gsub('[{}"]', ""):upper() end
  end
  return ""
end

-- Returns a { direct_targets, ambiguous_cands, has_item_targets, has_items }
-- table describing all razor edit areas across the project that can be
-- written to, or nil when none.
--
-- Return fields:
--   direct_targets  : list of { env, ts_s, ts_e, time_offset } ready to write.
--   ambiguous_cands : list of candidate-lists (one per item with 2+ visible take
--                     envelopes). Each candidate-list has the same shape as
--                     env_candidates used by the single-item popup.
--   has_item_targets: true when any target is a take envelope (item-based).
--   has_items       : true when a media item lies in a razor area (track body,
--                     or the item of a take envelope target): automation items
--                     cannot be inserted then.
--
-- REAPER writes one P_RAZOREDITS entry per covered element: a null-GUID entry for
-- the track body AND one non-null-GUID entry per envelope lane it covers. Both
-- kinds are written, so a razor spanning an item and track envelope lanes
-- writes the lanes AND the item's take envelope:
--
--   * Non-null GUIDs -> match each by GUID: a track envelope, else a take
--     envelope of an item under the area (written in item time, clamped to
--     the item).
--   * Null GUIDs (track body) -> scan media items in the razor range (items
--     whose take envelope was already matched by GUID are skipped). The
--     selected envelope wins when it is in the area (a take envelope of one
--     of those items: only that one is written for its item; a track
--     envelope of this track: written over the area when no item provides a
--     take envelope target and no envelope lane is in the razor). Otherwise
--     per item:
--       0 visible take FX envelopes -> skip item.
--       1 visible take FX envelope  -> direct_targets.
--       2+ visible take FX envelopes -> ambiguous_cands (needs lane popup).
function M.getRazorEditTargets()
  local direct_targets   = {}
  local ambiguous_cands  = {}
  local has_item_targets = false
  local has_items        = false
  local sel_env          = reaper.GetSelectedEnvelope(0)

  -- Media items of track overlapping [ts_s, ts_e]: { item, take, pos, s, e }
  -- with s / e = the overlap clamped to the item.
  local function itemsIn(track, ts_s, ts_e)
    local out = {}
    for ii = 0, reaper.CountTrackMediaItems(track) - 1 do
      local item   = reaper.GetTrackMediaItem(track, ii)
      local item_s = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
      local item_e = item_s + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
      if item_e > ts_s and item_s < ts_e then
        out[#out + 1] = { item = item, take = reaper.GetActiveTake(item), pos = item_s,
                          s = math.max(ts_s, item_s), e = math.min(ts_e, item_e) }
      end
    end
    return out
  end

  -- True when env is one of the take envelopes of take.
  local function takeHas(take, env)
    if not take or not env then return false end
    for ei = 0, reaper.CountTakeEnvelopes(take) - 1 do
      if reaper.GetTakeEnvelope(take, ei) == env then return true end
    end
    return false
  end

  for ti = 0, reaper.CountTracks(0) - 1 do
    local track = reaper.GetTrack(0, ti)
    local _, razor_str = reaper.GetSetMediaTrackInfo_String(track, "P_RAZOREDITS", "", false)
    if razor_str and razor_str ~= "" then

      -- Parse "start end guid" triplets.
      local null_areas = {}
      local env_areas  = {}
      for s, e, guid_tok in razor_str:gmatch("(%S+)%s+(%S+)%s+(%S+)") do
        local ts_s = tonumber(s)
        local ts_e = tonumber(e)
        if ts_s and ts_e and ts_e - ts_s >= 0.01 then
          local norm = guid_tok:gsub('[{}"]', ""):upper()
          if norm == "" then
            null_areas[#null_areas + 1] = { ts_s=ts_s, ts_e=ts_e }
          else
            env_areas[#env_areas + 1] = { ts_s=ts_s, ts_e=ts_e, guid=norm }
          end
        end
      end

      -- Take envelopes already targeted through their GUID (not written twice
      -- by the track-body scan below).
      local taken = {}

      do
        -- Envelope lane areas: match each by GUID, add as direct target.
        for _, area in ipairs(env_areas) do
          local found = false
          for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
            local env = reaper.GetTrackEnvelope(track, ei)
            if _getEnvGuid(env) == area.guid then
              direct_targets[#direct_targets + 1] = {
                env=env, ts_s=area.ts_s, ts_e=area.ts_e, time_offset=0,
              }
              found = true
              break
            end
          end
          if not found then
            -- Not a track envelope: a take envelope of an item under the area.
            for _, it in ipairs(itemsIn(track, area.ts_s, area.ts_e)) do
              if it.take and it.e - it.s >= 0.01 then
                for ei = 0, reaper.CountTakeEnvelopes(it.take) - 1 do
                  local env = reaper.GetTakeEnvelope(it.take, ei)
                  if _getEnvGuid(env) == area.guid then
                    direct_targets[#direct_targets + 1] = {
                      env=env, ts_s=it.s, ts_e=it.e, time_offset=it.pos,
                    }
                    has_item_targets, has_items = true, true
                    taken[it.take] = true
                    break
                  end
                end
              end
            end
          end
        end
      end

      do
        -- Track-body areas (also when envelope lanes are covered too: the
        -- razor then spans the items AND those lanes, both are written).
        -- Scan media items that overlap the razor range. The selected envelope
        -- wins for its item; else the take FX envelope count per item
        -- determines direct/ambiguous/skip.
        for _, area in ipairs(null_areas) do
          local items     = itemsIn(track, area.ts_s, area.ts_e)
          local n_from_it = 0
          if #items > 0 then has_items = true end
          for _, it in ipairs(items) do
            if taken[it.take] then
              n_from_it = n_from_it + 1   -- already written through its GUID
            elseif it.take and it.e - it.s >= 0.01 then
              if takeHas(it.take, sel_env) then
                direct_targets[#direct_targets + 1] = {
                  env=sel_env, ts_s=it.s, ts_e=it.e, time_offset=it.pos,
                }
                n_from_it = n_from_it + 1
              else
                local vis_envs = {}
                for ei = 0, reaper.CountTakeEnvelopes(it.take) - 1 do
                  local e = reaper.GetTakeEnvelope(it.take, ei)
                  if EnvUtils.isVisible(e) then
                    local _, en = reaper.GetEnvelopeName(e)
                    vis_envs[#vis_envs + 1] = { env=e, env_name=en }
                  end
                end
                if #vis_envs == 1 then
                  direct_targets[#direct_targets + 1] = {
                    env=vis_envs[1].env, ts_s=it.s, ts_e=it.e, time_offset=it.pos,
                  }
                  n_from_it = n_from_it + 1
                elseif #vis_envs > 1 then
                  local cands = {}
                  for _, ev in ipairs(vis_envs) do
                    cands[#cands + 1] = {
                      env=ev.env, env_name=ev.env_name,
                      ts_s=it.s, ts_e=it.e,
                      time_offset=it.pos,
                      parent_item=it.item, parent_take=it.take,
                    }
                  end
                  ambiguous_cands[#ambiguous_cands + 1] = cands
                  n_from_it = n_from_it + 1
                end
                -- 0 visible take FX envelopes: skip item silently.
              end
            end
          end
          if n_from_it > 0 then
            has_item_targets = true
          elseif sel_env and #env_areas == 0 then
            -- No take envelope to write and no envelope lane in the razor:
            -- the selected track envelope of this track, over the whole area.
            for ei = 0, reaper.CountTrackEnvelopes(track) - 1 do
              if reaper.GetTrackEnvelope(track, ei) == sel_env then
                direct_targets[#direct_targets + 1] = {
                  env=sel_env, ts_s=area.ts_s, ts_e=area.ts_e, time_offset=0,
                }
                break
              end
            end
          end
        end
      end

    end
  end

  if #direct_targets == 0 and #ambiguous_cands == 0 then return nil end
  return {
    direct_targets   = direct_targets,
    ambiguous_cands  = ambiguous_cands,
    has_item_targets = has_item_targets,
    has_items        = has_items,
  }
end

-- ── Context detection ─────────────────────────────────────────
-- Mirrors the target-resolution logic in Generate.lua so that
-- the context panel and INSERT buttons stay consistent.
-- Returns a context table:
--   has_target   : boolean — a valid writable target exists
--   track_num    : number|nil
--   env_name     : string|nil
--   cursor       : number — edit cursor position
--   ts_s, ts_e   : number — time selection bounds
--   use_ts       : boolean — true when a valid time selection exists
--   is_item_env  : boolean — target is a take/item-FX envelope
--   is_tempo_env : boolean — target is the Tempo Map envelope
--   item_idx     : number|nil — 1-based item index on its track
--   item_count   : number — selected item count (0 for track envelopes)
--   all_items_ok : boolean — all selected items have a visible FX envelope
--   env_candidates : nil | [{env,env_name,ts_s,ts_e,time_offset,parent_item,parent_take}]
--                    non-nil when a single item has 2+ visible take envelopes;
--                    the INSERT popup uses this list for the lane-selection dialog.
function M.getContextInfo()
  local cursor     = reaper.GetCursorPosition()
  local ts_s, ts_e = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  local use_ts     = (ts_e - ts_s >= 0.01)
  local track_num, env_name, is_item_env, item_idx

  -- Razor edit: highest priority — envelope lane areas override all selection-based logic.
  local razor = M.getRazorEditTargets()
  if razor then
    -- Pick the first available env for display (direct targets take priority).
    local first_env, first_ts_s, first_ts_e
    if #razor.direct_targets > 0 then
      first_env  = razor.direct_targets[1].env
      first_ts_s = razor.direct_targets[1].ts_s
      first_ts_e = razor.direct_targets[1].ts_e
    else
      -- Only ambiguous items: use the first candidate of the first item.
      local c    = razor.ambiguous_cands[1][1]
      first_env  = c.env ; first_ts_s = c.ts_s ; first_ts_e = c.ts_e
    end

    local _, en = reaper.GetEnvelopeName(first_env)

    -- Resolve track number; take envelopes need a P_TAKE → item → track path.
    local trk_num = nil
    local p_take  = reaper.GetEnvelopeInfo_Value(first_env, "P_TAKE")
    if p_take and p_take ~= 0 then
      local pitem = reaper.GetMediaItemTake_Item(p_take)
      if pitem then
        local ptk = reaper.GetMediaItemTrack(pitem)
        if ptk then trk_num = math.floor(reaper.GetMediaTrackInfo_Value(ptk, "IP_TRACKNUMBER")) end
      end
    else
      local p_track = reaper.GetEnvelopeInfo_Value(first_env, "P_TRACK")
      if p_track and p_track ~= 0 then
        trk_num = math.floor(reaper.GetMediaTrackInfo_Value(p_track, "IP_TRACKNUMBER"))
      end
    end

    local total_count = #razor.direct_targets + #razor.ambiguous_cands
    local env_disp    = total_count > 1 and (en .. " ×" .. total_count) or en

    return {
      has_target      = true,
      track_num       = trk_num,
      env_name        = env_disp,
      cursor          = cursor,
      ts_s            = first_ts_s,
      ts_e            = first_ts_e,
      use_ts          = true,
      -- An item in the razor area also rules out automation items.
      is_item_env     = razor.has_item_targets or razor.has_items,
      is_tempo_env    = (en == "Tempo map"),
      item_idx        = nil,
      item_count      = 0,
      all_items_ok    = true,
      razor_count     = total_count,
      -- multi_item_plan drives the popup flow for ambiguous items and batches
      -- all writes (direct + popup-confirmed) into a single undo block.
      multi_item_plan = {
        direct_targets  = razor.direct_targets,
        ambiguous_cands = razor.ambiguous_cands,
      },
    }
  end

  -- Case 1: explicitly selected envelope
  local sel_env = reaper.GetSelectedEnvelope(0)
  if sel_env then
    local _, n = reaper.GetEnvelopeName(sel_env)
    env_name   = n
    local p_take  = reaper.GetEnvelopeInfo_Value(sel_env, "P_TAKE")
    local p_track = reaper.GetEnvelopeInfo_Value(sel_env, "P_TRACK")
    if p_take and p_take ~= 0 then
      is_item_env = true
      local pitem = reaper.GetMediaItemTake_Item(p_take)
      if pitem then
        item_idx     = M.getItemIndexOnTrack(pitem)
        local ptrack = reaper.GetMediaItemTrack(pitem)
        if ptrack then
          track_num = math.floor(reaper.GetMediaTrackInfo_Value(ptrack, "IP_TRACKNUMBER"))
        end
      end
    elseif p_track and p_track ~= 0 then
      is_item_env = false
      track_num   = math.floor(reaper.GetMediaTrackInfo_Value(p_track, "IP_TRACKNUMBER"))
    end

    local visible = false
    do
      local ok, chunk = reaper.GetEnvelopeStateChunk(sel_env, "", false)
      if ok and chunk and #chunk > 0 then
        local vis = chunk:match("\nVIS (%d)")
        local act = chunk:match("\nACT (%d)")
        visible = (not vis or tonumber(vis) == 1) and (not act or tonumber(act) == 1)
      else
        local h = reaper.GetEnvelopeInfo_Value(sel_env, "I_TCPH")
        visible = h ~= nil and h > 0
      end
    end

    local is_tempo_env = false
    do
      local _, en = reaper.GetEnvelopeName(sel_env)
      is_tempo_env = (en == "Tempo map")
    end

    return {
      has_target   = visible,
      track_num    = track_num,
      env_name     = env_name,
      cursor       = cursor,
      ts_s         = ts_s,
      ts_e         = ts_e,
      use_ts       = use_ts,
      is_item_env  = is_item_env,
      is_tempo_env = is_tempo_env,
      item_idx     = item_idx,
      item_count   = 0,
      all_items_ok = visible,
    }
  end

  -- Case 2: selected media items
  local n_sel = reaper.CountSelectedMediaItems(0)
  if n_sel == 1 then
    local item = reaper.GetSelectedMediaItem(0, 0)
    local take = reaper.GetActiveTake(item)
    if take then
      -- Collect all visible take envelopes on this item
      local vis_envs = {}
      for ei = 0, reaper.CountTakeEnvelopes(take) - 1 do
        local e = reaper.GetTakeEnvelope(take, ei)
        if EnvUtils.isVisible(e) then
          local _, en = reaper.GetEnvelopeName(e)
          vis_envs[#vis_envs+1] = { env=e, env_name=en }
        end
      end
      if #vis_envs > 0 then
        -- Effective range: TS fully inside item → use TS; otherwise full item bounds
        local item_s = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        local item_e = item_s + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        local has_ts_inside = use_ts and ts_s >= item_s and ts_e <= item_e
        local eff_s  = has_ts_inside and ts_s or item_s
        local eff_e  = has_ts_inside and ts_e or item_e
        local ptrack = reaper.GetMediaItemTrack(item)
        if ptrack then
          track_num = math.floor(reaper.GetMediaTrackInfo_Value(ptrack, "IP_TRACKNUMBER"))
        end
        item_idx = M.getItemIndexOnTrack(item)

        if #vis_envs == 1 then
          -- Single visible take envelope → auto-select
          return {
            has_target   = true,
            track_num    = track_num,
            env_name     = vis_envs[1].env_name,
            cursor       = cursor,
            ts_s         = eff_s,
            ts_e         = eff_e,
            use_ts       = true,
            is_item_env  = true,
            is_tempo_env = false,
            item_idx     = item_idx,
            item_count   = 1,
            all_items_ok = true,
          }
        else
          -- Multiple visible take envelopes → build candidates list for popup
          local candidates = {}
          for _, ev in ipairs(vis_envs) do
            candidates[#candidates+1] = {
              env         = ev.env,
              env_name    = ev.env_name,
              ts_s        = eff_s,
              ts_e        = eff_e,
              time_offset = item_s,
              parent_item = item,
              parent_take = take,
            }
          end
          return {
            has_target     = true,
            track_num      = track_num,
            env_name       = vis_envs[1].env_name,
            cursor         = cursor,
            ts_s           = eff_s,
            ts_e           = eff_e,
            use_ts         = true,
            is_item_env    = true,
            is_tempo_env   = false,
            item_idx       = item_idx,
            item_count     = 1,
            all_items_ok   = true,
            env_candidates = candidates,
          }
        end
      end
      -- 0 visible take envelopes → fall through to Case 3
    end
  elseif n_sel > 1 then
    -- Multiple items: build a resolution plan.
    --   direct_targets : items with exactly 1 visible take envelope (auto-resolved).
    --   ambiguous_cands: items with 2+ visible take envelopes (need a lane popup each).
    --   Items with 0 visible envelopes are silently skipped.
    local direct_targets  = {}
    local ambiguous_cands = {}
    local first_ename     = nil
    local mixed           = false
    local has_any         = false

    for i = 0, n_sel - 1 do
      local item = reaper.GetSelectedMediaItem(0, i)
      local take = reaper.GetActiveTake(item)
      if take then
        local item_s    = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        local item_e    = item_s + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        local has_ts_in = use_ts and ts_s >= item_s and ts_e <= item_e
        local eff_s     = has_ts_in and ts_s or item_s
        local eff_e     = has_ts_in and ts_e or item_e

        -- Collect all visible take envelopes on this item.
        local vis_envs = {}
        for ei = 0, reaper.CountTakeEnvelopes(take) - 1 do
          local e = reaper.GetTakeEnvelope(take, ei)
          if EnvUtils.isVisible(e) then
            local _, en = reaper.GetEnvelopeName(e)
            vis_envs[#vis_envs + 1] = { env=e, env_name=en }
          end
        end

        if #vis_envs == 1 then
          has_any = true
          if not first_ename then first_ename = vis_envs[1].env_name
          elseif vis_envs[1].env_name ~= first_ename then mixed = true end
          direct_targets[#direct_targets + 1] = {
            env=vis_envs[1].env, ts_s=eff_s, ts_e=eff_e, time_offset=item_s,
          }
        elseif #vis_envs > 1 then
          has_any = true
          local cands = {}
          for _, ev in ipairs(vis_envs) do
            if not first_ename then first_ename = ev.env_name
            elseif ev.env_name ~= first_ename then mixed = true end
            cands[#cands + 1] = {
              env=ev.env, env_name=ev.env_name,
              ts_s=eff_s, ts_e=eff_e,
              time_offset=item_s,
              parent_item=item, parent_take=take,
            }
          end
          ambiguous_cands[#ambiguous_cands + 1] = cands
        end
        -- 0 visible envelopes: skip this item silently.

        if i == 0 then
          item_idx     = M.getItemIndexOnTrack(item)
          local ptrack = reaper.GetMediaItemTrack(item)
          if ptrack then
            track_num = math.floor(reaper.GetMediaTrackInfo_Value(ptrack, "IP_TRACKNUMBER"))
          end
        end
      end
    end

    env_name = mixed and "mixed" or first_ename
    return {
      has_target      = has_any,
      track_num       = track_num,
      env_name        = env_name,
      cursor          = cursor,
      ts_s            = ts_s,
      ts_e            = ts_e,
      use_ts          = use_ts,
      is_item_env     = true,
      is_tempo_env    = false,
      item_idx        = item_idx,
      item_count      = n_sel,
      all_items_ok    = has_any,
      -- multi_item_plan is consumed by Widgets.drawInsertPanel to drive
      -- direct writes and sequential lane-selection popups.
      multi_item_plan = has_any and {
        direct_targets  = direct_targets,
        ambiguous_cands = ambiguous_cands,
      } or nil,
    }
  end

  -- Case 3: track only — no auto-pick, has_target = false
  local sel_track = reaper.GetSelectedTrack(0, 0)
  if sel_track then
    track_num   = math.floor(reaper.GetMediaTrackInfo_Value(sel_track, "IP_TRACKNUMBER"))
    is_item_env = false
  end
  return {
    has_target   = false,
    track_num    = track_num,
    env_name     = nil,
    cursor       = cursor,
    ts_s         = ts_s,
    ts_e         = ts_e,
    use_ts       = use_ts,
    is_item_env  = is_item_env or false,
    is_tempo_env = false,
    item_idx     = nil,
    item_count   = 0,
    all_items_ok = false,
  }
end

return M