--[[--
Compact Native E-Ink Intraday Mini Sparkline Widget for Market Index Overview Cards.

Draws a crisp mini intraday line chart with dashed previous-close reference line
and terminal dot directly onto KOReader's Blitbuffer.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local TextWidget = require("ui/widget/textwidget")
local Widget = require("ui/widget/widget")

local Screen = Device.screen

local MiniChartWidget = Widget:extend{
    width = nil,
    height = nil,
    points = nil,      -- array of numeric close values
    prev_close = nil,  -- previous session close for dashed baseline
    change = nil,      -- daily change (>0 up, <0 down) for Colorsoft color
    bg_color = nil,    -- COLOR_WHITE when market open, COLOR_GRAY_E when off-hours/closed
}

function MiniChartWidget:init()
    self.width = self.width or Screen:scaleBySize(220)
    self.height = self.height or Screen:scaleBySize(56)
    self.dimen = Geom:new{ w = self.width, h = self.height }
end

function MiniChartWidget:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Fast run-length batched line drawing (cuts Blitbuffer FFI calls by 5x-10x on high-DPI Scribe).
local function drawLine(bb, x0, y0, x1, y1, color, thick, bx, by, bw, bh)
    x0 = math.floor(x0 + 0.5)
    y0 = math.floor(y0 + 0.5)
    x1 = math.floor(x1 + 0.5)
    y1 = math.floor(y1 + 0.5)
    local t = math.max(1, math.floor(thick or 1))
    local half = math.floor(t / 2)
    local max_x = bx + bw - t
    local max_y = by + bh - t

    -- Fast paths for horizontal & vertical segments (single paintRect call)
    if y0 == y1 then
        local lx = clamp(math.min(x0, x1) - half, bx, max_x)
        local rx = clamp(math.max(x0, x1) - half, bx, max_x)
        local ry = clamp(y0 - half, by, max_y)
        bb:paintRect(lx, ry, (rx - lx) + t, t, color)
        return
    elseif x0 == x1 then
        local rx = clamp(x0 - half, bx, max_x)
        local ty = clamp(math.min(y0, y1) - half, by, max_y)
        local by2 = clamp(math.max(y0, y1) - half, by, max_y)
        bb:paintRect(rx, ty, t, (by2 - ty) + t, color)
        return
    end

    local dx = math.abs(x1 - x0)
    local dy = math.abs(y1 - y0)
    local sx = (x0 < x1) and 1 or -1
    local sy = (y0 < y1) and 1 or -1
    local err = dx - dy

    if dx >= dy then
        -- Horizontal-major: batch contiguous pixels sharing the same y into a single wide rect
        local run_y = y0
        local run_min_x = x0
        local run_max_x = x0
        while true do
            if x0 == x1 and y0 == y1 then break end
            local e2 = 2 * err
            if e2 > -dy then
                err = err - dy
                x0 = x0 + sx
            end
            if e2 < dx then
                err = err + dx
                y0 = y0 + sy
            end
            if y0 == run_y then
                if x0 < run_min_x then run_min_x = x0 end
                if x0 > run_max_x then run_max_x = x0 end
            else
                local lx = clamp(run_min_x - half, bx, max_x)
                local rx = clamp(run_max_x - half, bx, max_x)
                local ry = clamp(run_y - half, by, max_y)
                bb:paintRect(lx, ry, (rx - lx) + t, t, color)
                run_y = y0
                run_min_x = x0
                run_max_x = x0
            end
        end
        local lx = clamp(run_min_x - half, bx, max_x)
        local rx = clamp(run_max_x - half, bx, max_x)
        local ry = clamp(run_y - half, by, max_y)
        bb:paintRect(lx, ry, (rx - lx) + t, t, color)
    else
        -- Vertical-major: batch contiguous pixels sharing the same x into a single tall rect
        local run_x = x0
        local run_min_y = y0
        local run_max_y = y0
        while true do
            if x0 == x1 and y0 == y1 then break end
            local e2 = 2 * err
            if e2 > -dy then
                err = err - dy
                x0 = x0 + sx
            end
            if e2 < dx then
                err = err + dx
                y0 = y0 + sy
            end
            if x0 == run_x then
                if y0 < run_min_y then run_min_y = y0 end
                if y0 > run_max_y then run_max_y = y0 end
            else
                local rx = clamp(run_x - half, bx, max_x)
                local ty = clamp(run_min_y - half, by, max_y)
                local by2 = clamp(run_max_y - half, by, max_y)
                bb:paintRect(rx, ty, t, (by2 - ty) + t, color)
                run_x = x0
                run_min_y = y0
                run_max_y = y0
            end
        end
        local rx = clamp(run_x - half, bx, max_x)
        local ty = clamp(run_min_y - half, by, max_y)
        local by2 = clamp(run_max_y - half, by, max_y)
        bb:paintRect(rx, ty, t, (by2 - ty) + t, color)
    end
end

local function getLineColor(change)
    if Screen:isColorScreen() and Blitbuffer.colorFromString then
        if change and change > 0 then
            return Blitbuffer.colorFromString("#C62828")
        elseif change and change < 0 then
            return Blitbuffer.colorFromString("#1B5E20")
        end
    end
    return Blitbuffer.COLOR_BLACK
end

-- Bounded LRU Blitbuffer cache for rendered mini sparklines (instant scrolling & unchanged refreshes on Scribe)
local SPARK_CACHE = {}
local SPARK_ORDER = {}
local SPARK_CACHE_MAX = 32

function MiniChartWidget.clearCache()
    for _, k in ipairs(SPARK_ORDER) do
        local entry = SPARK_CACHE[k]
        if entry and entry.bb and entry.bb.free then
            pcall(entry.bb.free, entry.bb)
        end
    end
    SPARK_CACHE = {}
    SPARK_ORDER = {}
end

local function buildSparkKey(w, h, bb_type, bg, col, prev_close, pts)
    local n = #pts
    local hsum = 0
    for i = 1, n do
        hsum = (hsum * 31 + math.floor((pts[i] or 0) * 100 + 0.5)) % 2147483647
    end
    local pc = prev_close and math.floor(prev_close * 100 + 0.5) or -1
    return string.format("%d:%d:%s:%s:%s:%d:%d:%d", w, h, tostring(bb_type), tostring(bg), tostring(col), pc, n, hsum)
end

local function renderMiniChartRaw(bb, x, y, w, h, pts, prev_close, col, bg_color)
    bb:paintRect(x, y, w, h, bg_color)
    bb:paintBorder(x, y, w, h, 1, Blitbuffer.COLOR_GRAY_B, 0)

    local n = #pts
    local min_v, max_v = pts[1], pts[1]
    for i = 2, n do
        if pts[i] < min_v then min_v = pts[i] end
        if pts[i] > max_v then max_v = pts[i] end
    end
    if prev_close then
        if prev_close < min_v then min_v = prev_close end
        if prev_close > max_v then max_v = prev_close end
    end

    local span = max_v - min_v
    if span < 1e-6 then span = math.max(1, max_v * 0.01) end
    local lo = min_v - span * 0.12
    local hi = max_v + span * 0.12

    local px = x + 3
    local py = y + 3
    local pw = math.max(10, w - 6)
    local ph = math.max(10, h - 6)

    local function valToY(v)
        local r = clamp((v - lo) / (hi - lo), 0, 1)
        return py + ph - 1 - math.floor(r * (ph - 2) + 0.5)
    end
    local function idxToX(i)
        return px + math.floor(((i - 1) / (n - 1)) * (pw - 3) + 0.5)
    end

    -- Crisp previous-close baseline
    if prev_close then
        local ref_y = valToY(prev_close)
        local cx = px
        while cx < px + pw do
            local seg = math.min(5, px + pw - cx)
            bb:paintRect(cx, ref_y, seg, 1, Blitbuffer.COLOR_BLACK)
            cx = cx + 9
        end
    end

    -- Crisp intraday curve
    local thick = math.max(2, math.floor(Screen:scaleBySize(1.8)))
    local prev_x, prev_y = idxToX(1), valToY(pts[1])
    for i = 2, n do
        local nx, ny = idxToX(i), valToY(pts[i])
        drawLine(bb, prev_x, prev_y, nx, ny, col, thick, px, py, pw, ph)
        prev_x, prev_y = nx, ny
    end

    -- Terminal dot
    bb:paintRect(clamp(prev_x - 2, px, px + pw - 5), clamp(prev_y - 2, py, py + ph - 5), 5, 5, col)
end

function MiniChartWidget:paintTo(bb, x, y)
    local w = math.max(1, math.floor((self.width or 220) + 0.5))
    local h = math.max(1, math.floor((self.height or 56) + 0.5))
    self.dimen.x = x
    self.dimen.y = y

    -- Viewport culling: skip off-screen sparklines immediately (massive scroll speedup on Scribe!)
    if bb.getHeight and (y + h <= 0 or y >= bb:getHeight()) then
        return
    end
    if bb.getWidth and (x + w <= 0 or x >= bb:getWidth()) then
        return
    end

    local bg = self.bg_color or Blitbuffer.COLOR_WHITE
    local pts = self.points
    if type(pts) ~= "table" or #pts < 2 then
        bb:paintRect(x, y, w, h, bg)
        bb:paintBorder(x, y, w, h, 1, Blitbuffer.COLOR_GRAY_B, 0)
        local msg = TextWidget:new{
            text = "走勢載入中…",
            face = Font:getFace("cfont", 11),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        local ms = msg:getSize()
        msg:paintTo(bb, x + math.floor((w - ms.w) / 2), y + math.floor((h - ms.h) / 2))
        msg:free()
        return
    end

    local col = getLineColor(self.change)

    -- Fast LRU Blitbuffer cache path (1 single C blitFrom per card on scroll/refresh!)
    if Blitbuffer.new and bb.blitFrom and bb.getType then
        local ok_t, bb_type = pcall(bb.getType, bb)
        if ok_t and bb_type ~= nil then
            local key = buildSparkKey(w, h, bb_type, bg, col, self.prev_close, pts)
            local cached = SPARK_CACHE[key]
            if cached and cached.bb then
                bb:blitFrom(cached.bb, x, y, 0, 0, w, h)
                return
            end
            local ok_new, off_bb = pcall(Blitbuffer.new, w, h, bb_type)
            if ok_new and off_bb then
                renderMiniChartRaw(off_bb, 0, 0, w, h, pts, self.prev_close, col, bg)
                if #SPARK_ORDER >= SPARK_CACHE_MAX then
                    local oldest = table.remove(SPARK_ORDER, 1)
                    local old_e = oldest and SPARK_CACHE[oldest]
                    if old_e and old_e.bb and old_e.bb.free then
                        pcall(old_e.bb.free, old_e.bb)
                    end
                    if oldest then SPARK_CACHE[oldest] = nil end
                end
                SPARK_CACHE[key] = { bb = off_bb }
                SPARK_ORDER[#SPARK_ORDER + 1] = key
                bb:blitFrom(off_bb, x, y, 0, 0, w, h)
                return
            end
        end
    end

    renderMiniChartRaw(bb, x, y, w, h, pts, self.prev_close, col, bg)
end

return MiniChartWidget
