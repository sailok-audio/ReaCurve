-- ============================================================
--   Generator.lua
--   Pure math: random generation, interpolation, preview.
--   No REAPER API calls. All values normalized to [0,1].
-- ============================================================

local M = {}

local GeneratorConfig = require("RANDConfig")
local Bezier          = require("Bezier")

-- ── Seeded LCG RNG ───────────────────────────────────────────
local function makeRng(seed)
  local s = (math.floor(math.abs(seed)) % 2147483647) + 1
  return function()
    s = (s * 1103515245 + 12345) % 2147483648
    return s / 2147483648
  end
end

-- ── Amplitude helpers ─────────────────────────────────────────
local function quantize(v, lo, hi, steps)
  if steps <= 1 then return (lo + hi) * 0.5 end
  local range = hi - lo
  if math.abs(range) < 1e-9 then return lo end
  local idx = math.floor((v - lo) / range * (steps - 1) + 0.5)
  idx = math.max(0, math.min(steps - 1, idx))
  return lo + idx * range / (steps - 1)
end

local function randAmp(rng, lo, hi, amp_free, quant_steps)
  local v = lo + rng() * (hi - lo)
  if not amp_free then v = quantize(v, lo, hi, quant_steps) end
  return v
end


-- ── Curve interpolation ───────────────────────────────────────
-- Matches REAPER's internal shape rendering.
-- Bezier (shape 5) is delegated to Bezier.lua (exact cubic bezier with
-- tension-driven control points and C¹ neighbor adjustment).

-- Interpolates between v0 and v1 at fraction t for a given REAPER shape.
-- v_prev / v_next (optional) are the neighbor values used by the bezier
-- continuity adjustment.
local function interpShape(t, v0, v1, shape, tension, v_prev, v_next)
  if shape == 1 then return v0 end
  if shape == 5 then return Bezier.eval(t, v0, v1, tension, v_prev, v_next) end
  local tc
  if     shape == 2 then tc = (1 - math.cos(t * math.pi)) * 0.5
  elseif shape == 3 then tc = 1 - (1 - t) * (1 - t)
  elseif shape == 4 then tc = t * t
  else                   tc = t
  end
  return v0 + tc * (v1 - v0)
end

