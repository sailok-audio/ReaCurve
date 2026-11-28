-- ============================================================
--   DRAWEngine.lua
--   Pure math for the DRAW tool.
--   No REAPER API calls, no ImGui calls.
--
--   Point model (shared with DRAWState):
--     pts[i]  = { tn, v, v_in }   tn/v normalized to [0, 1]
--       v     : value the curve LEAVES the point with (outgoing)
--       v_in  : optional value the curve ARRIVES with. When set, the point
--               is a "jump": the envelope steps vertically from v_in to v.
--               A jump is written to REAPER as two points at the same time.
--     segs[i] = { shape, tension }  curve from pts[i] to pts[i+1]
--   Invariant: #segs == #pts - 1.
-- ============================================================

local M = {}

local Bezier    = require("Bezier")
local Generator = require("Generator")   -- pure: dense curve sampling

-- Two pts closer than this (in tn) sit on the same time position.
M.EPS_TN = 0.0001
-- Two values closer than this are considered equal (a jump collapses).
M.EPS_V  = 0.0005

-- ── Copies ────────────────────────────────────────────────────
-- Shallow copy of a point (tn, v, v_in only).
local function copyPt(p)
  return { tn = p.tn, v = p.v, v_in = p.v_in }
end

-- Shallow copy of a segment, defaulting to linear.
local function copySeg(s)
  if not s then return { shape = 0, tension = 0.0 } end
  return { shape = s.shape or 0, tension = s.tension or 0.0 }
end

M.copyPt  = copyPt
M.copySeg = copySeg

-- ── Ramer-Douglas-Peucker simplification ─────────────────────
-- Distances computed in normalized (tn, v) space.
local function rdpRecurse(raw, lo, hi, tol, keep)
  if hi <= lo + 1 then return end
  local x1, y1 = raw[lo].tn,  raw[lo].v
  local x2, y2 = raw[hi].tn,  raw[hi].v
  local dx, dy  = x2 - x1,    y2 - y1
  local len2    = dx * dx + dy * dy

  local max_d, max_i = -1.0, lo
  for i = lo + 1, hi - 1 do
    local px, py = raw[i].tn - x1, raw[i].v - y1
    local d
    if len2 < 1e-12 then
      d = math.sqrt(px * px + py * py)
    else
      local t  = math.max(0.0, math.min(1.0, (px * dx + py * dy) / len2))
      local ex = px - t * dx
      local ey = py - t * dy
      d = math.sqrt(ex * ex + ey * ey)
    end
    if d > max_d then max_d = d ; max_i = i end
  end

  if max_d > tol then
    keep[max_i] = true
    rdpRecurse(raw, lo, max_i, tol, keep)
    rdpRecurse(raw, max_i, hi, tol, keep)
  end
end

