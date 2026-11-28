-- ============================================================
--   Bezier.lua
--   Exact REAPER bezier (shape 5) segment evaluation.
--   Pure math: no REAPER API calls, no ImGui, no dependencies.
--
--   Port of reaper_bezier_exact.html. A segment from v0 to v1 is a
--   cubic bezier in a normalized frame where x runs 0..1 along the
--   segment and y runs from +1 (v0 level) down to -1 (v1 level).
--   Control points depend on tension; when neighbor values are
--   supplied they are adjusted for C¹ continuity across points.
-- ============================================================

local M = {}

-- Linear interpolation helper
local function lerp(a, b, t) return a + (b - a) * t end

-- Raw control points for a given tension (no neighbor influence).
-- Returns cp1x, cp1y, cp2x, cp2y in the normalized frame.
function M.baseControlPoints(tension)
  if tension <= 0 then
    local f = tension + 1
    return 0.25 * f, lerp(-1, 0.5, f), 0.75 * f, lerp(-1, -0.5, f)
  else
    local f = tension
    return lerp(0.25, 1, f), lerp(0.5, 1, f), lerp(0.75, 1, f), lerp(-0.5, 1, f)
  end
end

-- Control points adjusted for C¹ continuity with neighbor values.
-- v_prev / v_next may be nil (no neighbor on that side -> raw CP kept).
-- The neighbor influence fades out as |tension| approaches 1.
function M.adjustedControlPoints(tension, v0, v1, v_prev, v_next)
  local cp1x, cp1y, cp2x, cp2y = M.baseControlPoints(tension)
  local dv = v1 - v0
  if math.abs(dv) < 1e-9 then return cp1x, cp1y, cp2x, cp2y end
  local at = math.abs(tension)
  if v_prev ~= nil then
    local cy = 1 - 0.25 * (v1 - v_prev) / dv
    cp1y = lerp(cy, cp1y, at)
  end
  if v_next ~= nil then
    local cy = -1 + 0.25 * (v_next - v0) / dv
    cp2y = lerp(cy, cp2y, at)
  end
  return cp1x, cp1y, cp2x, cp2y
end

-- Bezier x(s) with endpoints x=0 and x=1
local function bx(s, c1x, c2x)
  local u = 1 - s
  return 3*u*u*s*c1x + 3*u*s*s*c2x + s*s*s
end

-- Bezier y(s) with endpoints y=+1 and y=-1
local function by(s, c1y, c2y)
  local u = 1 - s
  return u*u*u + 3*u*u*s*c1y + 3*u*s*s*c2y - s*s*s
end

-- Solves x(s) = x for the curve parameter s by bisection.
-- x(s) is monotonic because both control-point x values lie in [0,1].
local function findS(x, c1x, c2x)
  if x <= 0 then return 0 end
  if x >= 1 then return 1 end
  local lo, hi = 0, 1
  for _ = 1, 64 do
    local m = (lo + hi) * 0.5
    if bx(m, c1x, c2x) < x then lo = m else hi = m end
  end
  return (lo + hi) * 0.5
end

-- Normalized progress [0,1] along the segment at time fraction t [0,1].
-- 0 = v0 level, 1 = v1 level. Independent of v0/v1 when no neighbors
-- are given, so it can be used as a pure shape function of t.
function M.shapeT(t, tension, v0, v1, v_prev, v_next)
  tension = tension or 0
  local cp1x, cp1y, cp2x, cp2y
  if v0 ~= nil and v1 ~= nil then
    cp1x, cp1y, cp2x, cp2y = M.adjustedControlPoints(tension, v0, v1, v_prev, v_next)
  else
    cp1x, cp1y, cp2x, cp2y = M.baseControlPoints(tension)
  end
  local s  = findS(t, cp1x, cp2x)
  local yn = by(s, cp1y, cp2y)
  return (1 - yn) * 0.5
end

-- Segment value at time fraction t [0,1] between v0 and v1.
function M.eval(t, v0, v1, tension, v_prev, v_next)
  return v0 + M.shapeT(t, tension, v0, v1, v_prev, v_next) * (v1 - v0)
end

return M
