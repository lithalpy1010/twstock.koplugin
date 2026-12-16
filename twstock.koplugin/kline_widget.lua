--[[--
Native E-Ink 3-Panel K-Line (Candlestick) Chart Widget for KOReader (v2.0).

Modeled on Fig1–Fig5 professional Taiwan K-line charts, optimized for E-Ink:
- Top Panel: OHLC Candlesticks + SMA5 / SMA20 / SMA60 / SMA120 / SMA240
  * Bullish (收 >= 開, 紅K): Hollow white box with crisp black border (黑框) + wicks
  * Bearish (收 < 開, 綠K): Solid filled black box (黑盒) + wicks
- Middle Panel: Volume bars (hollow up / solid down) + MA5 / MA10 curves
- Bottom Panel: KD(9,3) Stochastic Oscillator with 80/50/20 gridlines + X-axis ticks
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local Widget = require("ui/widget/widget")

local TwseApi = require("twse_api")

local Screen = Device.screen

local KlineWidget = Widget:extend{
    width = nil,
    height = nil,
    kline = nil,      -- output from TwseApi.fetchKlineSeries
    bg_color = nil,   -- COLOR_WHITE when open, COLOR_GRAY_E when off-hours/closed
}

function KlineWidget:init()
    self.width = self.width or Screen:scaleBySize(520)
    self.height = self.height or Screen:scaleBySize(420)
    self.dimen = Geom:new{ w = self.width, h = self.height }
end

function KlineWidget:free()
    if self._cached_bb then
        if self._cached_bb.free then
            pcall(self._cached_bb.free, self._cached_bb)
        end
        self._cached_bb = nil
        self._cached_key = nil
    end
end

function KlineWidget:onCloseWidget()
    self:free()
end

function KlineWidget:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function drawLine(bb, x0, y0, x1, y1, color, thickness, dash_on, dash_off, bx, by, bw, bh)
    x0 = math.floor(x0 + 0.5)
    y0 = math.floor(y0 + 0.5)
    x1 = math.floor(x1 + 0.5)
    y1 = math.floor(y1 + 0.5)

    local dx = math.abs(x1 - x0)
    local dy = math.abs(y1 - y0)
    local sx = (x0 < x1) and 1 or -1
    local sy = (y0 < y1) and 1 or -1
    local err = dx - dy
    local t = math.max(1, math.floor(thickness or 1))
    local half = math.floor(t / 2)
    local period = (dash_on and dash_off) and (dash_on + dash_off) or nil
    local step_idx = 0

    local min_x = bx
    local max_x = bx + bw - t
    local min_y = by
    local max_y = by + bh - t

    if not period then
        if y0 == y1 then
            local lx = clamp(math.min(x0, x1) - half, min_x, max_x)
            local rx = clamp(math.max(x0, x1) - half, min_x, max_x)
            local ry = clamp(y0 - half, min_y, max_y)
            bb:paintRect(lx, ry, (rx - lx) + t, t, color)
            return
        elseif x0 == x1 then
            local rx = clamp(x0 - half, min_x, max_x)
            local ty = clamp(math.min(y0, y1) - half, min_y, max_y)
            local by2 = clamp(math.max(y0, y1) - half, min_y, max_y)
            bb:paintRect(rx, ty, t, (by2 - ty) + t, color)
            return
        elseif dx >= dy then
            local run_y = y0
            local run_min_x, run_max_x = x0, x0
            while true do
                if x0 == x1 and y0 == y1 then break end
                local e2 = 2 * err
                if e2 > -dy then err = err - dy; x0 = x0 + sx end
                if e2 < dx then err = err + dx; y0 = y0 + sy end
                if y0 == run_y then
                    if x0 < run_min_x then run_min_x = x0 end
                    if x0 > run_max_x then run_max_x = x0 end
                else
                    local lx = clamp(run_min_x - half, min_x, max_x)
                    local rx = clamp(run_max_x - half, min_x, max_x)
                    local ry = clamp(run_y - half, min_y, max_y)
                    bb:paintRect(lx, ry, (rx - lx) + t, t, color)
                    run_y, run_min_x, run_max_x = y0, x0, x0
                end
            end
            local lx = clamp(run_min_x - half, min_x, max_x)
            local rx = clamp(run_max_x - half, min_x, max_x)
            local ry = clamp(run_y - half, min_y, max_y)
            bb:paintRect(lx, ry, (rx - lx) + t, t, color)
            return
        else
            local run_x = x0
            local run_min_y, run_max_y = y0, y0
            while true do
                if x0 == x1 and y0 == y1 then break end
                local e2 = 2 * err
                if e2 > -dy then err = err - dy; x0 = x0 + sx end
                if e2 < dx then err = err + dx; y0 = y0 + sy end
                if x0 == run_x then
                    if y0 < run_min_y then run_min_y = y0 end
                    if y0 > run_max_y then run_max_y = y0 end
                else
                    local rx = clamp(run_x - half, min_x, max_x)
                    local ty = clamp(run_min_y - half, min_y, max_y)
                    local by2 = clamp(run_max_y - half, min_y, max_y)
                    bb:paintRect(rx, ty, t, (by2 - ty) + t, color)
                    run_x, run_min_y, run_max_y = x0, y0, y0
                end
            end
            local rx = clamp(run_x - half, min_x, max_x)
            local ty = clamp(run_min_y - half, min_y, max_y)
            local by2 = clamp(run_max_y - half, min_y, max_y)
            bb:paintRect(rx, ty, t, (by2 - ty) + t, color)
            return
        end
    end

    while true do
        if (step_idx % period) < dash_on then
            bb:paintRect(clamp(x0 - half, min_x, max_x), clamp(y0 - half, min_y, max_y), t, t, color)
        end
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
        step_idx = step_idx + 1
    end
end

local function drawHLineDashed(bb, x0, x1, y, color, dash_on, dash_off)
    local cur = math.floor(x0)
    local end_x = math.floor(x1)
    local py = math.floor(y)
    while cur < end_x do
        local seg = math.min(dash_on, end_x - cur)
        if seg > 0 then
            bb:paintRect(cur, py, seg, 1, color)
        end
        cur = cur + dash_on + dash_off
    end
end

local function formatCompactVol(v)
    if not v or v <= 0 then return "0" end
    if v >= 1e9 then
        return string.format("%.1fB", v / 1e9)
    elseif v >= 1e6 then
        return string.format("%.1fM", v / 1e6)
    elseif v >= 1e3 then
        return string.format("%.0fK", v / 1e3)
    else
        return string.format("%.0f", v)
    end
end

local function slopeArrow(arr, idx)
    if not arr or not idx or idx < 2 then return "" end
    local cur = arr[idx]
    local prev = arr[idx - 1]
    if not cur or not prev then return "" end
    if cur > prev + 1e-6 then return "↑"
    elseif cur < prev - 1e-6 then return "↓"
    end
    return ""
end

local function paintText(bb, text, x, y, font_size, bold, fgcolor, max_w)
    local tw = TextWidget:new{
        text = text,
        face = Font:getFace("cfont", font_size),
        bold = bold or false,
        fgcolor = fgcolor or Blitbuffer.COLOR_BLACK,
        padding = 0,
        max_width = max_w,
    }
    tw:paintTo(bb, math.floor(x), math.floor(y))
    local sz = tw:getSize()
    tw:free()
    return sz
end

function KlineWidget:paintTo(bb, x, y)
    local w = math.max(1, math.floor((self.width or 520) + 0.5))
    local h = math.max(1, math.floor((self.height or 420) + 0.5))
    self.dimen.x = x
    self.dimen.y = y

    -- Viewport culling: skip off-screen paint during scrolling
    if bb.getHeight and (y + h <= 0 or y >= bb:getHeight()) then
        return
    end

    -- Cache rendered 3-panel K-line chart in an offscreen Blitbuffer (1 C blitFrom on scroll!)
    if Blitbuffer.new and bb.blitFrom and bb.getType then
        local ok_t, bb_type = pcall(bb.getType, bb)
        if ok_t and bb_type ~= nil then
            local key = string.format("%d:%d:%s:%s", w, h, tostring(bb_type), tostring(self.bg_color))
            if self._cached_bb and self._cached_key == key then
                bb:blitFrom(self._cached_bb, x, y, 0, 0, w, h)
                return
            end
            self:free()
            local ok_new, off_bb = pcall(Blitbuffer.new, w, h, bb_type)
            if ok_new and off_bb then
                self:_paintKlineRaw(off_bb, 0, 0, w, h)
                self._cached_bb = off_bb
                self._cached_key = key
                bb:blitFrom(off_bb, x, y, 0, 0, w, h)
                return
            end
        end
    end

    self:_paintKlineRaw(bb, x, y, w, h)
end

function KlineWidget:_paintKlineRaw(bb, x, y, w, h)
    bb:paintRect(x, y, w, h, self.bg_color or Blitbuffer.COLOR_WHITE)

    local kl = self.kline
    if not kl or not kl.bars or #kl.bars < 2 then
        local msg = TextWidget:new{
            text = "暫無 K 線資料",
            face = Font:getFace("cfont", 15),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        local ms = msg:getSize()
        msg:paintTo(bb, x + math.floor((w - ms.w) / 2), y + math.floor((h - ms.h) / 2))
        msg:free()
        return
    end

    local bars = kl.bars
    local n = #bars
    local is_idx = kl.is_index
    local dec = kl.decimals

    -- Compute price bounds across visible bars and MAs
    local p_min, p_max = math.huge, -math.huge
    local v_max = 0
    for i = 1, n do
        local b = bars[i]
        if b.low and b.low < p_min then p_min = b.low end
        if b.high and b.high > p_max then p_max = b.high end
        if b.close and b.close < p_min then p_min = b.close end
        if b.close and b.close > p_max then p_max = b.close end
        for _, arr in ipairs({ kl.sma5, kl.sma20, kl.sma60 }) do
            local mv = arr and arr[i]
            if mv then
                if mv < p_min then p_min = mv end
                if mv > p_max then p_max = mv end
            end
        end
        local vol = b.volume or 0
        if vol > v_max then v_max = vol end
    end
    if p_min == math.huge or p_max == -math.huge then
        p_min, p_max = 0, 100
    end
    local p_span = p_max - p_min
    if p_span < 1e-6 then p_span = math.max(1, p_max * 0.02) end
    local y_min = p_min - p_span * 0.06
    local y_max = p_max + p_span * 0.06
    local y_mid = (y_min + y_max) * 0.5

    -- Measure right-side Y-axis gutter width (matching Fig1/Fig3 right-axis layout)
    local axis_font = Font:getFace("cfont", 10)
    local sample_lbl = TextWidget:new{
        text = TwseApi.formatPrice(y_max, is_idx, dec),
        face = axis_font,
        padding = 0,
    }
    local gutter_r = math.max(Screen:scaleBySize(42), sample_lbl:getSize().w + Screen:scaleBySize(4))
    sample_lbl:free()

    local pad_l = Screen:scaleBySize(3)
    local pad_t = Screen:scaleBySize(2)
    local x_axis_h = Screen:scaleBySize(20)
    local plot_x = x + pad_l
    local plot_w = math.max(60, w - pad_l - gutter_r)
    local total_body_h = math.max(180, h - pad_t - x_axis_h)

    -- Prepare Panel 1 MA header lines early so we allocate exact 1 or 2 header rows (no truncation!)
    local sma_parts = {}
    local function addSmaPart(lbl, arr)
        local v = arr and arr[n]
        if v then
            sma_parts[#sma_parts + 1] = string.format("%s %s%s", lbl, TwseApi.formatPrice(v, is_idx, dec), slopeArrow(arr, n))
        end
    end
    addSmaPart("MA5", kl.sma5)
    addSmaPart("MA20", kl.sma20)
    addSmaPart("MA60", kl.sma60)
    addSmaPart("MA120", kl.sma120)

    local sma_line1, sma_line2 = nil, nil
    if #sma_parts == 0 then
        sma_line1 = "K線圖（空心框＝紅K／實心盒＝綠K）"
    elseif #sma_parts <= 2 then
        sma_line1 = table.concat(sma_parts, "   ")
    else
        sma_line1 = sma_parts[1] .. "   " .. sma_parts[2]
        local row2 = {}
        for i = 3, #sma_parts do row2[#row2 + 1] = sma_parts[i] end
        sma_line2 = table.concat(row2, "   ")
    end

    -- 3 Panel vertical allocation: Top K-line 54%, Middle Volume 21%, Bottom KD(9,3) 25%
    local p1_hdr_h = sma_line2 and Screen:scaleBySize(30) or Screen:scaleBySize(18)
    local p2_hdr_h = Screen:scaleBySize(16)
    local p3_hdr_h = Screen:scaleBySize(16)
    local p1_total = math.floor(total_body_h * 0.54)
    local p2_total = math.floor(total_body_h * 0.21)
    local p3_total = total_body_h - p1_total - p2_total

    local p1_y = y + pad_t
    local p1_plot_y = p1_y + p1_hdr_h
    local p1_plot_h = math.max(40, p1_total - p1_hdr_h - Screen:scaleBySize(4))

    local p2_y = p1_y + p1_total
    local p2_plot_y = p2_y + p2_hdr_h
    local p2_plot_h = math.max(24, p2_total - p2_hdr_h - Screen:scaleBySize(4))

    local p3_y = p2_y + p2_total
    local p3_plot_y = p3_y + p3_hdr_h
    local p3_plot_h = math.max(30, p3_total - p3_hdr_h - Screen:scaleBySize(2))

    -- Slot width & candle body width
    local slot_w = (plot_w - 4) / n
    local body_w = math.max(3, math.floor(slot_w * 0.68))
    if body_w % 2 == 0 and body_w > 3 then
        body_w = body_w - 1 -- odd width centers wick symmetrically!
    end
    local half_bw = math.floor(body_w / 2)

    local function barCenterX(i)
        return math.floor(plot_x + 2 + (i - 0.5) * slot_w + 0.5)
    end
    local function priceToY(v)
        local r = clamp((v - y_min) / (y_max - y_min), 0, 1)
        return p1_plot_y + p1_plot_h - 1 - math.floor(r * (p1_plot_h - 2) + 0.5)
    end
    local function volToY(v)
        if v_max <= 0 then return p2_plot_y + p2_plot_h - 1 end
        local r = clamp((v or 0) / (v_max * 1.05), 0, 1)
        return p2_plot_y + p2_plot_h - 1 - math.floor(r * (p2_plot_h - 2) + 0.5)
    end
    local function kdToY(v)
        local r = clamp((v or 50) / 100.0, 0, 1)
        return p3_plot_y + p3_plot_h - 1 - math.floor(r * (p3_plot_h - 2) + 0.5)
    end

    ----------------------------------------------------------------------------
    -- PANEL 1: Candlesticks (Hollow Black Box = Bullish / Solid Black Box = Bearish) + SMA
    ----------------------------------------------------------------------------
    paintText(bb, sma_line1, plot_x, p1_y + 1, 11, false, Blitbuffer.COLOR_BLACK, w - pad_l * 2)
    if sma_line2 then
        paintText(bb, sma_line2, plot_x, p1_y + Screen:scaleBySize(15), 11, false, Blitbuffer.COLOR_DARK_GRAY, w - pad_l * 2)
    end

    -- Subtle gridlines for Panel 1
    drawHLineDashed(bb, plot_x + 1, plot_x + plot_w - 1, p1_plot_y + math.floor(p1_plot_h * 0.25), Blitbuffer.COLOR_GRAY_D, 3, 5)
    drawHLineDashed(bb, plot_x + 1, plot_x + plot_w - 1, p1_plot_y + math.floor(p1_plot_h * 0.50), Blitbuffer.COLOR_GRAY_B, 4, 4)
    drawHLineDashed(bb, plot_x + 1, plot_x + plot_w - 1, p1_plot_y + math.floor(p1_plot_h * 0.75), Blitbuffer.COLOR_GRAY_D, 3, 5)

    -- Draw candlesticks
    local border_t = (body_w >= 7) and 2 or 1
    for i = 1, n do
        local b = bars[i]
        local cx = barCenterX(i)
        local yh = priceToY(b.high or b.close)
        local yl = priceToY(b.low or b.close)
        local yo = priceToY(b.open or b.close)
        local yc = priceToY(b.close)
        local top_y = math.min(yo, yc)
        local bot_y = math.max(yo, yc)
        local bh = math.max(1, bot_y - top_y + 1)
        local is_bull = ((b.close or 0) >= (b.open or b.close or 0))

        -- Upper & lower wicks
        if yh < top_y then
            bb:paintRect(cx, yh, 1, top_y - yh, Blitbuffer.COLOR_BLACK)
        end
        if yl > bot_y then
            bb:paintRect(cx, bot_y + 1, 1, yl - bot_y, Blitbuffer.COLOR_BLACK)
        end

        local bx = clamp(cx - half_bw, plot_x + 1, plot_x + plot_w - body_w - 1)
        if bh <= 2 then
            -- Doji / flat bar: crisp horizontal black bar
            bb:paintRect(bx, top_y, body_w, math.max(1, bh), Blitbuffer.COLOR_BLACK)
        elseif is_bull then
            -- 紅K (Bullish): Hollow white box with crisp black outline (黑框)
            bb:paintRect(bx, top_y, body_w, bh, Blitbuffer.COLOR_WHITE)
            bb:paintBorder(bx, top_y, body_w, bh, border_t, Blitbuffer.COLOR_BLACK, 0)
        else
            -- 綠K (Bearish): Solid filled black box (黑盒)
            bb:paintRect(bx, top_y, body_w, bh, Blitbuffer.COLOR_BLACK)
        end
    end

    -- Overlay SMA curves (MA5 solid black, MA20 dark gray, MA60 dashed gray)
    local function paintMaCurve(arr, color, thick, d_on, d_off)
        if not arr then return end
        local px0, py0 = nil, nil
        for i = 1, n do
            local mv = arr[i]
            if mv then
                local mx = barCenterX(i)
                local my = priceToY(mv)
                if px0 then
                    drawLine(bb, px0, py0, mx, my, color, thick, d_on, d_off, plot_x, p1_plot_y, plot_w, p1_plot_h)
                end
                px0, py0 = mx, my
            end
        end
    end
    paintMaCurve(kl.sma5, Blitbuffer.COLOR_BLACK, 1, nil, nil)
    paintMaCurve(kl.sma20, Blitbuffer.COLOR_DARK_GRAY, 2, nil, nil)
    paintMaCurve(kl.sma60, Blitbuffer.COLOR_DARK_GRAY, 1, 4, 3)

    -- Panel 1 border & right-side Y-axis ticks
    bb:paintBorder(plot_x, p1_plot_y, plot_w, p1_plot_h, 1, Blitbuffer.COLOR_DARK_GRAY, 0)
    local rx = plot_x + plot_w + Screen:scaleBySize(4)
    paintText(bb, TwseApi.formatPrice(y_max, is_idx, dec), rx, p1_plot_y, 10, false, Blitbuffer.COLOR_DARK_GRAY, gutter_r - 4)
    paintText(bb, TwseApi.formatPrice(y_mid, is_idx, dec), rx, p1_plot_y + math.floor(p1_plot_h / 2) - 6, 10, false, Blitbuffer.COLOR_DARK_GRAY, gutter_r - 4)
    paintText(bb, TwseApi.formatPrice(y_min, is_idx, dec), rx, p1_plot_y + p1_plot_h - 12, 10, false, Blitbuffer.COLOR_DARK_GRAY, gutter_r - 4)

    ----------------------------------------------------------------------------
    -- PANEL 2: Volume Bars + MA5 / MA10
    ----------------------------------------------------------------------------
    local last_v = bars[n].volume or 0
    local vma5_v = kl.vol_ma5 and kl.vol_ma5[n]
    local vma10_v = kl.vol_ma10 and kl.vol_ma10[n]
    local vol_hdr = string.format(
        "成交量 %s  MA5 %s  MA10 %s",
        formatCompactVol(last_v),
        vma5_v and formatCompactVol(vma5_v) or "--",
        vma10_v and formatCompactVol(vma10_v) or "--"
    )
    paintText(bb, vol_hdr, plot_x, p2_y + 1, 10, false, Blitbuffer.COLOR_BLACK, w - pad_l * 2)

    drawHLineDashed(bb, plot_x + 1, plot_x + plot_w - 1, p2_plot_y + math.floor(p2_plot_h * 0.5), Blitbuffer.COLOR_GRAY_D, 3, 4)

    if v_max > 0 then
        local bot_v_y = p2_plot_y + p2_plot_h - 1
        for i = 1, n do
            local b = bars[i]
            local vol = b.volume or 0
            if vol > 0 then
                local cx = barCenterX(i)
                local vy = volToY(vol)
                local vh = math.max(1, bot_v_y - vy + 1)
                local bx = clamp(cx - half_bw, plot_x + 1, plot_x + plot_w - body_w - 1)
                local is_bull = ((b.close or 0) >= (b.open or b.close or 0))
                if is_bull then
                    bb:paintRect(bx, vy, body_w, vh, Blitbuffer.COLOR_WHITE)
                    bb:paintBorder(bx, vy, body_w, vh, 1, Blitbuffer.COLOR_BLACK, 0)
                else
                    bb:paintRect(bx, vy, body_w, vh, Blitbuffer.COLOR_DARK_GRAY)
                end
            end
        end

        -- Volume MA5 / MA10 overlay
        local function paintVolMa(arr, color, d_on, d_off)
            if not arr then return end
            local px0, py0 = nil, nil
            for i = 1, n do
                local mv = arr[i]
                if mv and mv > 0 then
                    local mx = barCenterX(i)
                    local my = volToY(mv)
                    if px0 then
                        drawLine(bb, px0, py0, mx, my, color, 1, d_on, d_off, plot_x, p2_plot_y, plot_w, p2_plot_h)
                    end
                    px0, py0 = mx, my
                end
            end
        end
        paintVolMa(kl.vol_ma5, Blitbuffer.COLOR_BLACK, nil, nil)
        paintVolMa(kl.vol_ma10, Blitbuffer.COLOR_DARK_GRAY, 3, 3)
    end

    bb:paintBorder(plot_x, p2_plot_y, plot_w, p2_plot_h, 1, Blitbuffer.COLOR_DARK_GRAY, 0)
    if v_max > 0 then
        paintText(bb, formatCompactVol(v_max), rx, p2_plot_y, 10, false, Blitbuffer.COLOR_DARK_GRAY, gutter_r - 4)
        paintText(bb, formatCompactVol(v_max * 0.5), rx, p2_plot_y + math.floor(p2_plot_h / 2) - 5, 10, false, Blitbuffer.COLOR_DARK_GRAY, gutter_r - 4)
    end

    ----------------------------------------------------------------------------
    -- PANEL 3: KD(9,3) Stochastic Oscillator + X-Axis Date Ticks
    ----------------------------------------------------------------------------
    local cur_k = kl.kd_k and kl.kd_k[n]
    local cur_d = kl.kd_d and kl.kd_d[n]
    local kd_hdr = string.format(
        "K(9,3) %s%%%s   D(9,3) %s%%%s   (實線=K  虛線=D)",
        cur_k and string.format("%.2f", cur_k) or "--",
        slopeArrow(kl.kd_k, n),
        cur_d and string.format("%.2f", cur_d) or "--",
        slopeArrow(kl.kd_d, n)
    )
    paintText(bb, kd_hdr, plot_x, p3_y + 1, 10, false, Blitbuffer.COLOR_BLACK, w - pad_l * 2)

    local y80 = kdToY(80)
    local y50 = kdToY(50)
    local y20 = kdToY(20)
    drawHLineDashed(bb, plot_x + 1, plot_x + plot_w - 1, y80, Blitbuffer.COLOR_GRAY_B, 3, 4)
    drawHLineDashed(bb, plot_x + 1, plot_x + plot_w - 1, y50, Blitbuffer.COLOR_GRAY_B, 4, 4)
    drawHLineDashed(bb, plot_x + 1, plot_x + plot_w - 1, y20, Blitbuffer.COLOR_GRAY_B, 3, 4)

    -- Draw K (solid black) & D (dashed dark gray)
    local function paintKdCurve(arr, color, thick, d_on, d_off)
        if not arr then return end
        local px0, py0 = nil, nil
        for i = 1, n do
            local val = arr[i]
            if val then
                local mx = barCenterX(i)
                local my = kdToY(val)
                if px0 then
                    drawLine(bb, px0, py0, mx, my, color, thick, d_on, d_off, plot_x, p3_plot_y, plot_w, p3_plot_h)
                end
                px0, py0 = mx, my
            end
        end
    end
    paintKdCurve(kl.kd_d, Blitbuffer.COLOR_DARK_GRAY, 2, 4, 3)
    paintKdCurve(kl.kd_k, Blitbuffer.COLOR_BLACK, 2, nil, nil)

    bb:paintBorder(plot_x, p3_plot_y, plot_w, p3_plot_h, 1, Blitbuffer.COLOR_DARK_GRAY, 0)
    paintText(bb, "80", rx, y80 - 6, 10, false, Blitbuffer.COLOR_DARK_GRAY, gutter_r - 4)
    paintText(bb, "50", rx, y50 - 6, 10, false, Blitbuffer.COLOR_DARK_GRAY, gutter_r - 4)
    paintText(bb, "20", rx, y20 - 6, 10, false, Blitbuffer.COLOR_DARK_GRAY, gutter_r - 4)

    -- Bottom X-axis date ticks
    local x_lbl_y = p3_plot_y + p3_plot_h + Screen:scaleBySize(4)
    local s_lbl = bars[1].label or ""
    local m_lbl = bars[math.max(1, math.floor((n + 1) / 2))].label or ""
    local e_lbl = bars[n].label or ""
    paintText(bb, s_lbl, plot_x, x_lbl_y, 10, false, Blitbuffer.COLOR_DARK_GRAY)
    local mid_w = TextWidget:new{ text = m_lbl, face = axis_font, padding = 0 }
    local mw = mid_w:getSize().w
    mid_w:free()
    paintText(bb, m_lbl, plot_x + math.floor((plot_w - mw) / 2), x_lbl_y, 10, false, Blitbuffer.COLOR_DARK_GRAY)
    local end_w = TextWidget:new{ text = e_lbl, face = axis_font, padding = 0 }
    local ew = end_w:getSize().w
    end_w:free()
    paintText(bb, e_lbl, plot_x + plot_w - ew, x_lbl_y, 10, true, Blitbuffer.COLOR_BLACK)
end

return KlineWidget
