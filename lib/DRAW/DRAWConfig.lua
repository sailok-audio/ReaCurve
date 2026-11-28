-- ============================================================
--   DRAWConfig.lua
--   Constants for the DRAW tool.
-- ============================================================

local M = {}

-- ── Window dimensions ─────────────────────────────────────────
M.WIN_W     = 600
M.WIN_H     = 920
M.WIN_MIN_W = 360
M.WIN_MIN_H = 840
M.WIN_MAX_W = 1200
M.WIN_MAX_H = 1600

-- ── Layout ────────────────────────────────────────────────────
-- The canvas takes the height the window leaves after the fixed blocks
-- below it (measured every frame); BELOW_H_ESTIMATE is used on the first frame.
M.CANVAS_MIN_H      = 230
M.CANVAS_MAX_H      = 1000
M.CANVAS_BOTTOM_PAD = 2
M.BELOW_H_ESTIMATE  = 380
-- Height of the toolbar / target row controls.
M.TOOLBAR_H = 26
-- Height of the icon rows (interpolation, pattern).
M.ROW_H     = 26
-- Hover delay before a tooltip appears on DrawList widgets (seconds).
M.TIP_DELAY = 0.40

-- ── Grid ──────────────────────────────────────────────────────
M.DEFAULT_GRID_X = 8
M.DEFAULT_GRID_Y = 4
M.GRID_X_MAX     = 64
M.GRID_Y_MAX     = 32

-- ── Interaction ───────────────────────────────────────────────
M.PT_HIT_R     = 8      -- hit radius for point selection (px)
M.SEG_HIT_R    = 8      -- max distance from the drawn curve to hover a segment (px)
M.CURVE_HIT_R  = 7      -- hit radius for the curvature diamond (px)
M.HANDLE_R     = 5      -- half-size of the curvature diamond (px), smaller than a point
M.TENSION_DRAG_PX = 200 -- vertical mouse travel (px) for the whole -1 .. 1 tension range
-- Inner margins of the plot inside the canvas. The canvas (click area) is
-- larger than the plot: the curve stays inside 0 – 100 % but a rectangle
-- selection can start above / below it and edge points stay easy to grab.
M.CANVAS_PAD_X = 12   -- right margin
M.CANVAS_PAD_L = 38   -- left margin: the 0 / 50 / 100 % labels sit in it
M.CANVAS_PAD_Y = 40
M.ANCHOR_GAP   = 0.0005 -- min tn distance kept between an anchor and an interior pt

-- ── Undo ──────────────────────────────────────────────────────
M.UNDO_MAX = 40

-- ── Capture / reduction ───────────────────────────────────────
-- Captured sources with more points than this are re-fitted from samples.
M.CAPTURE_MAX_PTS = 96
-- Samples taken across a captured range before fitting.
M.CAPTURE_SAMPLES = 512
-- shapeFit error tolerance (normalized value units) used on capture.
M.CAPTURE_FIT_TOL = 0.01

-- ── Pre-built shape names (pattern buttons) ──────────────────
-- Names are the Engine.generateShape() ids; LABELS are the button captions.
-- Two rows of five buttons in INSERT PATTERN.
M.SHAPES       = { "Sine", "Triangle", "Square", "Saw Up", "Saw Down",
                   "Pump", "Stairs", "Trapezoid", "Half Sine", "Damped Sine" }
M.SHAPES_PER_ROW = 5
M.SHAPE_LABELS = { ["Sine"] = "Sine", ["Triangle"] = "Triangle", ["Square"] = "Square",
                   ["Saw Up"] = "Saw up", ["Saw Down"] = "Saw down",
                   ["Pump"] = "Pump", ["Stairs"] = "Stairs", ["Trapezoid"] = "Trapezoid",
                   ["Half Sine"] = "Half sine", ["Damped Sine"] = "Damped" }
-- Captions used when the full one does not fit under its button (narrow window).
M.SHAPE_SHORT  = { ["Sine"] = "Sine", ["Triangle"] = "Tri", ["Square"] = "Sqr",
                   ["Saw Up"] = "Up", ["Saw Down"] = "Down",
                   ["Pump"] = "Pump", ["Stairs"] = "Steps", ["Trapezoid"] = "Trap",
                   ["Half Sine"] = "Arch", ["Damped Sine"] = "Damp" }
-- What each waveform does (tooltips).
M.SHAPE_TIPS   = {
  ["Pump"]        = "Sidechain pump: fast drop, slow recovery",
  ["Stairs"]      = "Four rising steps per cycle",
  ["Trapezoid"]   = "Rise, hold, fall, hold",
  ["Half Sine"]   = "Arches from the bottom",
  ["Damped Sine"] = "Sine fading out over the stamped range (Cycles = number of oscillations)",
}
M.CYCLES_MAX   = 64
-- Pattern distribution: "fixed" = M.cycles stretched over the stamped span,
-- "grid" = M.cycles repeated in every grid column of the span.
M.DISTRIBUTIONS = {
  { id = "fixed", label = "Stretch over range", short = "Stretch",  tip = "N cycles stretched over the stamped range" },
  { id = "grid",  label = "Repeat per column",  short = "Per col.", tip = "N cycles in every grid column of the range" },
}

-- ── Segment interpolation buttons ─────────────────────────────
-- Each entry: {label, short (narrow windows), shape (0-5), tip}. The bezier tension comes from the
-- Tension slider next to the row (enabled for shape 5 only).
-- RND button: bezier segments get a random tension within ± this value.
M.RANDOM_TENSION_MAX = 0.8
M.CURVE_PRESETS = {
  { label = "Linear",   short = "Lin",  shape = 0, tip = "Linear" },
  { label = "Step",     short = "Step", shape = 1, tip = "Step: hold the value, then jump" },
  { label = "S-curve",  short = "S",    shape = 2, tip = "S-curve: slow start / slow end" },
  { label = "Ease out", short = "Out",  shape = 3, tip = "Ease out: fast start, slow end" },
  { label = "Ease in",  short = "In",   shape = 4, tip = "Ease in: slow start, fast end" },
  { label = "Bezier",   short = "Bz",   shape = 5, tip = "Bezier: curvature set by the Tension slider (or Alt+drag on the canvas)" },
}

-- ── Free-draw smoothing ───────────────────────────────────────
-- Fixed smoothing (no slider): RDP tolerance in normalized units, drawn
-- segments are bezier (tension 0) so the curve flows through the points.
M.DRAW_RDP_TOL = 0.04

return M
