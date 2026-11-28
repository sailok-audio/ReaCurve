-- ============================================================
--   DRAWPanel.lua
--   Main ImGui panel for the DRAW tool.
--
--   Layout (top → bottom)
--     history    Undo / Redo · clipboard chip · ? · Clear drawing
--     import     Load from REAPER · what it would import, or what to select
--     tools      Draw / Select / Pattern · Snap · Grid X / Y
--     INSERT PATTERN  five waveforms (violet = the waveform in use),
--                distribution (stretch over the range / repeat per column)
--                and cycle count; dimmed outside Pattern mode
--     canvas     takes the height left by the other blocks; the click area
--                is larger than the plot (the curve stays inside 0 – 100 %)
--     TRANSFORM SELECTION  counter pill, knobs Amplitude / Offset / Phase
--                composing from one snapshot, Reset
--     SEGMENT INTERPOLATION  six shapes + Random (no captions) and a narrow
--                Tension slider, caption above (bezier only)
--     apply      envelope points / automation item (values outside the
--                range are preserved)
--     target     pill: where the buttons above write (the REAPER selection),
--                or what to select
--     Every edit block acts on the canvas selection (points and segments,
--     violet), or on the whole curve when nothing is selected. A point at the
--     edge of a run of selected points only moves on the selected side.
--
--   Tools (buttons, keys D / S / P; Ctrl held = Draw, Ctrl+Shift held =
--   Pattern with the last waveform, both for as long as they are held)
--     Draw, Pattern and Paste stay active until Esc, S, a click on empty
--     space (never on a control or the canvas) or the Select
--     button brings back Select, the base mode. A click in the canvas
--     margins acts like one at the nearest edge of the plot (never a mode
--     switch: near misses must not drop the tool). G toggles Snap.
--     Keyboard shortcuts work in every tool while the mouse is over the
--     focused window; they are then captured from REAPER's global actions
--     (Space is handed back to REAPER's play / stop).
--     Draw             a plain drag paints a free-draw stroke
--     Select           the base mode: points, segments, rectangle
--     Pattern          the armed stamp (P arms the last waveform);
--                      Alt held flips the distribution for that stamp, R
--                      toggles it, mouse wheel = cycle count
--
--   Canvas interactions
--     click on empty   clears the selection
--     drag on empty    rectangle: selects the points inside and the segments
--                      whose middle is inside
--     click            select point / segment, drag to move (X and Y);
--                      clicking a selected element drags the whole selection;
--                      dragging one half of a vertical jump separates it
--     diamond          the middle of a selected segment: drag it to curve the
--                      selected segments (bezier tension follows the mouse)
--     Alt+drag         curve the segment anywhere on its length
--     Shift+click      add a point / segment to the selection (toggle);
--                      Shift+drag on empty adds a rectangle to it;
--                      Shift+click above / below a point in its column
--                      (snap on) → jump (step)
--     double-click     add point
--     Ctrl+drag        free draw (paints columns: the last pass wins; the
--                      painted span is replaced on release, fixed smoothing)
--     stamp armed      click = the waveform in that grid column, drag = over
--                      the swept columns, double-click = the whole curve;
--                      the inserted span is then selected (the tool stays
--                      armed); mouse wheel = cycle count
--     right-click      delete point / remove one side of a jump (Select)
--     Ctrl+Z / Ctrl+Y  undo / redo,  Del delete selection,  Ctrl+A select all
-- ============================================================

local M = {}

local S           = require("DRAWState")
local Cfg         = require("DRAWConfig")
local Engine      = require("DRAWEngine")
local DRAWWrite   = require("DRAWWrite")
local DRAWLoad    = require("DRAWLoad")
local Generator   = require("Generator")
local Theme       = require("Theme")
local Widgets     = require("Widgets")
local Logger      = require("Logger")
local ReaperUtils = require("ReaperUtils")
local EnvWriter   = require("EnvWriter")
local Slider      = require("Slider")
local Toggle      = require("Toggle")

local T      = Theme
local EPS_TN = Engine.EPS_TN
local EPS_V  = Engine.EPS_V

-- ── Palette ───────────────────────────────────────────────────
-- Same vocabulary as the other ReaCurve tools: lime curve (RAND preview),
-- violet = selected / will be modified, blue = tool (insert), orange = info.
local C_CURVE    = T.C_MRF_BASE     -- committed curve
local C_SEL      = "#C9A8FF"        -- selected segment core, dragged point
local C_SEL_GLOW = T.C_AI2_HOV      -- selected segment glow
local C_SEL_PT   = T.C_AI2_BASE     -- selected point fill
local C_PT       = T.C_CFG_BASE     -- control point
local C_PT_HOVER = "#FFFFFF"
local C_HANDLE   = "#FFD040"        -- curvature diamond (yellow, unlike points and curve)
local C_STAMP    = T.C_BTN_INS_HOV  -- stamp ghost (blue = insert)
local C_RAW      = "#FFFFFF"        -- free-draw stroke preview
local C_CURSOR   = "#FFFFFF"        -- ghost dot
local VI_BG, VI_HOV, VI_BRD = Widgets.VI_BG, Widgets.VI_HOV, Widgets.VI_BRD

-- MORPH "Capture Source 1" blue, reused for the CAPTURE button.
local CAP_R, CAP_G, CAP_B = 0.055, 0.647, 0.914

-- ── Per-frame hover state (not persisted) ─────────────────────
local _hov_pt_idx  = -1
local _hov_half    = "out"   -- "in" | "out": which half of a jump point is hovered
local _hov_seg_idx = -1
local _hov_jump    = -1      -- jump point whose vertical line is under the mouse
local _hov_handle  = -1      -- diamond of a selected segment under the mouse
local _hov_col     = nil     -- grid column under the mouse while the stamp is armed
local _hov_tn      = nil     -- mouse tn over the canvas while the stamp is armed
-- Segments in scope this frame ({[si] = true}): the selected segments, or
-- the segments between selected points. Highlighted and curved as one.
local _scope_segs  = {}
local _mod_draw    = false   -- Ctrl held over the canvas: Draw for this drag
local _mod_pattern = false   -- Ctrl+Shift held over the canvas: Pattern for this stamp
-- Waveform the canvas stamps this frame: the armed one (S.stamp), else the
-- last one while Ctrl+Shift is held, else nil.
local _stamp       = nil
-- Keyboard captured from REAPER during this frame (requested on the last one).
local _kb_captured = false
local _alt_dist    = false   -- Alt held while the stamp is armed: distribution flipped

-- ── Control states ────────────────────────────────────────────
-- Tension slider grab state.
local _ten = { prev = false }
-- Transform session of the knobs (see drawKnobRow): one base snapshot, three
-- values that all persist until the scope or the curve changes elsewhere.
local _xf = { sig = nil, gen = nil, base = nil, amp = 1.0, ofs = 0.0, phs = 0.0 }

-- Height of everything drawn below the canvas, measured each frame so the
-- canvas can take whatever height the window leaves.
local _below_h = nil

-- Hover timer for tooltips on DrawList widgets (keyed by widget).
local _rect_tip = { key = nil, t0 = 0 }

-- REAPER selection, re-read a few times per second.
local _sel_cache = { t = -1, tgt = nil, why = nil }

-- ── Small helpers ─────────────────────────────────────────────
local function clamp01(x) return math.max(0.0, math.min(1.0, x)) end

-- Canvas coordinate helpers.
local function toSX(tn, ox, ow)  return ox + tn * ow end
local function toSY(v,  oy, oh)  return oy + (1.0 - v) * oh end
local function toTn(sx, ox, ow)  return (sx - ox) / ow end
local function toV (sy, oy, oh)  return 1.0 - (sy - oy) / oh end

-- Number of selected segments.
local function countSelSegs()
  local n = 0
  for _ in pairs(S.sel_segs) do n = n + 1 end
  return n
end

-- tn span of the selected points. Returns lo, hi (or nil when none).
local function selectionSpan()
  local lo, hi = math.huge, -math.huge
  for idx in pairs(S.sel_pts) do
    local p = S.pts[idx]
    if p then
      if p.tn < lo then lo = p.tn end
      if p.tn > hi then hi = p.tn end
    end
  end
  if lo == math.huge then return nil end
  return lo, hi
end

-- Snaps a value / time to the grid when snap is on.
local function snapV(v)   return S.snap and Engine.snapToGrid(v, S.grid_y)  or v end
local function snapTn(tn) return S.snap and Engine.snapToGrid(tn, S.grid_x) or tn end

-- Grid column index under tn.
local function colAt(tn)
  local gx_n = math.max(S.grid_x, 1)
  return math.max(0, math.min(gx_n - 1, math.floor(clamp01(tn) * gx_n)))
end

-- Distribution in effect: S.cycle_mode, flipped while Alt is held over the
-- canvas with the stamp or the paste armed.
local function effectiveMode()
  if _alt_dist then return (S.cycle_mode == "grid") and "fixed" or "grid" end
  return S.cycle_mode
end

-- Number of cycles the stamp uses over n_cols columns: S.cycles stretched
-- over the span, or S.cycles in every column.
local function stampCycles(n_cols)
  local n = math.max(1, S.cycles)
  if effectiveMode() == "grid" then return n * math.max(1, n_cols) end
  return n
end

-- Refreshes the segments in scope (see _scope_segs).
local function refreshScopeSegs()
  local sc = S.scope()
  _scope_segs = (sc.kind == "sel") and sc.segs or {}
end

-- Moves the cycle count by dir (-1 / +1), clamped to [1, CYCLES_MAX].
local function nudgeCycles(dir)
  S.cycles = math.max(1, math.min(Cfg.CYCLES_MAX, (S.cycles or 1) + dir))
end

-- Brief highlight of a count changed by the mouse wheel on the canvas: the
-- time of the last change (the Cycles field, the paste ghost label).
local FLASH_DUR = 0.7
local _cyc_flash_t, _paste_flash_t = nil, nil

-- Strength of a flash started at t: 1 → 0 over FLASH_DUR (0 when none).
local function flashAlpha(t)
  if not t then return 0 end
  local e = reaper.time_precise() - t
  if e < 0 or e >= FLASH_DUR then return 0 end
  local f = 1 - e / FLASH_DUR
  return f * f
end

-- Draws the flash over the last item (tint + border), if one is running.
local function flashRect(ctx, dl, t)
  local a = flashAlpha(t)
  if a <= 0 then return end
  local x0, y0 = reaper.ImGui_GetItemRectMin(ctx)
  local x1, y1 = reaper.ImGui_GetItemRectMax(ctx)
  reaper.ImGui_DrawList_AddRectFilled(dl, x0, y0, x1, y1, T.hx(C_STAMP, 0.35 * a), 4)
  reaper.ImGui_DrawList_AddRect(dl, x0 - 1, y0 - 1, x1 + 1, y1 + 1, T.hx(C_STAMP, a), 4, 0, 2.0)
end

-- What the REAPER selection designates right now (cached 0.25 s).
local function currentSelection()
  local now = reaper.time_precise()
  if now - _sel_cache.t > 0.25 then
    _sel_cache.t = now
    _sel_cache.tgt, _sel_cache.why = DRAWLoad.resolveSelection()
  end
  return _sel_cache.tgt, _sel_cache.why
end

-- Selected envelope points of the active envelope (cached 0.25 s): DRAW's
-- last-resort write target (see writeMode).
local _pts_cache = { t = -1, tgt = nil }
local function currentPointsSelection()
  local now = reaper.time_precise()
  if now - _pts_cache.t > 0.25 then
    _pts_cache.t   = now
    _pts_cache.tgt = DRAWLoad.resolvePointsSelection()
  end
  return _pts_cache.tgt
end

-- Where the Envelope points button writes, with the other tools' priority
-- (razor edit > time selection / item envelope, through the shared insert
-- path), then DRAW's own fallback:
--   "shared"  the shared path (EnvWriter.resolveTargets)
--   "points"  the span of the 2+ selected points of the active envelope,
--             only when the shared rule finds nothing
--   nil       nowhere
-- The Automation item button always follows the shared rule (razor >
-- selected automation items > time selection).
local function writeMode(ctx_info)
  if ctx_info.razor_count or ctx_info.multi_item_plan or ctx_info.env_candidates then return "shared" end
  if ctx_info.has_target and (ctx_info.use_ts or ctx_info.is_item_env) then return "shared" end
  if currentPointsSelection() then return "points" end
  return nil
end

-- Status-bar readout of a point: normalized time / value, plus the time in
-- seconds when a REAPER target is known.
local function statusPt(label, tn, v)
  local tgt   = _sel_cache.tgt or S.edit_target
  local t_str = ""
  if tgt then
    local t0, t1
    if tgt.kind == "ai" and tgt.ai then
      t0, t1 = tgt.ai.pos, tgt.ai.pos + tgt.ai.len
    elseif tgt.kind == "env" and tgt.t0 and tgt.t1 then
      t0, t1 = tgt.t0 + (tgt.offset or 0), tgt.t1 + (tgt.offset or 0)
    end
    if t0 then t_str = string.format("   %.3f s", t0 + tn * (t1 - t0)) end
  end
  Logger.ok(string.format("%s   t %.3f   v %.3f%s", label, tn, v, t_str))
end

-- ── Tooltips ──────────────────────────────────────────────────
local FLAG_TIP = reaper.ImGui_HoveredFlags_ForTooltip and reaper.ImGui_HoveredFlags_ForTooltip() or nil
-- Tooltips also show on disabled items (they say how to enable them).
do
  local awd = reaper.ImGui_HoveredFlags_AllowWhenDisabled and reaper.ImGui_HoveredFlags_AllowWhenDisabled()
  if type(FLAG_TIP) == "number" and type(awd) == "number" then FLAG_TIP = FLAG_TIP | awd end
end

-- Tooltip on the last item (ImGui's own hover delay).
local function tip(ctx, text)
  if text and reaper.ImGui_IsItemHovered(ctx, FLAG_TIP) then reaper.ImGui_SetTooltip(ctx, text) end
end

-- Tooltip on a screen rectangle, for DrawList widgets that have no item of their own.
local function tipRect(ctx, key, x0, y0, x1, y1, text)
  if reaper.ImGui_IsMouseHoveringRect(ctx, x0, y0, x1, y1) then
    if _rect_tip.key ~= key then _rect_tip.key, _rect_tip.t0 = key, reaper.time_precise() end
    if reaper.time_precise() - _rect_tip.t0 >= Cfg.TIP_DELAY then reaper.ImGui_SetTooltip(ctx, text) end
  elseif _rect_tip.key == key then
    _rect_tip.key = nil
  end
end

-- ── Shared widgets, DRAW flavour ──────────────────────────────
-- Small label drawn with the DrawList, vertically centred in a slot of height h.
-- Returns the width it took.
local function labelText(ctx, dl, text, h, col)
  local sx, sy = reaper.ImGui_GetCursorScreenPos(ctx)
  local tw, th = reaper.ImGui_CalcTextSize(ctx, text)
  reaper.ImGui_DrawList_AddText(dl, sx, sy + math.floor((h - (th or 13)) * 0.5),
    col or T.hx(T.C_CFG_BASE, 0.85), text)
  reaper.ImGui_Dummy(ctx, tw, h)
  return tw
end

-- Button that turns violet when active (same palette as Widgets.drawViButtonRow).
local function viButton(ctx, id, label, active, w, h)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(),  4)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameBorderSize(), 1.0)
  local n
  if active then n = T.pushButtonHex(ctx, VI_BG, VI_HOV, T.C_TXT_PRI, VI_BRD)
  else           n = T.pushButtonHex(ctx, T.C_BG_PANEL2, T.C_CFG_SEL, T.C_CFG_BASE, T.C_BORDER) end
  local pressed = reaper.ImGui_Button(ctx, label .. "##" .. id, w, h)
  reaper.ImGui_PopStyleColor(ctx, n)
  reaper.ImGui_PopStyleVar(ctx, 2)
  return pressed
end

-- Neutral tool button; dimmed and inert when not enabled.
local function toolButton(ctx, id, label, w, h, enabled)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(),  4)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameBorderSize(), 1.0)
  local n = T.pushButtonHex(ctx, T.C_BG_PANEL2,
    enabled and T.C_CFG_SEL or T.C_BG_PANEL2,
    enabled and T.C_TXT_PRI or T.C_DISABLED, T.C_BORDER)
  local pressed = reaper.ImGui_Button(ctx, label .. "##" .. id, w, h)
  reaper.ImGui_PopStyleColor(ctx, n)
  reaper.ImGui_PopStyleVar(ctx, 2)
  return pressed and enabled
end

-- Text that fits in width w: the full one, else the short one (nil = full).
local function fitText(ctx, full, short, w)
  if not short or reaper.ImGui_CalcTextSize(ctx, full) <= w then return full end
  return short
end

