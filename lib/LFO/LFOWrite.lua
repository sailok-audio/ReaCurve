-- ============================================================
--   LFOWrite.lua
--   Both preview and write use VLFO() [0,1] directly.
--   Curve uses sagit*soft_dir. gscale prevents clipping.
--   Final mapping: yv → amp_range → envelope.
-- ============================================================
local M = {}
local Logger     = require("Logger")
local S          = require("LFOState")
local Cfg        = require("LFOConfig")
local Geo        = require("LFOGeometry")
local EnvUtils   = require("EnvelopeUtils")
local EnvConvert = require("EnvConvert")
local GridUtils  = require("GridUtils")
local EnvWriter  = require("EnvWriter")

local PI  = math.pi
local PI2 = math.pi * 2

local toEnvValue      = EnvConvert.toEnvValue
local getGridTimes    = GridUtils.getGridTimes
local getGridDivisions = GridUtils.getGridDivisions
local snapToGrid      = GridUtils.snapToGrid


-- Write one LFO cycle using VLFO values directly.
-- yv = VLFO-based interpolated value [0,1]
-- mapped to amp_range then to envelope.
-- add_wrap: write the closing point at base_t+cdur (default true).
--   Pass false for intermediate cycles to avoid duplicating the next cycle's first point.
-- target_idx: envelope point container (-1 = base envelope, >=0 = automation item index).
-- t_max (optional): latest allowed point time (keeps AI rewrites inside the item).
local function writeCycle(env, base_t, cdur, conv, lo, hi, mode, amp_lo, amp_hi, rshape, rtension, add_wrap, target_idx, t_max)
  if add_wrap == nil then add_wrap = true end
  target_idx = target_idx or -1
  local N=S.sides
  local has_curve=S.curve_mode>0 and S.curve_amt~=0
  local is_quant=S.quantize>=2
  -- Always sub-sample when curve is active; quantize is applied LAST after curve
  -- No curve → vertex points only; curve → use S.precision sub-samples per segment
  local prec=Cfg.PRECISION_PRESETS[S.precision_preset] or Cfg.PRECISION_PRESETS[3]
  -- Glitch (mode 5): force Ultra-Precise to capture every micro-variation
  if S.curve_mode==5 then prec=Cfg.PRECISION_PRESETS[1] end
  local SUB = has_curve and math.max(4, math.floor(prec.density/20)) or 1
  local sagit=Geo.CurveSagitteScale(N)
  local gscale=(SUB>1) and Geo.computeCurveScale() or 1.0

  local function write_pt(t_abs, yv, shape, tension)
    local v_ar=amp_lo+yv*(amp_hi-amp_lo)
    if t_max and t_abs > t_max then t_abs = t_max end
    reaper.InsertEnvelopePointEx(env, target_idx, t_abs, toEnvValue(v_ar,conv,lo,hi,mode), shape, tension, false, true)
  end

  -- Sort vertices by VTX time, anchored so vertex 0 is always at t=0
  local t0=Geo.VTX(0)
  local sorted_verts={}
  for i=0,N-1 do sorted_verts[#sorted_verts+1]={idx=i, t=(Geo.VTX(i)-t0)%1.0} end
  table.sort(sorted_verts, function(a,b)
    if math.abs(a.t-b.t)<1e-9 then return a.idx<b.idx end  -- stable: tiebreak by polygon index
    return a.t<b.t
  end)

  local all_pts={}
  for si=1,#sorted_verts do
    local i=sorted_verts[si].idx
    local i_next=sorted_verts[si%#sorted_verts+1].idx
    local y1=Geo.VLFO(i); local y2=Geo.VLFO(i_next)
    local t1=sorted_verts[si].t; local t2=sorted_verts[si%#sorted_verts+1].t
    if t2<t1 then t2=1.0 end  -- wrap-around only (strict <)
    if math.abs(t2-t1)<1e-3 then  -- very close or collocated points → no curve
      -- Discontinuity: emit the boundary point without a curve
      all_pts[#all_pts+1]={t=base_t+t1*cdur, y=y1, sh=rshape, tn=rtension}
    elseif SUB>1 then
      for k=0,SUB-1 do
        local t=k/SUB; local xt=t1+(t2-t1)*t
        local yr1=Geo.VRadarY_raw(i); local yr2=Geo.VRadarY_raw(i_next)
        local base_raw=yr1+(yr2-yr1)*Geo.ShapeT(t)
        -- Use actual temporal position so curve direction is correct after flip/reorder
        local angle_t=(t1+(t2-t1)*t+S.phase)*PI2-PI*0.5
        local co=Geo.CurveOff(t,si)
        local y_raw
        if S.curve_mode==4 then
          -- Wavefold only
          local scale = 1.0 + math.abs(co) * 2.0
          y_raw = Geo.wavefold(base_raw * scale)
        else
          -- Standard + Glitch (mode 5): standard pipeline, hard clamp [-1,1]
          local cv=co*sagit*(-math.sin(angle_t))*gscale
          y_raw=math.max(-1,math.min(1, base_raw+cv))
        end
        local yv=Geo.Quantize(math.max(0,math.min(1, 0.5+(y_raw*S.amp+S.offset)*0.5)))
        all_pts[#all_pts+1]={t=base_t+xt*cdur, y=yv, sh=0, tn=0}
      end
    else
      all_pts[#all_pts+1]={t=base_t+t1*cdur, y=y1, sh=rshape, tn=rtension}
    end
  end
  local lshape=SUB>1 and 0 or rshape; local ltension=SUB>1 and 0 or rtension
  -- Always append the wrap point so shapeFit sees the full cycle; written only when add_wrap=true.
  all_pts[#all_pts+1]={t=base_t+cdur, y=Geo.VLFO(sorted_verts[1].idx), sh=lshape, tn=ltension}
  table.sort(all_pts, function(a,b) return a.t<b.t end)
  -- Apply shapeFit when curve active (minimum points with morpher algorithm)
  if has_curve and #all_pts>2 then
    local prec2=Cfg.PRECISION_PRESETS[S.precision_preset] or Cfg.PRECISION_PRESETS[3]
    local samp={}
    for _,pt in ipairs(all_pts) do samp[#samp+1]={tn=(pt.t-base_t)/cdur, v=pt.y} end
    local lv,hv=math.huge,-math.huge
    for _,s in ipairs(samp) do
      if s.v<lv then lv=s.v end; if s.v>hv then hv=s.v end
    end
    local rng=math.max(hv-lv,1e-6)
    local thr=math.max(0.001, rng*(prec2.threshold_pct/100))
    local fitted=Geo.shapeFit(samp, thr)
    local n=  #fitted
    for i,ft in ipairs(fitted) do
      if add_wrap or i < n then
        write_pt(base_t+ft.tn*cdur, ft.v, ft.shape or 0, ft.tension or 0)
      end
    end
  else
    local n=#all_pts
    for i,p in ipairs(all_pts) do
      if add_wrap or i < n then
        write_pt(p.t, p.y, p.sh, p.tn)
      end
    end
  end
end

-- Writes the LFO into one envelope target (env, ts_s, ts_e, time_offset).
-- Shared by generate() and generateAutomationItem(); caller owns Undo/UIRefresh blocks.
-- ai_idx (optional): rewrite into this existing automation item. The AI bounds
-- are kept as-is (no grid snapping) and points go straight into the AI.
-- Returns the number of grid cells (grid mode) or S.cycles (free mode) that were written.
local function _writeTarget(env, ts_s, ts_e, time_offset, for_ai, ai_idx)
  local conv    = EnvUtils.detectConverter(env)
  local lo,hi,mode = EnvUtils.resolveRange(env)
  local range   = Cfg.AMP_RANGES[S.amp_range] or Cfg.AMP_RANGES[1]
  local rshape  = S.segment_shape
  local rtension = (rshape == 5) and S.bezier_tension or 0
  local target_idx = ai_idx or -1
  -- AI rewrite: never place a point on the item end boundary (REAPER would extend it).
  local t_max = ai_idx and (ts_e - EnvWriter.AI_END_MARGIN) or nil

  if S.cycle_mode == "grid" and not ai_idx then
    ts_s = snapToGrid(ts_s) ; ts_e = snapToGrid(ts_e)
  end
  local dur   = ts_e - ts_s
  -- For AI, write at project time (no offset); for base envelope, offset by item start.
  local rel_s = for_ai and ts_s or (ts_s - (time_offset or 0))

  if S.cycle_mode == "grid" then
    local divs = getGridDivisions(ts_s, ts_e)
    if not for_ai then
      -- Anchor point just before the region to preserve pre-LFO value.
      local ANCHOR = 1e-6
      local _, val_start = reaper.Envelope_Evaluate(env, rel_s - ANCHOR, 0, 0)
      local _, val_end   = reaper.Envelope_Evaluate(env, rel_s + dur, 0, 0)
      reaper.DeleteEnvelopePointRangeEx(env, -1, rel_s - ANCHOR, rel_s + dur + ANCHOR)
      reaper.InsertEnvelopePointEx(env, -1, rel_s - ANCHOR, val_start, 0, 0, false, true)
      for di, div in ipairs(divs) do
        local seg_dur = (div.hi - div.lo) * dur
        if seg_dur > 0.001 then
          writeCycle(env, rel_s + div.lo * dur, seg_dur, conv, lo, hi, mode, range.lo, range.hi, rshape, rtension, di == #divs)
        end
      end
      reaper.InsertEnvelopePointEx(env, -1, rel_s + dur, val_end, 0, 0, false, true)
      reaper.Envelope_SortPointsEx(env, -1)
    else
      for di, div in ipairs(divs) do
        local seg_dur = (div.hi - div.lo) * dur
        if seg_dur > 0.001 then
          writeCycle(env, ts_s + div.lo * dur, seg_dur, conv, lo, hi, mode, range.lo, range.hi, rshape, rtension, di == #divs, target_idx, t_max)
        end
      end
    end
    return #divs
  else
    local cdur = dur / S.cycles
    if not for_ai then
      local ANCHOR = 1e-6
      local _, val_start = reaper.Envelope_Evaluate(env, rel_s - ANCHOR, 0, 0)
      local _, val_end   = reaper.Envelope_Evaluate(env, rel_s + dur, 0, 0)
      reaper.DeleteEnvelopePointRangeEx(env, -1, rel_s - ANCHOR, rel_s + dur + ANCHOR)
      reaper.InsertEnvelopePointEx(env, -1, rel_s - ANCHOR, val_start, 0, 0, false, true)
      for c = 0, S.cycles - 1 do
        writeCycle(env, rel_s + c * cdur, cdur, conv, lo, hi, mode, range.lo, range.hi, rshape, rtension, c == S.cycles - 1)
      end
      reaper.InsertEnvelopePointEx(env, -1, rel_s + dur, val_end, 0, 0, false, true)
      reaper.Envelope_SortPointsEx(env, -1)
    else
      for c = 0, S.cycles - 1 do
        writeCycle(env, ts_s + c * cdur, cdur, conv, lo, hi, mode, range.lo, range.hi, rshape, rtension, c == S.cycles - 1, target_idx, t_max)
      end
    end
    return S.cycles
  end
end

-- Writes the LFO as envelope points to each resolved target.
-- Razor edit envelope-lane areas take priority over time selection / item selection.
function M.generate()
  local targets = EnvWriter.resolveTargets()
  if not targets then return end

  reaper.Undo_BeginBlock() ; reaper.PreventUIRefresh(1)

  local cell_count = 0
  for _, tgt in ipairs(targets) do
    cell_count = _writeTarget(tgt.env, tgt.ts_s, tgt.ts_e, tgt.time_offset, false)
  end

  reaper.PreventUIRefresh(-1) ; reaper.UpdateArrange()
  reaper.Undo_EndBlock("Polygon LFO Generator", -1)

  if S.cycle_mode == "grid" then
    Logger.ok(string.format("✔ Grid: %d cells — %d target(s)", cell_count, #targets))
  else
    Logger.ok(string.format("✔ %d cycles × %d vertices — %d target(s)", S.cycles, S.sides, #targets))
  end
end

-- Rewrites the LFO into an existing automation item (full AI span).
local function _rewriteAI(env, ai_idx)
  local pos, len = EnvWriter.prepareAIRewrite(env, ai_idx)
  _writeTarget(env, pos, pos + len, 0, true, ai_idx)
  reaper.Envelope_SortPointsEx(env, ai_idx)
end

-- Replaces the content of every selected automation item in place.
local function _replaceSelectedAIs(targets)
  reaper.Undo_BeginBlock() ; reaper.PreventUIRefresh(1)
  for _, tgt in ipairs(targets) do
    _rewriteAI(tgt.env, tgt.ai_idx)
  end
  reaper.PreventUIRefresh(-1) ; reaper.UpdateArrange()
  reaper.Undo_EndBlock("Polygon LFO Generator – replace AI", -1)
  Logger.ok(string.format("✔ %d automation item(s) replaced", #targets))
end

-- Writes an automation item for each resolved target.
-- Priority (EnvWriter.pickAITargets): razor edit > selected automation items
-- (replaced in place) > time selection / item selection.
-- For razor / time selection, an AI already sitting on exactly the same
-- bounds is overwritten instead of stacking a new one on top.
function M.generateAutomationItem()
  -- Selected AIs are the targets when the priority rule says so.
  local ai_targets = EnvWriter.getAIReplaceTargets()
  if ai_targets then
    _replaceSelectedAIs(ai_targets)
    return
  end

  local targets = EnvWriter.resolveTargets()
  if not targets then return end

  reaper.Undo_BeginBlock() ; reaper.PreventUIRefresh(1)
  local n_inserted = 0
  local n_replaced = 0

  for _, tgt in ipairs(targets) do
    local env, ts_s, ts_e, time_offset = tgt.env, tgt.ts_s, tgt.ts_e, tgt.time_offset
    local _, en = reaper.GetEnvelopeName(env)

    if (time_offset or 0) ~= 0 then
      Logger.error("⚠  AI not supported on take FX envelopes")
    elseif en == "Tempo map" then
      Logger.error("⚠  AI not supported on Tempo track")
    else
      -- Match against the snapped bounds in grid mode (the bounds the AI was created with).
      local m_s, m_e = ts_s, ts_e
      if S.cycle_mode == "grid" then m_s = snapToGrid(ts_s) ; m_e = snapToGrid(ts_e) end
      local existing = EnvWriter.findAIAtRange(env, m_s, m_e)
      if existing then
        _rewriteAI(env, existing)
        n_replaced = n_replaced + 1
      else
        _writeTarget(env, ts_s, ts_e, time_offset, true)
        local ai_idx = EnvWriter.finalizeAutomationItem(env, m_s, m_e)
        if ai_idx >= 0 then
          n_inserted = n_inserted + 1
        else
          Logger.error("⚠  InsertAutomationItem failed")
        end
      end
    end
  end

  reaper.PreventUIRefresh(-1) ; reaper.UpdateArrange()
  reaper.Undo_EndBlock("Polygon LFO Generator – AI", -1)
  if n_inserted + n_replaced > 0 then
    Logger.ok(string.format("✔ %d automation item(s) inserted, %d replaced", n_inserted, n_replaced))
  end
end

return M