-- ── Shape resolution ─────────────────────────────────────────
-- meta_shape 6 = Random: picks shape + tension from shape_rng.
local function resolveShape(meta_shape, shape_rng, tension)
  if meta_shape ~= 6 then
    return meta_shape, (meta_shape == 5) and (tension or 0.0) or 0.0
  end
  local pool = GeneratorConfig.RANDOM_SHAPE_POOL
  local idx  = math.max(1, math.min(#pool, math.floor(shape_rng() * #pool) + 1))
  local sh   = pool[idx]
  -- For bezier: also randomize tension in [-1, 1]
  local tn_val = (sh == 5) and (shape_rng() * 2.0 - 1.0) or 0.0
  return sh, tn_val
end

local function makePoint(tn, v, sh, tn_val)
  return { tn=tn, v=v, shape=sh, tension=tn_val }
end

-- ── Free mode ────────────────────────────────────────────────
function M.generateFree(params)
  local rng       = makeRng(params.seed)
  local shape_rng = makeRng(params.shape_seed)
  local n         = math.max(2, math.floor(params.n_points))
  local lo, hi    = params.amp_lo, params.amp_hi

  -- Stratified jitter: divide [0,1] into n-1 equal slots,
  -- place one inner point randomly within the central 80% of each slot.
  -- Guarantees a minimum gap of ~20% of slot width between any two consecutive points,
  -- eliminates clustering entirely, keeps exactly n points, no sort or redistribution needed.
  local slot = 1.0 / (n - 1)
  local tns = { 0.0 }
  for i = 1, n - 2 do
    tns[#tns+1] = i * slot + slot * 0.1 + rng() * slot * 0.8
  end
  tns[#tns+1] = 1.0

  local pts = {}
  for i = 1, n do
    local sh, tn_val = resolveShape(params.shape, shape_rng, params.tension)
    pts[i] = makePoint(tns[i], randAmp(rng, lo, hi, params.amp_free, params.quant_steps), sh, tn_val)
  end
  return pts
end

-- ── Grid mode ────────────────────────────────────────────────
-- X positions are 100% deterministic: seed only affects Y (amplitude).
-- ppd=1 -> one point per grid line (at div.lo).
-- ppd=2 -> two points per division at div.lo and div.lo + span/2.
-- ppd=N -> N equidistant points at div.lo + span * k/N  (k=0..N-1).
-- A final point is always added at tn=1.0 (last grid line).
function M.generateGrid(params, divisions)
  local rng       = makeRng(params.seed)
  local shape_rng = makeRng(params.shape_seed)
  local ppd       = math.max(1, math.floor(params.pts_per_div))
  local lo, hi    = params.amp_lo, params.amp_hi

  local pts = {}

  for _, div in ipairs(divisions) do
    local span = div.hi - div.lo
    for k = 0, ppd - 1 do
      local tn         = div.lo + span * (k / ppd)   -- purely deterministic, no rng
      local sh, tn_val = resolveShape(params.shape, shape_rng, params.tension)
      pts[#pts+1] = makePoint(tn, randAmp(rng, lo, hi, params.amp_free, params.quant_steps), sh, tn_val)
    end
  end

  -- Final point at tn=1.0 (last grid line / end of selection)
  do
    local sh, tn_val = resolveShape(params.shape, shape_rng, params.tension)
    pts[#pts+1] = makePoint(1.0, randAmp(rng, lo, hi, params.amp_free, params.quant_steps), sh, tn_val)
  end

  return pts
end

-- ── Evaluation ───────────────────────────────────────────────
local function evalPtsAt(pts, tn)
  if #pts == 0 then return 0.5 end
  if tn <= pts[1].tn then return pts[1].v end
  if tn >= pts[#pts].tn then return pts[#pts].v end
  local lo_i, hi_i = 1, #pts
  while hi_i - lo_i > 1 do
    local mid = math.floor((lo_i + hi_i) / 2)
    if pts[mid].tn <= tn then lo_i = mid else hi_i = mid end
  end
  local span = pts[hi_i].tn - pts[lo_i].tn
  if span < 1e-12 then return pts[lo_i].v end
  local t      = (tn - pts[lo_i].tn) / span
  local v_prev = lo_i > 1      and pts[lo_i - 1].v or nil
  local v_next = hi_i < #pts   and pts[hi_i + 1].v or nil
  return interpShape(t, pts[lo_i].v, pts[hi_i].v,
    pts[lo_i].shape or 0, pts[lo_i].tension or 0, v_prev, v_next)
end

-- Builds a dense [{tn, v}] display array.
-- Strategy: for each segment between control points, sample the interior at high
-- density (endpoints excluded from the sampled loop).  All control points are then
-- inserted directly with their exact p.v so that:
--   (a) dots always sit on the curve, and
--   (b) coincident points (step pairs sharing the same tn) both appear in the
--       output and draw as a vertical step instead of a diagonal.
-- evalPtsAt is intentionally NOT used for exact control-point entries because its
-- binary search skips past the first of two duplicate-tn points, returning the
-- second point's value and producing a wrong approach value.
function M.buildPreview(pts)
  if #pts < 2 then return {} end

  -- Minimum samples per segment
  local seg_samples = 48

  local out  = {}
  local seen = {}  -- deduplicate sampled (non-control-point) tn positions
  local seq  = 0   -- monotonic counter for stable sort of equal-tn entries

  -- Add an interior sample via evalPtsAt (deduplicated by rounded-tn key).
  local function addSample(tn)
    local key = math.floor(tn * 1000000 + 0.5)
    if seen[key] then return end
    seen[key] = true
    seq = seq + 1
    out[#out + 1] = { tn = tn, v = evalPtsAt(pts, tn), _seq = seq }
  end

  -- Sample segment interiors only (t0 and t1 are added by the control-point
  -- loop below, so s runs from 1 to seg_samples-1, never reaching t1).
  for i = 1, #pts - 1 do
    local t0   = pts[i].tn
    local t1   = pts[i + 1].tn
    local span = t1 - t0
    if span > 1e-9 then
      if pts[i].shape == 1 then
        -- Square step: sample the flat region up to just before the edge;
        -- t1 will be added by the control-point loop as the new level.
        for s = 1, seg_samples - 1 do
          addSample(t0 + span * s / seg_samples)
        end
        addSample(t1 - span * 0.0003)   -- last flat sample, right before the edge
      else
        -- All other shapes: interior samples only (s = 1 .. seg_samples - 1).
        for s = 1, seg_samples - 1 do
          addSample(t0 + span * s / seg_samples)
        end
      end
    end
    -- Zero-span (coincident) segments: both endpoints handled by the loop below.
  end

  -- Insert every control point directly with its exact v value.
  -- Bypassing evalPtsAt here is critical: for two pts sharing the same tn,
  -- evalPtsAt would return the second pt's value for both, collapsing the step.
  -- Direct insertion gives each pt its own entry, and the stable sort below
  -- preserves the original pts array order so the step draws correctly
  -- (first pt on top, second pt below, vertical line between them).
  for _, p in ipairs(pts) do
    seq = seq + 1
    out[#out + 1] = { tn = p.tn, v = p.v, _seq = seq }
  end

  -- Stable sort: primary key = tn, secondary = _seq.
  -- _seq preserves insertion order so coincident control points appear in
  -- their original array sequence (pts[i] before pts[i+1]).
  table.sort(out, function(a, b)
    if a.tn ~= b.tn then return a.tn < b.tn end
    return a._seq < b._seq
  end)

  -- Strip the temporary sequencing field before returning.
  for _, s in ipairs(out) do s._seq = nil end

  return out
end

-- ── State refresh ─────────────────────────────────────────────
-- refreshPreview lives in GeneratorWrite.lua so grid mode can read
-- the real REAPER project grid instead of a fake single-division fallback.

return M