-- First text of the list that fits in width w (the last one otherwise).
local function firstFit(ctx, list, w)
  for _, t in ipairs(list) do
    if reaper.ImGui_CalcTextSize(ctx, t) <= w then return t end
  end
  return list[#list]
end

-- Draws text centred in [x0, x0 + w], clipped to that width.
local function centredText(ctx, dl, text, x0, y, w, col)
  local tw = reaper.ImGui_CalcTextSize(ctx, text)
  reaper.ImGui_DrawList_PushClipRect(dl, x0, y - 2, x0 + w, y + 40, true)
  reaper.ImGui_DrawList_AddText(dl, math.floor(x0 + math.max(0, (w - tw) * 0.5)), y, col, text)
  reaper.ImGui_DrawList_PopClipRect(dl)
end

-- Row of equal-width icon buttons laid out in an explicit width.
-- items: [{ id, tip, draw(dl, ctx, bx, by, bw, bh, col) [, label] }]
--   label: optional caption drawn under the button (the row then takes one
--          text line more).
-- style "select": violet when id == active_id (a state, like RAND's shapes).
-- style "tool":   the blue insert palette when id == active_id (an armed tool).
-- Returns the id of the clicked item, or nil (never when disabled).
local function drawIconRow(ctx, dl, items, style, active_id, total_w, bh, gap, prefix, disabled)
  local n  = #items
  local bw = math.max(16, math.floor((total_w - gap * (n - 1)) / n))
  local clicked = nil
  local rects, has_label = {}, false
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(),  4)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameBorderSize(), 1.0)
  for i, item in ipairs(items) do
    local active = active_id ~= nil and active_id == item.id
    local nc, col
    if active and style == "tool" then
      nc  = T.pushButtonHex(ctx, T.C_BTN_INS_BASE, T.C_BTN_INS_HOV, "#FFFFFF", T.C_BTN_INS_HOV)
      col = T.hx("#FFFFFF", 0.95)
    elseif active then
      nc  = T.pushButtonHex(ctx, VI_BG, VI_HOV, T.C_TXT_PRI, VI_BRD)
      col = T.hx(T.C_TXT_PRI, 0.95)
    elseif style == "tool" then
      nc  = T.pushButtonHex(ctx, T.C_BTN_INS_BG, T.C_BTN_INS_PRESS, T.C_CFG_BASE, T.C_BTN_INS_PRESS)
      col = T.hx(T.C_CFG_BASE, disabled and 0.45 or 0.85)
    else
      nc  = T.pushButtonHex(ctx, T.C_BG_PANEL2, T.C_CFG_SEL, T.C_CFG_BASE, T.C_BORDER)
      col = T.hx(T.C_CFG_BASE, disabled and 0.45 or 0.80)
    end
    if reaper.ImGui_Button(ctx, prefix .. i, bw, bh) and not disabled then clicked = item.id end
    local bx, by   = reaper.ImGui_GetItemRectMin(ctx)
    local bw2, bh2 = reaper.ImGui_GetItemRectSize(ctx)
    item.draw(dl, ctx, bx, by, bw2, bh2, col)
    if disabled then
      reaper.ImGui_DrawList_AddRectFilled(dl, bx, by, bx + bw2, by + bh2, T.hx(T.C_BG_MAIN, 0.50), 4)
    end
    reaper.ImGui_PopStyleColor(ctx, nc)
    tip(ctx, item.tip)
    rects[i] = { bx, by, bw2, bh2, active }
    if item.label then has_label = true end
    if i < n then reaper.ImGui_SameLine(ctx, 0, gap) end
  end
  reaper.ImGui_PopStyleVar(ctx, 2)
  -- Captions under the buttons (one extra text line).
  if has_label then
    local fh = reaper.ImGui_GetTextLineHeight(ctx)
    for i, item in ipairs(items) do
      if item.label then
        local bx, by, bw2, bh2, active = table.unpack(rects[i])
        -- The short caption when the full one is wider than its button.
        local text = fitText(ctx, item.label, item.short, bw2 + 2)
        local col  = active and T.hx(T.C_TXT_PRI, 0.90) or T.hx(T.C_CFG_BASE, disabled and 0.35 or 0.65)
        centredText(ctx, dl, text, bx - 1, by + bh2 + 3, bw2 + 2, col)
      end
    end
    reaper.ImGui_Dummy(ctx, 1, fh)
  end
  return clicked
end

-- Icon drawing a centred text label.
-- Icon drawing a centred text label (the short one when the full one does
-- not fit the button).
local function textIconFn(label, short)
  return function(dl, ctx, bx, by, bw, bh, col)
    local text = fitText(ctx, label, short, bw - 8)
    local _, th = reaper.ImGui_CalcTextSize(ctx, text)
    centredText(ctx, dl, text, bx + 2, math.floor(by + (bh - (th or 13)) * 0.5), bw - 4, col)
  end
end

-- Icon of a curvature preset: the REAPER shape glyphs; the bezier one is
-- the word "Bezier" ("Bz" when the button is too narrow).
local function curveIconFn(shape)
  return function(dl, ctx, bx, by, bw, bh, col)
    if shape ~= 5 then
      Widgets.drawShapeIcon(dl, ctx, bx, by, bw, bh, shape, col)
      return
    end
    local text = fitText(ctx, "Bezier", "Bz", bw - 8)
    local _, th = reaper.ImGui_CalcTextSize(ctx, text)
    centredText(ctx, dl, text, bx + 2, math.floor(by + (bh - (th or 13)) * 0.5), bw - 4, col)
  end
end

-- Icon of a stamp waveform: two cycles, so it reads as a wave and not as a
-- segment curvature.
local function waveIconFn(name)
  return function(dl, ctx, bx, by, bw, bh, col)
    local pad    = 4
    local iw, ih = math.max(4, bw - pad * 2), math.max(4, bh - pad * 2)
    local ox, oy = math.floor(bx + pad), math.floor(by + pad)
    local n      = 2
    local function P(t, v) return ox + t * iw, oy + (1 - v) * ih end
    local function line(t1, v1, t2, v2)
      local x1, y1 = P(t1, v1)
      local x2, y2 = P(t2, v2)
      reaper.ImGui_DrawList_AddLine(dl, x1, y1, x2, y2, col, 1.5)
    end
    -- Sampled curve over the whole icon: fn(t) for t in [0, 1].
    local function curve(fn)
      local px, py
      for k = 0, 48 do
        local t = k / 48
        local x, y = P(t, fn(t))
        if px then reaper.ImGui_DrawList_AddLine(dl, px, py, x, y, col, 1.5) end
        px, py = x, y
      end
    end
    if name == "Sine" then
      curve(function(t) return 0.5 + 0.5 * math.sin(t * math.pi * 2 * n) end)
      return
    elseif name == "Half Sine" then
      curve(function(t) return math.abs(math.sin(t * math.pi * n)) end)
      return
    elseif name == "Damped Sine" then
      curve(function(t) return 0.5 + 0.5 * math.exp(-2.3 * t) * math.sin(t * math.pi * 2 * 3) end)
      return
    elseif name == "Pump" then
      curve(function(t)
        local u = (t * n) % 1
        if u < 0.08 then return 1 - u / 0.08 end
        local r = (u - 0.08) / 0.92
        return 1 - (1 - r) * (1 - r)
      end)
      return
    end
    for k = 0, n - 1 do
      local a, d = k / n, 1 / n
      if name == "Triangle" then
        line(a, 0.5, a + 0.25 * d, 1) ; line(a + 0.25 * d, 1, a + 0.75 * d, 0) ; line(a + 0.75 * d, 0, a + d, 0.5)
      elseif name == "Square" then
        line(a, 1, a + 0.5 * d, 1) ; line(a + 0.5 * d, 1, a + 0.5 * d, 0)
        line(a + 0.5 * d, 0, a + d, 0) ; line(a + d, 0, a + d, 1)
      elseif name == "Saw Up" then
        line(a, 0, a + d, 1) ; line(a + d, 1, a + d, 0)
      elseif name == "Saw Down" then
        line(a, 1, a + d, 0) ; line(a + d, 0, a + d, 1)
      elseif name == "Stairs" then
        for s2 = 0, 3 do
          local x0, x1, v = a + d * s2 / 4, a + d * (s2 + 1) / 4, s2 / 3
          line(x0, v, x1, v)
          if s2 < 3 then line(x1, v, x1, (s2 + 1) / 3) else line(x1, v, x1, 0) end
        end
      elseif name == "Trapezoid" then
        line(a, 0, a + 0.25 * d, 1) ; line(a + 0.25 * d, 1, a + 0.5 * d, 1)
        line(a + 0.5 * d, 1, a + 0.75 * d, 0) ; line(a + 0.75 * d, 0, a + d, 0)
      end
    end
  end
end

-- ── Canvas background, grid, Y labels ─────────────────────────
local function drawCanvasBG(ctx, dl, ox, oy, ow, oh)
  reaper.ImGui_DrawList_AddRectFilled(dl, ox, oy, ox + ow, oy + oh, T.hx(T.C_BG_PANEL))
  for i = 1, S.grid_x - 1 do
    local gx = ox + (i / S.grid_x) * ow
    reaper.ImGui_DrawList_AddLine(dl, gx, oy, gx, oy + oh, T.hx("#FFFFFF", 0.07), 0.8)
  end
  for i = 1, S.grid_y - 1 do
    local gy = oy + (i / S.grid_y) * oh
    reaper.ImGui_DrawList_AddLine(dl, ox, gy, ox + ow, gy, T.hx("#FFFFFF", 0.07), 0.8)
  end
  -- 0 / 50 / 100 % lines, their labels in the left gutter (never under the
  -- points at the left edge).
  local fh = reaper.ImGui_GetTextLineHeight(ctx)
  for _, lv in ipairs({ { 1.0, "100%", 0.20 }, { 0.5, "50%", 0.20 }, { 0.0, "0%", 0.20 } }) do
    local y = oy + (1.0 - lv[1]) * oh
    reaper.ImGui_DrawList_AddLine(dl, ox, y, ox + ow, y, T.hx(lv[1] == 0.5 and "#888888" or "#FFFFFF", lv[3]), 1.0)
    local tw = reaper.ImGui_CalcTextSize(ctx, lv[2])
    reaper.ImGui_DrawList_AddText(dl, ox - 6 - tw, y - math.floor(fh * 0.5), T.hx("#9AA4B2", 0.80), lv[2])
  end
  reaper.ImGui_DrawList_AddRect(dl, ox, oy, ox + ow, oy + oh, T.hx(T.C_BORDER, 0.70), 0, 0, 1.0)
end

