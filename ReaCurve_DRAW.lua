-- @description ReaCurve - DRAW (Envelope Painter)
-- @author sailok
-- @version 1.0.0
-- @about
--   Interactive envelope painter — draw shapes freely or by placing points,
--   adjust curvature per segment, fill with repeating shapes, then insert
--   as envelope points or an automation item.
--
--   Requires: ReaImGui extension, js_ReaScriptAPI
--   Optional: SWS/S&M extension (improves envelope range detection)
--   Install the "ReaCurve Suite" package to get all dependencies.
-- @link https://github.com/sailok-audio/ReaCurve

-- ============================================================
--   ReaCurve_DRAW.lua
--   Can be launched standalone or imported as a module in the Hub.
-- ============================================================

local script_name = "DRAW  —  Envelope Painter"
local DRAW_Tool   = {}

local _script_path = ({reaper.get_action_context()})[2]:match('^.+[/\\]'):gsub('\\', '/')
-- lib/RAND is needed because the shared Generator.lua (curve preview) requires RANDConfig.
package.path = _script_path .. "lib/DRAW/?.lua;"
            .. _script_path .. "lib/RAND/?.lua;"
            .. _script_path .. "lib/UI/?.lua;"
            .. _script_path .. "lib/CommonFunction/?.lua;"
            .. _script_path .. "lib/CommonFunction/UI/?.lua;"
            .. package.path

-- ── Dependency check (standalone only) ───────────────────────
if not SLK_HUB_IN_USE then
  local missing = {}
  if not reaper.ImGui_CreateContext then
    missing[#missing + 1] = "ReaImGui  (Extensions > ReaImGui)"
  end
  if not reaper.JS_ReaScriptAPI_Version then
    missing[#missing + 1] = "js_ReaScriptAPI  (Extensions > js_ReaScriptAPI)"
  end
  if #missing > 0 then
    reaper.MB(
      script_name .. " requires the following missing package(s):\n\n"
      .. table.concat(missing, "\n")
      .. "\n\nInstall them via ReaPack and restart REAPER.",
      "ReaCurve — Missing dependencies", 0)
    return
  end
end

local DRAWConfig = require("DRAWConfig")
local DRAWPanels = require("DRAWPanel")
local Logger     = require("Logger")

-- ── MAIN DRAW FUNCTION (called by Hub or Standalone) ──────────
function DRAW_Tool.drawUI(ctx)
  DRAWPanels.drawUI(ctx)
end

-- ── STANDALONE LOGIC ──────────────────────────────────────────
local function standalone_main()
  local ctx = reaper.ImGui_CreateContext(script_name)
  Logger.ok("DRAW: draw your envelope, then insert")

  local SW = require("StandaloneWindow")
  SW.run(ctx, script_name, {
    win_w         = DRAWConfig.WIN_W,
    win_h         = DRAWConfig.WIN_H,
    win_min_w     = DRAWConfig.WIN_MIN_W,
    win_min_h     = DRAWConfig.WIN_MIN_H,
    win_max_w     = DRAWConfig.WIN_MAX_W,
    win_max_h     = DRAWConfig.WIN_MAX_H,
    ext_state_key = "ReaCurve_DRAW",
  }, DRAW_Tool.drawUI, {
    child_id = "##draw_content",
    -- Drags on the panel (rectangle selection, knobs, sliders) must never
    -- move the window: only its title bar does.
    move_from_title_only = true,
  })
end

if not SLK_HUB_IN_USE then
  standalone_main()
end

return DRAW_Tool
