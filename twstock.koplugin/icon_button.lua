--[[--
Crisp Native E-Ink Vector Icon Button Widget for KOReader (v2.2.0).

Draws high-DPI anti-jagged vector icons directly onto KOReader's Blitbuffer so icons
render identically and razor-sharp on Kindle 2022, Kindle Scribe, Colorsoft, and
Android KOReader with zero font-glyph or SVG-name compatibility risk:
- "refresh": Thick clockwise circular arrow matching Fig8.jpg
- "pencil":  Clean 45-degree pencil icon for Edit mode
- "return":  Clean curved Return / Back arrow icon (replacing "✕ 關閉")
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")

local Screen = Device.screen

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Paint a filled circle (brush stamp) for smooth thick vector strokes.
local function paintDisc(bb, cx, cy, r, color, bx, by, bw, bh)
    local ir = math.max(1, math.floor(r + 0.5))
    local icx = math.floor(cx + 0.5)
    local icy = math.floor(cy + 0.5)
    local r2 = r * r
    local min_x, max_x = bx, bx + bw - 1
    local min_y, max_y = by, by + bh - 1
    for dy = -ir, ir do
        local py = icy + dy
        if py >= min_y and py <= max_y then
            local rem = r2 - dy * dy
            if rem >= 0 then
                local span = math.floor(math.sqrt(rem) + 0.5)
                local x0 = clamp(icx - span, min_x, max_x)
                local x1 = clamp(icx + span, min_x, max_x)
                if x1 >= x0 then
                    bb:paintRect(x0, py, x1 - x0 + 1, 1, color)
                end
            end
        end
    end
end

--- Paint a smooth thick line segment using disc stamps.
local function paintThickLine(bb, x0, y0, x1, y1, radius, color, bx, by, bw, bh)
    local dx = x1 - x0
    local dy = y1 - y0
    local dist = math.sqrt(dx * dx + dy * dy)
    local steps = math.max(1, math.ceil(dist * 1.5))
    for i = 0, steps do
        local t = i / steps
        paintDisc(bb, x0 + dx * t, y0 + dy * t, radius, color, bx, by, bw, bh)
    end
end

--- Paint a solid filled triangle using horizontal scanlines.
local function paintFilledTriangle(bb, x1, y1, x2, y2, x3, y3, color, bx, by, bw, bh)
    local min_y = math.max(by, math.floor(math.min(y1, y2, y3)))
    local max_y = math.min(by + bh - 1, math.ceil(math.max(y1, y2, y3)))
    local min_x = bx
    local max_x = bx + bw - 1

    local edges = {
        { x1, y1, x2, y2 },
        { x2, y2, x3, y3 },
        { x3, y3, x1, y1 },
    }
    for py = min_y, max_y do
        local xs = {}
        local sy = py + 0.5
        for _, e in ipairs(edges) do
            local ax, ay, bx_, by_ = e[1], e[2], e[3], e[4]
            if (ay <= sy and by_ > sy) or (by_ <= sy and ay > sy) then
                local t = (sy - ay) / (by_ - ay)
                xs[#xs + 1] = ax + t * (bx_ - ax)
            end
        end
        if #xs >= 2 then
            table.sort(xs)
            local lx = clamp(math.floor(xs[1] + 0.5), min_x, max_x)
            local rx = clamp(math.floor(xs[#xs] + 0.5), min_x, max_x)
            if rx >= lx then
                bb:paintRect(lx, py, rx - lx + 1, 1, color)
            end
        end
    end
end

local VectorIcon = Widget:extend{
    icon_name = "refresh", -- "refresh" | "pencil" | "return"
    size = nil,
    fgcolor = Blitbuffer.COLOR_BLACK,
    bgcolor = Blitbuffer.COLOR_WHITE,
}

-- Module-level Blitbuffer sprite cache for vector icons (1 C blitFrom instead of ~1,280 paintRect calls!)
local ICON_SPRITE_CACHE = {}
local ICON_SPRITE_ORDER = {}
local ICON_SPRITE_MAX = 24

local function clearIconSpriteCache()
    for _, key in ipairs(ICON_SPRITE_ORDER) do
        local sp = ICON_SPRITE_CACHE[key]
        if sp and sp.free then
            pcall(sp.free, sp)
        end
    end
    ICON_SPRITE_CACHE = {}
    ICON_SPRITE_ORDER = {}
end

local function renderVectorIconRaw(icon_name, bb, x, y, s, fg, bg)
    if icon_name == "refresh" then
        -- Exact Fig8.jpg clockwise circular refresh arrow
        local cx = x + s * 0.48
        local cy = y + s * 0.52
        local r = s * 0.34
        local stroke_r = math.max(1.2, s * 0.085)

        -- Draw ~285 deg clockwise arc: from ~35 deg around bottom -> left -> top -> upper-right (-40 deg)
        local a_start = math.rad(35)
        local a_end = math.rad(320)
        local steps = math.max(28, math.min(64, math.floor(s * 1.1)))
        for i = 0, steps do
            local ang = a_start + (a_end - a_start) * (i / steps)
            local px = cx + math.cos(ang) * r
            local py = cy + math.sin(ang) * r
            paintDisc(bb, px, py, stroke_r, fg, x, y, s, s)
        end

        -- Bold triangular arrowhead at upper-right tip pointing clockwise
        local tip_x = cx + math.cos(a_end) * (r + s * 0.02)
        local tip_y = cy + math.sin(a_end) * (r + s * 0.02)
        local p1x = tip_x + s * 0.14
        local p1y = tip_y - s * 0.12
        local p2x = tip_x + s * 0.14
        local p2y = tip_y + s * 0.18
        local p3x = tip_x - s * 0.15
        local p3y = tip_y + s * 0.14
        paintFilledTriangle(bb, p1x, p1y, p2x, p2y, p3x, p3y, fg, x, y, s, s)

    elseif icon_name == "pencil" then
        -- Crisp diagonal pencil icon (45 deg): eraser at top-right, nib at bottom-left
        local thick = math.max(1.8, s * 0.115)
        local sx0, sy0 = x + s * 0.30, y + s * 0.70
        local sx1, sy1 = x + s * 0.74, y + s * 0.26
        paintThickLine(bb, sx0, sy0, sx1, sy1, thick, fg, x, y, s, s)

        -- Subtle separator groove between eraser cap & barrel
        local ex0, ey0 = x + s * 0.62, y + s * 0.24
        local ex1, ey1 = x + s * 0.76, y + s * 0.38
        paintThickLine(bb, ex0, ey0, ex1, ey1, math.max(1.0, s * 0.04), bg, x, y, s, s)

        -- Sharp triangular pencil tip at bottom-left
        local tip_x, tip_y = x + s * 0.13, y + s * 0.87
        local b1x, b1y = x + s * 0.22, y + s * 0.62
        local b2x, b2y = x + s * 0.38, y + s * 0.78
        paintFilledTriangle(bb, tip_x, tip_y, b1x, b1y, b2x, b2y, fg, x, y, s, s)

        -- Clean writing baseline under pencil
        local line_y = y + s * 0.88
        paintThickLine(bb, x + s * 0.42, line_y, x + s * 0.86, line_y, math.max(1.0, s * 0.045), fg, x, y, s, s)

    elseif icon_name == "return" then
        -- Crisp curved Return / Back icon
        local stroke_r = math.max(1.2, s * 0.085)
        local top_y = y + s * 0.35
        local bot_y = y + s * 0.74
        local mid_y = (top_y + bot_y) * 0.5
        local arc_r = (bot_y - top_y) * 0.5
        local arc_cx = x + s * 0.64

        paintThickLine(bb, x + s * 0.30, top_y, arc_cx, top_y, stroke_r, fg, x, y, s, s)

        local steps = math.max(16, math.min(32, math.floor(s * 0.6)))
        for i = 0, steps do
            local ang = math.rad(-90 + 180 * (i / steps))
            paintDisc(bb, arc_cx + math.cos(ang) * arc_r, mid_y + math.sin(ang) * arc_r, stroke_r, fg, x, y, s, s)
        end

        paintThickLine(bb, arc_cx, bot_y, x + s * 0.36, bot_y, stroke_r, fg, x, y, s, s)

        local tip_x = x + s * 0.12
        local base_x = x + s * 0.37
        local ah = s * 0.20
        paintFilledTriangle(bb, tip_x, top_y, base_x, top_y - ah, base_x, top_y + ah, fg, x, y, s, s)

    elseif icon_name == "search" then
        -- Crisp magnifying glass icon (circular lens + diagonal handle)
        local cx = x + s * 0.42
        local cy = y + s * 0.42
        local r = s * 0.26
        local stroke_r = math.max(1.2, s * 0.08)
        local steps = math.max(24, math.min(56, math.floor(s * 1.1)))
        for i = 0, steps do
            local ang = (2 * math.pi) * (i / steps)
            paintDisc(bb, cx + math.cos(ang) * r, cy + math.sin(ang) * r, stroke_r, fg, x, y, s, s)
        end
        local h_start = r * 0.72
        paintThickLine(bb, cx + h_start, cy + h_start, x + s * 0.85, y + s * 0.85, math.max(1.6, s * 0.10), fg, x, y, s, s)

    elseif icon_name == "undo" then
        -- Crisp counter-clockwise curved undo arrow icon
        local stroke_r = math.max(1.2, s * 0.085)
        local cx = x + s * 0.54
        local cy = y + s * 0.58
        local r = s * 0.30

        -- Draw arc from bottom-right (~55 deg) counter-clockwise over top to upper-left (~215 deg)
        local a_start = math.rad(55)
        local a_end = math.rad(-145)
        local steps = math.max(24, math.min(52, math.floor(s * 0.9)))
        for i = 0, steps do
            local ang = a_start + (a_end - a_start) * (i / steps)
            paintDisc(bb, cx + math.cos(ang) * r, cy + math.sin(ang) * r, stroke_r, fg, x, y, s, s)
        end

        -- Bold triangular arrowhead at upper-left pointing down-left
        local tip_x = cx + math.cos(a_end) * r - s * 0.09
        local tip_y = cy + math.sin(a_end) * r + s * 0.07
        local p1x = tip_x + s * 0.03
        local p1y = tip_y - s * 0.27
        local p2x = tip_x + s * 0.28
        local p2y = tip_y - s * 0.01
        paintFilledTriangle(bb, tip_x, tip_y, p1x, p1y, p2x, p2y, fg, x, y, s, s)
    end
end

function VectorIcon:init()
    self.size = self.size or Screen:scaleBySize(22)
    self.dimen = Geom:new{ w = self.size, h = self.size }
end

function VectorIcon:getSize()
    return Geom:new{ w = self.size, h = self.size }
end

function VectorIcon:paintTo(bb, x, y)
    local s = math.max(1, math.floor((self.size or 22) + 0.5))
    self.dimen.x = x
    self.dimen.y = y

    -- Skip off-screen paint cleanly
    if bb.getHeight and (y + s <= 0 or y >= bb:getHeight()) then
        return
    end

    local fg = self.fgcolor or Blitbuffer.COLOR_BLACK
    local bg = self.bgcolor or Blitbuffer.COLOR_WHITE

    -- Fast Blitbuffer sprite cache path (zero vector recomputation across repaints)
    if Blitbuffer.new and bb.blitFrom and bb.getType then
        local ok_t, bb_type = pcall(bb.getType, bb)
        if ok_t and bb_type ~= nil then
            local key = string.format("%s:%d:%s:%s:%s", tostring(self.icon_name), s, tostring(fg), tostring(bg), tostring(bb_type))
            local sprite = ICON_SPRITE_CACHE[key]
            if not sprite then
                local ok_new, new_bb = pcall(Blitbuffer.new, s, s, bb_type)
                if ok_new and new_bb then
                    new_bb:paintRect(0, 0, s, s, bg)
                    renderVectorIconRaw(self.icon_name, new_bb, 0, 0, s, fg, bg)
                    if #ICON_SPRITE_ORDER >= ICON_SPRITE_MAX then
                        local oldest = table.remove(ICON_SPRITE_ORDER, 1)
                        local old_sp = oldest and ICON_SPRITE_CACHE[oldest]
                        if old_sp and old_sp.free then
                            pcall(old_sp.free, old_sp)
                        end
                        if oldest then ICON_SPRITE_CACHE[oldest] = nil end
                    end
                    ICON_SPRITE_CACHE[key] = new_bb
                    ICON_SPRITE_ORDER[#ICON_SPRITE_ORDER + 1] = key
                    sprite = new_bb
                end
            end
            if sprite then
                bb:blitFrom(sprite, x, y, 0, 0, s, s)
                return
            end
        end
    end

    renderVectorIconRaw(self.icon_name, bb, x, y, s, fg, bg)
end

local IconButton = InputContainer:extend{
    icon_name = "refresh",
    icon_size = nil,
    preselect = false,
    bordersize = nil,
    radius = nil,
    padding_h = nil,
    padding_v = nil,
    show_parent = nil,
    callback = nil,
}

function IconButton:init()
    local icon_sz = self.icon_size or Screen:scaleBySize(22)
    local fg = self.preselect and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
    local bg = self.preselect and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE

    self.icon_widget = VectorIcon:new{
        icon_name = self.icon_name,
        size = icon_sz,
        fgcolor = fg,
        bgcolor = bg,
    }
    self.frame = FrameContainer:new{
        bordersize = self.bordersize or Size.border.default,
        radius = self.radius or Size.radius.window,
        color = Blitbuffer.COLOR_BLACK,
        background = bg,
        padding_left = self.padding_h or Screen:scaleBySize(10),
        padding_right = self.padding_h or Screen:scaleBySize(10),
        padding_top = self.padding_v or Screen:scaleBySize(5),
        padding_bottom = self.padding_v or Screen:scaleBySize(5),
        show_parent = self.show_parent,
        self.icon_widget,
    }
    self[1] = self.frame
    self.dimen = self.frame:getSize()
    self.ges_events = {
        TapIconButton = {
            GestureRange:new{
                ges = "tap",
                range = function()
                    return self.frame and self.frame.dimen or self.dimen
                end,
            },
        },
    }
end

function IconButton:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    if self.frame then
        self.frame:paintTo(bb, x, y)
    end
end

function IconButton:onTapIconButton()
    if self.callback then
        self.callback()
    end
    return true
end

IconButton.VectorIcon = VectorIcon
IconButton.clearCache = clearIconSpriteCache

return IconButton