-- ── Free draw: stroke raster → replacement points ────────────
-- Snap mode: one point per grid line inside the stroke, value read from the
-- raster and snapped. Free mode: RDP simplification of the raster (fixed
-- tolerance). Drawn segments are bezier (tension 0) so the curve flows
-- through the points.
-- Returns drawn [{tn, v, shape, tension}] (tn-sorted), lo, hi — or nil.
local function buildDrawnPts()
  local samples = S.strokeSamples()
  if not samples or #samples < 1 then return nil end
  local drawn
  if S.snap then
    local gx_n = math.max(S.grid_x, 1)
    local g_lo = math.floor(samples[1].tn * gx_n + 0.5)
    local g_hi = math.floor(samples[#samples].tn * gx_n + 0.5)
    drawn = {}
    for g = g_lo, g_hi do
      local tn = g / gx_n
      local v  = S.strokeValueAt(tn) or samples[1].v
      drawn[#drawn + 1] = { tn = tn, v = Engine.snapToGrid(v, S.grid_y) }
    end
  elseif #samples >= 2 then
    drawn = Engine.rdpReduce(samples, Cfg.DRAW_RDP_TOL)
  else
    drawn = { { tn = samples[1].tn, v = samples[1].v } }
  end
  if #drawn == 0 then return nil end
  for _, p in ipairs(drawn) do
    p.shape   = 5
    p.tension = 0.0
  end
  return drawn, drawn[1].tn, drawn[#drawn].tn
end

-- Set of point indices being moved by the current drag ({[idx] = true}), or nil.
local function movingSet()
  if S.drag.active then return { [S.drag.idx] = true } end
  if S.multi_drag.active then return S.sel_pts end
  if S.seg_drag.active then
    return { [S.seg_drag.seg_idx] = true, [S.seg_drag.seg_idx + 1] = true }
  end
  return nil
end

-- Swept tn range of the current move (original span ∪ current span), or nil.
local function moveSweep()
  if S.drag.active and S.drag.started then
    local p = S.pts[S.drag.idx]
    if p and S.drag.orig_tn then
      return math.min(S.drag.orig_tn, p.tn), math.max(S.drag.orig_tn, p.tn)
    end
  elseif S.multi_drag.active and S.multi_drag.started then
    local lo, hi = selectionSpan()
    if lo then
      return math.min(S.multi_drag.orig_lo or lo, lo), math.max(S.multi_drag.orig_hi or hi, hi)
    end
  elseif S.seg_drag.active and S.seg_drag.started then
    local a, b = S.pts[S.seg_drag.seg_idx], S.pts[S.seg_drag.seg_idx + 1]
    if a and b then
      return math.min(S.seg_drag.orig_lo or a.tn, a.tn), math.max(S.seg_drag.orig_hi or b.tn, b.tn)
    end
  end
  return nil
end

-- ── Shape fill ────────────────────────────────────────────────
-- Waveform points of `name` with n_cycles, remapped into [lo, hi], as a
-- tn-sorted flat list (v_in jumps kept).
local function shapeInto(name, n_cycles, lo, hi)
  local range_w = math.max(0.001, hi - lo)
  local out = {}
  for _, p in ipairs(Engine.generateShape(name, n_cycles)) do
    out[#out + 1] = {
      tn = lo + p.tn * range_w, v = p.v, v_in = p.v_in,
      shape = p.shape, tension = p.tension,
    }
  end
  return out
end

-- Fills [lo, hi] with a named shape, replacing what is there.
local function fillShape(name, n_cycles, lo, hi)
  S.pushUndo()
  S.applyPts(Engine.replaceRange(S.pts, S.segs, shapeInto(name, n_cycles, lo, hi), lo, hi))
  Logger.ok(string.format("%s × %d into [%.2f – %.2f]  → %d pts", name, n_cycles, lo, hi, #S.pts))
end

-- Selects the points inside [lo, hi] and the segments fully inside, so the
-- knobs and the Shape row act on what was just inserted.
local function selectSpan(lo, hi)
  S.sel_pts, S.sel_segs, S.sel_seg = {}, {}, nil
  for i, p in ipairs(S.pts) do
    if p.tn >= lo - EPS_TN and p.tn <= hi + EPS_TN then S.sel_pts[i] = true end
  end
  for si = 1, #S.pts - 1 do
    if S.pts[si].tn >= lo - EPS_TN and S.pts[si + 1].tn <= hi + EPS_TN then
      S.sel_segs[si] = true
      S.sel_seg = S.sel_seg or si
    end
  end
end

-- ── Copy / paste ──────────────────────────────────────────────
-- The copied block is the whole span between the first and the last selected
-- point (unselected points inside included). Pasting overwrites the range it
-- covers, is cut at the end of the curve, and the pasted span is selected.

-- Span of the current selection (lo, hi) when it can be copied, else nil
-- (silently: the Copy button is dimmed and its tooltip says why).
local function copySpan()
  local sc = S.scope()
  if sc.kind ~= "sel" or sc.hi - sc.lo < EPS_TN then return nil end
  return sc.lo, sc.hi
end

-- Ctrl+C: copies the selected span. Returns lo, hi (nil when nothing).
local function copySelection()
  local lo, hi = copySpan()
  if not lo then return nil end
  local bpts, bsegs, w = Engine.extractRange(S.pts, S.segs, lo, hi)
  S.clipboard = { pts = bpts, segs = bsegs, w = w }
  Logger.ok(string.format("Copied %d pts  (Ctrl+V to paste)", #bpts))
  return lo, hi
end

-- Writes a placed block (Engine.placeBlock) into the curve and selects it.
local function writeBlock(list, lo, hi, what)
  S.pushUndo()
  S.applyPts(Engine.replaceRange(S.pts, S.segs, list, lo, hi))
  S.normalizeJumps()
  selectSpan(lo, hi)
  Logger.ok(string.format("%s [%.2f – %.2f]  → %d pts", what, lo, hi, #S.pts))
end

-- Ctrl+X: copies the selected span, then removes every point inside it
-- (anchors kept): the curve bridges the gap.
local function cutSelection()
  local lo, hi = copySelection()
  if not lo then return end
  local del = {}
  for i, p in ipairs(S.pts) do
    if not S.isAnchor(i) and p.tn >= lo - EPS_TN and p.tn <= hi + EPS_TN then del[#del + 1] = i end
  end
  S.pushUndo()
  table.sort(del, function(a, b) return a > b end)
  for _, idx in ipairs(del) do S.removePt(idx) end
  S.normalizeJumps()
  S.clearPtSel()
  S.clearSegSel()
  Logger.ok(string.format("Cut %d pts", #del))
end

-- Ctrl+D: duplicates the selected span right after itself (the clipboard is
-- left alone); the copy becomes the selection, so Ctrl+D again repeats it.
local function duplicateSelection()
  local lo, hi = copySpan()
  if not lo then return end
  local bpts, bsegs = Engine.extractRange(S.pts, S.segs, lo, hi)
  local list, plo, phi = Engine.placeBlock(bpts, bsegs, hi)
  if not list then
    Logger.error("⚠  No room after the selection")
    return
  end
  writeBlock(list, plo, phi, "Duplicate")
end

-- Ctrl+V: arms the paste ghost (a mode, like Pattern: click to drop, Esc,
-- S or the Select button to leave). Does nothing while nothing is copied
-- (the Paste button is dimmed and its tooltip says why).
local function armPaste()
  if not S.clipboard then return end
  S.stamp, S.tool = nil, "paste"
  S.stamp_drag.active = false
  S.paste_drag.active = false
  Logger.ok("Paste: click to drop, drag to fit, wheel = copies (click on empty space or Esc to leave)")
end

-- Start of a paste at tn: snapped to the grid when Snap is on.
local function pasteStart(tn)
  local t = clamp01(tn)
  if S.snap then t = Engine.snapToGrid(t, S.grid_x) end
  return math.min(t, 1.0 - EPS_TN)
end

-- Moves the number of paste copies by dir (-1 / +1), clamped to [1, CYCLES_MAX].
local function nudgePasteReps(dir)
  S.paste_reps = math.max(1, math.min(Cfg.CYCLES_MAX, (S.paste_reps or 1) + dir))
end

-- Copies a paste fits into n_cols columns: S.paste_reps stretched over the
-- span, or S.paste_reps in every column (the distribution, like Pattern).
local function pasteCopies(n_cols)
  local n = math.max(1, S.paste_reps or 1)
  if effectiveMode() == "grid" then return n * math.max(1, n_cols) end
  return n
end

-- Paste span of the current hover / drag, the same gestures as the stamp:
--   hover / click  lo = the mouse (snapped), hi = nil: the copies keep their
--                  natural width, back to back (cut at the end)
--   drag           Snap on: the swept grid columns; Snap off: exactly the
--                  swept range; the copies are fitted into it
-- Returns lo, hi (nil = natural width), number of copies; nil when none.
local function pasteSpan()
  local cb = S.clipboard
  if not cb or cb.w <= EPS_TN then return nil end
  local gx_n = math.max(S.grid_x, 1)
  local pd   = S.paste_drag
  if pd.active and pd.started then
    if S.snap then
      local a, b = math.min(pd.c0, pd.c1), math.max(pd.c0, pd.c1)
      return a / gx_n, (b + 1) / gx_n, pasteCopies(b - a + 1)
    end
    local lo, hi = math.min(pd.tn0, pd.tn1), math.max(pd.tn0, pd.tn1)
    if hi - lo <= EPS_TN then return nil end
    return lo, hi, pasteCopies(math.max(1, math.floor((hi - lo) * gx_n + 0.5)))
  end
  local tn = (pd.active and pd.tn0) or _hov_tn
  if not tn then return nil end
  return pasteStart(tn), nil, math.max(1, S.paste_reps or 1)
end

-- replaceRange list of n copies of the clipboard from lo: fitted into
-- [lo, hi], or at their natural width when hi is nil. Returns list, lo, hi
-- (Engine.placeBlock), nil when nothing fits.
local function pasteList(lo, hi, n)
  local cb    = S.clipboard
  local scale = hi and ((hi - lo) / (n * cb.w)) or 1.0
  local bp, bs = Engine.repeatBlock(cb.pts, cb.segs, cb.w, n, scale)
  return Engine.placeBlock(bp, bs, lo)
end

-- Stamp span of the current hover / drag: lo, hi, n_cycles (nil when none).
-- Snap on: whole grid columns (hover / click = one column, drag = the swept
-- ones). Snap off: no column at all, only a drag defines the range, exactly
-- the swept one ("Repeat per column" then counts the columns it spans,
-- rounded, at least one); hovering shows no ghost and a plain click inserts
-- nothing.
local function stampSpan()
  if not _stamp then return nil end
  local gx_n = math.max(S.grid_x, 1)
  local sd   = S.stamp_drag
  if not S.snap then
    if sd.active and sd.started and sd.tn0 and sd.tn1 then
      local lo, hi = math.min(sd.tn0, sd.tn1), math.max(sd.tn0, sd.tn1)
      if hi - lo > EPS_TN then
        return lo, hi, stampCycles(math.max(1, math.floor((hi - lo) * gx_n + 0.5)))
      end
    end
    return nil
  end
  local c0, c1
  if S.stamp_drag.active then
    c0, c1 = S.stamp_drag.c0, S.stamp_drag.started and S.stamp_drag.c1 or S.stamp_drag.c0
  elseif _hov_col then
    c0, c1 = _hov_col, _hov_col
  else
    return nil
  end
  local a, b = math.min(c0, c1), math.max(c0, c1)
  return a / gx_n, (b + 1) / gx_n, stampCycles(b - a + 1)
end

-- ── Preview source ────────────────────────────────────────────
-- REAPER-format points to display this frame: during a free draw or a
-- point move this is the curve that WILL exist on release (live result),
-- otherwise the committed curve.
local function previewSource()
  if S.is_drawing then
    local drawn, lo, hi = buildDrawnPts()
    if drawn then
      local p, s = Engine.replaceRange(S.pts, S.segs, drawn, lo, hi)
      return Engine.toEnvPts(p, s)
    end
  else
    local lo, hi = moveSweep()
    if lo then
      -- Non-selected points swept over by the move are removed on release.
      local moving = movingSet() or {}
      local p, s = Engine.sortedCopy(S.pts, S.segs, function(i, pt)
        return moving[i] or S.isAnchor(i) or pt.tn <= lo + EPS_TN or pt.tn >= hi - EPS_TN
      end)
      return Engine.toEnvPts(p, s)
    end
  end
  return S.getPtsWithShape()
end

-- ── Stroke preview (Ctrl+drag) ────────────────────────────────
-- Snap mode: dots on the grid points that will be committed. Free mode: the
-- painted columns as a faint polyline.
local function drawRawPath(dl, ox, oy, ow, oh)
  if not S.is_drawing then return end
  if S.snap then
    local drawn = buildDrawnPts()
    if not drawn then return end
    for _, p in ipairs(drawn) do
      local px, py = toSX(p.tn, ox, ow), toSY(p.v, oy, oh)
      reaper.ImGui_DrawList_AddCircleFilled(dl, px, py, 5.5, T.hx(C_SEL, 0.90))
      reaper.ImGui_DrawList_AddCircle(dl, px, py, 5.5, T.hx("#FFFFFF", 0.55), 16, 1.0)
    end
  else
    local samples = S.strokeSamples()
    if not samples or #samples < 2 then return end
    for i = 1, #samples - 1 do
      reaper.ImGui_DrawList_AddLine(dl,
        toSX(samples[i].tn, ox, ow),     toSY(samples[i].v, oy, oh),
        toSX(samples[i + 1].tn, ox, ow), toSY(samples[i + 1].v, oy, oh),
        T.hx(C_RAW, 0.22), 1.0)
    end
  end
end

-- ── Stamp ghost ───────────────────────────────────────────────
-- The waveform that a click / release would insert, drawn faint over the
-- hovered column or the swept span, with the cycle count.
local function drawStampGhost(ctx, dl, ox, oy, ow, oh)
  local lo, hi, n = stampSpan()
  if not lo then
    -- Snap off, before the drag: a faint start band with a line where the
    -- insertion will begin (the drag then sets the range).
    local sd  = S.stamp_drag
    local tn0 = (sd.active and sd.tn0) or _hov_tn
    if _stamp and not S.snap and tn0 then
      local x  = toSX(tn0, ox, ow)
      local bw = 14
      reaper.ImGui_DrawList_AddRectFilledMultiColor(dl, x, oy, x + bw, oy + oh,
        T.hx(C_STAMP, 0.22), T.hx(C_STAMP, 0.0), T.hx(C_STAMP, 0.0), T.hx(C_STAMP, 0.22))
      reaper.ImGui_DrawList_AddRectFilledMultiColor(dl, x - bw, oy, x, oy + oh,
        T.hx(C_STAMP, 0.0), T.hx(C_STAMP, 0.22), T.hx(C_STAMP, 0.22), T.hx(C_STAMP, 0.0))
      reaper.ImGui_DrawList_AddLine(dl, x, oy, x, oy + oh, T.hx(C_STAMP, 0.85), 1.5)
      local lbl = string.format("%s · drag to set the range", _stamp)
      local tw, th = reaper.ImGui_CalcTextSize(ctx, lbl)
      local lx = math.max(ox + 4, math.min(ox + ow - tw - 4, x + 8))
      reaper.ImGui_DrawList_AddRectFilled(dl, lx - 4, oy + 4, lx + tw + 4, oy + 8 + (th or 13), T.hx(T.C_BG_MAIN, 0.80), 3)
      reaper.ImGui_DrawList_AddText(dl, lx, oy + 6, T.hx(C_STAMP, 1.0), lbl)
    end
    return
  end
  local x0, x1 = toSX(lo, ox, ow), toSX(hi, ox, ow)
  reaper.ImGui_DrawList_AddRectFilled(dl, x0, oy, x1, oy + oh, T.hx(C_STAMP, 0.10))
  reaper.ImGui_DrawList_AddRect(dl, x0, oy, x1, oy + oh, T.hx(C_STAMP, 0.55), 0, 0, 1.0)
  -- Expand jumps into coincident entries for the dense preview.
  local flat = {}
  for _, p in ipairs(shapeInto(_stamp, n, lo, hi)) do
    if p.v_in then flat[#flat + 1] = { tn = p.tn, v = p.v_in, shape = 0, tension = 0.0 } end
    flat[#flat + 1] = { tn = p.tn, v = p.v, shape = p.shape, tension = p.tension }
  end
  local dense = Generator.buildPreview(flat)
  local px, py
  for _, sp in ipairs(dense) do
    local fx, fy = toSX(sp.tn, ox, ow), toSY(sp.v, oy, oh)
    if px then reaper.ImGui_DrawList_AddLine(dl, px, py, fx, fy, T.hx(C_STAMP, 0.85), 2.0) end
    px, py = fx, fy
  end
  local lbl = string.format("%s × %d", _stamp, n)
  local tw, th = reaper.ImGui_CalcTextSize(ctx, lbl)
  local lx, ly = math.max(ox + 4, math.min(ox + ow - tw - 4, (x0 + x1) * 0.5 - tw * 0.5)), oy + 6
  reaper.ImGui_DrawList_AddRectFilled(dl, lx - 4, ly - 2, lx + tw + 4, ly + (th or 13) + 2, T.hx(T.C_BG_MAIN, 0.80), 3)
  -- Flash when the wheel changed the cycle count (as the Cycles field).
  local fa = flashAlpha(_cyc_flash_t)
  if fa > 0 then
    reaper.ImGui_DrawList_AddRectFilled(dl, lx - 4, ly - 2, lx + tw + 4, ly + (th or 13) + 2, T.hx(C_STAMP, 0.35 * fa), 3)
    reaper.ImGui_DrawList_AddRect(dl, lx - 5, ly - 3, lx + tw + 5, ly + (th or 13) + 3, T.hx(C_STAMP, fa), 3, 0, 2.0)
  end
  reaper.ImGui_DrawList_AddText(dl, lx, ly, T.hx(C_STAMP, 1.0), lbl)
end

-- ── Paste ghost ───────────────────────────────────────────────
-- The copies where a click / release would drop them: faint band over the
-- range they cover and their curve, with a label (copy count, flashing when
-- the wheel changes it; the distribution while a drag fits them).
local function drawPasteGhost(ctx, dl, ox, oy, ow, oh)
  -- Never together with the stamp ghost (Ctrl+Shift held while pasting).
  if S.tool ~= "paste" or _stamp or not S.clipboard then return end
  local s_lo, s_hi, n = pasteSpan()
  if not s_lo then return end
  local list, lo, hi = pasteList(s_lo, s_hi, n)
  if not list then return end
  local x0, x1 = toSX(lo, ox, ow), toSX(hi, ox, ow)
  reaper.ImGui_DrawList_AddRectFilled(dl, x0, oy, x1, oy + oh, T.hx(C_STAMP, 0.10))
  reaper.ImGui_DrawList_AddRect(dl, x0, oy, x1, oy + oh, T.hx(C_STAMP, 0.55), 0, 0, 1.0)
  -- Expand jumps into coincident entries for the dense preview.
  local flat = {}
  for _, p in ipairs(list) do
    if p.v_in then flat[#flat + 1] = { tn = p.tn, v = p.v_in, shape = 0, tension = 0.0 } end
    flat[#flat + 1] = { tn = p.tn, v = p.v, shape = p.shape, tension = p.tension }
  end
  local px, py
  for _, sp in ipairs(Generator.buildPreview(flat)) do
    local fx, fy = toSX(sp.tn, ox, ow), toSY(sp.v, oy, oh)
    if px then reaper.ImGui_DrawList_AddLine(dl, px, py, fx, fy, T.hx(C_STAMP, 0.85), 2.0) end
    px, py = fx, fy
  end
  local lbl
  if s_hi then
    lbl = string.format("Paste × %d · %s", n, effectiveMode() == "grid" and "per column" or "stretched")
  else
    lbl = string.format("Paste × %d · click to drop, drag to fit", n)
  end
  local tw, th = reaper.ImGui_CalcTextSize(ctx, lbl)
  local lx = math.max(ox + 4, math.min(ox + ow - tw - 4, (x0 + x1) * 0.5 - tw * 0.5))
  local bx0, by0, bx1, by1 = lx - 4, oy + 4, lx + tw + 4, oy + 8 + (th or 13)
  reaper.ImGui_DrawList_AddRectFilled(dl, bx0, by0, bx1, by1, T.hx(T.C_BG_MAIN, 0.80), 3)
  -- Flash when the wheel changed the copy count.
  local fa = flashAlpha(_paste_flash_t)
  if fa > 0 then
    reaper.ImGui_DrawList_AddRectFilled(dl, bx0, by0, bx1, by1, T.hx(C_STAMP, 0.35 * fa), 3)
    reaper.ImGui_DrawList_AddRect(dl, bx0 - 1, by0 - 1, bx1 + 1, by1 + 1, T.hx(C_STAMP, fa), 3, 0, 2.0)
  end
  reaper.ImGui_DrawList_AddText(dl, lx, oy + 6, T.hx(C_STAMP, 1.0), lbl)
end

-- ── Curve ─────────────────────────────────────────────────────
-- Draws the dense preview; the tn ranges of selected segments get a violet
-- glow + core so the selection reads at a glance.
local function drawCurve(dl, dense, ox, oy, ow, oh)
  if #dense < 2 then return end
  local sel_ranges = {}
  for si in pairs(_scope_segs) do
    if si >= 1 and si < #S.pts then
      sel_ranges[#sel_ranges + 1] = { t0 = S.pts[si].tn, t1 = S.pts[si + 1].tn }
    end
  end
  local function isSelected(tn)
    for _, r in ipairs(sel_ranges) do
      if tn >= r.t0 and tn <= r.t1 then return true end
    end
    return false
  end

  local prev_x, prev_y, prev_tn
  for _, sp in ipairs(dense) do
    local fx, fy = toSX(sp.tn, ox, ow), toSY(sp.v, oy, oh)
    if prev_x then
      -- A piece belongs to a selected segment when its midpoint does.
      if #sel_ranges > 0 and isSelected((prev_tn + sp.tn) * 0.5) then
        reaper.ImGui_DrawList_AddLine(dl, prev_x, prev_y, fx, fy, T.hx(C_SEL_GLOW, 0.28), 7.0)
        reaper.ImGui_DrawList_AddLine(dl, prev_x, prev_y, fx, fy, T.hx(C_SEL, 1.0), 2.6)
      else
        reaper.ImGui_DrawList_AddLine(dl, prev_x, prev_y, fx, fy, T.hx(C_CURVE, 0.85), 1.6)
      end
    end
    prev_x, prev_y, prev_tn = fx, fy, sp.tn
  end
end

-- ── Control points ────────────────────────────────────────────
-- A jump point draws both halves (incoming hollow, outgoing filled) joined by
-- a thin vertical line. During a free draw, points inside the drawn range are
-- hidden since they are about to be replaced.
local function drawPoints(dl, ox, oy, ow, oh)
  local hide_lo, hide_hi
  if S.is_drawing then
    local _, lo, hi = buildDrawnPts()
    if lo then hide_lo, hide_hi = lo - EPS_TN, hi + EPS_TN end
  end

  for i, p in ipairs(S.pts) do
    local hidden = hide_lo and p.tn >= hide_lo and p.tn <= hide_hi
    if not hidden then
      local px = toSX(p.tn, ox, ow)
      local py = toSY(p.v,  oy, oh)
      local is_drag = (S.drag.active and S.drag.idx == i) or (S.multi_drag.active and S.sel_pts[i])
      local is_sel  = S.sel_pts[i]

      -- Incoming half of a jump.
      if Engine.hasJump(S.pts, S.segs, i) then
        local py_in = toSY(p.v_in, oy, oh)
        if is_sel then
          reaper.ImGui_DrawList_AddLine(dl, px, py_in, px, py, T.hx(C_SEL_GLOW, 0.28), 7.0)
          reaper.ImGui_DrawList_AddLine(dl, px, py_in, px, py, T.hx(C_SEL, 1.0), 2.6)
        elseif _hov_jump == i then
          reaper.ImGui_DrawList_AddLine(dl, px, py_in, px, py, T.hx(C_PT_HOVER, 0.85), 2.0)
        else
          reaper.ImGui_DrawList_AddLine(dl, px, py_in, px, py, T.hx(C_PT, 0.45), 1.0)
        end
        local col_in
        if is_drag and S.drag.half == "in" then                col_in = T.hx(C_SEL, 1.0)
        elseif is_sel then                                      col_in = T.hx(C_SEL, 0.95)
        elseif _hov_pt_idx == i and _hov_half == "in" then      col_in = T.hx(C_PT_HOVER, 0.92)
        else                                                    col_in = T.hx(C_PT, 0.85) end
        reaper.ImGui_DrawList_AddCircleFilled(dl, px, py_in, 5.0, T.hx(T.C_BG_PANEL, 0.90))
        reaper.ImGui_DrawList_AddCircle(dl, px, py_in, 5.0, col_in, 16, is_sel and 2.2 or 1.6)
      end

      -- Outgoing value (the point itself).
      local col, ring, r
      if is_drag and (S.drag.half ~= "in" or not p.v_in or S.multi_drag.active) then
        col, ring, r = T.hx(C_SEL, 1.0), T.hx("#FFFFFF", 0.95), 7.0
      elseif is_sel then
        col, ring, r = T.hx(C_SEL_PT, 1.0), T.hx("#FFFFFF", 0.95), 7.0
      elseif _hov_pt_idx == i and _hov_half == "out" then
        col, ring, r = T.hx(C_PT_HOVER, 0.95), T.hx("#FFFFFF", 0.35), 5.5
      else
        col, ring, r = T.hx(C_PT, 0.90), T.hx("#FFFFFF", 0.30), 5.5
      end
      if is_sel then
        reaper.ImGui_DrawList_AddCircleFilled(dl, px, py, r + 4, T.hx(C_SEL_GLOW, 0.30))
      end
      reaper.ImGui_DrawList_AddCircleFilled(dl, px, py, r,   col)
      reaper.ImGui_DrawList_AddCircleFilled(dl, px, py, 2.0, T.hx(T.C_BG_PANEL, 0.85))
      reaper.ImGui_DrawList_AddCircle(dl, px, py, r, ring, 16, is_sel and 1.6 or 1.0)
    end
  end
end

-- ── Curvature diamonds ────────────────────────────────────────
-- Screen position of the diamond of segment si: on the curve, mid-segment.
-- A flat segment has no diamond (nothing to curve).
local function handlePos(si, ox, oy, ow, oh)
  if not (si and si >= 1 and si < #S.pts) then return nil end
  local v0, v1 = Engine.segValues(S.pts, S.segs, si)
  if not v0 or math.abs(v1 - v0) < EPS_V then return nil end
  local p0, p1 = S.pts[si], S.pts[si + 1]
  local tn_mid = (p0.tn + p1.tn) * 0.5
  local v_mid  = Engine.evalSeg(S.pts, S.segs, si, 0.5)
  return toSX(tn_mid, ox, ow), toSY(clamp01(v_mid), oy, oh)
end

-- Diamond of a selected segment under the mouse, or -1.
local function findHandleAt(mx, my, ox, oy, ow, oh)
  local best, best_d2 = -1, Cfg.CURVE_HIT_R ^ 2
  for si in pairs(_scope_segs) do
    local hx, hy = handlePos(si, ox, oy, ow, oh)
    if hx then
      local d2 = (mx - hx) ^ 2 + (my - hy) ^ 2
      if d2 <= best_d2 then best, best_d2 = si, d2 end
    end
  end
  return best
end

-- Draws a yellow diamond on every selected non-flat segment (dimmer while
-- the segment is not a bezier yet), white ring when hovered / dragged.
local function drawCurveHandles(dl, ox, oy, ow, oh)
  if S.is_drawing or _stamp then return end
  local HR = Cfg.HANDLE_R
  for si in pairs(_scope_segs) do
    local hx, hy = handlePos(si, ox, oy, ow, oh)
    if hx then
      local sg     = S.segs[si]
      local curved = sg and sg.shape == 5
      local hot    = _hov_handle == si or (S.curve_drag.active and S.curve_drag.seg_idx == si)
      local fill   = T.hx(C_HANDLE, curved and 1.0 or 0.75)
      local brd    = T.hx("#FFFFFF", hot and 0.95 or 0.60)
      local r      = hot and HR + 1 or HR
      reaper.ImGui_DrawList_AddQuadFilled(dl, hx, hy - r, hx + r, hy, hx, hy + r, hx - r, hy, fill)
      reaper.ImGui_DrawList_AddQuad(dl, hx, hy - r, hx + r, hy, hx, hy + r, hx - r, hy, brd, 1.2)
    end
  end
end

-- ── Ghost cursor dot ──────────────────────────────────────────
local function drawCursorDot(dl, ox, oy, ow, oh, tn, v)
  if tn < 0 or tn > 1 or v < 0 or v > 1 then return end
  local dx, dy = toSX(tn, ox, ow), toSY(v, oy, oh)
  reaper.ImGui_DrawList_AddCircle(dl, dx, dy, 4.5, T.hx(C_CURSOR, 0.45), 16, 1.0)
  reaper.ImGui_DrawList_AddCircleFilled(dl, dx, dy, 1.8, T.hx(C_CURSOR, 0.30))
end

-- ── Hit tests ─────────────────────────────────────────────────
-- Nearest point half under the mouse. Returns idx, half ("in"/"out") or -1.
local function findPtAt(mx, my, ox, oy, ow, oh)
  local best_d2, best_i, best_half = Cfg.PT_HIT_R ^ 2, -1, "out"
  for i, p in ipairs(S.pts) do
    local px = toSX(p.tn, ox, ow)
    local d2 = (mx - px) ^ 2 + (my - toSY(p.v, oy, oh)) ^ 2
    if d2 <= best_d2 then best_d2, best_i, best_half = d2, i, "out" end
    if Engine.hasJump(S.pts, S.segs, i) then
      local d2i = (mx - px) ^ 2 + (my - toSY(p.v_in, oy, oh)) ^ 2
      if d2i < best_d2 then best_d2, best_i, best_half = d2i, i, "in" end
    end
  end
  return best_i, best_half
end

-- ── Point insertion from a click ──────────────────────────────
-- Adds a point at (tn, v); both halves keep the shape of the segment that
-- was split. With snap on, a click in the column of an existing point turns
-- that point into a jump (its old value becomes the incoming side).
local function insertOrJump(tn, v)
  local existing = S.snap and S.findPtAtTn(tn) or nil
  S.pushUndo()
  if existing then
    S.setJump(existing, v)
    S.normalizeJumps()
  else
    S.insertPt(tn, v, S.segs[S.segAt(tn)])
  end
  S.clearSegSel()
  S.clearPtSel()
  Logger.ok(string.format("%d pts", #S.pts))
end

-- ── Group drag ────────────────────────────────────────────────
-- Arms a drag of the whole selection: the endpoints of the selected segments
-- join the selected points, and both selections survive the move.
local function armMultiDrag(mn_tn, mn_v)
  for si in pairs(S.sel_segs) do
    if S.segs[si] then S.sel_pts[si] = true ; S.sel_pts[si + 1] = true end
  end
  S.multi_drag = {
    active = true, started = false,
    start_tn = mn_tn, start_v = mn_v, base_pts = {},
  }
  for idx in pairs(S.sel_pts) do
    local sp = S.pts[idx]
    if sp then S.multi_drag.base_pts[idx] = { tn = sp.tn, v = sp.v, v_in = sp.v_in } end
  end
  S.multi_drag.orig_lo, S.multi_drag.orig_hi = selectionSpan()
end

-- ── Rectangle release ─────────────────────────────────────────
-- Selects the points inside the rectangle and the segments whose middle is
-- inside.
-- A point counts when either of its halves is inside. A segment counts when
-- its representative point is inside: the middle of the curve, or for a
-- Step the middle of its vertical edge (its level runs through the row of
-- points and would get selected along with them otherwise). With Shift
-- (st.additive) the result is added to the current selection.
local function finishRect(st)
  local tn_lo, tn_hi = math.min(st.tn0, st.tn1), math.max(st.tn0, st.tn1)
  local v_lo,  v_hi  = math.min(st.v0,  st.v1),  math.max(st.v0,  st.v1)
  if not st.additive then S.sel_pts, S.sel_segs, S.sel_seg = {}, {}, nil end
  for i, p in ipairs(S.pts) do
    if p.tn >= tn_lo and p.tn <= tn_hi then
      -- The point's value range: a single value, or the whole vertical of a
      -- jump (a rectangle crossing that line selects the point).
      local a = p.v_in and math.min(p.v, p.v_in) or p.v
      local b = p.v_in and math.max(p.v, p.v_in) or p.v
      if b >= v_lo and a <= v_hi then S.sel_pts[i] = true end
    end
  end
  for si = 1, #S.pts - 1 do
    local tn_c, v_c
    if (S.segs[si].shape or 0) == 1 then
      local v0, v1 = Engine.segValues(S.pts, S.segs, si)
      tn_c, v_c = S.pts[si + 1].tn, (v0 + v1) * 0.5
    else
      tn_c = (S.pts[si].tn + S.pts[si + 1].tn) * 0.5
      v_c  = Engine.evalSeg(S.pts, S.segs, si, 0.5)
    end
    if tn_c >= tn_lo and tn_c <= tn_hi and v_c >= v_lo and v_c <= v_hi then
      S.sel_segs[si] = true
      S.sel_seg = S.sel_seg or si
    end
  end
end

-- ── Unified canvas mouse handler ──────────────────────────────
-- Curvature drag record for segment si pressed at screen y my: the tension
-- starts from the segment's own (0 when it is not a bezier yet).
local function curveDragStart(si, my)
  local sg = S.segs[si]
  local ten0 = (sg and (sg.shape or 0) == 5) and (sg.tension or 0.0) or 0.0
  return { active = true, started = false, seg_idx = si, ten = ten0, last_my = my }
end

local function handleCanvasMouse(ctx, mx, my, mn_tn, mn_v, snap_tn, snap_v,
                                 ctrl, shift, alt, hovered, ox, oy, ow, oh)
  local down     = reaper.ImGui_IsMouseDown(ctx, 0)
  local dragging = reaper.ImGui_IsMouseDragging(ctx, 0)

  -- ── Free draw in progress ────────────────────────────────────
  if S.is_drawing then
    if down then
      S.strokeAdd(clamp01(mn_tn), clamp01(mn_v))
    else
      local drawn, lo, hi = buildDrawnPts()
      if drawn then
        S.pushUndo()
        S.applyPts(Engine.replaceRange(S.pts, S.segs, drawn, lo, hi))
        Logger.ok(string.format("Free draw → %d pts", #drawn))
      end
      S.strokeEnd()
    end
    return
  end

  -- ── Stamp armed ──────────────────────────────────────────────
  -- Click = the waveform in the hovered grid column, drag = over the swept
  -- columns, double-click = the whole curve. Wheel changes the cycle count.
  -- The tool stays armed until Esc / S / Select.
  if _stamp then
    _hov_pt_idx, _hov_seg_idx, _hov_handle, _hov_jump = -1, -1, -1, -1
    _hov_col  = hovered and colAt(mn_tn) or nil
    _hov_tn   = hovered and clamp01(mn_tn) or nil
    _alt_dist = alt and (hovered or S.stamp_drag.active) or false
    local wheel = hovered and reaper.ImGui_GetMouseWheel(ctx) or 0
    if wheel and wheel ~= 0 then
      nudgeCycles(wheel > 0 and 1 or -1)
      _cyc_flash_t = reaper.time_precise()
    end
    if S.stamp_drag.active then
      if dragging then
        S.stamp_drag.started = true
        S.stamp_drag.c1  = colAt(mn_tn)
        S.stamp_drag.tn1 = clamp01(mn_tn)
      elseif not down then
        local lo, hi, n = stampSpan()
        S.stamp_drag.active = false
        if lo then
          -- The inserted span becomes the selection, so the knobs and the
          -- interpolation row act on it; the tool stays armed.
          fillShape(_stamp, n, lo, hi)
          selectSpan(lo, hi)
        end
      end
      return
    end
    if hovered and reaper.ImGui_IsMouseDoubleClicked(ctx, 0) then
      fillShape(_stamp, stampCycles(math.max(S.grid_x, 1)), 0.0, 1.0)
      selectSpan(0.0, 1.0)
      return
    end
    if hovered and reaper.ImGui_IsMouseClicked(ctx, 0) then
      local c = colAt(mn_tn)
      S.stamp_drag = { active = true, started = false, c0 = c, c1 = c,
                       tn0 = clamp01(mn_tn), tn1 = clamp01(mn_tn) }
      return
    end
    return
  end
  _hov_col  = nil
  _hov_tn   = nil
  _alt_dist = false

  -- ── Paste armed (Ctrl+V) ─────────────────────────────────────
  -- Same gestures as Pattern: click = the copies at the mouse (natural
  -- width), drag = fitted into the swept columns / range, double-click =
  -- the whole curve, wheel = number of copies, Alt held = the other
  -- distribution. The mode stays until Esc / S / Select / a click on empty space.
  if S.tool == "paste" then
    _hov_pt_idx, _hov_seg_idx, _hov_handle, _hov_jump = -1, -1, -1, -1
    local pd  = S.paste_drag
    _hov_tn   = hovered and clamp01(mn_tn) or nil
    _alt_dist = alt and (hovered or pd.active) or false
    local wheel = hovered and reaper.ImGui_GetMouseWheel(ctx) or 0
    if wheel and wheel ~= 0 then
      nudgePasteReps(wheel > 0 and 1 or -1)
      _paste_flash_t = reaper.time_precise()
    end
    if not S.clipboard then return end
    if pd.active then
      if dragging then
        pd.started = true
        pd.c1, pd.tn1 = colAt(mn_tn), clamp01(mn_tn)
      elseif not down then
        local lo, hi, n = pasteSpan()
        pd.active = false
        if lo then
          local list, plo, phi = pasteList(lo, hi, n)
          if list then writeBlock(list, plo, phi, string.format("Paste × %d", n)) end
        end
      end
      return
    end
    if hovered and reaper.ImGui_IsMouseDoubleClicked(ctx, 0) then
      local n = pasteCopies(math.max(S.grid_x, 1))
      local list, plo, phi = pasteList(0.0, 1.0, n)
      if list then writeBlock(list, plo, phi, string.format("Paste × %d", n)) end
      return
    end
    if hovered and reaper.ImGui_IsMouseClicked(ctx, 0) then
      local c = colAt(mn_tn)
      S.paste_drag = { active = true, started = false, c0 = c, c1 = c,
                       tn0 = clamp01(mn_tn), tn1 = clamp01(mn_tn) }
    end
    return
  end

  -- ── Curvature drag (diamond or Alt) ──────────────────────────
  -- Relative: the tension starts from the segment's own and follows the
  -- vertical mouse motion (Cfg.TENSION_DRAG_PX for the whole -1 .. 1 range,
  -- Shift = 4x finer), in the direction that moves the curve's middle with
  -- the mouse. Solving it from the absolute mouse position jumped to ±1 on
  -- the first pixel (a click a little off the diamond, or a segment with a
  -- small rise whose bezier middle barely moves). Every selected segment
  -- receives the same tension.
  if S.curve_drag.active then
    local cd = S.curve_drag
    if dragging then
      if not cd.started then S.pushUndo() ; cd.started = true end
      local si = cd.seg_idx
      local v0, v1, vp, vn = Engine.segValues(S.pts, S.segs, si)
      if v0 and math.abs(v1 - v0) >= EPS_V then
        local k   = (2.0 / Cfg.TENSION_DRAG_PX) * (shift and 0.25 or 1.0)
        local dir = Engine.tensionDir(v0, v1, vp, vn)
        cd.ten     = math.max(-1.0, math.min(1.0, (cd.ten or 0.0) + dir * (cd.last_my - my) * k))
        cd.last_my = my
        local ten  = cd.ten
        local targets = { [si] = true }
        for k in pairs(_scope_segs) do targets[k] = true end
        for k in pairs(targets) do
          if S.segs[k] then S.segs[k].shape = 5 ; S.segs[k].tension = ten end
        end
        Logger.ok(string.format("seg %d   tension %.2f", si, ten))
      end
    elseif not down then
      S.curve_drag.active = false
    end
    return
  end

  -- ── Rectangle selection (empty canvas) ───────────────────────
  -- A drag selects what the rectangle covers; a plain click clears.
  if S.rect_sel.active then
    local st = S.rect_sel
    if dragging then
      st.started = true
      st.tn1, st.v1 = mn_tn, mn_v
    elseif not down then
      if st.started then
        finishRect(st)
      elseif not st.additive then
        S.clearPtSel() ; S.clearSegSel()
      end
      st.active = false
    end
    return
  end

  -- ── Segment drag ─────────────────────────────────────────────
  -- Both endpoints move rigidly by one (tn, v) delta, so the segment goes
  -- where the mouse goes. Anchors stay locked in time. Points swept over are
  -- removed on release, like a point move.
  if S.seg_drag.active then
    if dragging then
      if not S.seg_drag.started then S.pushUndo() ; S.seg_drag.started = true end
      local si   = S.seg_drag.seg_idx
      local base = S.seg_drag.base
      local ba   = base[si]
      if ba and base[si + 1] then
        local d_tn = mn_tn - S.seg_drag.start_tn
        local d_v  = mn_v  - S.seg_drag.start_v
        -- Snap the delta relative to the left endpoint (segment length is kept).
        if S.snap then
          d_tn = Engine.snapToGrid(clamp01(ba.tn + d_tn), S.grid_x) - ba.tn
          d_v  = Engine.snapToGrid(clamp01(ba.v  + d_v),  S.grid_y) - ba.v
        end
        -- Keep every value of both endpoints inside [0, 1] with one shared delta.
        local v_min, v_max = math.huge, -math.huge
        for _, b in pairs(base) do
          for _, v in ipairs({ b.v, b.v_in }) do
            if v < v_min then v_min = v end
            if v > v_max then v_max = v end
          end
        end
        d_v = math.max(-v_min, math.min(1.0 - v_max, d_v))
        -- Keep interior endpoints inside the anchor gap with one shared delta.
        for idx, b in pairs(base) do
          if not S.isAnchor(idx) then
            d_tn = math.max(Cfg.ANCHOR_GAP - b.tn, math.min(1.0 - Cfg.ANCHOR_GAP - b.tn, d_tn))
          end
        end
        for idx, b in pairs(base) do
          local p = S.pts[idx]
          if p then
            if not S.isAnchor(idx) then p.tn = b.tn + d_tn end
            p.v = clamp01(b.v + d_v)
            if b.v_in then p.v_in = clamp01(b.v_in + d_v) end
          end
        end
        local a = S.pts[si]
        if a then statusPt(string.format("seg %d", si), a.tn, a.v) end
      end
    elseif not down then
      local si = S.seg_drag.seg_idx
      local lo, hi = moveSweep()
      S.seg_drag.active = false
      if S.seg_drag.started and S.pts[si] and S.pts[si + 1] then
        -- Move the two endpoints as a selection; the segment selection follows
        -- its table through the reorder (tags), then the points are released.
        S.sel_pts = { [si] = true, [si + 1] = true }
        S.finishMove(lo, hi)
        S.sel_pts = {}
      end
    end
    return
  end

  -- ── Single point drag ────────────────────────────────────────
  -- The point moves freely (grid-snapped when snap is on); non-selected points
  -- it sweeps over are removed on release, an exact landing on another point
  -- merges into a jump (Ableton-like). Dragging one half of a jump separates
  -- it from the other half, which stays in place.
  if S.drag.active then
    if dragging then
      if not S.drag.started then
        S.pushUndo()
        S.drag.started = true
        local jp = S.pts[S.drag.idx]
        if jp and jp.v_in and Engine.hasJump(S.pts, S.segs, S.drag.idx) then
          S.drag.idx = S.splitJump(S.drag.idx, S.drag.half)
          S.sel_pts  = { [S.drag.idx] = true }
        end
      end
      local idx = S.drag.idx
      local p   = S.pts[idx]
      if p then
        local raw_tn = mn_tn + S.drag.off_tn
        local raw_v  = mn_v  + S.drag.off_v
        local new_v  = clamp01(snapV(clamp01(raw_v)))
        if idx == 1 then
          p.tn = 0.0
        elseif idx == #S.pts then
          p.tn = 1.0
        else
          local new_tn = snapTn(clamp01(raw_tn))
          p.tn = math.max(Cfg.ANCHOR_GAP, math.min(1.0 - Cfg.ANCHOR_GAP, new_tn))
        end
        if S.drag.half == "in" and p.v_in then p.v_in = new_v else p.v = new_v end
        statusPt(string.format("pt %d", idx), p.tn, new_v)
      end
    elseif not down then
      local idx = S.drag.idx
      local lo, hi = moveSweep()
      S.drag.active = false
      if S.drag.started and S.pts[idx] then
        S.sel_pts = { [idx] = true }
        S.finishMove(lo, hi)
      end
    end
    return
  end

  -- ── Group drag (selected points + endpoints of selected segments) ──
  if S.multi_drag.active then
    if dragging then
      if not S.multi_drag.started then S.pushUndo() ; S.multi_drag.started = true end
      local d_tn = mn_tn - S.multi_drag.start_tn
      local d_v  = mn_v  - S.multi_drag.start_v
      for idx, base in pairs(S.multi_drag.base_pts) do
        local p = S.pts[idx]
        if p then
          local nv = clamp01(base.v + d_v)
          if S.snap then nv = Engine.snapToGrid(nv, S.grid_y) end
          p.v = nv
          if base.v_in then
            local nvi = clamp01(base.v_in + d_v)
            if S.snap then nvi = Engine.snapToGrid(nvi, S.grid_y) end
            p.v_in = nvi
          end
          if idx == 1 then
            p.tn = 0.0
          elseif idx == #S.pts then
            p.tn = 1.0
          else
            local ntn = base.tn + d_tn
            if S.snap then ntn = Engine.snapToGrid(ntn, S.grid_x) end
            p.tn = math.max(Cfg.ANCHOR_GAP, math.min(1.0 - Cfg.ANCHOR_GAP, ntn))
          end
        end
      end
      Logger.ok(string.format("%d pts   Δt %+.3f   Δv %+.3f", S.countSelPts(), d_tn, d_v))
    elseif not down then
      local lo, hi = moveSweep()
      S.multi_drag.active = false
      if S.multi_drag.started then
        -- Non-selected points swept over by the selection are removed;
        -- point and segment selections survive the reorder.
        S.finishMove(lo, hi)
      end
    end
    return
  end

  -- ── Hover detection (idle) ───────────────────────────────────
  -- Priority: diamond of a selected segment > point > segment. The Draw
  -- tool paints wherever the mouse is, so nothing is hovered with it.
  _hov_pt_idx, _hov_half, _hov_seg_idx, _hov_handle, _hov_jump = -1, "out", -1, -1, -1
  if hovered and S.tool ~= "draw" and not ctrl then
    _hov_handle = findHandleAt(mx, my, ox, oy, ow, oh)
    if _hov_handle < 0 then
      _hov_pt_idx, _hov_half = findPtAt(mx, my, ox, oy, ow, oh)
      if _hov_pt_idx < 0 then
        local dense = Generator.buildPreview(S.getPtsWithShape())
        -- A vertical line is either a Step edge (its segment) or the
        -- vertical of a jump point (that point).
        local hs, hp = Engine.hitSegment(dense, S.pts, mx, my, ox, oy, ow, oh, Cfg.SEG_HIT_R, S.segs)
        _hov_seg_idx, _hov_jump = hs or -1, hp or -1
      end
    end
  end

  -- ── New clicks ───────────────────────────────────────────────
  local clicked_l = hovered and reaper.ImGui_IsMouseClicked(ctx, 0)
  local dbl       = hovered and reaper.ImGui_IsMouseDoubleClicked(ctx, 0)
  local clicked_r = hovered and reaper.ImGui_IsMouseClicked(ctx, 1)
  local n_selected = S.countSelPts() + countSelSegs()

  if clicked_l then
    -- Draw tool or Ctrl+click: start a free draw (one raster column per
    -- canvas pixel).
    if ctrl or S.tool == "draw" then
      S.strokeBegin(ow, clamp01(mn_tn), clamp01(mn_v))
      S.clearSegSel()
      S.clearPtSel()
      return
    end

    -- Diamond of a selected segment: curve the selected segments.
    if _hov_handle >= 1 then
      S.sel_seg    = _hov_handle
      S.curve_drag = curveDragStart(_hov_handle, my)
      return
    end

    -- Alt+click on a segment: curvature drag anywhere on its length.
    if alt and _hov_seg_idx >= 1 then
      if not S.sel_segs[_hov_seg_idx] then
        S.selectSeg(_hov_seg_idx, false)
        S.clearPtSel()
      end
      S.sel_seg    = _hov_seg_idx
      S.curve_drag = curveDragStart(_hov_seg_idx, my)
      return
    end

    if _hov_pt_idx >= 1 then
      local p      = S.pts[_hov_pt_idx]
      local half_v = (_hov_half == "in" and p.v_in) and p.v_in or p.v
      if shift then
        if S.snap and math.abs(snap_v - half_v) > EPS_V then
          -- Shift+click above / below a point in its column: make it a jump.
          S.pushUndo()
          S.setJump(_hov_pt_idx, snap_v)
        else
          S.selectPt(_hov_pt_idx, true)
        end
      elseif S.sel_pts[_hov_pt_idx] and n_selected > 1 then
        -- Click inside a multi-selection: drag the whole selection.
        armMultiDrag(mn_tn, mn_v)
      else
        S.selectPt(_hov_pt_idx, false)
        S.clearSegSel()
        S.drag = {
          active = true, started = false,
          idx    = _hov_pt_idx, half = _hov_half,
          off_tn = p.tn - mn_tn, off_v = half_v - mn_v,
          orig_tn = p.tn,
        }
      end

    elseif _hov_jump >= 1 then
      -- The vertical of a jump: the point itself. Shift toggles it; a drag
      -- moves the whole jump (both values together), like a group drag.
      local idx = _hov_jump
      if shift then
        S.selectPt(idx, true)
      else
        if not (S.sel_pts[idx] and n_selected > 1) then
          S.selectPt(idx, false)
          S.clearSegSel()
        end
        armMultiDrag(mn_tn, mn_v)
      end

    elseif _hov_seg_idx >= 1 then
      local si = _hov_seg_idx
      if shift then
        S.selectSeg(si, true)
      elseif S.sel_segs[si] and n_selected > 1 then
        -- Click on a segment of a multi-selection: drag the whole selection.
        S.sel_seg = si
        armMultiDrag(mn_tn, mn_v)
      else
        -- Segment: exclusive select and arm a free drag.
        S.selectSeg(si, false)
        S.clearPtSel()
        local a, b = S.pts[si], S.pts[si + 1]
        S.seg_drag = {
          active = true, started = false, seg_idx = si,
          start_tn = mn_tn, start_v = mn_v,
          base = {
            [si]     = { tn = a.tn, v = a.v, v_in = a.v_in },
            [si + 1] = { tn = b.tn, v = b.v, v_in = b.v_in },
          },
          orig_lo = a.tn, orig_hi = b.tn,
        }
      end

    elseif dbl then
      insertOrJump(snap_tn, snap_v)

    else
      -- Empty canvas: a drag is a rectangle selection (Shift adds to the
      -- current one), a click clears.
      -- Raw coordinates: the rectangle may start in the canvas margins.
      S.rect_sel = {
        active = true, started = false, additive = shift,
        tn0 = mn_tn, v0 = mn_v, tn1 = mn_tn, v1 = mn_v,
      }
    end
  end

  if clicked_r then
    if S.tool == "draw" then
      -- Nothing with the pencil: Esc, S or Select leaves it.
    elseif _hov_pt_idx >= 1 then
      if Engine.hasJump(S.pts, S.segs, _hov_pt_idx) then
        -- Remove the hovered side of the jump.
        S.pushUndo()
        S.clearJump(_hov_pt_idx, _hov_half)
      elseif S.isAnchor(_hov_pt_idx) then
        Logger.error("Cannot delete anchor points (start / end)")
      else
        S.pushUndo()
        S.removePt(_hov_pt_idx)
        _hov_pt_idx = -1
        Logger.ok(string.format("%d pts", #S.pts))
      end
    else
      S.clearSegSel()
      S.clearPtSel()
    end
  end
end

-- ── Keyboard ──────────────────────────────────────────────────
-- Deletes the selected points (anchors protected).
local function deleteSelectedPts()
  local to_del = {}
  for idx in pairs(S.sel_pts) do
    if not S.isAnchor(idx) then to_del[#to_del + 1] = idx end
  end
  if #to_del == 0 then return end
  table.sort(to_del, function(a, b) return a > b end)
  S.pushUndo()
  for _, idx in ipairs(to_del) do S.removePt(idx) end
  Logger.ok(string.format("%d pts", #S.pts))
end

-- True while the mouse is over the focused panel: its shortcuts are live and
-- captured from REAPER (see drawUI). Still true while a control is dragged.
local function panelHasKeyboard(ctx)
  return reaper.ImGui_IsWindowFocused(ctx)
     and reaper.ImGui_IsWindowHovered(ctx, reaper.ImGui_HoveredFlags_AllowWhenBlockedByActiveItem())
     and true or false
end

-- Every shortcut of the panel, whatever the tool (the canvas handler returns
-- early in Pattern and during a stroke, so they cannot live there):
--   Ctrl+Z / Ctrl+Shift+Z / Ctrl+Y  undo / redo,  Ctrl+A  select all points
--   Ctrl+C / Ctrl+X  copy / cut the selected span,  Ctrl+V  arm the paste
--   ghost,  Ctrl+D  duplicate after the span
--   Del         delete the selected points
--   S / D / P   Select / Draw / Pattern,  G  Snap,  R  flip the distribution
--   Space       REAPER play / stop (the keyboard is captured from REAPER)
--   Esc         back to Select (from Draw, Pattern or Paste)
-- Ignored while a field is typed in or a control / the canvas is dragged.
--
-- Esc is special: REAPER moves the keyboard focus away from the window when
-- it is pressed, so it may never reach ImGui. It is also read through
-- js_ReaScriptAPI (a DRAW dependency, which sees the key before REAPER) and
-- only needs the mouse over the panel, not the focus. The focus is left
-- where REAPER puts it.
local _vk_t, _vk_down = nil, nil
local _frame, _esc_frame = 0, -100   -- Esc seen by ImGui and js counts once

-- Keys that went down since the previous frame, through js_ReaScriptAPI.
local function pollVKeys()
  _vk_down = nil
  if not reaper.JS_VKeys_GetDown then return end
  local now = reaper.time_precise()
  if _vk_t then _vk_down = reaper.JS_VKeys_GetDown(_vk_t) end
  _vk_t = now
end

-- True when virtual key vk (0x01-0xFF) went down since the previous frame.
local function vkPressed(vk)
  return type(_vk_down) == "string" and #_vk_down >= vk and _vk_down:byte(vk) ~= 0
end

local function handleKeys(ctx)
  _frame = _frame + 1
  pollVKeys()
  if reaper.ImGui_IsAnyItemActive(ctx) then return end
  local hov = reaper.ImGui_IsWindowHovered(ctx, reaper.ImGui_HoveredFlags_AllowWhenBlockedByActiveItem())
  if hov and (vkPressed(0x1B) or reaper.ImGui_IsKeyPressed(ctx, reaper.ImGui_Key_Escape(), false)) then   -- 0x1B = VK_ESCAPE
    if _frame - _esc_frame > 3 and (S.stamp or S.tool ~= "select") then
      S.stamp, S.tool = nil, "select"
      S.stamp_drag.active = false
    end
    _esc_frame = _frame
    return
  end
  if not panelHasKeyboard(ctx) then return end
  local function pressed(key) return reaper.ImGui_IsKeyPressed(ctx, key(), false) end
  local ctrl  = reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Ctrl())
  local shift = reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Shift())
  if ctrl then
    if pressed(reaper.ImGui_Key_Z) then
      if shift then S.redo() else S.undo() end
    elseif pressed(reaper.ImGui_Key_Y) then
      S.redo()
    elseif pressed(reaper.ImGui_Key_A) then
      S.selectAllPts()
      S.clearSegSel()
    elseif pressed(reaper.ImGui_Key_C) then
      copySelection()
    elseif pressed(reaper.ImGui_Key_X) then
      cutSelection()
    elseif pressed(reaper.ImGui_Key_V) then
      armPaste()
    elseif pressed(reaper.ImGui_Key_D) then
      duplicateSelection()
    end
    return
  end
  if pressed(reaper.ImGui_Key_Delete) then
    deleteSelectedPts()
  elseif pressed(reaper.ImGui_Key_D) then
    S.tool = "draw" ; S.stamp = nil ; S.stamp_drag.active = false
  elseif pressed(reaper.ImGui_Key_S) then
    S.tool = "select" ; S.stamp = nil ; S.stamp_drag.active = false
  elseif pressed(reaper.ImGui_Key_P) then
    S.stamp = S.stamp or S.last_stamp or Cfg.SHAPES[1]
    if S.tool == "paste" then S.tool = "select" end   -- one mode at a time
  elseif pressed(reaper.ImGui_Key_R) then
    S.cycle_mode = (S.cycle_mode == "grid") and "fixed" or "grid"
  elseif pressed(reaper.ImGui_Key_G) then
    S.snap = not S.snap
    Logger.ok(S.snap and "Snap on" or "Snap off")
  elseif _kb_captured and pressed(reaper.ImGui_Key_Space) then
    -- Captured from REAPER: hand play / stop back to it.
    reaper.Main_OnCommand(40044, 0)   -- Transport: Play/stop
  end
end

-- ── Pencil cursor ─────────────────────────────────────────────
-- Replaces the system cursor over the canvas while Draw is in effect: a
-- pencil whose tip is the hot spot (x, y), drawn on the foreground list so
-- it is never clipped by the canvas.
local function drawPencilCursor(ctx, x, y)
  if reaper.ImGui_MouseCursor_None then
    reaper.ImGui_SetMouseCursor(ctx, reaper.ImGui_MouseCursor_None())
  end
  local fg = reaper.ImGui_GetForegroundDrawList(ctx)
  local s  = 18
  -- Body from the tip (bottom-left) to the top-right, with a dark outline.
  local function body(col, w)
    reaper.ImGui_DrawList_AddLine(fg, x + s * 0.18, y - s * 0.18, x + s * 0.92, y - s * 0.92, col, w)
  end
  body(T.hx(T.C_BG_MAIN, 0.95), 6.0)
  body(T.hx("#FFFFFF", 0.95), 3.6)
  -- Eraser end and tip.
  reaper.ImGui_DrawList_AddLine(fg, x + s * 0.80, y - s * 0.80, x + s * 0.92, y - s * 0.92, T.hx(C_SEL, 1.0), 3.6)
  reaper.ImGui_DrawList_AddTriangleFilled(fg, x, y, x + s * 0.30, y - s * 0.08, x + s * 0.08, y - s * 0.30,
    T.hx("#FFFFFF", 0.95))
  reaper.ImGui_DrawList_AddCircleFilled(fg, x, y, 1.6, T.hx(T.C_BG_MAIN, 1.0))
end

-- ── Canvas ────────────────────────────────────────────────────
-- oh: canvas height for this frame (see drawUI).
local function drawCanvas(ctx, dl, oh)
  local avw    = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local bx, by = reaper.ImGui_GetCursorScreenPos(ctx)
  local bw, bh = avw, oh

  -- InvisibleButton FIRST: claims the region so ImGui will not window-drag here.
  reaper.ImGui_InvisibleButton(ctx, "##draw_canvas", bw, bh)
  local hovered = reaper.ImGui_IsItemHovered(ctx)

  -- The plot sits inside a margin: the curve is limited to 0 – 100 % but the
  -- click area extends around it, so edge points and segments can be grabbed
  -- or rectangle-selected from outside the plot.
  local PL, PX, PY = Cfg.CANVAS_PAD_L, Cfg.CANVAS_PAD_X, Cfg.CANVAS_PAD_Y
  local ox, oy, ow = bx + PL, by + PY, bw - PL - PX
  oh = bh - 2 * PY
  -- The whole click area is tinted so the margins read as part of the canvas.
  reaper.ImGui_DrawList_AddRectFilled(dl, bx, by, bx + bw, by + bh, T.hx(T.C_BG_MAIN))
  reaper.ImGui_DrawList_AddRectFilled(dl, bx, by, bx + bw, by + bh, T.hx(T.C_BG_PANEL, 0.45), 4)

  local mx, my = reaper.ImGui_GetMousePos(ctx)
  local ctrl   = reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Ctrl())
  local shift  = reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Shift())
  local alt    = reaper.ImGui_IsKeyDown(ctx, reaper.ImGui_Mod_Alt())

  local mn_tn   = toTn(mx, ox, ow)
  local mn_v    = toV(my,  oy, oh)
  local snap_tn = clamp01(S.snap and Engine.snapToGrid(mn_tn, S.grid_x) or mn_tn)
  local snap_v  = clamp01(S.snap and Engine.snapToGrid(mn_v,  S.grid_y) or mn_v)

  -- Ctrl+Shift held over the panel: Pattern with the last waveform, for as
  -- long as it is held, so its settings can be changed in INSERT PATTERN
  -- meanwhile (a stamp drag in progress finishes even if released).
  local panel_hov = reaper.ImGui_IsWindowHovered(ctx, reaper.ImGui_HoveredFlags_AllowWhenBlockedByActiveItem())
  _mod_pattern = not S.stamp and not S.is_drawing
    and ((ctrl and shift and (hovered or panel_hov)) or (_stamp ~= nil and S.stamp_drag.active)) or false
  _stamp = S.stamp or (_mod_pattern and (S.last_stamp or Cfg.SHAPES[1])) or nil

  -- A click in the margins around the plot is handled like any other: the
  -- stroke, the stamp or the paste starts at the nearest edge (values are
  -- clamped to 0 – 100 %), so a near miss never drops the tool.
  handleCanvasMouse(ctx, mx, my, mn_tn, mn_v, snap_tn, snap_v, ctrl, shift, alt, hovered, ox, oy, ow, oh)
  handleKeys(ctx)
  S.syncSelection()
  refreshScopeSegs()
  _mod_draw = S.is_drawing or (ctrl and not shift and hovered and S.tool ~= "paste") or false

  -- ── Rendering (clipped to the button, so edge points are whole) ──
  reaper.ImGui_DrawList_PushClipRect(dl, bx, by, bx + bw, by + bh, true)
  drawCanvasBG(ctx, dl, ox, oy, ow, oh)

  local dense = Generator.buildPreview(previewSource())
  drawCurve(dl, dense, ox, oy, ow, oh)
  drawRawPath(dl, ox, oy, ow, oh)

  if S.rect_sel.active and S.rect_sel.started then
    local rx0 = toSX(math.min(S.rect_sel.tn0, S.rect_sel.tn1), ox, ow)
    local rx1 = toSX(math.max(S.rect_sel.tn0, S.rect_sel.tn1), ox, ow)
    local ry0 = toSY(math.max(S.rect_sel.v0,  S.rect_sel.v1),  oy, oh)
    local ry1 = toSY(math.min(S.rect_sel.v0,  S.rect_sel.v1),  oy, oh)
    reaper.ImGui_DrawList_AddRectFilled(dl, rx0, ry0, rx1, ry1, T.hx(C_SEL_GLOW, 0.14))
    reaper.ImGui_DrawList_AddRect(dl, rx0, ry0, rx1, ry1, T.hx(C_SEL, 0.80), 0, 0, 1.0)
  end

  drawPoints(dl, ox, oy, ow, oh)
  drawCurveHandles(dl, ox, oy, ow, oh)
  drawStampGhost(ctx, dl, ox, oy, ow, oh)
  drawPasteGhost(ctx, dl, ox, oy, ow, oh)

  -- Ghost cursor: idle, hovering empty canvas.
  if hovered and not _stamp and S.tool ~= "paste"
    and not S.is_drawing and not S.drag.active and not S.curve_drag.active
    and not S.seg_drag.active and not S.multi_drag.active and not S.rect_sel.active
    and _hov_pt_idx < 0 and _hov_seg_idx < 0 and _hov_handle < 0 and _hov_jump < 0
  then
    drawCursorDot(dl, ox, oy, ow, oh, snap_tn, snap_v)
  end

  reaper.ImGui_DrawList_PopClipRect(dl)

  -- Pencil cursor while Draw is in effect (tool, Ctrl held or a stroke).
  if hovered and not _stamp and (S.tool == "draw" or _mod_draw or S.is_drawing) then
    drawPencilCursor(ctx, mx, my)
  end
  reaper.ImGui_Dummy(ctx, 1, 1)
end

-- ── Section header ────────────────────────────────────────────
-- Caption on the left (same look as Widgets.drawSectionSep), an optional
-- pill right after it, and the rule underneath.
-- cap_col (optional): caption colour (an active block is highlighted).
local function sectionHead(ctx, dl, label, pill_text, pill_bg, pill_fg, cap_col)
  local sx, sy = reaper.ImGui_GetCursorScreenPos(ctx)
  local sw     = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local fh     = reaper.ImGui_GetTextLineHeight(ctx)
  reaper.ImGui_DrawList_AddText(dl, sx + 4, sy, cap_col or T.hx("#FFFFFF", 0.55), label)
  if pill_text then
    local lw = reaper.ImGui_CalcTextSize(ctx, label)
    local pw = reaper.ImGui_CalcTextSize(ctx, pill_text) + 16
    local px = sx + 4 + lw + 10
    reaper.ImGui_DrawList_AddRectFilled(dl, px, sy - 2, px + pw, sy + fh + 2, pill_bg, 4)
    reaper.ImGui_DrawList_AddText(dl, px + 8, sy, pill_fg, pill_text)
  end
  reaper.ImGui_Dummy(ctx, 1, fh - 2)
  local lx, ly = reaper.ImGui_GetCursorScreenPos(ctx)
  reaper.ImGui_DrawList_AddLine(dl, lx, ly, lx + sw, ly, T.hx("#FFFFFF", 0.18))
  reaper.ImGui_Dummy(ctx, 1, 3)
end

-- Thin vertical rule between two groups of a row.
local function vRule(dl, x, y0, y1)
  reaper.ImGui_DrawList_AddLine(dl, x, y0, x, y1, T.hx("#FFFFFF", 0.14), 1.0)
end

-- Small caption above a control group.
local function groupCaption(ctx, dl, x, y, text)
  reaper.ImGui_DrawList_AddText(dl, x, y, T.hx(T.C_CFG_BASE, 0.70), text)
end

-- ── Tool icons ────────────────────────────────────────────────
-- Small glyphs for the tool buttons, drawn in a square of side s at (x, y).
local function pencilIcon(dl, x, y, s, col)
  -- Body from the bottom-left corner to the top-right, tip at the bottom-left.
  reaper.ImGui_DrawList_AddLine(dl, x + s * 0.22, y + s * 0.78, x + s * 0.92, y + s * 0.08, col, 2.4)
  reaper.ImGui_DrawList_AddLine(dl, x + s * 0.70, y + s * 0.30, x + s * 0.92, y + s * 0.08, T.hx(T.C_BG_MAIN, 0.55), 1.0)
  reaper.ImGui_DrawList_AddTriangleFilled(dl, x, y + s, x + s * 0.08, y + s * 0.70, x + s * 0.30, y + s * 0.92, col)
end

local function arrowIcon(dl, x, y, s, col)
  -- Mouse pointer, as a classic cursor outline on a 12-unit grid: a filled
  -- head and a tail quad (both convex), then the whole outline drawn on top
  -- so the edges stay crisp at small sizes.
  local k = s / 12
  local function p(px, py) return x + 1 + px * k, y + py * k end
  local ax, ay = p(0, 0)        -- tip
  local bx, by = p(0, 11)       -- bottom of the left edge
  local cx, cy = p(3, 8.3)      -- notch, left of the tail
  local dx, dy = p(5.2, 12.5)   -- tail end, left
  local ex, ey = p(7, 11.7)     -- tail end, right
  local fx, fy = p(4.9, 7.6)    -- notch, right of the tail
  local gx, gy = p(8.3, 7.6)    -- right corner of the head
  reaper.ImGui_DrawList_AddTriangleFilled(dl, ax, ay, bx, by, gx, gy, col)
  reaper.ImGui_DrawList_AddQuadFilled(dl, cx, cy, dx, dy, ex, ey, fx, fy, col)
  local pts = { ax, ay, bx, by, cx, cy, dx, dy, ex, ey, fx, fy, gx, gy, ax, ay }
  for i = 1, #pts - 2, 2 do
    reaper.ImGui_DrawList_AddLine(dl, pts[i], pts[i + 1], pts[i + 2], pts[i + 3], col, 1.2)
  end
end

local function waveIcon(dl, x, y, s, col)
  -- One and a half sine cycles.
  local px, py
  for k = 0, 20 do
    local t = k / 20
    local vx, vy = x + t * s, y + s * 0.5 - math.sin(t * math.pi * 3) * s * 0.42
    if px then reaper.ImGui_DrawList_AddLine(dl, px, py, vx, vy, col, 1.8) end
    px, py = vx, vy
  end
end

-- Tool button: icon + caption (icon only when caption is nil). style "select" = violet when active (a mode),
-- "tool" = the blue insert palette when active (an armed insert tool).
local function toolModeButton(ctx, dl, id, caption, active, style, w, h, icon_fn)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(),  4)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameBorderSize(), 1.0)
  local n, col
  if active and style == "tool" then
    n   = T.pushButtonHex(ctx, T.C_BTN_INS_BASE, T.C_BTN_INS_HOV, "#FFFFFF", T.C_BTN_INS_HOV)
    col = T.hx("#FFFFFF", 0.95)
  elseif active then
    n   = T.pushButtonHex(ctx, VI_BG, VI_HOV, T.C_TXT_PRI, VI_BRD)
    col = T.hx(T.C_TXT_PRI, 0.95)
  else
    n   = T.pushButtonHex(ctx, T.C_BG_PANEL2, T.C_CFG_SEL, T.C_CFG_BASE, T.C_BORDER)
    col = T.hx(T.C_CFG_BASE, 0.85)
  end
  local pressed = reaper.ImGui_Button(ctx, "##" .. id, w, h)
  local bx, by   = reaper.ImGui_GetItemRectMin(ctx)
  local bw, bh   = reaper.ImGui_GetItemRectSize(ctx)
  local is, gap  = 12, 7
  if not caption then
    -- Icon only (narrow window): the tooltip names the tool.
    icon_fn(dl, math.floor(bx + (bw - is) * 0.5), math.floor(by + (bh - is) * 0.5), is, col)
  else
    local tw, th = reaper.ImGui_CalcTextSize(ctx, caption)
    local x0     = math.floor(bx + (bw - (is + gap + tw)) * 0.5)
    icon_fn(dl, x0, math.floor(by + (bh - is) * 0.5), is, col)
    reaper.ImGui_DrawList_AddText(dl, x0 + is + gap, math.floor(by + (bh - (th or 13)) * 0.5), col, caption)
  end
  reaper.ImGui_PopStyleColor(ctx, n)
  reaper.ImGui_PopStyleVar(ctx, 2)
  return pressed
end

-- ── Copy / Paste row (under the canvas) ───────────────────────
-- Two buttons side by side. Copy copies the selected span (Ctrl+C), enabled
-- while something is selected. Paste shows a thumbnail of what was copied
-- and its point count, and arms the paste mode (Ctrl+V); violet while
-- pasting, dimmed while nothing is copied. The thumbnail is rebuilt only
-- when the clipboard changes.
local _clip_cache = { src = nil, dense = nil }

-- Paste button with the thumbnail of the copied block.
local function drawPasteButton(ctx, dl, w, h)
  local cb     = S.clipboard
  local active = cb ~= nil and S.tool == "paste" and not _stamp
  local fh     = reaper.ImGui_GetTextLineHeight(ctx)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(),  4)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameBorderSize(), 1.0)
  local n
  if active then n = T.pushButtonHex(ctx, VI_BG, VI_HOV, T.C_TXT_PRI, VI_BRD)
  else           n = T.pushButtonHex(ctx, T.C_BG_PANEL2, cb and T.C_CFG_SEL or T.C_BG_PANEL2, T.C_CFG_BASE, T.C_BORDER) end
  local pressed = reaper.ImGui_Button(ctx, "##draw_clip", w, h)
  reaper.ImGui_PopStyleColor(ctx, n)
  reaper.ImGui_PopStyleVar(ctx, 2)
  local bx, by = reaper.ImGui_GetItemRectMin(ctx)
  local ty     = by + math.floor((h - fh) * 0.5)

  if not cb then
    centredText(ctx, dl, "Paste", bx, ty, w, T.hx(T.C_DISABLED, 0.90))
    tip(ctx, "Paste: nothing copied yet. Select points, then Copy (Ctrl+C)")
    return
  end

  if _clip_cache.src ~= cb then
    local flat = {}
    for i, p in ipairs(cb.pts) do
      local g  = cb.segs[i]
      local tn = (cb.w > 0) and (p.tn / cb.w) or 0
      if p.v_in then flat[#flat + 1] = { tn = tn, v = p.v_in, shape = 0, tension = 0.0 } end
      flat[#flat + 1] = { tn = tn, v = p.v, shape = g and g.shape or 0, tension = g and g.tension or 0.0 }
    end
    _clip_cache.src, _clip_cache.dense = cb, Generator.buildPreview(flat)
  end
  -- "Paste" + count on the left, the thumbnail on the right.
  local reps = math.max(1, S.paste_reps or 1)
  local rtxt = reps > 1 and string.format(" × %d", reps) or ""
  local lbl = firstFit(ctx, { string.format("Paste%s  ·  %d pts", rtxt, #cb.pts), "Paste" .. rtxt, "Paste" }, w - 48 - 20)
  local col = active and T.hx(T.C_TXT_PRI) or T.hx(T.C_CFG_BASE, 0.90)
  reaper.ImGui_DrawList_AddText(dl, bx + 10, ty, col, lbl)
  local tw, th = 40, h - 8
  local tx, tyb = bx + w - tw - 5, by + 4
  reaper.ImGui_DrawList_AddRectFilled(dl, tx, tyb, tx + tw, tyb + th, T.hx(T.C_BG_MAIN, 0.85), 2)
  local ccol = active and T.hx("#FFFFFF", 0.95) or T.hx(C_CURVE, 0.90)
  local px, py
  for _, sp in ipairs(_clip_cache.dense or {}) do
    local x, y = tx + 2 + sp.tn * (tw - 4), tyb + 2 + (1 - sp.v) * (th - 4)
    if px then reaper.ImGui_DrawList_AddLine(dl, px, py, x, y, ccol, 1.2) end
    px, py = x, y
  end
  tip(ctx, string.format("Paste (Ctrl+V): the copied block, %d points, %d %% of the curve wide.\n"
    .. "Click on the canvas to drop it, drag to fit the copies in columns / a range, double-click for the whole curve,\n"
    .. "mouse wheel = number of copies, Alt held = other distribution. Click on empty space or Esc to leave.\n"
    .. "Ctrl+D duplicates the selection.",
    #cb.pts, math.floor(cb.w * 100 + 0.5)))
  if pressed then armPaste() end
end

-- The row: Copy | Paste, full width.
local function drawCopyPasteRow(ctx, dl)
  local TB  = Cfg.TOOLBAR_H
  local avw = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local bw  = math.floor((avw - 6) / 2)
  local sc  = S.scope()
  local can = sc.kind == "sel" and sc.hi - sc.lo > EPS_TN
  local lbl = fitText(ctx, "Copy selection", "Copy", bw - 16)
  if toolButton(ctx, "draw_copy", lbl, bw, TB, can) then copySelection() end
  tip(ctx, can and "Copy the selected span (Ctrl+C; Ctrl+X cuts it)"
               or "Copy: select at least two points (or a segment) first")
  reaper.ImGui_SameLine(ctx, 0, 6)
  drawPasteButton(ctx, dl, avw - bw - 6, TB)
end

-- ── Help popup ────────────────────────────────────────────────
-- Every mouse gesture and shortcut of the panel, grouped by tool, opened by
-- the "?" button of the history row. Keep it in sync with handleCanvasMouse()
-- and handleKeys().
local HELP_SECTIONS = {
  { title = "SELECT  (S)", rows = {
    { "Drag a selected element",    "Move the whole selection" },
    { "Drag on empty space",        "Rectangle selection (Shift+drag adds)" },
    { "Double-click",               "Add a point" },
    { "Drag the yellow diamond",    "Curve the selected segments (bezier)" },
    { "Alt+drag a segment",         "Curve it anywhere on its length" },
    { "Shift+click above / below",  "Snap on: turn a point into a jump" },
    { "Click a vertical line",      "Select the jump; drag moves it" },
    { "Drag one half of a jump",    "Split the jump in two points" },
    { "Right-click a point",        "Delete it (or one side of a jump)" },
  } },
  { title = "DRAW  (D, or hold Ctrl)", rows = {
    { "Drag",                       "Paint the curve freehand" },
    { "Go back over the stroke",    "The last pass wins" },
  } },
  { title = "PATTERN  (P, or hold Ctrl+Shift)", rows = {
    { "Click / drag (Snap on)",     "Stamp one / several grid columns" },
    { "Drag (Snap off)",            "Stamp exactly the dragged range" },
    { "Double-click",               "Stamp the whole curve" },
    { "Mouse wheel",                "Number of cycles" },
    { "Hold Alt",                   "Use the other distribution" },
    { "R",                          "Switch the distribution" },
  } },
  { title = "PASTE  (Ctrl+V)", rows = {
    { "Click",                      "Drop the copies there (natural width)" },
    { "Drag (Snap on / off)",       "Fit the copies in the columns / range" },
    { "Double-click",               "Fill the whole curve" },
    { "Mouse wheel",                "Number of copies" },
    { "Hold Alt",                   "Use the other distribution" },
    { "Ctrl+D",                     "Duplicate the selection after itself" },
  } },
  { title = "OTHER", rows = {
    { "G",                          "Snap on / off" },
    { "Click on empty space",       "Back to Select (from Draw, Pattern, Paste)" },
    { "Esc",                        "Back to Select" },
  } },
}

-- Draws the popup content when it is open (BeginPopup / EndPopup pair).
local function drawHelpPopup(ctx)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_PopupBg(), T.hx(T.C_BG_MAIN, 0.98))
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Border(),  T.hx(VI_BRD, 0.55))
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_WindowPadding(), 14, 12)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_WindowRounding(), 6)
  if reaper.ImGui_BeginPopup(ctx, "##draw_help") then
    -- Width of the gesture column: the longest gesture text.
    local col_x = 0
    for _, sec in ipairs(HELP_SECTIONS) do
      for _, r in ipairs(sec.rows) do
        local w = reaper.ImGui_CalcTextSize(ctx, r[1])
        if w > col_x then col_x = w end
      end
    end
    col_x = col_x + 24
    for i, sec in ipairs(HELP_SECTIONS) do
      if i > 1 then reaper.ImGui_Dummy(ctx, 1, 6) end
      reaper.ImGui_TextColored(ctx, T.hx(C_SEL, 1.0), sec.title)
      for _, r in ipairs(sec.rows) do
        reaper.ImGui_TextColored(ctx, T.hx(T.C_TXT_PRI, 0.95), r[1])
        reaper.ImGui_SameLine(ctx, col_x)
        reaper.ImGui_TextColored(ctx, T.hx(T.C_CFG_BASE, 0.80), r[2])
      end
    end
    reaper.ImGui_EndPopup(ctx)
  end
  reaper.ImGui_PopStyleVar(ctx, 2)
  reaper.ImGui_PopStyleColor(ctx, 2)
end

-- ── Row 1: history ────────────────────────────────────────────
-- Undo / Redo on the left, "?" (help popup) and Clear drawing (red) flush
-- right. In a narrow window Undo / Redo keep only their arrow and Clear
-- drawing becomes Clear.
local function drawHistoryRow(ctx, dl)
  local TB = Cfg.TOOLBAR_H
  local fh = reaper.ImGui_GetTextLineHeight(ctx)
  local row_x, row_y = reaper.ImGui_GetCursorScreenPos(ctx)
  local full_w  = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local compact = full_w < (76 + 4 + 76) + 10 + 24 + 6 + 104
  local uw, cw, hw = compact and 30 or 76, compact and 56 or 104, 24

  if toolButton(ctx, "draw_undo", compact and "↶" or "↶  Undo", uw, TB, #S.undo_stack > 0) then S.undo() end
  tip(ctx, "Undo (Ctrl+Z)")
  reaper.ImGui_SameLine(ctx, 0, 4)
  if toolButton(ctx, "draw_redo", compact and "↷" or "↷  Redo", uw, TB, #S.redo_stack > 0) then S.redo() end
  tip(ctx, "Redo (Ctrl+Y)")

  -- Help, left of Clear.
  reaper.ImGui_SameLine(ctx, 0, 0)
  reaper.ImGui_SetCursorScreenPos(ctx, row_x + math.max(0, full_w - cw - 6 - hw), row_y)
  if toolButton(ctx, "draw_help", "?", hw, TB, true) then reaper.ImGui_OpenPopup(ctx, "##draw_help") end
  tip(ctx, "Mouse gestures and keyboard shortcuts")
  drawHelpPopup(ctx)

  -- Clear, flush right (text drawn by hand so the ID stays the same).
  reaper.ImGui_SetCursorScreenPos(ctx, row_x + math.max(0, full_w - cw), row_y)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(),  4)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameBorderSize(), 1.0)
  local n_c = T.pushButtonHex(ctx, "#2A1414", "#7A2020", "#FF8080", "#962424")
  if reaper.ImGui_Button(ctx, "##draw_clear", cw, TB) then
    S.clear()
    Logger.ok("Cleared  (Ctrl+Z restores)")
  end
  local bx, by = reaper.ImGui_GetItemRectMin(ctx)
  centredText(ctx, dl, compact and "Clear" or "Clear drawing", bx, by + math.floor((TB - fh) * 0.5), cw,
    T.hx("#FF8080", 1.0))
  reaper.ImGui_PopStyleColor(ctx, n_c)
  reaper.ImGui_PopStyleVar(ctx, 2)
  tip(ctx, "Clear drawing: back to a flat line (undoable). The editor only: nothing changes in REAPER")
end

-- ── Row 2: import ─────────────────────────────────────────────
-- Load from REAPER, full width, in the look of MORPH's capture buttons
-- (Widgets.drawSourceSlotButton, empty state): rounded, blue border, circle
-- + cross icon. Dimmed while nothing importable is selected; the tooltip
-- says what it would import or what to select.
local function drawImportRow(ctx, dl)
  local BH  = Cfg.TOOLBAR_H + 4
  local fh  = reaper.ImGui_GetTextLineHeight(ctx)
  local sel = currentSelection()
  local w   = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local cr, cg, cb = CAP_R, CAP_G, CAP_B
  local on  = sel ~= nil

  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(),   8)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameBorderSize(), 1.5)
  local k = on and 1.0 or 0.45
  local n = T.pushButtonRGB(ctx,
    cr * 0.15, cg * 0.15, cb * 0.15,
    on and cr * 0.40 or cr * 0.15, on and cg * 0.40 or cg * 0.15, on and cb * 0.40 or cb * 0.15,
    math.min(1, cr + 0.5), math.min(1, cg + 0.5), math.min(1, cb + 0.5),
    cr * 0.7 * k, cg * 0.7 * k, cb * 0.7 * k)
  local pressed = reaper.ImGui_Button(ctx, "##draw_capture", w, BH)
  reaper.ImGui_PopStyleColor(ctx, n)
  reaper.ImGui_PopStyleVar(ctx, 2)

  -- Circle + cross icon and label, centred as in MORPH.
  local bx, by = reaper.ImGui_GetItemRectMin(ctx)
  local a      = on and 1.0 or 0.40
  local ic_col = T.rgba(math.min(1, cr + 0.3), math.min(1, cg + 0.3), math.min(1, cb + 0.3), 0.80 * a)
  local tx_col = T.rgba(math.min(1, cr + 0.5), math.min(1, cg + 0.5), math.min(1, cb + 0.5), a)
  local lbl    = "Load from REAPER"
  local lw     = reaper.ImGui_CalcTextSize(ctx, lbl)
  local ic_r, gap = 9, 12
  local tx  = bx + (w - (2 * ic_r + gap + lw)) * 0.5 + 2 * ic_r + gap
  local icx = math.floor(tx - gap - ic_r)
  local cy  = math.floor(by + BH * 0.5)
  local arm = math.floor(ic_r * 0.6)
  reaper.ImGui_DrawList_AddCircle(dl, icx, cy, ic_r, ic_col, 24, 1.8)
  reaper.ImGui_DrawList_AddLine(dl, icx - arm, cy, icx + arm, cy, ic_col, 1.8)
  reaper.ImGui_DrawList_AddLine(dl, icx, cy - arm, icx, cy + arm, ic_col, 1.8)
  reaper.ImGui_DrawList_AddText(dl, tx, by + math.floor((BH - fh) * 0.5), tx_col, lbl)

  if on then
    tip(ctx, "Import into the canvas: " .. (sel.label or "?")
      .. "\nautomation item  >  selected envelope points (2+)  >  time selection on the envelope")
  else
    tip(ctx, "Select envelope points or an automation item (or set a time selection) to import its curve")
  end
  if pressed and on then
    DRAWLoad.loadFromSelection()
    _sel_cache.t = -1
  end
end

-- ── Row 9: REAPER target (under the write buttons) ─────────────
-- The same pill as the other tools (Widgets.drawSimpleContextPanel), with
-- their priority: razor edit > selected automation items > envelope + time
-- selection, then DRAW's fallback (selected envelope points), else what to
-- select.
local function drawTargetRow(ctx, dl, ctx_info)
  local fh = reaper.ImGui_GetTextLineHeight(ctx)
  local sx, sy = reaper.ImGui_GetCursorScreenPos(ctx)
  local sw     = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local pill_h = fh + 8
  local ty     = sy + math.floor((pill_h - fh) * 0.5)
  reaper.ImGui_DrawList_AddRectFilled(dl, sx, sy, sx + sw, sy + pill_h, T.hx(T.C_INFO, 0.07), 4)

  local ic_col = T.hx(T.C_INFO, 0.80)
  local ci     = ctx_info
  local ai     = ci.ai_targets and ci.ai_targets[1] or nil
  local mode   = writeMode(ci)
  local text, col, with_icon
  if ci.razor_count then
    text = string.format("Razor › %s  [%.2fs – %.2fs]", ci.env_name or "?", ci.ts_s or 0, ci.ts_e or 0)
    col, with_icon = ic_col, true
  elseif ai then
    local n = #ci.ai_targets
    text = string.format("TRK_%d › %s  [AI%s  %.2fs – %.2fs]",
      ai.track_num or 0, ai.ename or "?", n > 1 and (" ×" .. n) or "", ai.ts_s, ai.ts_e)
    col, with_icon = ic_col, true
  elseif mode == "shared" then
    text = (ci.env_name and ci.track_num)
      and string.format("TRK_%d › %s  [%.2fs – %.2fs]", ci.track_num, ci.env_name, ci.ts_s or 0, ci.ts_e or 0)
      or (ci.env_name or "?")
    col, with_icon = ic_col, true
  elseif mode == "points" then
    text, col, with_icon = currentPointsSelection().label or "?", ic_col, true
  else
    text = firstFit(ctx, { "⚠  Set a time selection + envelope, select an automation item or 2+ points",
                           "⚠  Set a time selection, an AI or 2+ points",
                           "⚠  No target selected" }, sw - 16)
    col  = T.hx(T.C_INFO, 0.88)
  end

  local right = sx + sw - 6
  reaper.ImGui_DrawList_PushClipRect(dl, sx, sy, right, sy + pill_h, true)
  if with_icon then
    local ic_x, cy_ic, ts = sx + 10, sy + pill_h * 0.5, 5
    reaper.ImGui_DrawList_AddTriangleFilled(dl, ic_x, cy_ic - ts, ic_x, cy_ic + ts, ic_x + ts * 1.6, cy_ic, col)
    reaper.ImGui_DrawList_AddText(dl, ic_x + 20, ty, col, text)
  else
    local lw = reaper.ImGui_CalcTextSize(ctx, text)
    reaper.ImGui_DrawList_AddText(dl, sx + math.max(8, (sw - lw) * 0.5), ty, col, text)
  end
  reaper.ImGui_DrawList_PopClipRect(dl)
  tipRect(ctx, "draw_target", sx, sy, right, sy + pill_h, text)

  -- Reserve the row in the layout.
  reaper.ImGui_SetCursorScreenPos(ctx, sx, sy)
  reaper.ImGui_Dummy(ctx, sw, pill_h)
end

-- ── Row 3: tools and grid ─────────────────────────────────────
-- Draw / Select / Pattern on the left (the one in effect: the armed stamp,
-- Draw while Ctrl is held, else S.tool), Snap and the grid size on the right.
-- In a narrow window the tool buttons keep only their icon and "Grid X"
-- becomes "X".

-- Width of the Snap + grid group for the given sizes.
local function gridGroupWidth(ctx, snap_w, x_lbl, field_w, pm_w, sep)
  local xw = reaper.ImGui_CalcTextSize(ctx, x_lbl)
  local yw = reaper.ImGui_CalcTextSize(ctx, "Y")
  return snap_w + sep + xw + 4 + field_w + 2 * (2 + pm_w) + sep + yw + 4 + field_w + 2 * (2 + pm_w)
end

-- One grid count: field + − / +. Returns the new value.
local function gridCount(ctx, id, value, vmax, field_w, pm_w, TB, fh, what)
  Widgets.pushComboStyle(ctx)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FramePadding(), 4, math.max(1, math.floor((TB - fh) * 0.5)))
  reaper.ImGui_SetNextItemWidth(ctx, field_w)
  local ch, nv = reaper.ImGui_DragInt(ctx, "##draw_g" .. id, value, 0.1, 1, vmax, "%d")
  tip(ctx, "Grid " .. what .. "s: drag, or Ctrl+click to type")
  if ch and nv then value = math.max(1, math.min(vmax, nv)) end
  reaper.ImGui_PopStyleVar(ctx)
  Widgets.popComboStyle(ctx)
  reaper.ImGui_SameLine(ctx, 0, 2)
  if toolButton(ctx, "draw_g" .. id .. "_dec", "−", pm_w, TB, value > 1) then value = value - 1 end
  tip(ctx, "One " .. what .. " less")
  reaper.ImGui_SameLine(ctx, 0, 2)
  if toolButton(ctx, "draw_g" .. id .. "_inc", "+", pm_w, TB, value < vmax) then value = value + 1 end
  tip(ctx, "One " .. what .. " more")
  return value
end

local function drawToolsRow(ctx, dl)
  local TB  = Cfg.TOOLBAR_H
  local fh  = reaper.ImGui_GetTextLineHeight(ctx)
  local row_x, row_y = reaper.ImGui_GetCursorScreenPos(ctx)
  local full_w = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local gap    = 4

  local compact = full_w < 3 * 64 + 2 * gap + 12 + gridGroupWidth(ctx, 50, "Grid X", 32, 20, 10)
  local snap_w, x_lbl, field_w, pm_w, sep = 50, "Grid X", 32, 20, 10
  if compact then snap_w, x_lbl, field_w, pm_w, sep = 42, "X", 28, 18, 6 end
  local right_w = gridGroupWidth(ctx, snap_w, x_lbl, field_w, pm_w, sep)
  local tw = compact and 30 or math.max(64, math.min(100, math.floor((full_w - right_w - 12 - 2 * gap) / 3)))

  local pattern_on = S.stamp ~= nil or _mod_pattern
  local draw_on    = not pattern_on and (S.tool == "draw" or _mod_draw or S.is_drawing)
  local select_on  = not pattern_on and not draw_on and S.tool ~= "paste"

  if toolModeButton(ctx, dl, "draw_tool_draw", (not compact) and "Draw" or nil, draw_on, "select", tw, TB, pencilIcon) then
    S.tool = "draw" ; S.stamp = nil ; S.stamp_drag.active = false
  end
  tip(ctx, "Draw (D, or hold Ctrl for one stroke): drag on the canvas to paint the curve freehand.\nStays active until Esc or a click on empty space")
  reaper.ImGui_SameLine(ctx, 0, gap)
  if toolModeButton(ctx, dl, "draw_tool_select", (not compact) and "Select" or nil, select_on, "select", tw, TB, arrowIcon) then
    S.tool = "select" ; S.stamp = nil ; S.stamp_drag.active = false
  end
  tip(ctx, "Select (S, or Esc from another tool): click or drag points and segments, drag on empty space for a rectangle,\ndouble-click to add a point, Alt+drag to curve a segment")
  reaper.ImGui_SameLine(ctx, 0, gap)
  if toolModeButton(ctx, dl, "draw_tool_pattern", (not compact) and "Pattern" or nil, pattern_on, "select", tw, TB, waveIcon) then
    S.stamp = S.stamp or S.last_stamp or Cfg.SHAPES[1]
    if S.tool == "paste" then S.tool = "select" end   -- one mode at a time
  end
  tip(ctx, "Pattern (P): stamp the chosen waveform. Click a grid column, drag over several,\ndouble-click for the whole curve. Mouse wheel = cycles, Alt held = other distribution.\nCtrl+Shift held = Pattern for one stamp. Stays active until Esc or a click on empty space")

  -- Snap + grid, flush right.
  reaper.ImGui_SameLine(ctx, 0, 0)
  reaper.ImGui_SetCursorScreenPos(ctx, row_x + math.max(0, full_w - right_w), row_y)
  if viButton(ctx, "draw_snap", "Snap", S.snap, snap_w, TB) then S.snap = not S.snap end
  tip(ctx, "Snap (G): points, moves and free draw on the grid (X and Y)")
  reaper.ImGui_SameLine(ctx, 0, sep)
  labelText(ctx, dl, x_lbl, TB)
  reaper.ImGui_SameLine(ctx, 0, 4)
  S.grid_x = gridCount(ctx, "x", S.grid_x, Cfg.GRID_X_MAX, field_w, pm_w, TB, fh, "column")
  reaper.ImGui_SameLine(ctx, 0, sep)
  labelText(ctx, dl, "Y", TB)
  reaper.ImGui_SameLine(ctx, 0, 4)
  S.grid_y = gridCount(ctx, "y", S.grid_y, Cfg.GRID_Y_MAX, field_w, pm_w, TB, fh, "row")
end

-- ── Block 5: TRANSFORM SELECTION ──────────────────────────────
-- Header with the counter pill, then one row: three inline knobs (arc +
-- caption + value box) separated by rules, Reset at the right. The three
-- values compose from one snapshot of the scope (S.xfBegin / S.xfApply):
-- moving one knob never resets the others. The snapshot and the values
-- reset together when the scope changes or the curve is edited elsewhere.
local function drawTransformBlock(ctx, dl, scope)
  -- No whole-curve fallback: without a canvas selection the knobs are
  -- disabled (Ctrl+A selects every point to transform the whole curve).
  local has_sel = scope.kind == "sel"
  local pill, bg, fg
  local head_w = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  if has_sel then
    pill = string.format("%d point%s · %d segment%s",
      scope.n_pts, scope.n_pts == 1 and "" or "s", scope.n_scope_segs, scope.n_scope_segs == 1 and "" or "s")
    -- Narrow window: the short counter when the full one runs past the edge.
    local need = reaper.ImGui_CalcTextSize(ctx, "TRANSFORM SELECTION") + reaper.ImGui_CalcTextSize(ctx, pill) + 34
    if need > head_w then pill = string.format("%d pts · %d segs", scope.n_pts, scope.n_scope_segs) end
    bg, fg = T.hx(VI_BG, 0.85), T.hx(T.C_TXT_PRI, 0.95)
  else
    pill = "nothing selected"
    bg, fg = T.hx(T.C_BG_PANEL2), T.hx(T.C_CFG_BASE, 0.60)
  end
  sectionHead(ctx, dl, "TRANSFORM SELECTION", pill, bg, fg)

  -- Span only: a phase rotation re-derives the selection (counts change) and
  -- must not restart the session, or every turn would compound.
  local sig = string.format("%s:%.4f:%.4f", scope.kind, scope.lo, scope.hi)
  if _xf.sig ~= sig or _xf.gen ~= S.edit_gen then
    _xf.sig, _xf.gen, _xf.base = sig, S.edit_gen, nil
    _xf.amp, _xf.ofs, _xf.phs = 1.0, 0.0, 0.0
  end

  local fh     = reaper.ImGui_GetTextLineHeight(ctx)
  local avw    = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local RW     = avw < 420 and 46 or 60               -- Reset button width
  local KO     = { inline = true, box_w = 48 }
  local row_h  = math.max(Widgets.KNOB_D, fh * 2 + 4)
  local row_x, row_y = reaper.ImGui_GetCursorScreenPos(ctx)
  local zone_w = avw - RW - 10
  local slot_w = math.floor(zone_w / 3)
  local span   = scope.hi - scope.lo
  local n_pts  = 0
  for _ in pairs(scope.pts) do n_pts = n_pts + 1 end

  -- Re-applies the session from the base snapshot (taken on first touch).
  local function apply()
    if not _xf.base then
      S.pushUndo()
      _xf.base = S.xfBegin(scope)
    end
    S.xfApply(_xf.base, _xf.amp, _xf.ofs, _xf.phs)
    _xf.gen = S.edit_gen
  end

  -- Draws knob i in its slot and re-applies the session when its value changed.
  local function knob(i, key, id, label, vmin, vmax, neutral, disabled, tip_text)
    local kw = Widgets.knobInlineWidth(ctx, label, KO)
    local kx = row_x + (i - 1) * slot_w + math.floor((slot_w - kw) * 0.5)
    reaper.ImGui_SetCursorScreenPos(ctx, kx, row_y)
    local nv = Widgets.drawKnob(ctx, id, label, _xf[key], vmin, vmax, "%.2f", disabled, neutral, KO)
    tipRect(ctx, "k_" .. key, kx, row_y, kx + kw, row_y + row_h, tip_text)
    if not disabled and type(nv) == "number" and math.abs(nv - _xf[key]) > 1e-9 then
      _xf[key] = nv
      apply()
      Logger.ok(string.format("%s %.2f", label, nv))
    end
    if i > 1 then vRule(dl, row_x + (i - 1) * slot_w, row_y + 2, row_y + row_h - 2) end
  end

  local need_sel = has_sel and "" or ("\nSelect points or segments on the canvas first (Ctrl+A: all)")
  -- "Amp" when "Amplitude" makes the knob wider than its slot.
  local amp_lbl = (Widgets.knobInlineWidth(ctx, "Amplitude", KO) <= slot_w) and "Amplitude" or "Amp"
  knob(1, "amp", "draw_amp", amp_lbl, -2.0, 2.0, 1.0, not has_sel or n_pts == 0,
    "Amplitude: scale the selected values around the centre, negative values flip them (double-click: 1.00)" .. need_sel)
  knob(2, "ofs", "draw_ofs", "Offset",   -0.5, 0.5, 0.0, not has_sel or n_pts == 0,
    "Shift the selected values (double-click: 0.00)" .. need_sel)
  knob(3, "phs", "draw_phs", "Phase",    -1.0, 1.0, 0.0, not has_sel or span < EPS_TN,
    "Rotate the selected span in time, wrapping around (double-click: 0.00)" .. need_sel)

  -- Reset: back to the snapshot the knobs started from.
  local touched = has_sel and _xf.base ~= nil
  reaper.ImGui_SetCursorScreenPos(ctx, row_x + avw - RW, row_y + math.floor((row_h - Cfg.ROW_H) * 0.5))
  if toolButton(ctx, "draw_xf_reset", "Reset", RW, Cfg.ROW_H, touched) then
    _xf.amp, _xf.ofs, _xf.phs = 1.0, 0.0, 0.0
    apply()
    Logger.ok("Transform reset")
  end
  tip(ctx, "Reset Amplitude, Offset and Phase (the selection goes back to where the knobs started)")

  reaper.ImGui_SetCursorScreenPos(ctx, row_x, row_y + row_h)
  reaper.ImGui_Dummy(ctx, 1, 1)
end

-- ── Block 6: SEGMENT INTERPOLATION ────────────────────────────
-- One row: six shapes (no captions, tooltips only) on the left, then RND,
-- and a narrow Tension slider on the right ("Tension" above the track, the
-- value under it, like the sliders of the other tools); the buttons are
-- centred on the track. When the buttons would get too narrow the slider
-- goes under them. A shape is highlighted (violet) only when every
-- segment in scope has it, so turning Phase (which changes which segment
-- comes first) never makes the highlight jump; mixed shapes highlight
-- nothing. Tension is enabled when they are all bezier. Unlike the knobs,
-- the row never falls back on the whole curve: it is disabled until points
-- or segments are selected on the canvas.
local function drawInterpBlock(ctx, dl, scope)
  sectionHead(ctx, dl, "SEGMENT INTERPOLATION")
  local first, uniform, n_segs = nil, true, 0
  if scope.kind == "sel" then
    for si in pairs(scope.segs) do
      if S.segs[si] then
        n_segs = n_segs + 1
        if not first or si < first then first = si end
      end
    end
    local sh0
    for si in pairs(scope.segs) do
      local sg = S.segs[si]
      if sg then
        sh0 = sh0 or (sg.shape or 0)
        if (sg.shape or 0) ~= sh0 then uniform = false end
      end
    end
  end
  local ref       = first and S.segs[first] or nil
  local enabled   = ref ~= nil
  local cur_shape = (ref and uniform) and (ref.shape or 0) or -1
  local cur_ten   = (cur_shape == 5) and (ref.tension or 0.0) or 0.0

  local fh     = reaper.ImGui_GetTextLineHeight(ctx)
  local avw    = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local row_x, row_y = reaper.ImGui_GetCursorScreenPos(ctx)
  local SH     = 16                                  -- track height
  local GAP    = 3                                   -- between buttons
  local SEP    = 14                                  -- buttons | slider
  local sl_w   = math.max(90, math.min(140, math.floor(avw * 0.27)))
  local sl_h   = fh + SH + fh - 2                    -- caption + track + value
  -- Inline while the seven buttons keep at least their height in width.
  local inline = math.floor((avw - sl_w - SEP - GAP * 6) / 7) >= Cfg.ROW_H
  local left_w = inline and (avw - sl_w - SEP) or avw
  local sl_x   = inline and (row_x + left_w + SEP) or (row_x + math.floor((avw - sl_w) * 0.5))
  local sl_y   = inline and row_y or (row_y + Cfg.ROW_H + 4)
  local row_h  = inline and sl_h or Cfg.ROW_H
  -- Inline, the buttons are centred on the track.
  local btn_y  = inline and (row_y + fh + math.floor((SH - Cfg.ROW_H) * 0.5)) or row_y

  -- Shapes, then RND (an action, never highlighted); no captions.
  local need_sel = "\nSelect points or segments on the canvas first"
  local items = {}
  for _, pr in ipairs(Cfg.CURVE_PRESETS) do
    items[#items + 1] = {
      id = pr.shape, draw = curveIconFn(pr.shape),
      tip = enabled and pr.tip or (pr.tip .. need_sel),
    }
  end
  local rnd_tip = "Random: every selected segment gets a different interpolation at each click"
  items[#items + 1] = {
    id = "rnd", draw = textIconFn("RND", "Rnd"),
    tip = enabled and rnd_tip or (rnd_tip .. need_sel),
  }
  reaper.ImGui_SetCursorScreenPos(ctx, row_x, btn_y)
  local clicked = drawIconRow(ctx, dl, items, "select", cur_shape, left_w, Cfg.ROW_H, GAP, "##cv", not enabled)
  if clicked == "rnd" and enabled then
    S.pushUndo()
    S.randomizeSegShapes(scope.segs)
    Logger.ok(string.format("Random interpolation on %d segment%s", n_segs, n_segs == 1 and "" or "s"))
  elseif clicked and enabled then
    S.pushUndo()
    S.setSegShape(scope.segs, clicked)
  end
  -- Tension (bezier only): the shared slider, "Tension" above the track and
  -- the value under it; no min / max labels at this width.
  if inline then vRule(dl, row_x + left_w + math.floor(SEP * 0.5), row_y + 2, row_y + row_h - 2) end
  local ten_on = enabled and cur_shape == 5
  reaper.ImGui_SetCursorScreenPos(ctx, sl_x, sl_y)
  -- anchor_sx keeps the track under its caption.
  local nv, act = Slider.drawFloat(ctx, "draw_ten", "Tension", cur_ten, -1.0, 1.0, "%.2f", sl_w,
    not ten_on, 0.0, { sld_h = SH, gap = 0, min_label = "", max_label = "",
                       return_active = true, anchor_sx = sl_x })
  if ten_on then
    local changed = type(nv) == "number" and math.abs(nv - cur_ten) > 1e-9
    if (act and not _ten.prev) or (changed and not act) then S.pushUndo() end
    if act or changed then S.setSegTension(scope.segs, nv) end
    _ten.prev = act and true or false
  else
    _ten.prev = false
  end
  local _, y_sl = reaper.ImGui_GetCursorScreenPos(ctx)
  reaper.ImGui_SetCursorScreenPos(ctx, row_x, math.max(y_sl, row_y + row_h))
  reaper.ImGui_Dummy(ctx, 1, 1)
end

-- ── Block 7: INSERT PATTERN ───────────────────────────────────
-- Two rows of five waveforms with captions on the left (violet = the waveform
-- in use) and, at every width, one column on their right: the Distribution
-- toggle of the cycles over the stamped range, then the cycle count under
-- it, each under its caption. The block only responds in Pattern mode
-- (Pattern button, P or Ctrl+Shift held); outside it every control is
-- dimmed, the last waveform still shown. Distribution also responds while
-- pasting (it spreads the copies the same way). The cycle field flashes when
-- the mouse wheel changes it on the canvas.
local function drawPatternBlock(ctx, dl)
  sectionHead(ctx, dl, "INSERT PATTERN")
  -- Drawn before the canvas: read the armed stamp now (the canvas computes
  -- _stamp later in the frame), with the Ctrl+Shift state of the last frame.
  local eff = S.stamp or (_mod_pattern and (S.last_stamp or Cfg.SHAPES[1])) or nil
  local off = eff == nil
  local dist_off = off and S.tool ~= "paste"
  local fh  = reaper.ImGui_GetTextLineHeight(ctx)
  local RH  = Cfg.ROW_H
  local avw = select(1, reaper.ImGui_GetContentRegionAvail(ctx))
  local row_x, row_y = reaper.ImGui_GetCursorScreenPos(ctx)
  local row_h = fh + 3 + RH
  local need_mode = "\nEnter Pattern mode first: Pattern button, P, or hold Ctrl+Shift"
  local function capCol(dim) return dim and T.hx(T.C_DISABLED, 0.80) or T.hx(T.C_CFG_BASE, 0.70) end

  -- Right column (Distribution over Cycles), the waveforms take the rest.
  local SEP   = 18
  local col_w = math.max(128, math.min(220, math.floor(avw * 0.34)))
  local pat_w = avw - col_w - SEP
  local col_x = row_x + pat_w + SEP
  local items  = {}
  for _, name in ipairs(Cfg.SHAPES) do
    local what = Cfg.SHAPE_TIPS[name] and (" (" .. Cfg.SHAPE_TIPS[name] .. ")") or ""
    local t = (Cfg.SHAPE_LABELS[name] or name) .. what
         .. (S.snap and ": click a grid column to stamp it, drag over several columns, double-click for the whole curve."
                     or ": drag over the range to stamp, double-click for the whole curve.")
         .. "\nThe inserted span is selected; the tool stays active until Esc or a click on empty space"
    items[#items + 1] = {
      id = name, draw = waveIconFn(name), label = Cfg.SHAPE_LABELS[name] or name, short = Cfg.SHAPE_SHORT[name],
      tip = off and (t .. need_mode) or t,
    }
  end
  -- Waveforms on rows of Cfg.SHAPES_PER_ROW buttons (prefix per row keeps
  -- the button IDs unique).
  local clicked
  local per = Cfg.SHAPES_PER_ROW
  for r0 = 1, #items, per do
    local row_items = {}
    for k = r0, math.min(#items, r0 + per - 1) do row_items[#row_items + 1] = items[k] end
    local prefix = (r0 == 1) and "##wv" or ("##wv" .. r0 .. "_")
    clicked = drawIconRow(ctx, dl, row_items, "select", eff or S.last_stamp, pat_w, RH, 4, prefix, off) or clicked
  end
  local n_rows = math.ceil(#items / per)
  local rows_h = n_rows * row_h + (n_rows - 1) * 4
  if clicked and clicked ~= eff then
    -- Pattern mode: switch the waveform. Ctrl+Shift held: only change the
    -- waveform it uses, the mode stays temporary.
    S.last_stamp = clicked
    if S.stamp then S.stamp = clicked end
    S.stamp_drag.active = false
  end
  vRule(dl, row_x + pat_w + math.floor(SEP * 0.5), row_y + 2, row_y + rows_h - 2)

  -- Distribution: the shared two-state Toggle of the other tools (violet
  -- pill), showing the one in effect (Alt held flips it); short labels when
  -- the full ones do not fit their half.
  reaper.ImGui_DrawList_AddText(dl, col_x, row_y, capCol(dist_off), "Distribution")
  local d_a, d_b = Cfg.DISTRIBUTIONS[1], Cfg.DISTRIBUTIONS[2]   -- "fixed", "grid"
  local tg_y = row_y + fh + 3
  local half = math.floor((col_w - 2) / 2)
  reaper.ImGui_SetCursorScreenPos(ctx, col_x, tg_y)
  if Toggle.draw(ctx, "draw_dist", col_w, RH,
       fitText(ctx, d_a.label, d_a.short, half - 10), fitText(ctx, d_b.label, d_b.short, half - 10),
       effectiveMode() == d_a.id, { disabled = dist_off }) then
    S.cycle_mode = (S.cycle_mode == d_a.id) and d_b.id or d_a.id
  end
  -- One tooltip per half.
  for k, d in ipairs({ d_a, d_b }) do
    local t  = d.tip .. "\nR toggles, Alt held while stamping or pasting uses the other one"
    local x0 = col_x + (k - 1) * (half + 2)
    tipRect(ctx, "draw_dist_" .. d.id, x0, tg_y, x0 + half, tg_y + RH, dist_off and (t .. need_mode) or t)
  end

  -- Cycles, under Distribution: field + − / + over the column width.
  local cyc_y  = row_y + row_h + 4
  local fld_w  = col_w - (4 + 22 + 3 + 22)
  reaper.ImGui_DrawList_AddText(dl, col_x, cyc_y, capCol(off), "Cycles")
  reaper.ImGui_SetCursorScreenPos(ctx, col_x, cyc_y + fh + 3)
  if off then reaper.ImGui_BeginDisabled(ctx, true) end
  Widgets.pushComboStyle(ctx)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FramePadding(), 4, math.max(1, math.floor((RH - fh) * 0.5)))
  reaper.ImGui_SetNextItemWidth(ctx, fld_w)
  local ch, nc = reaper.ImGui_DragInt(ctx, "##draw_cycles", S.cycles, 0.1, 1, Cfg.CYCLES_MAX, "%d")
  if ch and nc and not off then S.cycles = math.max(1, math.min(Cfg.CYCLES_MAX, nc)) end
  reaper.ImGui_PopStyleVar(ctx)
  Widgets.popComboStyle(ctx)
  if off then reaper.ImGui_EndDisabled(ctx) end
  flashRect(ctx, dl, _cyc_flash_t)
  tip(ctx, "Cycles: drag, Ctrl+click to type, or mouse wheel on the canvas while the pattern tool is armed"
    .. (off and need_mode or ""))
  reaper.ImGui_SameLine(ctx, 0, 4)
  if toolButton(ctx, "draw_cyc_dec", "−", 22, RH, not off and S.cycles > 1) then nudgeCycles(-1) end
  reaper.ImGui_SameLine(ctx, 0, 3)
  if toolButton(ctx, "draw_cyc_inc", "+", 22, RH, not off and S.cycles < Cfg.CYCLES_MAX) then nudgeCycles(1) end

  reaper.ImGui_SetCursorScreenPos(ctx, row_x, math.max(cyc_y + fh + 3 + RH, row_y + rows_h))
  reaper.ImGui_Dummy(ctx, 1, 1)
end

-- ── Row 8: apply ──────────────────────────────────────────────
-- The shared insert panel (razor edits and take-lane popups included),
-- full width, extended with DRAW's own
-- target: the span of the selected envelope points, used only when the
-- shared rule (razor > time selection) finds nothing (see writeMode). Every
-- range is written with the envelope outside it preserved.
local function drawApplyRow(ctx, dl, ctx_info)
  local mode = writeMode(ctx_info)
  local ci = {}
  for k, v in pairs(ctx_info) do ci[k] = v end
  ci.force_pts = (mode == "points")
  Widgets.drawInsertPanel(ctx, dl, ci,
    function()
      local pts = S.getPtsWithShape()
      if mode == "points" then DRAWWrite.applyToSelectedPoints(pts)
      else                     DRAWWrite.insertEnvelope(pts) end
      _sel_cache.t, _pts_cache.t = -1, -1
    end,
    function()
      DRAWWrite.insertAutomationItem(S.getPtsWithShape())
      _sel_cache.t, _pts_cache.t = -1, -1
    end,
    #S.pts >= 2)
end

-- ── Leaving a mode by clicking on empty space ────────────────
-- Draw, Pattern and Paste stay active after use; a left click on the panel
-- where there is nothing to interact with (background, captions, gaps
-- between controls) brings back Select (Esc does too, but REAPER often takes
-- the key away). A click on any control (buttons such as Clear drawing,
-- knobs, sliders, the INSERT PATTERN block) or on the canvas, margins
-- included, keeps the mode. Called at the end of drawUI, once every item of
-- the frame exists: an item hovered or activated by the press is a control.
local function leaveModeOnEmptyClick(ctx)
  if not (S.stamp or S.tool ~= "select") or S.is_drawing then return end
  if not reaper.ImGui_IsMouseClicked(ctx, 0) then return end
  if reaper.ImGui_IsAnyItemHovered(ctx) or reaper.ImGui_IsAnyItemActive(ctx) then return end
  -- Default flags: false over a popup (the help) or outside the panel.
  if not reaper.ImGui_IsWindowHovered(ctx) then return end
  S.stamp, S.tool = nil, "select"
  S.stamp_drag.active = false
  S.paste_drag.active = false
end

-- ── Main UI entry point ───────────────────────────────────────
function M.drawUI(ctx)
  local dl       = reaper.ImGui_GetWindowDrawList(ctx)
  local ctx_info = ReaperUtils.getContextInfo()
  -- Selected automation items as AI-button target (replaced in place), as in RAND.
  ctx_info.ai_targets = EnvWriter.pickAITargets(EnvWriter.getSelectedAITargets(),
    ctx_info.razor_count ~= nil)

  if SLK_HUB_IN_USE then reaper.ImGui_Dummy(ctx, 1, 4) end

  drawHistoryRow(ctx, dl)
  drawImportRow(ctx, dl)
  drawToolsRow(ctx, dl)
  -- INSERT PATTERN sits right above the canvas it stamps into.
  drawPatternBlock(ctx, dl)

  -- The canvas takes what the window leaves after the blocks below it
  -- (their height was measured on the previous frame).
  local _, avail_h = reaper.ImGui_GetContentRegionAvail(ctx)
  local below      = _below_h or Cfg.BELOW_H_ESTIMATE
  local oh = math.floor(math.max(Cfg.CANVAS_MIN_H,
    math.min(Cfg.CANVAS_MAX_H, avail_h - below - Cfg.CANVAS_BOTTOM_PAD)))
  local _, y_canvas = reaper.ImGui_GetCursorScreenPos(ctx)
  drawCanvas(ctx, dl, oh)
  -- Copy / Paste, right under the curve they act on.
  drawCopyPasteRow(ctx, dl)

  local scope = S.scope()
  drawTransformBlock(ctx, dl, scope)
  drawInterpBlock(ctx, dl, scope)
  reaper.ImGui_Dummy(ctx, 1, 4)
  drawApplyRow(ctx, dl, ctx_info)
  drawTargetRow(ctx, dl, ctx_info)
  reaper.ImGui_Dummy(ctx, 1, 1)
  Widgets.drawStatusBar(ctx, dl)

  -- Everything except the canvas button itself, the spacing and dummy right
  -- after it included (leaving them out made the content overflow by a pixel
  -- and brought up a useless scrollbar). y_end also holds the trailing item
  -- spacing, which the content does not occupy: that much slack remains.
  local _, y_end = reaper.ImGui_GetCursorScreenPos(ctx)
  _below_h = math.max(0, y_end - y_canvas - oh)

  -- A click on empty space leaves Draw / Pattern / Paste (every item exists now).
  leaveModeOnEmptyClick(ctx)

  -- Keyboard for the next frame: while the mouse is over the focused panel,
  -- its shortcuts must reach it instead of REAPER's global actions (S would
  -- split items, Del delete envelope points, Ctrl+Z undo the project).
  _kb_captured = panelHasKeyboard(ctx)
  if _kb_captured then reaper.ImGui_SetNextFrameWantCaptureKeyboard(ctx, true) end
end

return M
