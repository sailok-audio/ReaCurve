-- ============================================================
--   DRAWState.lua
--   Data container for the DRAW tool.
--   No REAPER API calls, no ImGui calls.
--
--   pts[i]  = { tn, v, v_in }  -- v_in (optional) makes the point a jump:
--             the curve arrives at v_in and leaves at v (see DRAWEngine).
--   segs[i] = { shape, tension } describes the curve from pts[i] to pts[i+1].
--   Invariant: #segs == #pts - 1 at all times.
--   pts are kept tn-sorted with no two points at the same tn: coincident
--   points are merged into one jump point (see mergeCoincident).
-- ============================================================

local M = {}

local Engine = require("DRAWEngine")
local Cfg    = require("DRAWConfig")

local EPS_TN = Engine.EPS_TN
local EPS_V  = Engine.EPS_V

-- ── Curve data ────────────────────────────────────────────────
M.pts = {
  { tn = 0.0, v = 0.5 },
  { tn = 1.0, v = 0.5 },
}
M.segs = {
  { shape = 0, tension = 0.0 },
}

-- ── Selection ─────────────────────────────────────────────────
-- Primary selected segment (shows the curvature handle). nil when none.
M.sel_seg  = nil
-- Set of selected segment indices: {[si] = true}.
M.sel_segs = {}
-- Set of selected point indices: {[i] = true}. Independent of sel_segs.
M.sel_pts  = {}

-- ── Tool settings ─────────────────────────────────────────────
M.snap   = false
M.grid_x = 8
M.grid_y = 4

