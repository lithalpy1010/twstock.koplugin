--[[--
Native E-Ink Line Chart & Two-Tier Fan Forecast Widget for KOReader (v2.0).

Draws directly onto KOReader's Blitbuffer with zero external image libraries:
- Historical price curve (solid 2-3px line; color-aware on Colorsoft, crisp black on grayscale)
- Full-span MA20 overlay (computed on 1-year history so it covers the entire viewport)
  or intraday 前收 reference line
- Right-side forecast zone (~5.2% width, 1/5 of legacy 26% zone) with:
  * Light background tint (COLOR_GRAY_E)
  * Shaded 50% core probability fan (COLOR_GRAY_D)
  * Dotted 80% outer probability corridor
  * Smooth non-linear curved dashed ensemble forecast path + terminal marker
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

local ChartWidget = Widget:extend{
    width = nil,
    height = nil,
    series = nil,     -- output from TwseApi.fetchChartSeries
    analysis = nil,   -- output from TrendEngine.analyze
    bg_color = nil,   -- COLOR_WHITE when open, COLOR_GRAY_E when off-hours/closed
}

function ChartWidget:init()
    self.width = self.width or Screen:scaleBySize(500)
    self.height = self.height or Screen:scaleBySize(225)
    self.dimen = Geom:new{ w = self.width, h = self.height }
end

function ChartWidget:free()
    if self._cached_bb then
        if self._cached_bb.free then
            pcall(self._cached_bb.free, self._cached_bb)
        end
        self._cached_bb = nil
        self._cached_key = nil
    end
end

function ChartWidget:onCloseWidget()
    self:free()
end

function ChartWidget:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Draw a crisp (optionally dashed) line segment clamped inside plot bounds.
-- Solid lines use run-length span batching to cut Blitbuffer FFI calls by 5x-10x on Scribe.
local function drawLine(bb, x0, y0, x1, y1, color, thickness, dash_on, dash_off, bx, by, bw, bh, step_offset)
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
    local step_idx = step_offset or 0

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
            return step_idx + dx
        elseif x0 == x1 then
            local rx = clamp(x0 - half, min_x, max_x)
            local ty = clamp(math.min(y0, y1) - half, min_y, max_y)
            local by2 = clamp(math.max(y0, y1) - half, min_y, max_y)
            bb:paintRect(rx, ty, t, (by2 - ty) + t, color)
            return step_idx + dy
        elseif dx >= dy then
            local run_y = y0
            local run_min_x, run_max_x = x0, x0
            while true do
                if x0 == x1 and y0 == y1 then break end
                local e2 = 2 * err
                if e2 > -dy then err = err - dy; x0 = x0 + sx end
                if e2 < dx then err = err + dx; y0 = y0 + sy end
                step_idx = step_idx + 1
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
            return step_idx
        else
            local run_x = x0
            local run_min_y, run_max_y = y0, y0
            while true do
                if x0 == x1 and y0 == y1 then break end
                local e2 = 2 * err
                if e2 > -dy then err = err - dy; x0 = x0 + sx end
                if e2 < dx then err = err + dx; y0 = y0 + sy end
                step_idx = step_idx + 1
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
            return step_idx
        end
    end

    while true do
        if (step_idx % period) < dash_on then
            local rx = clamp(x0 - half, min_x, max_x)
            local ry = clamp(y0 - half, min_y, max_y)
            bb:paintRect(rx, ry, t, t, color)
        end
        if x0 == x1 and y0 == y1 then
            break
        end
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
    return step_idx
end

local function drawHLineDashed(bb, x0, x1, y, color, thickness, dash_on, dash_off)
    local t = math.max(1, math.floor(thickness or 1))
    local cur = math.floor(x0)
    local end_x = math.floor(x1)
    local py = math.floor(y)
    while cur < end_x do
        local seg = math.min(dash_on, end_x - cur)
        if seg > 0 then
            bb:paintRect(cur, py, seg, t, color)
        end
        cur = cur + dash_on + dash_off
    end
end

local function drawVLineDashed(bb, x, y0, y1, color, thickness, dash_on, dash_off)
    local t = math.max(1, math.floor(thickness or 1))
    local cur = math.floor(y0)
    local end_y = math.floor(y1)
    local px = math.floor(x)
    while cur < end_y do
        local seg = math.min(dash_on, end_y - cur)
        if seg > 0 then
            bb:paintRect(px, cur, t, seg, color)
        end
        cur = cur + dash_on + dash_off
    end
end

--- Shade the vertical polygon band between two piecewise-linear curves (x0..x1).
local function shadeBandSegment(bb, x0, y0_top, y0_bot, x1, y1_top, y1_bot, color, bx, by, bw, bh)
    local ix0 = math.floor(x0 + 0.5)
    local ix1 = math.floor(x1 + 0.5)
    local span = ix1 - ix0
    if span <= 0 then return end
    local min_y = by + 1
    local max_y = by + bh - 2
    for cx = ix0, ix1 do
        if cx >= bx + 1 and cx <= bx + bw - 2 then
            local t = (cx - ix0) / span
            local yt = math.floor(y0_top + (y1_top - y0_top) * t + 0.5)
            local yb = math.floor(y0_bot + (y1_bot - y0_bot) * t + 0.5)
            if yt > yb then yt, yb = yb, yt end
            yt = clamp(yt, min_y, max_y)
            yb = clamp(yb, min_y, max_y)
            local rh = yb - yt + 1
            if rh > 0 then
                bb:paintRect(cx, yt, 1, rh, color)
            end
        end
    end
end

local function getCurveColor(is_up, is_down)
    if Screen:isColorScreen() and Blitbuffer.colorFromString then
        if is_up then
            return Blitbuffer.colorFromString("#C62828")
        elseif is_down then
            return Blitbuffer.colorFromString("#1B5E20")
        end
    end
    return Blitbuffer.COLOR_BLACK
end

local function getForecastColor(direction)
    if Screen:isColorScreen() and Blitbuffer.colorFromString then
        if direction and direction > 0 then
            return Blitbuffer.colorFromString("#C62828")
        elseif direction and direction < 0 then
            return Blitbuffer.colorFromString("#1B5E20")
        end
    end
    return Blitbuffer.COLOR_BLACK
end

function ChartWidget:paintTo(bb, x, y)
    local w = math.max(1, math.floor((self.width or 500) + 0.5))
    local h = math.max(1, math.floor((self.height or 225) + 0.5))
    self.dimen.x = x
    self.dimen.y = y

    -- Viewport culling: skip off-screen paint during scrolling
    if bb.getHeight and (y + h <= 0 or y >= bb:getHeight()) then
        return
    end

    -- Cache rendered chart in an offscreen Blitbuffer so scrolling StockDetail blits in 1 C call!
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
                self:_paintChartRaw(off_bb, 0, 0, w, h)
                self._cached_bb = off_bb
                self._cached_key = key
                bb:blitFrom(off_bb, x, y, 0, 0, w, h)
                return
            end
        end
    end

    self:_paintChartRaw(bb, x, y, w, h)
end

function ChartWidget:_paintChartRaw(bb, x, y, w, h)
    -- Clear background (white when open, light gray when off-hours/weekend/holiday)
    local base_bg = self.bg_color or Blitbuffer.COLOR_WHITE
    bb:paintRect(x, y, w, h, base_bg)

    local series = self.series
    local analysis = self.analysis
    if not series or not series.points or #series.points < 2 then
        local msg = TextWidget:new{
            text = "暫無走勢資料",
            face = Font:getFace("cfont", 15),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        local ms = msg:getSize()
        msg:paintTo(bb, x + math.floor((w - ms.w) / 2), y + math.floor((h - ms.h) / 2))
        msg:free()
        return
    end

    local points = series.points
    local n = #points
    local is_index = series.is_index
    local is_intraday = (series.timeframe == "intraday")
    local forecast = (analysis and analysis.forecast) or {}
    local has_fc = (#forecast > 0)

    -- Compute value bounds across historical prices, prev_close, MA20, and forecast corridor
    local min_v = points[1].close
    local max_v = points[1].close
    local function extendBounds(val)
        if val ~= nil then
            if val < min_v then min_v = val end
            if val > max_v then max_v = val end
        end
    end

    for i = 1, n do
        extendBounds(points[i].close)
        if (not is_intraday) and analysis and analysis.ma20_series then
            extendBounds(analysis.ma20_series[i])
        end
    end
    if is_intraday and series.prev_close then
        extendBounds(series.prev_close)
    end
    for _, fc in ipairs(forecast) do
        extendBounds(fc.upper)
        extendBounds(fc.lower)
    end

    local span_v = max_v - min_v
    if span_v < 1e-6 then
        span_v = math.max(1, max_v * 0.02)
    end
    local pad_v = span_v * 0.08
    local y_min = min_v - pad_v
    local y_max = max_v + pad_v
    local y_mid = (y_min + y_max) * 0.5

    -- Build Y-axis tick labels first to measure exact left gutter width
    local axis_font = Font:getFace("cfont", 11)
    local dec_override = series.decimals
    local lbl_top = TextWidget:new{
        text = TwseApi.formatPrice(y_max, is_index, dec_override),
        face = axis_font,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        padding = 0,
    }
    local lbl_mid = TextWidget:new{
        text = TwseApi.formatPrice(y_mid, is_index, dec_override),
        face = axis_font,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        padding = 0,
    }
    local lbl_bot = TextWidget:new{
        text = TwseApi.formatPrice(y_min, is_index, dec_override),
        face = axis_font,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        padding = 0,
    }

    local gutter_l = math.max(lbl_top:getSize().w, lbl_mid:getSize().w, lbl_bot:getSize().w) + Screen:scaleBySize(6)
    local pad_r = Screen:scaleBySize(3)
    local pad_t = Screen:scaleBySize(6)
    local gutter_b = Screen:scaleBySize(22)

    local px = x + gutter_l
    local py = y + pad_t
    local pw = math.max(40, w - gutter_l - pad_r)
    local ph = math.max(40, h - pad_t - gutter_b)

    -- Determine whether to use fixed full-session time X-axis for intraday ("當日")
    local sess = (is_intraday and type(series.session_spec) == "table") and series.session_spec or nil
    local pt_fracs = nil
    local last_frac = 1.0
    if sess and sess.duration_min and sess.duration_min > 0 then
        local fracs = {}
        local valid_cnt = 0
        for i = 1, n do
            local lbl = points[i].label or ""
            local hh, mm = lbl:match("(%d+):(%d+)")
            if hh and mm then
                local pm = tonumber(hh) * 60 + tonumber(mm)
                local elapsed = (pm - sess.start_min) % (24 * 60)
                if elapsed > sess.duration_min + 90 then
                    elapsed = 0 -- pre-open tick slightly before open
                end
                fracs[i] = clamp(elapsed / sess.duration_min, 0, 1)
                valid_cnt = valid_cnt + 1
            end
        end
        if valid_cnt >= 2 then
            -- Fill any missing intermediate fraction monotonically
            for i = 1, n do
                if not fracs[i] then
                    fracs[i] = (i > 1 and fracs[i - 1]) or 0
                end
            end
            pt_fracs = fracs
            last_frac = fracs[n]
        end
    end

    -- Horizontal allocation (v2.5):
    -- Forecast display zone is 1/5 of legacy 26% (~5.2% of plot width), giving ~94.8% to historical series.
    -- * Fixed intraday mid-session (last_frac < 0.88): entire pw = full open..close session;
    --   forecast projects ~5.2% immediately forward from last_x inside the remaining trading day.
    -- * Fixed intraday post-close (last_frac >= 0.88) or multi-day: left ~94.8% = full session/history, right ~5.2% = forecast.
    local mid_session_live = (pt_fracs ~= nil and last_frac < 0.88)
    local session_w, split_x, fc_end_x
    if pt_fracs then
        if mid_session_live then
            session_w = pw
        else
            session_w = has_fc and math.floor(pw * 0.948) or pw
        end
    else
        session_w = has_fc and math.floor(pw * 0.948) or pw
    end

    local function valToY(v)
        local ratio = (v - y_min) / (y_max - y_min)
        ratio = clamp(ratio, 0, 1)
        return py + ph - 1 - math.floor(ratio * (ph - 2) + 0.5)
    end

    local function histIdxToX(i)
        if pt_fracs then
            return px + math.floor(pt_fracs[i] * (session_w - 1) + 0.5)
        end
        if n <= 1 then return px end
        return px + math.floor(((i - 1) / (n - 1)) * (session_w - 1) + 0.5)
    end

    local last_x = histIdxToX(n)
    local last_y = valToY(points[n].close)

    if mid_session_live then
        split_x = last_x
        -- Project forecast forward by ~5.2% of plot width (1/5 of legacy forecast width)
        local fc_px = math.max(8, math.floor(pw * 0.052 + 0.5))
        fc_end_x = math.min(px + pw - 4, split_x + fc_px)
    else
        split_x = px + session_w
        fc_end_x = px + pw - 3
    end
    local fc_w = math.max(0, fc_end_x - split_x)

    local function fcStepToX(k)
        local h_steps = #forecast
        if h_steps <= 0 or fc_w <= 0 then return split_x end
        return split_x + math.floor((k / h_steps) * fc_w + 0.5)
    end

    -- 1. Forecast zone subtle shading + shaded 50% core probability fan
    if has_fc and fc_w > 2 then
        local is_gray_bg = (base_bg == Blitbuffer.COLOR_GRAY_E)
        local fc_zone_bg = is_gray_bg and Blitbuffer.COLOR_GRAY_D or Blitbuffer.COLOR_GRAY_E
        local fc_core_bg = is_gray_bg and Blitbuffer.COLOR_GRAY_B or Blitbuffer.COLOR_GRAY_D
        local shade_w = mid_session_live and (fc_end_x - split_x + 2) or (px + pw - split_x)
        bb:paintRect(split_x, py, math.min(shade_w, px + pw - split_x), ph, fc_zone_bg)
        local ps_x = last_x
        local ps_top, ps_bot = last_y, last_y
        for k, fc in ipairs(forecast) do
            local fx = fcStepToX(k)
            local f_top = valToY(fc.inner_high or fc.upper)
            local f_bot = valToY(fc.inner_low or fc.lower)
            shadeBandSegment(bb, ps_x, ps_top, ps_bot, fx, f_top, f_bot, fc_core_bg, px, py, pw, ph)
            ps_x, ps_top, ps_bot = fx, f_top, f_bot
        end
    end

    -- 2. Horizontal subtle gridlines
    local grid_y_mid = py + math.floor(ph / 2)
    drawHLineDashed(bb, px + 1, px + pw - 1, grid_y_mid, Blitbuffer.COLOR_GRAY_B, 1, 4, 4)
    drawHLineDashed(bb, px + 1, px + pw - 1, py + math.floor(ph * 0.25), Blitbuffer.COLOR_GRAY_D, 1, 3, 5)
    drawHLineDashed(bb, px + 1, px + pw - 1, py + math.floor(ph * 0.75), Blitbuffer.COLOR_GRAY_D, 1, 3, 5)

    -- 3. Prominent intraday previous-close ("前收") reference line across entire plot width
    if is_intraday and series.prev_close then
        local ref_y = valToY(series.prev_close)
        local ref_thick = math.max(2, math.floor(Screen:scaleBySize(2)))
        drawHLineDashed(bb, px + 1, px + pw - 2, ref_y, Blitbuffer.COLOR_BLACK, ref_thick, 8, 4)
        local ref_tag = TextWidget:new{
            text = "前收",
            face = Font:getFace("cfont", 10),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            padding = 0,
        }
        local rts = ref_tag:getSize()
        local tag_y = (ref_y - rts.h - 2 >= py + 2) and (ref_y - rts.h - 2) or (ref_y + ref_thick + 2)
        ref_tag:paintTo(bb, px + Screen:scaleBySize(4), clamp(tag_y, py + 2, py + ph - rts.h - 2))
        ref_tag:free()
    end

    -- 4. Vertical divider between actual series and forecast zone
    if has_fc and fc_w > 2 then
        drawVLineDashed(bb, split_x, py + 1, py + ph - 1, Blitbuffer.COLOR_DARK_GRAY, 1, 4, 4)
    end

    -- 5. Daily MA20 overlay curve (thin gray line across full viewport)
    if (not is_intraday) and analysis and analysis.ma20_series then
        local ma_thick = math.max(1, math.floor(Screen:scaleBySize(1.2)))
        local prev_mx, prev_my = nil, nil
        for i = 1, n do
            local mv = analysis.ma20_series[i]
            if mv then
                local mx = histIdxToX(i)
                local my = valToY(mv)
                if prev_mx then
                    drawLine(bb, prev_mx, prev_my, mx, my, Blitbuffer.COLOR_DARK_GRAY, ma_thick, nil, nil, px, py, pw, ph)
                end
                prev_mx, prev_my = mx, my
            end
        end
    end

    -- 6. Forecast 80% outer corridor (dotted) + curved central ensemble trend (dashed)
    if has_fc and fc_w > 2 then
        local band_thick = math.max(1, math.floor(Screen:scaleBySize(1)))
        local fc_thick = math.max(2, math.floor(Screen:scaleBySize(2.2)))
        local fc_color = getForecastColor(analysis and analysis.direction)

        local pu_x, pu_y = last_x, last_y
        local pl_x, pl_y = last_x, last_y
        local pm_x, pm_y = last_x, last_y
        local dash_phase = 0

        for k, fc in ipairs(forecast) do
            local fx = fcStepToX(k)
            local fu_y = valToY(fc.upper)
            local fl_y = valToY(fc.lower)
            local fm_y = valToY(fc.mid)

            drawLine(bb, pu_x, pu_y, fx, fu_y, Blitbuffer.COLOR_DARK_GRAY, band_thick, 2, 4, px, py, pw, ph)
            drawLine(bb, pl_x, pl_y, fx, fl_y, Blitbuffer.COLOR_DARK_GRAY, band_thick, 2, 4, px, py, pw, ph)
            dash_phase = drawLine(bb, pm_x, pm_y, fx, fm_y, fc_color, fc_thick, 8, 5, px, py, pw, ph, dash_phase)

            pu_x, pu_y = fx, fu_y
            pl_x, pl_y = fx, fl_y
            pm_x, pm_y = fx, fm_y
        end

        -- Hollow target dot at forecast horizon end
        local dot_r = math.max(3, math.floor(Screen:scaleBySize(3.5)))
        if bb.paintCircle then
            bb:paintCircle(pm_x, pm_y, dot_r, fc_color, math.max(2, math.floor(Screen:scaleBySize(1.5))))
        else
            bb:paintRect(pm_x - dot_r, pm_y - dot_r, dot_r * 2, dot_r * 2, fc_color)
        end
    end

    -- 7. Main historical price curve (crisp bold line)
    local ref_base = (is_intraday and series.prev_close) or points[1].close
    local net_diff = points[n].close - ref_base
    local line_color = getCurveColor(net_diff > 0, net_diff < 0)
    local line_thick = math.max(2, math.floor(Screen:scaleBySize(2.2)))

    for i = 2, n do
        -- Defense-in-depth: never draw a horizontal wrap-back line if upstream timestamps cross a session boundary
        if not (pt_fracs and pt_fracs[i] < pt_fracs[i - 1] - 0.1) then
            local x0 = histIdxToX(i - 1)
            local y0 = valToY(points[i - 1].close)
            local x1 = histIdxToX(i)
            local y1 = valToY(points[i].close)
            drawLine(bb, x0, y0, x1, y1, line_color, line_thick, nil, nil, px, py, pw, ph)
        end
    end

    -- Solid marker dot at the latest real price
    local cur_r = math.max(3, math.floor(Screen:scaleBySize(3)))
    bb:paintRect(last_x - cur_r, last_y - cur_r, cur_r * 2 + 1, cur_r * 2 + 1, line_color)

    -- 8. Plot frame border
    local bw = math.max(1, math.floor(Size.border.default))
    bb:paintBorder(px, py, pw, ph, bw, Blitbuffer.COLOR_DARK_GRAY, 0)

    -- 9. Paint Y-axis labels (right-aligned in left gutter)
    local lbl_pad = Screen:scaleBySize(5)
    lbl_top:paintTo(bb, px - lbl_pad - lbl_top:getSize().w, py)
    lbl_mid:paintTo(bb, px - lbl_pad - lbl_mid:getSize().w, py + math.floor((ph - lbl_mid:getSize().h) / 2))
    lbl_bot:paintTo(bb, px - lbl_pad - lbl_bot:getSize().w, py + ph - lbl_bot:getSize().h)
    lbl_top:free()
    lbl_mid:free()
    lbl_bot:free()

    -- 10. Paint X-axis labels along the bottom (fixed full-session hours for 當日!)
    local label_y = py + ph + Screen:scaleBySize(4)
    local start_txt, mid_txt, end_txt
    if pt_fracs and sess then
        start_txt = sess.start_label
        mid_txt = sess.mid_label
        end_txt = sess.end_label
    else
        start_txt = points[1].label or ""
        mid_txt = points[math.max(1, math.floor((n + 1) / 2))].label or ""
        end_txt = points[n].label or ""
    end

    local x_lbl_start = TextWidget:new{ text = start_txt, face = axis_font, fgcolor = Blitbuffer.COLOR_DARK_GRAY, padding = 0 }
    local x_lbl_mid = TextWidget:new{ text = mid_txt, face = axis_font, fgcolor = Blitbuffer.COLOR_DARK_GRAY, padding = 0 }
    local x_lbl_end = TextWidget:new{ text = end_txt, face = axis_font, fgcolor = Blitbuffer.COLOR_BLACK, padding = 0 }

    local fc_lbl = nil
    local fc_lbl_x = nil
    if has_fc and not mid_session_live and fc_w > 2 then
        local fc_txt = (fc_w >= Screen:scaleBySize(44)) and "集成預測" or "預測"
        fc_lbl = TextWidget:new{
            text = fc_txt,
            face = axis_font,
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            padding = 0,
        }
        local fx_center = split_x + math.floor((fc_w - fc_lbl:getSize().w) / 2)
        fc_lbl_x = clamp(fx_center, px + 2, x + w - fc_lbl:getSize().w - Screen:scaleBySize(2))
    end

    x_lbl_start:paintTo(bb, px, label_y)
    local mid_x = px + math.floor((session_w - x_lbl_mid:getSize().w) / 2)
    if mid_x > px + x_lbl_start:getSize().w + Screen:scaleBySize(6) then
        x_lbl_mid:paintTo(bb, mid_x, label_y)
    end

    local end_right_limit = fc_lbl_x and (fc_lbl_x - Screen:scaleBySize(4)) or (px + session_w - Screen:scaleBySize(2))
    local end_x = math.min(px + session_w - Screen:scaleBySize(2), end_right_limit) - x_lbl_end:getSize().w
    if end_x > mid_x + x_lbl_mid:getSize().w + Screen:scaleBySize(4) then
        x_lbl_end:paintTo(bb, end_x, label_y)
    end
    x_lbl_start:free()
    x_lbl_mid:free()
    x_lbl_end:free()

    if fc_lbl and fc_lbl_x then
        fc_lbl:paintTo(bb, fc_lbl_x, label_y)
        fc_lbl:free()
    end
end

return ChartWidget