-- Reduces a tn-sorted list of {tn, v} samples with Ramer-Douglas-Peucker.
-- Returns [{tn, v}].
function M.rdpReduce(raw, tolerance)
  if #raw == 0 then return {} end
  local out = {}
  if #raw <= 2 then
    for _, p in ipairs(raw) do out[#out + 1] = { tn = p.tn, v = p.v } end
    return out
  end
  local keep = {}
  keep[1]    = true
  keep[#raw] = true
  rdpRecurse(raw, 1, #raw, tolerance, keep)
  for i = 1, #raw do
    if keep[i] then out[#out + 1] = { tn = raw[i].tn, v = raw[i].v } end
  end
  return out
end

-- ── Shape fit (point reduction) ───────────────────────────────
-- Reduces a dense tn-sorted [{tn, v}] sample array to the smallest set of
-- envelope-compatible control points [{tn, v, shape, tension}] whose maximum
-- reconstruction error is <= threshold. Same algorithm as MORPHEngine:
-- greedy forward scan over the shape candidates, then a backward merge of
-- redundant points. Coincident samples (steps) come out as two points at the
-- same tn, which fromEnvPts() folds into one jump point.
local FIT_CANDIDATES = {
  { id = 0, fn = function(t) return t end },                    -- linear
  { id = 2, fn = function(t) return t * t * (3 - 2 * t) end },  -- slow start/end
  { id = 3, fn = function(t) return 2 * t - t * t end },        -- fast start
  { id = 4, fn = function(t) return t * t end },                -- fast end
}

-- Maximum absolute error of fn over samples[lo_i..hi_i] (endpoints are exact).
local function fitSegError(samples, lo_i, hi_i, fn)
  local lo, hi = samples[lo_i], samples[hi_i]
  local span   = hi.tn - lo.tn
  if span < 1e-12 then
    -- Zero-span piece: only exact when every sample shares the end value.
    local max_err = 0
    for i = lo_i + 1, hi_i - 1 do
      local e = math.abs(samples[i].v - lo.v)
      if e > max_err then max_err = e end
    end
    return max_err
  end
  local max_err = 0
  for i = lo_i + 1, hi_i - 1 do
    local t  = (samples[i].tn - lo.tn) / span
    local e  = math.abs(samples[i].v - (lo.v + fn(t) * (hi.v - lo.v)))
    if e > max_err then max_err = e end
  end
  return max_err
end

-- Best candidate and its error for samples[lo_i..hi_i].
local function fitBest(samples, lo_i, hi_i)
  local best, best_err = FIT_CANDIDATES[1], math.huge
  for _, c in ipairs(FIT_CANDIDATES) do
    local err = fitSegError(samples, lo_i, hi_i, c.fn)
    if err < best_err then best_err = err ; best = c end
  end
  return best, best_err
end

-- opts (optional): { step_gap, step_min_dv } — two consecutive fitted points
-- closer than step_gap in tn with a value difference above step_min_dv are a
-- sampled step: they are made coincident so they become one jump point.
function M.shapeFit(samples, threshold, opts)
  if #samples <= 2 then
    local out = {}
    for _, p in ipairs(samples) do out[#out + 1] = { tn = p.tn, v = p.v, shape = 0, tension = 0 } end
    return out
  end

  -- Pass 1: greedy forward scan.
  local initial = {}
  local start   = 1
  while start < #samples do
    local best_end, best_cand = start + 1, FIT_CANDIDATES[1]
    for hi = start + 1, #samples do
      local cand, err = fitBest(samples, start, hi)
      if err <= threshold then best_end, best_cand = hi, cand else break end
    end
    initial[#initial + 1] = { idx = start, tn = samples[start].tn, v = samples[start].v, shape = best_cand.id }
    start = best_end
  end
  initial[#initial + 1] = { idx = #samples, tn = samples[#samples].tn, v = samples[#samples].v, shape = 0 }

  -- Pass 2: merge redundant points.
  local i = 2
  while i < #initial do
    local prev, nxt = initial[i - 1], initial[i + 1]
    local cand, err = fitBest(samples, prev.idx, nxt.idx)
    if err <= threshold then
      table.remove(initial, i)
      prev.shape = cand.id
    else
      i = i + 1
    end
  end

  local out = {}
  for _, p in ipairs(initial) do
    out[#out + 1] = { tn = p.tn, v = p.v, shape = p.shape, tension = 0 }
  end

  -- Pass 3: sampled steps → coincident pairs (folded into jumps by fromEnvPts).
  if opts and opts.step_gap then
    local min_dv = opts.step_min_dv or 0.05
    for k = 1, #out - 1 do
      local a, b = out[k], out[k + 1]
      if b.tn - a.tn <= opts.step_gap and math.abs(b.v - a.v) >= min_dv then
        a.tn = b.tn
      end
    end
  end
  return out
end

-- ── Grid snap ─────────────────────────────────────────────────
-- Snaps val to the nearest grid line across [0, 1] with n_divs divisions.
function M.snapToGrid(val, n_divs)
  if n_divs < 2 then return math.max(0.0, math.min(1.0, val)) end
  local cell = math.floor(val * n_divs + 0.5)
  return math.max(0, math.min(n_divs, cell)) / n_divs
end

-- ── Shape generation ──────────────────────────────────────────
-- Generates a repeating named shape over [0, 1] with n_cycles repetitions.
-- Returns [{tn, v, v_in, shape, tension}] where shape/tension describe the
-- OUTGOING segment of each point. Saw shapes use jumps (v_in) at cycle
-- boundaries instead of duplicated points.
--   Pump         sidechain duck: 1, fast drop to 0, slow recovery to 1
--   Stairs       four rising Step levels per cycle (0, 1/3, 2/3, 1)
--   Trapezoid    rise, hold high, fall, hold low
--   Half Sine    arches from 0 up to 1 and back to 0
--   Damped Sine  a sine around the centre whose amplitude decays over the
--                whole span (to about a tenth at the end)
local DAMP_K = math.log(10)   -- Damped Sine: amplitude e^(-k·tn), 0.1 at tn = 1
local PUMP_DROP = 0.08        -- Pump: share of the cycle taken by the drop
function M.generateShape(shape_name, n_cycles)
  local n   = math.max(1, n_cycles)
  local pts = {}

  for c = 0, n - 1 do
    local t0 = c / n
    local dt = 1.0 / n
    local first_cycle = (c == 0)

    if shape_name == "Sine" then
      -- Peak -> trough half-waves are exact cosine arcs with REAPER's
      -- slow start/end shape (2); only the first quarter (centre -> peak,
      -- fast start) and the last quarter (trough -> centre, fast end) are
      -- approximations. No point is needed at interior cycle boundaries.
      if first_cycle then
        pts[#pts + 1] = { tn = t0, v = 0.5, shape = 3, tension = 0 }
      end
      pts[#pts + 1] = { tn = t0 + dt * 0.25, v = 1.0, shape = 2, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * 0.75, v = 0.0, shape = (c == n - 1) and 4 or 2, tension = 0 }

    elseif shape_name == "Triangle" then
      pts[#pts + 1] = { tn = t0,             v = 0.5, shape = 0, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * 0.25, v = 1.0, shape = 0, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * 0.75, v = 0.0, shape = 0, tension = 0 }

    elseif shape_name == "Square" then
      pts[#pts + 1] = { tn = t0,            v = 1.0, shape = 1, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * 0.5, v = 0.0, shape = 1, tension = 0 }

    elseif shape_name == "Saw Up" then
      -- Ramp 0 -> 1; at each cycle boundary the point arrives at 1 and leaves at 0.
      pts[#pts + 1] = { tn = t0, v = 0.0, v_in = (not first_cycle) and 1.0 or nil,
                        shape = 0, tension = 0 }

    elseif shape_name == "Saw Down" then
      pts[#pts + 1] = { tn = t0, v = 1.0, v_in = (not first_cycle) and 0.0 or nil,
                        shape = 0, tension = 0 }

    elseif shape_name == "Pump" then
      -- Linear drop, then a fast-start / slow-end recovery (shape 3).
      pts[#pts + 1] = { tn = t0,                   v = 1.0, shape = 0, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * PUMP_DROP,  v = 0.0, shape = 3, tension = 0 }

    elseif shape_name == "Stairs" then
      -- Step segments hold each level; the next cycle restarts at 0.
      for k = 0, 3 do
        pts[#pts + 1] = { tn = t0 + dt * k / 4, v = k / 3, shape = 1, tension = 0 }
      end

    elseif shape_name == "Trapezoid" then
      pts[#pts + 1] = { tn = t0,             v = 0.0, shape = 0, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * 0.25, v = 1.0, shape = 0, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * 0.5,  v = 1.0, shape = 0, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * 0.75, v = 0.0, shape = 0, tension = 0 }

    elseif shape_name == "Half Sine" then
      -- Rise fast-start / slow-end (3), fall slow-start / fast-end (4).
      pts[#pts + 1] = { tn = t0,            v = 0.0, shape = 3, tension = 0 }
      pts[#pts + 1] = { tn = t0 + dt * 0.5, v = 1.0, shape = 4, tension = 0 }

    elseif shape_name == "Damped Sine" then
      -- Same segment shapes as Sine, peaks and troughs scaled by the decay.
      local function amp(t) return 0.5 * math.exp(-DAMP_K * t) end
      if first_cycle then
        pts[#pts + 1] = { tn = t0, v = 0.5, shape = 3, tension = 0 }
      end
      local tp, tt = t0 + dt * 0.25, t0 + dt * 0.75
      pts[#pts + 1] = { tn = tp, v = 0.5 + amp(tp), shape = 2, tension = 0 }
      pts[#pts + 1] = { tn = tt, v = 0.5 - amp(tt), shape = (c == n - 1) and 4 or 2, tension = 0 }
    end
  end

  -- Closing point at tn = 1.
  if     shape_name == "Square"   then
    pts[#pts + 1] = { tn = 1.0, v = 1.0, shape = 0, tension = 0 }
  elseif shape_name == "Saw Up"   then
    pts[#pts + 1] = { tn = 1.0, v = 0.0, v_in = 1.0, shape = 0, tension = 0 }
  elseif shape_name == "Saw Down" then
    pts[#pts + 1] = { tn = 1.0, v = 1.0, v_in = 0.0, shape = 0, tension = 0 }
  elseif shape_name == "Pump" or shape_name == "Stairs" then
    pts[#pts + 1] = { tn = 1.0, v = 1.0, shape = 0, tension = 0 }
  elseif shape_name == "Trapezoid" or shape_name == "Half Sine" then
    pts[#pts + 1] = { tn = 1.0, v = 0.0, shape = 0, tension = 0 }
  else
    pts[#pts + 1] = { tn = 1.0, v = 0.5, shape = 0, tension = 0 }
  end

  return pts
end

-- ── Arrival value ─────────────────────────────────────────────
-- Value the curve actually has when it reaches pts[i]. After a Step segment
-- the curve still holds the value of the previous point, whatever the point
-- at i says; otherwise it is the incoming side of a jump, or the value itself.
function M.arrivalValue(pts, segs, i)
  local p = pts[i]
  if i > 1 then
    local s = segs[i - 1]
    if s and s.shape == 1 then return pts[i - 1].v end
    if p.v_in then return p.v_in end
  end
  return p.v
end

-- True when the jump of pts[i] is meaningful: it has an incoming value and
-- the incoming segment is not a Step (a Step already produces the step).
function M.hasJump(pts, segs, i)
  local p = pts[i]
  if not p or not p.v_in or i == 1 then return false end
  local s = segs[i - 1]
  return not (s and s.shape == 1)
end

-- ── Model <-> REAPER point list ───────────────────────────────
-- Converts the (pts, segs) model into the flat [{tn, v, shape, tension}] list
-- used by Generator.buildPreview() and EnvWriter.insertPoints().
-- A jump emits two entries at the same tn: the incoming value first.
function M.toEnvPts(pts, segs)
  local out = {}
  for i, p in ipairs(pts) do
    if M.hasJump(pts, segs, i) then
      out[#out + 1] = { tn = p.tn, v = p.v_in, shape = 0, tension = 0.0 }
    end
    local s = segs[i]
    out[#out + 1] = {
      tn      = p.tn,
      v       = p.v,
      shape   = s and s.shape   or 0,
      tension = s and s.tension or 0.0,
    }
  end
  return out
end

-- Converts a tn-sorted flat REAPER list [{tn, v, shape, tension}] into the
-- (pts, segs) model. Consecutive entries at the same tn become one jump point
-- (first value = incoming, last value = outgoing).
function M.fromEnvPts(list)
  local pts, segs = {}, {}
  for _, e in ipairs(list) do
    local last = pts[#pts]
    if last and math.abs(e.tn - last.tn) < M.EPS_TN then
      last.v_in = last.v_in or last.v
      last.v    = e.v
      segs[#segs] = { shape = e.shape or 0, tension = e.tension or 0.0 }
    else
      pts[#pts + 1]   = { tn = e.tn, v = e.v }
      segs[#segs + 1] = { shape = e.shape or 0, tension = e.tension or 0.0 }
    end
  end
  -- The last point has no outgoing segment.
  segs[#segs] = nil
  -- Collapse jumps whose two values are equal.
  for _, p in ipairs(pts) do
    if p.v_in and math.abs(p.v_in - p.v) < M.EPS_V then p.v_in = nil end
  end
  return pts, segs
end

-- ── Sorted copy ───────────────────────────────────────────────
-- Returns tn-sorted copies of (pts, segs). Each point keeps its own outgoing
-- segment across the reorder. keep_fn(i, p) (optional) filters points out.
-- Equal tn keep their original relative order.
function M.sortedCopy(pts, segs, keep_fn)
  local items = {}
  for i, p in ipairs(pts) do
    if not keep_fn or keep_fn(i, p) then
      items[#items + 1] = { pt = copyPt(p), seg = copySeg(segs[i]), idx = i }
    end
  end
  table.sort(items, function(a, b)
    if a.pt.tn ~= b.pt.tn then return a.pt.tn < b.pt.tn end
    return a.idx < b.idx
  end)
  local out_pts, out_segs = {}, {}
  for k, it in ipairs(items) do
    out_pts[k] = it.pt
    if k < #items then out_segs[k] = it.seg end
  end
  return out_pts, out_segs
end

-- ── Range replacement ─────────────────────────────────────────
-- Replaces everything in [lo, hi] with new_pts and returns new (pts, segs).
-- Pure: the inputs are not modified.
--   new_pts : tn-sorted [{tn, v, v_in, shape, tension}], shape/tension = outgoing
--             segment of that point; first.tn ~ lo, last.tn ~ hi.
-- Rules:
--   * Points strictly outside [lo, hi] are kept with their segments.
--   * Left junction: the last kept-left point keeps its outgoing shape, except
--     when it is the start anchor alone: then the bridge takes the shape of the
--     new content so a curve drawn from scratch is uniform.
--   * An existing point AT lo keeps its incoming value as a jump into the new
--     content (the curve arriving from the left is not altered).
--   * An existing point AT hi keeps its OUTGOING value and segment; the final
--     value of the new content becomes the incoming side of the jump.
--   * Without a point at hi, the new last point takes the shape of the old
--     segment that was crossing hi (continuity to the right).
--   * Anchors (tn 0 / 1) never carry a jump.
function M.replaceRange(pts, segs, new_pts, lo, hi)
  local eps = M.EPS_TN
  if #new_pts == 0 then return M.sortedCopy(pts, segs) end

  local left, right = {}, {}
  local e_lo, e_hi
  local span_seg = nil   -- outgoing seg of the old point whose segment crosses hi
  for i, p in ipairs(pts) do
    local c, s = copyPt(p), copySeg(segs[i])
    if p.tn < lo - eps then
      left[#left + 1] = { pt = c, seg = s }
      span_seg = s
    elseif p.tn > hi + eps then
      right[#right + 1] = { pt = c, seg = s }
    else
      if not e_lo and math.abs(p.tn - lo) <= eps then
        e_lo = { pt = c, seg = s, idx = i, arrival = M.arrivalValue(pts, segs, i) }
      end
      if math.abs(p.tn - hi) <= eps then e_hi = { pt = c, seg = s, idx = i } end
      span_seg = s
    end
  end

  local n_new = #new_pts
  local first = copyPt(new_pts[1])
  local last  = (n_new == 1) and first or copyPt(new_pts[n_new])
  local first_shape = { shape = new_pts[1].shape or 0, tension = new_pts[1].tension or 0.0 }

  local out_pts, out_segs = {}, {}

  -- Kept-left points and their segments; the last one bridges into the new content.
  for j, L in ipairs(left) do
    out_pts[#out_pts + 1] = L.pt
    if j < #left then
      out_segs[#out_segs + 1] = L.seg
    elseif #left == 1 then
      out_segs[#out_segs + 1] = first_shape
    else
      out_segs[#out_segs + 1] = L.seg
    end
  end

  -- Left boundary: the value the old curve arrives with becomes the incoming
  -- side of a jump into the new content (nothing left of lo changes).
  first.v_in = nil
  if e_lo then
    first.tn = e_lo.pt.tn
    if e_lo.idx > 1 and math.abs(e_lo.arrival - first.v) > M.EPS_V then
      first.v_in = e_lo.arrival
    end
  end

  -- Value the new content arrives with at hi (a Step holds its start value).
  local new_arrival = last.v_in or last.v
  if n_new >= 2 and (new_pts[n_new - 1].shape or 0) == 1 then
    new_arrival = new_pts[n_new - 1].v
  end

  -- New points and the segments between them.
  for k = 1, n_new do
    local p
    if k == 1 then p = first elseif k == n_new then p = last else p = copyPt(new_pts[k]) end
    out_pts[#out_pts + 1] = p
    if k < n_new then
      out_segs[#out_segs + 1] = { shape = new_pts[k].shape or 0, tension = new_pts[k].tension or 0.0 }
    end
  end

  -- Right boundary.
  if e_hi then
    last.tn = e_hi.pt.tn
    if e_hi.idx == #pts then
      -- End anchor: its value is the incoming one; anchors never jump.
      last.v    = new_arrival
      last.v_in = nil
    else
      last.v    = e_hi.pt.v
      last.v_in = (math.abs(new_arrival - last.v) > M.EPS_V) and new_arrival or nil
    end
    if #right > 0 then out_segs[#out_segs + 1] = e_hi.seg end
  elseif #right > 0 then
    out_segs[#out_segs + 1] = span_seg or { shape = 0, tension = 0.0 }
  end

  -- Kept-right points.
  for j, R in ipairs(right) do
    out_pts[#out_pts + 1] = R.pt
    if j < #right then out_segs[#out_segs + 1] = R.seg end
  end

  return out_pts, out_segs
end

-- ── Segment evaluation ────────────────────────────────────────
-- Interpolates between v0 and v1 for a REAPER shape (0-5).
-- v_prev / v_next feed the bezier C1 neighbour adjustment (may be nil).
local function interp(t, v0, v1, shape, tension, v_prev, v_next)
  if shape == 1 then return v0 end
  if shape == 5 then return Bezier.eval(t, v0, v1, tension or 0, v_prev, v_next) end
  local tc
  if     shape == 2 then tc = (1 - math.cos(t * math.pi)) * 0.5
  elseif shape == 3 then tc = 1 - (1 - t) * (1 - t)
  elseif shape == 4 then tc = t * t
  else tc = t end
  return v0 + tc * (v1 - v0)
end
M.interp = interp

-- Returns the values that define segment i as REAPER sees it:
--   v0 (start), v1 (end), v_prev (point before start), v_next (point after end).
-- Jumps count as separate REAPER points, so a jump at either end supplies the
-- neighbour value itself.
function M.segValues(pts, segs, i)
  local a, b = pts[i], pts[i + 1]
  if not a or not b then return nil end
  local v0 = a.v
  local v1 = b.v_in or b.v
  local v_prev
  if a.v_in and i > 1 then
    v_prev = a.v_in
  elseif pts[i - 1] then
    v_prev = pts[i - 1].v
  end
  local v_next
  if b.v_in then
    v_next = b.v
  elseif pts[i + 2] then
    v_next = pts[i + 2].v_in or pts[i + 2].v
  end
  return v0, v1, v_prev, v_next
end

-- Evaluates segment i at local parameter t in [0, 1].
function M.evalSeg(pts, segs, i, t)
  local v0, v1, vp, vn = M.segValues(pts, segs, i)
  if v0 == nil then return 0.5 end
  local s = segs[i] or { shape = 0, tension = 0.0 }
  return interp(t, v0, v1, s.shape or 0, s.tension or 0.0, vp, vn)
end

-- Finds the bezier tension whose curve passes through target_v at mid-segment.
-- Bisection on [-1, 1]; the mid value is monotonic in tension. Returns 0 for
-- flat segments (no tension can move them).
function M.solveTension(v0, v1, v_prev, v_next, target_v)
  if math.abs(v1 - v0) < M.EPS_V then return 0.0 end
  local function mid(t) return Bezier.eval(0.5, v0, v1, t, v_prev, v_next) end
  local f_lo = mid(-1.0) - target_v
  local f_hi = mid( 1.0) - target_v
  if f_lo * f_hi > 0 then
    -- Target outside the reachable range: clamp to the closest extreme.
    return (math.abs(f_lo) < math.abs(f_hi)) and -1.0 or 1.0
  end
  local lo, hi = -1.0, 1.0
  for _ = 1, 24 do
    local m  = (lo + hi) * 0.5
    local fm = mid(m) - target_v
    if (fm < 0) == (f_lo < 0) then lo = m ; f_lo = fm else hi = m end
  end
  return (lo + hi) * 0.5
end

-- ── Segment hit test on the drawn curve ───────────────────────
-- dense : tn-sorted display samples [{tn, v}] (Generator.buildPreview output)
-- pts   : model points (tn-sorted, no coincident tn)
-- mx,my : mouse in screen px; ox,oy,ow,oh : canvas rect in px
-- Returns the index of the segment whose drawn polyline passes within radius
-- px of the mouse, or nil. A vertical piece (zero tn width) is the vertical
-- of a jump point: it returns nil, the index of that point (second value);
-- when the segment arriving there is a Step (segs given), the vertical is
-- that Step's edge and its segment index is returned instead.
function M.hitSegment(dense, pts, mx, my, ox, oy, ow, oh, radius, segs)
  if #dense < 2 or #pts < 2 then return nil end
  local best_d, best_si, best_pt = radius, nil, nil
  local si = 1
  for k = 1, #dense - 1 do
    local a, b = dense[k], dense[k + 1]
    if b.tn - a.tn <= 1e-9 and math.abs(b.v - a.v) * oh > 1.0 then
      -- Vertical piece: distance to the vertical line between both values.
      local x0       = ox + a.tn * ow
      local y0, y1   = oy + (1.0 - a.v) * oh, oy + (1.0 - b.v) * oh
      local ylo, yhi = math.min(y0, y1), math.max(y0, y1)
      local dy = (my < ylo) and (ylo - my) or ((my > yhi) and (my - yhi) or 0)
      local d  = math.sqrt((mx - x0) ^ 2 + dy ^ 2)
      if d <= best_d then
        for i = 1, #pts do
          if math.abs(pts[i].tn - a.tn) < M.EPS_TN then
            local s_in = segs and i > 1 and segs[i - 1] or nil
            if s_in and s_in.shape == 1 then
              best_d, best_si, best_pt = d, i - 1, nil
            else
              best_d, best_si, best_pt = d, nil, i
            end
            break
          end
        end
      end
    elseif b.tn - a.tn > 1e-9 then
      local mid_tn = (a.tn + b.tn) * 0.5
      -- Advance the segment pointer so that pts[si].tn <= mid_tn < pts[si+1].tn.
      while si < #pts - 1 and pts[si + 1].tn <= mid_tn do si = si + 1 end
      local x0, y0 = ox + a.tn * ow, oy + (1.0 - a.v) * oh
      local x1, y1 = ox + b.tn * ow, oy + (1.0 - b.v) * oh
      local dx, dy = x1 - x0, y1 - y0
      local len2   = dx * dx + dy * dy
      local d
      if len2 < 1e-6 then
        d = math.sqrt((mx - x0) ^ 2 + (my - y0) ^ 2)
      else
        local t = math.max(0.0, math.min(1.0, ((mx - x0) * dx + (my - y0) * dy) / len2))
        d = math.sqrt((mx - x0 - t * dx) ^ 2 + (my - y0 - t * dy) ^ 2)
      end
      if d <= best_d then best_d, best_si, best_pt = d, si, nil end
    end
  end
  return best_si, best_pt
end

-- ── Curve evaluation ──────────────────────────────────────────
-- Curve value at normalized time tn. At a jump point the segment ending there
-- yields the incoming value and the segment starting there the outgoing one;
-- a tn sitting exactly on a point returns its outgoing value.
function M.evalAt(pts, segs, tn)
  if #pts == 0 then return 0.5 end
  if tn <= pts[1].tn then return pts[1].v end
  if tn >= pts[#pts].tn then return pts[#pts].v end
  for i = 1, #pts - 1 do
    local a, b = pts[i], pts[i + 1]
    if tn >= a.tn and tn <= b.tn then
      local span = b.tn - a.tn
      if span < 1e-12 then return b.v end
      if tn >= b.tn then return b.v_in or b.v end
      return M.evalSeg(pts, segs, i, (tn - a.tn) / span)
    end
  end
  return pts[#pts].v
end

-- ── Range rotation (phase) ────────────────────────────────────
-- Rotates the content of [lo, hi] in time by phs turns (fractional part
-- used) with wrap-around, like a phase shift of a periodic signal: the curve
-- is cut at lo + f * span, the part after the cut becomes the start of the
-- span, the part before it is appended after, and the old start / end meet
-- at a junction (a jump when their values differ). The cut value becomes the
-- value at both edges. Pure: returns new (pts, segs).
local function splitInPlace(pts, segs, tn)
  for i, p in ipairs(pts) do
    if math.abs(p.tn - tn) < M.EPS_TN then return i end
  end
  local si = math.max(1, #pts - 1)
  for k = 1, #pts - 1 do
    if pts[k].tn <= tn and tn <= pts[k + 1].tn then si = k ; break end
  end
  table.insert(pts,  si + 1, { tn = tn, v = M.evalAt(pts, segs, tn) })
  table.insert(segs, si + 1, copySeg(segs[si]))
  return si + 1
end

function M.rotateRange(pts, segs, lo, hi, phs)
  local span = hi - lo
  local f    = phs - math.floor(phs)
  if span < M.EPS_TN or f < 1e-9 or f > 1 - 1e-9 then return M.sortedCopy(pts, segs) end
  local p, s = M.sortedCopy(pts, segs)
  splitInPlace(p, s, lo)
  splitInPlace(p, s, hi)
  local tn_c = lo + f * span
  splitInPlace(p, s, tn_c)
  local function at(tn)
    for i, pt in ipairs(p) do
      if math.abs(pt.tn - tn) < M.EPS_TN then return i end
    end
  end
  local i_lo, i_hi, i_c = at(lo), at(hi), at(tn_c)
  local L, C = p[i_lo], p[i_c]
  local arrival_h = M.arrivalValue(p, s, i_hi)
  local arrival_c = M.arrivalValue(p, s, i_c)
  local J   = hi - f * span
  local out = {}
  -- New start: the cut point's departure.
  out[#out + 1] = { tn = lo, v = C.v, shape = s[i_c].shape, tension = s[i_c].tension }
  -- Content after the cut, shifted to the start.
  for i = i_c + 1, i_hi - 1 do
    local pt = p[i]
    out[#out + 1] = { tn = lo + (pt.tn - tn_c), v = pt.v, v_in = pt.v_in,
                      shape = s[i].shape, tension = s[i].tension }
  end
  -- Junction: the old end arrives, the old start departs.
  local junction_in = (math.abs(arrival_h - L.v) > M.EPS_V) and arrival_h or nil
  out[#out + 1] = { tn = J, v = L.v, v_in = junction_in, shape = s[i_lo].shape, tension = s[i_lo].tension }
  -- Content before the cut, appended after the junction.
  for i = i_lo + 1, i_c - 1 do
    local pt = p[i]
    out[#out + 1] = { tn = J + (pt.tn - lo), v = pt.v, v_in = pt.v_in,
                      shape = s[i].shape, tension = s[i].tension }
  end
  -- New end: the cut point's arrival.
  out[#out + 1] = { tn = hi, v = arrival_c, shape = 0, tension = 0.0 }
  return M.replaceRange(pts, segs, out, lo, hi)
end

-- ── Copy / paste blocks ───────────────────────────────────────
-- Extracts the curve between lo and hi as a block: model points with tn
-- relative to lo (0 .. hi - lo) and the segments between them. The first
-- point leaves without its incoming value (it belongs to the curve before
-- lo); the last one holds the value the curve arrives with at hi (after a
-- Step: the held value) and no outgoing segment (the curve after hi decides).
-- Returns bpts, bsegs, width. Pure: the inputs are not modified.
function M.extractRange(pts, segs, lo, hi)
  local p, s = M.sortedCopy(pts, segs)
  local i_lo = splitInPlace(p, s, lo)
  local i_hi = splitInPlace(p, s, hi)   -- hi > lo: i_lo stays valid
  local bpts, bsegs = {}, {}
  for i = i_lo, i_hi do
    local q = p[i]
    local e = { tn = q.tn - lo, v = q.v, v_in = q.v_in }
    if i == i_lo then e.v_in = nil end
    if i == i_hi then e.v, e.v_in = M.arrivalValue(p, s, i), nil end
    bpts[#bpts + 1] = e
    if i < i_hi then bsegs[#bsegs + 1] = copySeg(s[i]) end
  end
  return bpts, bsegs, hi - lo
end

-- Chains n copies of a block from extractRange end to end, its time scaled
-- by `scale`. Each junction is one point: the next copy's start value, with
-- the previous copy's end value as incoming value when they differ (a jump).
-- Returns bpts, bsegs, width in the same format. Pure.
function M.repeatBlock(bpts, bsegs, w, n, scale)
  local p, s = {}, {}
  for k = 0, n - 1 do
    for i, q in ipairs(bpts) do
      if i == 1 and k > 0 then
        local last = p[#p]
        last.v_in = (math.abs(last.v - q.v) > M.EPS_V) and last.v or nil
        last.v    = q.v
      else
        p[#p + 1] = { tn = (k * w + q.tn) * scale, v = q.v, v_in = q.v_in }
      end
    end
    for _, g in ipairs(bsegs) do s[#s + 1] = copySeg(g) end
  end
  return p, s, n * w * scale
end

-- Direction in which the mid-segment value of a bezier moves when its
-- tension grows: 1 (up) or -1 (down); 0 for a flat segment.
function M.tensionDir(v0, v1, v_prev, v_next)
  if math.abs(v1 - v0) < M.EPS_V then return 0 end
  local up   = Bezier.eval(0.5, v0, v1,  0.5, v_prev, v_next)
  local down = Bezier.eval(0.5, v0, v1, -0.5, v_prev, v_next)
  return (up >= down) and 1 or -1
end

-- Places a block from extractRange so that it starts at `start`, cut at tn 1
-- when it runs past the end (the cut point takes the block's value there).
-- Returns the replaceRange list [{tn, v, v_in, shape, tension}], lo, hi, or
-- nil when nothing fits.
function M.placeBlock(bpts, bsegs, start)
  local p, s = {}, {}
  for i, q in ipairs(bpts)  do p[i] = { tn = start + q.tn, v = q.v, v_in = q.v_in } end
  for i, g in ipairs(bsegs) do s[i] = copySeg(g) end
  if #p < 2 or 1.0 - start < M.EPS_TN then return nil end
  if p[#p].tn > 1.0 + M.EPS_TN then
    local k = splitInPlace(p, s, 1.0)
    for i = #p, k + 1, -1 do table.remove(p, i) end
    for i = #s, k, -1 do table.remove(s, i) end
    p[k].v_in = nil
  end
  local out = {}
  for i, q in ipairs(p) do
    local g = s[i]
    out[i] = { tn = q.tn, v = q.v, v_in = q.v_in,
               shape = g and g.shape or 0, tension = g and g.tension or 0.0 }
  end
  return out, out[1].tn, out[#out].tn
end

return M