-- Shape / tension of the bridge created when a start anchor has to be added
-- (enforceAnchors). New points otherwise inherit the shape of the segment
-- they split (see the panel's insertOrJump).
M.insert_shape   = 0
M.insert_tension = 0.0

-- Active canvas tool: "select" (points / segments / rectangle) or "draw"
-- (a plain drag paints a free-draw stroke). The pattern tool is M.stamp.
M.tool = "select"

-- Shape stamp (pattern tool): name of the armed waveform (nil = the tool
-- above) and its drag (grid column indices). last_stamp is re-armed by the
-- Pattern tool button.
M.stamp      = nil
M.stamp_drag = { active = false, started = false, c0 = 0, c1 = 0 }
M.last_stamp = "Sine"

-- Copied block (Ctrl+C / Ctrl+X), kept for the session:
--   { pts, segs, w }  from Engine.extractRange (tn relative to the block start)
-- nil until something is copied. S.tool = "paste" arms its ghost (Ctrl+V).
M.clipboard = nil
-- Paste mode, same gestures as Pattern: number of copies (mouse wheel) and
-- the drag that fits them into columns / a range.
M.paste_reps = 1
M.paste_drag = { active = false, started = false, c0 = 0, c1 = 0 }

-- Pattern distribution: "fixed" = M.cycles over the stamped span, "grid" =
-- M.cycles in every grid column of the span.
M.cycle_mode = "fixed"
M.cycles     = 1

-- Edit generation: bumped by every undo snapshot / undo / redo / reset.
-- Panel sliders use it to know when their reference snapshot went stale.
M.edit_gen = 0

-- Where the current curve was loaded from (set by DRAWLoad; only used for
-- the time readout of the status bar, never as a write target). nil when the
-- curve was drawn from scratch.
--   { kind = "ai",  env, ai_idx, label }
--   { kind = "env", env, t0, t1, label }   -- t0/t1 in the envelope time base
M.edit_target = nil

-- ── Interaction state ─────────────────────────────────────────
-- Free-draw stroke raster while Ctrl+drag is held (see strokeBegin).
M.raw        = nil
M.is_drawing = false

-- Single-point drag. `started` turns true on the first frame of real mouse
-- motion (that is when the undo snapshot is taken). half = "in" | "out".
M.drag = {
  active = false, started = false,
  idx = nil, half = "out",
  off_tn = 0, off_v = 0,
  orig_tn = nil,   -- tn at drag start (points swept over are removed on release)
}

-- Curvature-handle drag.
M.curve_drag = { active = false, started = false, seg_idx = nil }

-- Segment drag: both endpoints move rigidly by the same (tn, v) delta.
M.seg_drag = {
  active = false, started = false,
  seg_idx  = nil,
  start_tn = nil, start_v = nil,   -- mouse at drag start
  base     = {},                   -- { [idx] = {tn, v, v_in} } for both endpoints
  orig_lo  = nil, orig_hi = nil,   -- endpoint tn at drag start
}

-- Multi-point drag (selected pts move together).
M.multi_drag = {
  active = false, started = false,
  start_tn = nil, start_v = nil,
  base_pts = {},   -- { [idx] = {tn, v, v_in} } snapshot at drag start
  orig_lo = nil, orig_hi = nil,   -- tn span of the selection at drag start
}

-- Rectangle selection (plain LMB drag on empty canvas area). `started`
-- turns true on the first real motion; a plain click is not a rectangle.
M.rect_sel = { active = false, started = false, tn0 = 0, v0 = 0, tn1 = 0, v1 = 0 }


-- Undo / redo stacks of {pts, segs} snapshots.
M.undo_stack = {}
M.redo_stack = {}
M.undo_max   = 40

-- ── Helpers ───────────────────────────────────────────────────
-- Flat REAPER-format list for preview and write.
function M.getPtsWithShape()
  return Engine.toEnvPts(M.pts, M.segs)
end

-- True for the first / last point (locked at tn 0 / 1, never a jump).
function M.isAnchor(idx)
  return idx == 1 or idx == #M.pts
end

-- Index of the point sitting at tn (within EPS_TN), or nil.
function M.findPtAtTn(tn)
  for i, p in ipairs(M.pts) do
    if math.abs(p.tn - tn) < EPS_TN then return i end
  end
  return nil
end

-- ── Free-draw raster ──────────────────────────────────────────
-- The stroke is rasterised into columns (one per canvas pixel): every pass
-- overwrites the columns it crosses, so going back and forth leaves the
-- last pass, like painting. While drawing, M.raw is
--   { w, cols = {[col] = v}, min, max, last_c, last_v }.
function M.strokeBegin(n_cols, tn, v)
  M.raw = { w = math.max(2, math.floor(n_cols)), cols = {}, min = nil, max = nil,
            last_c = nil, last_v = nil }
  M.is_drawing = true
  M.strokeAdd(tn, v)
end

-- Adds a sample; the columns between the previous sample and this one get
-- interpolated values.
function M.strokeAdd(tn, v)
  local r = M.raw
  if not r then return end
  v = math.max(0.0, math.min(1.0, v))
  local c = math.floor(math.max(0.0, math.min(1.0, tn)) * r.w + 0.5)
  if r.last_c == nil or c == r.last_c then
    r.cols[c] = v
  else
    local c0, v0 = r.last_c, r.last_v
    local n, step = math.abs(c - c0), (c > c0) and 1 or -1
    for k = 1, n do
      r.cols[c0 + k * step] = v0 + (v - v0) * (k / n)
    end
  end
  r.last_c, r.last_v = c, v
  if not r.min or c < r.min then r.min = c end
  if not r.max or c > r.max then r.max = c end
end

-- The raster as a tn-sorted [{tn, v}] list, one entry per column (nil when empty).
function M.strokeSamples()
  local r = M.raw
  if not r or not r.min then return nil end
  local out, last_v = {}, r.cols[r.min]
  for c = r.min, r.max do
    local v = r.cols[c]
    if v == nil then v = last_v end
    last_v = v
    out[#out + 1] = { tn = c / r.w, v = v }
  end
  return out
end

-- Value of the raster at tn (nearest column, clamped to the stroke), or nil.
function M.strokeValueAt(tn)
  local r = M.raw
  if not r or not r.min then return nil end
  local c = math.max(r.min, math.min(r.max, math.floor(tn * r.w + 0.5)))
  return r.cols[c]
end

-- Ends the stroke (the caller commits the points first).
function M.strokeEnd()
  M.raw = nil
  M.is_drawing = false
end

-- ── Undo / redo ───────────────────────────────────────────────
-- Deep copy of the curve data.
local function snapshot()
  local snap = { pts = {}, segs = {}, sel_pts = {}, sel_segs = {}, sel_seg = M.sel_seg }
  for i, p in ipairs(M.pts)  do snap.pts[i]  = Engine.copyPt(p)  end
  for i, s in ipairs(M.segs) do snap.segs[i] = Engine.copySeg(s) end
  -- The selection travels with the curve: undo / redo give it back.
  for i in pairs(M.sel_pts)  do snap.sel_pts[i]  = true end
  for i in pairs(M.sel_segs) do snap.sel_segs[i] = true end
  return snap
end

-- Restores the selection stored in a snapshot (indices still in range).
local function restoreSelection(snap)
  for i in pairs(snap.sel_pts or {}) do
    if M.pts[i] then M.sel_pts[i] = true end
  end
  for i in pairs(snap.sel_segs or {}) do
    if M.segs[i] then M.sel_segs[i] = true end
  end
  M.sel_seg = (snap.sel_seg and M.segs[snap.sel_seg]) and snap.sel_seg or nil
end

-- Resets every transient interaction flag (after undo, reset, load).
local function clearTransient()
  M.sel_pts  = {}
  M.sel_segs = {}
  M.sel_seg  = nil
  M.drag.active       = false ; M.drag.started       = false
  M.seg_drag.active   = false ; M.seg_drag.started   = false
  M.curve_drag.active = false ; M.curve_drag.started = false
  M.multi_drag.active = false ; M.multi_drag.started = false
  M.rect_sel.active   = false
  M.stamp_drag.active = false ; M.stamp_drag.started = false
  M.paste_drag.active = false ; M.paste_drag.started = false
  M.raw        = nil
  M.is_drawing = false
end

-- Takes a snapshot before a destructive operation and clears the redo stack.
function M.pushUndo()
  M.undo_stack[#M.undo_stack + 1] = snapshot()
  if #M.undo_stack > M.undo_max then table.remove(M.undo_stack, 1) end
  M.redo_stack = {}
  M.edit_gen = M.edit_gen + 1
end

-- Restores the last snapshot (current state goes to the redo stack).
function M.undo()
  if #M.undo_stack == 0 then return false end
  M.redo_stack[#M.redo_stack + 1] = snapshot()
  local snap = table.remove(M.undo_stack)
  M.pts, M.segs = snap.pts, snap.segs
  clearTransient()
  restoreSelection(snap)
  M.edit_gen = M.edit_gen + 1
  return true
end

-- Re-applies the last undone snapshot.
function M.redo()
  if #M.redo_stack == 0 then return false end
  M.undo_stack[#M.undo_stack + 1] = snapshot()
  local snap = table.remove(M.redo_stack)
  M.pts, M.segs = snap.pts, snap.segs
  clearTransient()
  restoreSelection(snap)
  M.edit_gen = M.edit_gen + 1
  return true
end

-- ── Sorting ───────────────────────────────────────────────────
-- Sorts pts by tn and rebuilds segs so each point keeps its outgoing segment
-- (the same segment table, so selection tags survive the reorder).
-- Equal tn keep their original relative order (stable), so a later
-- mergeCoincident() sees them in a deterministic order.
function M.sortPts()
  local seg_by_orig = {}
  for i, p in ipairs(M.pts) do
    p._idx = i
    seg_by_orig[i] = M.segs[i]
  end
  table.sort(M.pts, function(a, b)
    if a.tn ~= b.tn then return a.tn < b.tn end
    return a._idx < b._idx
  end)
  M.segs = {}
  for i = 1, #M.pts - 1 do
    M.segs[i] = seg_by_orig[M.pts[i]._idx] or { shape = 0, tension = 0.0 }
  end
  for _, p in ipairs(M.pts) do p._idx = nil end
end

-- ── Selection tagging across reorders ─────────────────────────
-- Tags the selected point and segment tables so the selection survives
-- sortPts / merges / removals.
function M.tagSelection()
  for i, p in ipairs(M.pts) do p._sel = M.sel_pts[i] and true or nil end
  for si, s in ipairs(M.segs) do
    s._sel  = M.sel_segs[si] and true or nil
    s._prim = (si == M.sel_seg) and true or nil
  end
end

-- Rebuilds sel_pts / sel_segs / sel_seg from the tags set by tagSelection()
-- and clears them.
function M.reselectTagged()
  M.sel_pts  = {}
  M.sel_segs = {}
  M.sel_seg  = nil
  local first
  for i, p in ipairs(M.pts) do
    if p._sel then M.sel_pts[i] = true end
    p._sel = nil
  end
  for si, s in ipairs(M.segs) do
    if s._sel then
      M.sel_segs[si] = true
      first = first or si
      if s._prim then M.sel_seg = si end
    end
    s._sel, s._prim = nil, nil
  end
  if not M.sel_seg then M.sel_seg = first end
end

-- ── Coincident merge ──────────────────────────────────────────
-- Merges consecutive points sharing the same tn into one jump point:
-- the first supplies the incoming value, the second the outgoing value and
-- the outgoing segment. Merging into an anchor keeps the anchor.
-- Call on a tn-sorted list (after sortPts or a clamped drag).
function M.mergeCoincident()
  local i = 1
  while i < #M.pts do
    local a, b = M.pts[i], M.pts[i + 1]
    if math.abs(b.tn - a.tn) < EPS_TN then
      if i == 1 then
        -- Start anchor absorbs b: it takes the outgoing value and segment of b.
        a.v = b.v
        a._sel = a._sel or b._sel
        table.remove(M.pts,  i + 1)
        table.remove(M.segs, i)
      else
        -- The value the curve reaches a with (a Step before a holds its start).
        b.v_in = Engine.arrivalValue(M.pts, M.segs, i)
        if i + 1 == #M.pts then
          -- End anchor: its value is the incoming one.
          b.v    = b.v_in
          b.v_in = nil
        elseif math.abs(b.v_in - b.v) < EPS_V then
          b.v_in = nil
        end
        b._sel = b._sel or a._sel
        table.remove(M.pts,  i)
        table.remove(M.segs, i)
      end
    else
      i = i + 1
    end
  end
end

-- ── Point insertion / removal ─────────────────────────────────
-- Inserts a point at (tn, v) inside the segment that contains tn.
-- The new outgoing segment takes `seg`; the left sub-segment keeps the old
-- shape. Selection indices are remapped. Returns the new index.
function M.insertPt(tn, v, seg)
  local insert_idx = #M.pts
  for si = 1, #M.pts - 1 do
    if M.pts[si].tn <= tn and tn <= M.pts[si + 1].tn then
      insert_idx = si + 1 ; break
    end
  end
  table.insert(M.pts,  insert_idx, { tn = tn, v = v })
  table.insert(M.segs, insert_idx, Engine.copySeg(seg))
  -- Remap selections above the insertion point.
  local new_sel = {}
  for pi in pairs(M.sel_pts) do new_sel[pi >= insert_idx and pi + 1 or pi] = true end
  M.sel_pts = new_sel
  local new_segs = {}
  for si in pairs(M.sel_segs) do new_segs[si >= insert_idx and si + 1 or si] = true end
  M.sel_segs = new_segs
  if M.sel_seg and M.sel_seg >= insert_idx then M.sel_seg = M.sel_seg + 1 end
  return insert_idx
end

-- Removes pts[idx]; the two segments around it merge and keep the LEFT shape.
-- Selection indices are remapped.
function M.removePt(idx)
  table.remove(M.pts, idx)
  local seg_to_remove = math.min(idx, #M.segs)
  if seg_to_remove >= 1 then table.remove(M.segs, seg_to_remove) end
  local n = #M.pts
  local new_segs = {}
  for si in pairs(M.sel_segs) do
    if si < idx then new_segs[si] = true
    elseif si > idx and si - 1 < n then new_segs[si - 1] = true end
  end
  M.sel_segs = new_segs
  if M.sel_seg then
    if M.sel_seg > idx then
      M.sel_seg = M.sel_seg - 1
    elseif M.sel_seg == idx then
      M.sel_seg = nil
    end
    if M.sel_seg and (M.sel_seg >= n or M.sel_seg < 1) then M.sel_seg = nil end
    if not M.sel_seg then M.sel_seg = next(M.sel_segs) end
  end
  local new_pts = {}
  for pi in pairs(M.sel_pts) do
    if pi < idx then new_pts[pi] = true
    elseif pi > idx then new_pts[pi - 1] = true end
  end
  M.sel_pts = new_pts
end

-- ── Jumps ─────────────────────────────────────────────────────
-- Gives pts[idx] a new outgoing value; its previous value becomes the
-- incoming side of the jump. Anchors just take the value.
function M.setJump(idx, new_v)
  local p = M.pts[idx]
  if not p then return end
  if M.isAnchor(idx) then p.v = new_v ; p.v_in = nil ; return end
  local vin = p.v_in or p.v
  p.v = new_v
  p.v_in = (math.abs(vin - new_v) > EPS_V) and vin or nil
end

-- Removes one side of a jump: half "in" drops the incoming value, half "out"
-- keeps the incoming value as the single value.
function M.clearJump(idx, half)
  local p = M.pts[idx]
  if not p or not p.v_in then return end
  if half == "out" then p.v = p.v_in end
  p.v_in = nil
end

-- Collapses a jump whose two values became equal (after a drag).
function M.collapseJump(idx)
  local p = M.pts[idx]
  if p and p.v_in and math.abs(p.v_in - p.v) < EPS_V then p.v_in = nil end
end

-- Drops meaningless incoming values: anchors, flat jumps, and jumps that sit
-- right after a Step segment (the Step already holds the previous value).
function M.normalizeJumps()
  for i, p in ipairs(M.pts) do
    if p.v_in then
      if not Engine.hasJump(M.pts, M.segs, i) or math.abs(p.v_in - p.v) < EPS_V then
        p.v_in = nil
      end
    end
  end
end

-- Finishes a horizontal move of the selected points (Ableton-like): every
-- non-selected interior point inside the swept tn range [lo, hi] is removed,
-- then points are re-sorted and exact coincidences merge into jumps.
-- The selection is preserved across the reorder.
function M.finishMove(lo, hi)
  if lo and hi then
    local to_del = {}
    for i, p in ipairs(M.pts) do
      if not M.sel_pts[i] and not M.isAnchor(i)
         and p.tn > lo + EPS_TN and p.tn < hi - EPS_TN then
        to_del[#to_del + 1] = i
      end
    end
    table.sort(to_del, function(a, b) return a > b end)
    for _, i in ipairs(to_del) do M.removePt(i) end
  end
  for idx in pairs(M.sel_pts) do M.collapseJump(idx) end
  M.tagSelection()
  M.sortPts()
  M.mergeCoincident()
  M.reselectTagged()
  M.normalizeJumps()
end

-- ── Selection coherence ───────────────────────────────────────
-- One rule for the whole selection: a segment is selected exactly when its
-- two endpoints are selected. Selecting a segment selects its endpoints and
-- two adjacent selected points select the segment between them, so the
-- selection never mixes loose segments and loose points. The panel calls
-- this once per frame, after the canvas handled the mouse.
function M.syncSelection()
  for si in pairs(M.sel_segs) do
    if M.segs[si] then M.sel_pts[si] = true ; M.sel_pts[si + 1] = true end
  end
  local segs = {}
  for idx in pairs(M.sel_pts) do
    if M.segs[idx] and M.sel_pts[idx + 1] then segs[idx] = true end
  end
  M.sel_segs = segs
  if M.sel_seg and not segs[M.sel_seg] then M.sel_seg = nil end
  if not M.sel_seg then
    for si in pairs(segs) do
      if not M.sel_seg or si < M.sel_seg then M.sel_seg = si end
    end
  end
end

-- ── Segment selection ─────────────────────────────────────────
-- additive=true toggles membership (Shift), false selects exclusively.
-- Deselecting a segment deselects its endpoints (see syncSelection).
function M.selectSeg(si, additive)
  if additive then
    if M.sel_segs[si] then
      M.sel_segs[si] = nil
      M.sel_pts[si], M.sel_pts[si + 1] = nil, nil
      M.sel_segs[si - 1], M.sel_segs[si + 1] = nil, nil
      if M.sel_seg == si then M.sel_seg = next(M.sel_segs) end
    else
      M.sel_segs[si] = true
      M.sel_seg      = si
    end
  else
    M.sel_segs = { [si] = true }
    M.sel_seg  = si
  end
end

-- Clears the segment selection.
function M.clearSegSel()
  M.sel_segs = {}
  M.sel_seg  = nil
end

-- ── Point selection ───────────────────────────────────────────
-- additive=true toggles membership (Shift), false selects exclusively.
-- Deselecting a point deselects the segments it ends (see syncSelection).
function M.selectPt(idx, additive)
  if additive then
    if M.sel_pts[idx] then
      M.sel_pts[idx] = nil
      M.sel_segs[idx - 1], M.sel_segs[idx] = nil, nil
    else
      M.sel_pts[idx] = true
    end
  else
    M.sel_pts = { [idx] = true }
  end
end

-- Clears the point selection.
function M.clearPtSel()
  M.sel_pts = {}
end

-- Selects every point.
function M.selectAllPts()
  M.sel_pts = {}
  for i = 1, #M.pts do M.sel_pts[i] = true end
end

-- Number of selected points.
function M.countSelPts()
  local n = 0
  for _ in pairs(M.sel_pts) do n = n + 1 end
  return n
end

-- ── Scope (what the edit block acts on) ──────────────────────
-- The canvas selection; without one, the whole curve.
--   kind   "sel" | "all"
--   lo, hi tn span of the scope
--   pts    {[idx] = true}  value targets: the selected points plus the
--          endpoints of the selected segments (every point for "all")
--   segs   {[si] = true}   curve targets: the selected segments plus every
--          segment whose two endpoints are selected points, so a mixed
--          selection never loses the segments between its points (every
--          segment for "all")
--   n_pts, n_segs  selection counts (0 for "all")
--   n_scope_segs   number of curve targets
function M.scope()
  local sel_segs, sel_pts, n_segs, n_pts = {}, {}, 0, 0
  for si in pairs(M.sel_segs) do
    if M.segs[si] then sel_segs[si] = true ; n_segs = n_segs + 1 end
  end
  for idx in pairs(M.sel_pts) do
    if M.pts[idx] then sel_pts[idx] = true ; n_pts = n_pts + 1 end
  end
  if n_segs > 0 or n_pts > 0 then
    local pts = {}
    for idx in pairs(sel_pts) do pts[idx] = true end
    for si in pairs(sel_segs) do pts[si] = true ; pts[si + 1] = true end
    local segs, n_scope_segs = {}, 0
    for si in pairs(sel_segs) do segs[si] = true end
    for idx in pairs(sel_pts) do
      if M.segs[idx] and sel_pts[idx + 1] then segs[idx] = true end
    end
    for _ in pairs(segs) do n_scope_segs = n_scope_segs + 1 end
    local lo, hi = math.huge, -math.huge
    for idx in pairs(pts) do
      local tn = M.pts[idx].tn
      if tn < lo then lo = tn end
      if tn > hi then hi = tn end
    end
    return { kind = "sel", lo = lo, hi = hi, pts = pts, segs = segs, n_pts = n_pts, n_segs = n_segs,
             n_scope_segs = n_scope_segs }
  end
  local pts, segs = {}, {}
  for i = 1, #M.pts do pts[i] = true end
  for si = 1, #M.pts - 1 do segs[si] = true end
  return { kind = "all", lo = 0.0, hi = 1.0, pts = pts, segs = segs, n_pts = 0, n_segs = 0,
           n_scope_segs = #M.pts - 1 }
end

-- Index of the segment containing tn (the first one when tn sits on a point).
function M.segAt(tn)
  for si = 1, #M.pts - 1 do
    if M.pts[si].tn <= tn and tn <= M.pts[si + 1].tn then return si end
  end
  return math.max(1, #M.pts - 1)
end

-- ── Scope values (Amp / Offset) ───────────────────────────────
-- Reference snapshot of the scope values, keyed by point table. A point at
-- the edge of a run of consecutive targets only exposes the half facing the
-- run (the neighbour outside keeps its value, a jump appears when the values
-- diverge); an isolated target and the anchors expose both halves.
function M.collectValues(scope)
  local base = {}
  for idx in pairs(scope.pts) do
    local p = M.pts[idx]
    if p then
      local e = { v = p.v, v_in = p.v_in, mode = "both" }
      if scope.kind == "sel" and not M.isAnchor(idx) then
        local left, right = scope.pts[idx - 1], scope.pts[idx + 1]
        if     right and not left then e.mode = "out"
        elseif left and not right then e.mode = "in" end
      end
      base[p] = e
    end
  end
  return base
end

-- Applies fn(value) to the reference values of the points still alive,
-- snapping the results to the grid when snap is on.
function M.applyValues(base, fn)
  local live = {}
  for _, p in ipairs(M.pts) do live[p] = true end
  local function f(v)
    v = math.max(0.0, math.min(1.0, fn(v)))
    if M.snap then v = Engine.snapToGrid(v, M.grid_y) end
    return v
  end
  for p, b in pairs(base) do
    if live[p] then
      if b.mode == "out" then
        p.v_in = b.v_in or b.v
        p.v    = f(b.v)
      elseif b.mode == "in" then
        p.v    = b.v
        p.v_in = f(b.v_in or b.v)
      else
        p.v = f(b.v)
        if b.v_in then p.v_in = f(b.v_in) end
      end
    end
  end
end

-- Collapses the jumps that became flat after a value edit.
function M.releaseValues()
  for i = 1, #M.pts do M.collapseJump(i) end
  M.normalizeJumps()
end

-- Splits the jump at idx into two points at the same tn: the incoming half
-- (value v_in) followed by the outgoing half (value v, keeping the outgoing
-- segment), joined by a linear segment, so one half can be dragged away.
-- Returns the index of the half named by `half` ("in" | "out").
function M.splitJump(idx, half)
  local p = M.pts[idx]
  if not p or not p.v_in then return idx end
  table.insert(M.pts,  idx, { tn = p.tn, v = p.v_in })
  table.insert(M.segs, idx, { shape = 0, tension = 0.0 })
  p.v_in = nil
  local new_sel = {}
  for pi in pairs(M.sel_pts) do new_sel[pi >= idx and pi + 1 or pi] = true end
  M.sel_pts = new_sel
  local new_segs = {}
  for si in pairs(M.sel_segs) do new_segs[si >= idx and si + 1 or si] = true end
  M.sel_segs = new_segs
  if M.sel_seg and M.sel_seg >= idx then M.sel_seg = M.sel_seg + 1 end
  return (half == "in") and idx or idx + 1
end

-- ── Transform session (knobs) ─────────────────────────────────
-- The knobs compose from ONE snapshot: amp, offset and phase always rebuild
-- the scope span from the base taken when the first knob was touched, so
-- every knob keeps its value until the scope or the curve changes elsewhere.
-- Call inside an undo.
function M.xfBegin(scope)
  local p, sg = Engine.sortedCopy(M.pts, M.segs)
  local base  = {
    pts = p, segs = sg, n = #p,
    kind = scope.kind, lo = scope.lo, hi = scope.hi, pt_set = {},
    sel_pts = {}, sel_segs = {}, sel_seg = M.sel_seg,
    had_segs = scope.n_segs > 0,
  }
  for i in pairs(scope.pts) do base.pt_set[i] = true end
  for i in pairs(M.sel_pts)  do base.sel_pts[i]  = true end
  for i in pairs(M.sel_segs) do base.sel_segs[i] = true end
  return base
end

-- Rebuilds the curve from base: amp / ofs, then the phase rotation. The base
-- selection is restored, re-derived from the span when the point set changed.
function M.xfApply(base, amp, ofs, phs)
  local lo, hi = base.lo, base.hi
  M.pts, M.segs = Engine.sortedCopy(base.pts, base.segs)
  local reindexed = false
  if math.abs(amp - 1.0) > 1e-9 or math.abs(ofs) > 1e-9 then
    local scope = { kind = base.kind, lo = lo, hi = hi, pts = base.pt_set }
    M.applyValues(M.collectValues(scope), function(v) return 0.5 + (v - 0.5) * amp + ofs end)
    M.releaseValues()
  end
  if math.abs(phs) > 1e-9 then
    M.pts, M.segs = Engine.rotateRange(M.pts, M.segs, lo, hi, phs)
    reindexed = true
  end
  -- Selection: exact restore when the indices are unchanged, else the span.
  M.sel_pts, M.sel_segs, M.sel_seg = {}, {}, nil
  if base.kind == "sel" then
    if not reindexed then
      for i in pairs(base.sel_pts)  do M.sel_pts[i]  = true end
      for i in pairs(base.sel_segs) do M.sel_segs[i] = true end
      M.sel_seg = base.sel_seg
    else
      for i, pt in ipairs(M.pts) do
        if pt.tn >= lo - EPS_TN and pt.tn <= hi + EPS_TN then
          M.sel_pts[i] = true
          if base.had_segs and M.pts[i + 1] and M.pts[i + 1].tn <= hi + EPS_TN then
            M.sel_segs[i] = true
            M.sel_seg = M.sel_seg or i
          end
        end
      end
    end
  end
  M.tagSelection()
  M.enforceAnchors()
  M.reselectTagged()
end

-- Sets the shape of every segment in `targets` ({[si] = true}). Switching a
-- segment to bezier starts from a flat tension; other shapes drop it.
-- A Step holds the start value until the next point. When the end value of a
-- segment only exists as the incoming side of a jump (a saw ramp reaches its
-- peak and drops at once), that value would vanish and the result would be
-- flat: such a segment is split in its middle instead, the start value held
-- for the first half and the end value for the second half (a saw becomes a
-- square wave). The new point and segment join the selection with the
-- segment they come from.
function M.setSegShape(targets, shape)
  -- Segments to split, found before the shapes change (hasJump reads them),
  -- processed from the highest index so the lower ones stay valid.
  local split = {}
  if shape == 1 then
    for si in pairs(targets) do
      local a, b = M.pts[si], M.pts[si + 1]
      if a and b and M.segs[si] and Engine.hasJump(M.pts, M.segs, si + 1)
         and math.abs(b.v_in - a.v) > EPS_V then
        split[#split + 1] = si
      end
    end
    table.sort(split, function(x, y) return x > y end)
  end

  for si in pairs(targets) do
    local sg = M.segs[si]
    if sg then
      if shape ~= 5 or sg.shape ~= 5 then sg.tension = 0.0 end
      sg.shape = shape
    end
  end

  for _, si in ipairs(split) do
    local a, b    = M.pts[si], M.pts[si + 1]
    local seg_sel = M.sel_segs[si]
    local pts_sel = M.sel_pts[si] and M.sel_pts[si + 1]
    -- insertPt copies the (now Step) segment for the second half and remaps
    -- the selection above the new index.
    local idx = M.insertPt((a.tn + b.tn) * 0.5, b.v_in, M.segs[si])
    if seg_sel then M.sel_segs[idx] = true end
    if seg_sel or pts_sel then M.sel_pts[idx] = true end
  end
  M.normalizeJumps()
end

-- Gives every segment in `targets` a random interpolation, always different
-- from its current one (shapes 0-5; a bezier gets a random tension within
-- ± Cfg.RANDOM_TENSION_MAX). Step is applied last through setSegShape, so a
-- saw ramp is split rather than flattened and the other indices stay valid.
function M.randomizeSegShapes(targets)
  local groups = {}
  for si in pairs(targets) do
    local sg = M.segs[si]
    if sg then
      local sh = math.random(0, 4)
      if sh >= (sg.shape or 0) then sh = sh + 1 end   -- skip the current shape
      groups[sh] = groups[sh] or {}
      groups[sh][si] = true
    end
  end
  for sh = 0, 5 do
    if sh ~= 1 and groups[sh] then
      M.setSegShape(groups[sh], sh)
      if sh == 5 then
        for si in pairs(groups[sh]) do
          M.segs[si].tension = (math.random() * 2 - 1) * Cfg.RANDOM_TENSION_MAX
        end
      end
    end
  end
  if groups[1] then M.setSegShape(groups[1], 1) end
end

-- Makes every segment in `targets` a bezier with the given tension.
function M.setSegTension(targets, tension)
  for si in pairs(targets) do
    local sg = M.segs[si]
    if sg then sg.shape = 5 ; sg.tension = tension end
  end
  M.normalizeJumps()
end

-- ── Anchors ───────────────────────────────────────────────────
-- Guarantees a point at tn=0 and tn=1, sorted pts and no coincident tn.
-- Anchors never carry a jump: the start anchor keeps its outgoing value, the
-- end anchor its incoming value. A missing start anchor is bridged with the
-- active insert curvature so a curve drawn from scratch stays uniform.
function M.enforceAnchors()
  if #M.pts == 0 then
    M.pts  = { { tn = 0.0, v = 0.5 }, { tn = 1.0, v = 0.5 } }
    M.segs = { { shape = 0, tension = 0.0 } }
    return
  end
  M.sortPts()
  M.mergeCoincident()
  local first = M.pts[1]
  if first.tn > EPS_TN then
    table.insert(M.pts,  1, { tn = 0.0, v = first.v_in or first.v })
    table.insert(M.segs, 1, { shape = M.insert_shape, tension = M.insert_tension })
  else
    first.tn   = 0.0
    first.v_in = nil
  end
  local last = M.pts[#M.pts]
  if last.tn < 1.0 - EPS_TN then
    M.pts[#M.pts + 1]   = { tn = 1.0, v = last.v }
    M.segs[#M.segs + 1] = { shape = 0, tension = 0.0 }
  else
    last.tn = 1.0
    if last.v_in then last.v = last.v_in ; last.v_in = nil end
  end
  -- Keep #segs == #pts - 1 (defensive).
  while #M.segs < #M.pts - 1 do M.segs[#M.segs + 1] = { shape = 0, tension = 0.0 } end
  while #M.segs > #M.pts - 1 do M.segs[#M.segs] = nil end
  M.normalizeJumps()
end

-- Replaces the whole curve (after free draw, shape fill, load) and clears
-- the selection. The caller is responsible for pushUndo().
function M.applyPts(pts, segs)
  M.pts, M.segs = pts, segs
  M.enforceAnchors()
  M.sel_pts  = {}
  M.sel_segs = {}
  M.sel_seg  = nil
end

-- ── Clear (undoable) ──────────────────────────────────────────
-- Back to the default flat line; the history is kept so Ctrl+Z restores.
function M.clear()
  M.pushUndo()
  M.pts  = { { tn = 0.0, v = 0.5 }, { tn = 1.0, v = 0.5 } }
  M.segs = { { shape = 0, tension = 0.0 } }
  clearTransient()
end

-- ── Full reset ────────────────────────────────────────────────
-- Restores the default flat line. Tool settings (snap, grid, insert shape,
-- ruler range, cycles) are intentionally kept.
function M.reset()
  M.pts  = { { tn = 0.0, v = 0.5 }, { tn = 1.0, v = 0.5 } }
  M.segs = { { shape = 0, tension = 0.0 } }
  clearTransient()
  M.undo_stack = {}
  M.redo_stack = {}
  M.edit_gen = M.edit_gen + 1
end

return M
