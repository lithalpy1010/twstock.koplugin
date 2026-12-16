--[[--
Multi-Model Quantitative Ensemble Forecast Engine (v2.0) — Pure LuaJIT.

Instead of a single straight-line extrapolation, this engine combines 4 statistical
and historical-pattern models on deep history (~240 trading days or ~270 intraday bars):

1. k-NN Historical Analog Pattern Matching (45%):
   Scans the full historical dataset for the Top-K most similar recent return-shape
   windows (cosine + L2 similarity) and aggregates their actual realized future paths.
2. Holt Damped Exponential Smoothing + Bollinger Mean Reversion (35%):
   Models damped trend velocity with Ornstein-Uhlenbeck pull toward MA20 when stretched.
3. MACD(12,26,9) + RSI(14) Momentum Curvature (20%):
   Models momentum acceleration/deceleration and overbought/oversold inflection curves.
4. RiskMetrics EWMA Dynamic Volatility Cone (lambda = 0.94) + Empirical Analog Dispersion:
   Produces a two-tier probability fan (inner 50% core band + outer 80% corridor).

Note: Statistical / technical estimation for reference only; not investment advice.
--]]

local TrendEngine = {}

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Compute Simple Moving Average series aligned with `closes`.
function TrendEngine.computeSMA(closes, period)
    local out = {}
    local n = #closes
    if n == 0 or period < 1 then return out end
    local running = 0
    for i = 1, n do
        running = running + closes[i]
        if i > period then
            running = running - closes[i - period]
        end
        out[i] = (i >= period) and (running / period) or nil
    end
    return out
end

--- Compute Exponential Moving Average series aligned with `closes`.
function TrendEngine.computeEMA(closes, period)
    local out = {}
    local n = #closes
    if n == 0 then return out end
    local k = 2.0 / (period + 1.0)
    out[1] = closes[1]
    for i = 2, n do
        out[i] = closes[i] * k + out[i - 1] * (1.0 - k)
    end
    return out
end

--- Compute Wilder's RSI(14) (adapts gracefully on shorter series).
function TrendEngine.computeRSI(closes, period)
    local n = #closes
    if n < 3 then return nil end
    local p = math.min(period or 14, n - 1)
    if p < 2 then return nil end

    local avg_gain, avg_loss = 0, 0
    for i = 2, p + 1 do
        local diff = closes[i] - closes[i - 1]
        if diff > 0 then avg_gain = avg_gain + diff else avg_loss = avg_loss - diff end
    end
    avg_gain = avg_gain / p
    avg_loss = avg_loss / p

    for i = p + 2, n do
        local diff = closes[i] - closes[i - 1]
        local g = diff > 0 and diff or 0
        local l = diff < 0 and (-diff) or 0
        avg_gain = (avg_gain * (p - 1) + g) / p
        avg_loss = (avg_loss * (p - 1) + l) / p
    end

    if avg_loss < 1e-12 then
        return (avg_gain < 1e-12) and 50.0 or 100.0
    end
    return 100.0 - (100.0 / (1.0 + avg_gain / avg_loss))
end

--- Compute MACD(12, 26, 9) latest values and histogram acceleration.
function TrendEngine.computeMACD(closes)
    local n = #closes
    if n < 6 then
        return { dif = 0, signal = 0, hist = 0, hist_delta = 0 }
    end
    local fast = math.min(12, math.max(3, math.floor(n * 0.2)))
    local slow = math.min(26, math.max(fast + 2, math.floor(n * 0.45)))
    local sig_p = math.min(9, math.max(3, math.floor(n * 0.15)))

    local ema_f = TrendEngine.computeEMA(closes, fast)
    local ema_s = TrendEngine.computeEMA(closes, slow)
    local dif_series = {}
    for i = 1, n do
        dif_series[i] = ema_f[i] - ema_s[i]
    end
    local sig_series = TrendEngine.computeEMA(dif_series, sig_p)
    local hist_now = dif_series[n] - sig_series[n]
    local hist_prev = (n >= 2) and (dif_series[n - 1] - sig_series[n - 1]) or hist_now
    return {
        dif = dif_series[n],
        signal = sig_series[n],
        hist = hist_now,
        hist_delta = hist_now - hist_prev,
    }
end

--- Compute Bollinger Band (20-period) stats at latest point.
function TrendEngine.computeBollinger(closes, period)
    local n = #closes
    local p = math.min(period or 20, n)
    if p < 2 then
        return { mid = closes[n] or 0, std = 0, z = 0, pct_b = 0.5 }
    end
    local sum = 0
    for i = n - p + 1, n do sum = sum + closes[i] end
    local mean = sum / p
    local var = 0
    for i = n - p + 1, n do
        local d = closes[i] - mean
        var = var + d * d
    end
    local std = math.sqrt(var / p)
    local z = (std > 1e-9) and ((closes[n] - mean) / std) or 0
    local pct_b = (std > 1e-9) and ((closes[n] - (mean - 2 * std)) / (4 * std)) or 0.5
    return { mid = mean, std = std, z = z, pct_b = pct_b }
end

--- Compute log returns and RiskMetrics EWMA volatility (lambda = 0.94).
function TrendEngine.computeEwmaVolatility(closes, lambda)
    local n = #closes
    local returns = {}
    for i = 2, n do
        if closes[i] > 0 and closes[i - 1] > 0 then
            returns[i - 1] = math.log(closes[i] / closes[i - 1])
        else
            returns[i - 1] = 0
        end
    end
    local nr = #returns
    if nr == 0 then
        return returns, 0.005
    end
    -- Seed initial variance with sample variance of first few bars
    local seed_n = math.min(nr, 10)
    local var_ewma = 0
    for i = 1, seed_n do
        var_ewma = var_ewma + returns[i] * returns[i]
    end
    var_ewma = var_ewma / seed_n
    local lam = lambda or 0.94
    for i = 2, nr do
        var_ewma = lam * var_ewma + (1.0 - lam) * (returns[i] * returns[i])
    end
    local sigma = math.sqrt(math.max(var_ewma, 1e-8))
    sigma = clamp(sigma, 0.002, 0.08)
    return returns, sigma
end

--- Model 1: k-NN Historical Analog Pattern Matching.
-- Matches the latest L-bar normalized log-return shape against all past windows
-- and averages their actual realized future cumulative return paths.
function TrendEngine.knnAnalogForecast(closes, returns, horizon, pattern_len, top_k, ewma_sigma)
    local n = #closes
    local nr = #returns -- returns[i] corresponds to closes[i+1] / closes[i]
    local L = pattern_len or 10
    local K = top_k or 7

    -- Need enough historical windows before the current window
    local max_end_r = nr - horizon - 2
    if nr < L + horizon + 6 or max_end_r <= L then
        return nil
    end

    -- Build normalized query vector from the latest L returns
    local function normalizeVec(start_r)
        local mean = 0
        for j = 0, L - 1 do
            mean = mean + returns[start_r + j]
        end
        mean = mean / L
        local norm2 = 0
        local vec = {}
        for j = 0, L - 1 do
            local v = returns[start_r + j] - mean
            vec[j + 1] = v
            norm2 = norm2 + v * v
        end
        local norm = math.sqrt(norm2)
        if norm < 1e-9 then
            return nil, 0, mean
        end
        for j = 1, L do
            vec[j] = vec[j] / norm
        end
        return vec, norm, mean
    end

    local q_vec, q_norm, q_mean = normalizeVec(nr - L + 1)
    if not q_vec then
        return nil
    end

    -- Scan every candidate historical window
    local candidates = {}
    for end_r = L, max_end_r do
        local c_vec, c_norm, c_mean = normalizeVec(end_r - L + 1)
        if c_vec then
            local dot = 0
            local l2 = 0
            for j = 1, L do
                dot = dot + q_vec[j] * c_vec[j]
                local diff = q_vec[j] - c_vec[j]
                l2 = l2 + diff * diff
            end
            -- Combine directional cosine similarity [-1, 1] + scale/regime proximity
            local cos_sim = clamp((dot + 1.0) * 0.5, 0, 1)
            local l2_sim = 1.0 / (1.0 + math.sqrt(l2))
            local vol_ratio = math.min(q_norm, c_norm) / math.max(q_norm, c_norm)
            -- Sign-agreement bonus on recent cumulative drift
            local drift_bonus = ((q_mean * c_mean) >= 0) and 1.0 or 0.88
            local sim = (0.58 * cos_sim + 0.27 * l2_sim + 0.15 * vol_ratio) * drift_bonus
            candidates[#candidates + 1] = {
                end_r = end_r,
                close_idx = end_r + 1, -- index in closes[] at end of pattern
                sim = sim,
            }
        end
    end

    if #candidates < 3 then
        return nil
    end

    table.sort(candidates, function(a, b) return a.sim > b.sim end)

    -- Pick Top-K non-overlapping analogs (at least 3 bars apart)
    local selected = {}
    for _, cand in ipairs(candidates) do
        local too_close = false
        for _, sel in ipairs(selected) do
            if math.abs(cand.end_r - sel.end_r) < 3 then
                too_close = true
                break
            end
        end
        if not too_close then
            selected[#selected + 1] = cand
            if #selected >= K then break end
        end
    end

    if #selected < 2 then
        return nil
    end

    -- Aggregate realized future log-return paths weighted by similarity^4
    local w_sum = 0
    local avg_sim = 0
    local up_w = 0
    local path_cum = {}
    local paths_raw = {}
    local weights = {}
    for k = 1, horizon do path_cum[k] = 0 end

    for idx, sel in ipairs(selected) do
        local w = math.max(0.05, sel.sim) ^ 4
        weights[idx] = w
        w_sum = w_sum + w
        avg_sim = avg_sim + sel.sim

        local base_p = closes[sel.close_idx]
        local p_arr = {}
        for k = 1, horizon do
            local fut_p = closes[sel.close_idx + k]
            local cum_r = (fut_p and base_p and base_p > 0) and math.log(fut_p / base_p) or 0
            -- Guard against extreme split/outlier anomalies
            cum_r = clamp(cum_r, -0.25, 0.25)
            p_arr[k] = cum_r
            path_cum[k] = path_cum[k] + w * cum_r
        end
        paths_raw[idx] = p_arr
        local end_r_val = p_arr[horizon]
        local scale_r = math.max((ewma_sigma or 0.005) * math.sqrt(horizon) * 0.6, 0.003)
        -- Soft directional contribution in [0, 1] so tiny sub-noise wiggles count near 0.5 (neutral)
        local soft_up = 0.5 + 0.5 * clamp(end_r_val / scale_r, -1, 1)
        up_w = up_w + w * soft_up
    end

    avg_sim = avg_sim / #selected
    local spread = {}
    for k = 1, horizon do
        path_cum[k] = path_cum[k] / w_sum
        local var_k = 0
        for idx = 1, #selected do
            local d = paths_raw[idx][k] - path_cum[k]
            var_k = var_k + weights[idx] * d * d
        end
        spread[k] = math.sqrt(var_k / w_sum)
    end

    return {
        path_cum = path_cum,
        spread = spread,
        match_count = #selected,
        sample_size = n,
        avg_sim = avg_sim,
        up_prob = up_w / w_sum,
    }
end

--- Model 2: Holt's Damped Double Exponential Smoothing + Bollinger Mean Reversion.
-- Returns cumulative log-return path for k = 1..horizon.
function TrendEngine.holtMeanRevertPath(closes, horizon, boll, sigma)
    local n = #closes
    local log_p = {}
    for i = 1, n do
        log_p[i] = math.log(math.max(closes[i], 1e-6))
    end

    local alpha = 0.32
    local beta = 0.14
    local phi = 0.80
    local level = log_p[1]
    local trend = (n >= 2) and (log_p[2] - log_p[1]) or 0
    for i = 2, n do
        local prev_l = level
        local prev_t = trend
        level = alpha * log_p[i] + (1.0 - alpha) * (prev_l + phi * prev_t)
        trend = beta * (level - prev_l) + (1.0 - beta) * phi * prev_t
    end

    -- Clamp trend per step to ±0.9*sigma so single crash bar doesn't explode exponentially
    trend = clamp(trend, -sigma * 0.9, sigma * 0.9)

    local last_log = log_p[n]
    local ma_log = (boll and boll.mid > 0) and math.log(boll.mid) or last_log
    -- Mean-reversion pull activates smoothly when stretched past ±1.0σ from MA20
    local stretch = (boll and math.abs(boll.z) > 1.0) and clamp((math.abs(boll.z) - 1.0) * 0.08, 0, 0.16) or 0.03

    local path_cum = {}
    local cur = last_log
    local v = trend
    for k = 1, horizon do
        v = v * phi
        local pull = (ma_log - cur) * stretch
        cur = cur + v + pull
        path_cum[k] = cur - last_log
    end
    return path_cum
end

--- Model 3: MACD(12,26,9) + RSI(14) Momentum Curvature Path.
-- Captures turning-point deceleration and oversold/overbought rebound curvature.
function TrendEngine.momentumCurvaturePath(closes, horizon, macd, rsi, sigma)
    local n = #closes
    local last_p = closes[n]
    if last_p <= 0 then
        local z = {}
        for k = 1, horizon do z[k] = 0 end
        return z
    end

    -- Normalize MACD histogram & its acceleration into log-return units
    local hist_norm = clamp((macd.hist / last_p) * 1.4, -sigma * 0.8, sigma * 0.8)
    local accel_norm = clamp((macd.hist_delta / last_p) * 2.2, -sigma * 0.5, sigma * 0.5)

    -- RSI curvature bias: oversold (<32) gently curves upward after initial dip; overbought (>68) curves down
    local rsi_curve = 0
    if rsi then
        if rsi < 32 then
            rsi_curve = ((32 - rsi) / 32) * sigma * 0.35
        elseif rsi > 68 then
            rsi_curve = -((rsi - 68) / 32) * sigma * 0.35
        end
    end

    local path_cum = {}
    local cum = 0
    local vel = hist_norm * 0.55
    for k = 1, horizon do
        -- Momentum decays while acceleration & RSI elasticity bend the curve over later steps
        local late_factor = (k / horizon)
        vel = vel * 0.76 + accel_norm * (0.55 ^ (k - 1)) + rsi_curve * late_factor * 0.45
        vel = clamp(vel, -sigma * 0.85, sigma * 0.85)
        cum = cum + vel
        path_cum[k] = cum
    end
    return path_cum
end

--- Compute Taiwan standard Stochastic Oscillator K(9,3) & D(9,3) over OHLC bars.
function TrendEngine.computeKD(bars, period)
    period = period or 9
    local n = #(bars or {})
    local k_arr, d_arr = {}, {}
    if n == 0 then return k_arr, d_arr end
    local prev_k, prev_d = 50.0, 50.0
    for i = 1, n do
        local start_j = math.max(1, i - period + 1)
        local hi, lo = -math.huge, math.huge
        for j = start_j, i do
            local b = bars[j]
            local bh = b.high or b.close
            local bl = b.low or b.close
            if bh and bh > hi then hi = bh end
            if bl and bl < lo then lo = bl end
        end
        local c = bars[i].close
        local rsv = 50.0
        if c and hi > lo then
            rsv = ((c - lo) / (hi - lo)) * 100.0
        end
        local k_val = (2.0 / 3.0) * prev_k + (1.0 / 3.0) * rsv
        local d_val = (2.0 / 3.0) * prev_d + (1.0 / 3.0) * k_val
        k_val = clamp(k_val, 0.0, 100.0)
        d_val = clamp(d_val, 0.0, 100.0)
        k_arr[i] = k_val
        d_arr[i] = d_val
        prev_k, prev_d = k_val, d_val
    end
    return k_arr, d_arr
end

--- Run full multi-model ensemble analysis & curved multi-step forecast.
-- Uses `series.model_points` (full 1y / 5d history) for modeling and aligns
-- `ma20_series` to `series.points` (displayed viewport).
function TrendEngine.analyze(series)
    if not series or type(series.points) ~= "table" or #series.points < 2 then
        return nil
    end

    local display_pts = series.points
    local model_pts = (type(series.model_points) == "table" and #series.model_points >= #display_pts)
        and series.model_points or display_pts

    local closes = {}
    for i = 1, #model_pts do
        closes[i] = model_pts[i].close
    end

    local n = #closes
    local last_price = closes[n]
    local is_intraday = (series.timeframe == "intraday")

    -- Technical indicators computed on FULL historical series (so MA20 covers entire viewport!)
    local full_ma5 = TrendEngine.computeSMA(closes, 5)
    local ma20_period = (n >= 20) and 20 or math.max(5, math.floor(n * 0.6))
    local full_ma20 = TrendEngine.computeSMA(closes, ma20_period)
    local ma5 = full_ma5[n]
    local ma20 = full_ma20[n]
    local rsi = TrendEngine.computeRSI(closes, 14)
    local macd = TrendEngine.computeMACD(closes)
    local boll = TrendEngine.computeBollinger(closes, ma20_period)
    local returns, ewma_sigma = TrendEngine.computeEwmaVolatility(closes, 0.94)

    -- Slice MA20 tail to align 1-to-1 with display_pts
    local disp_n = #display_pts
    local ma20_display = {}
    local offset = n - disp_n
    for i = 1, disp_n do
        ma20_display[i] = full_ma20[offset + i]
    end

    -- Choose forecast horizon & k-NN pattern length by timeframe
    local horizon, horizon_label, pattern_len
    if is_intraday then
        horizon = 8
        horizon_label = "短線推估(+40分)"
        pattern_len = 10
    elseif series.timeframe == "5d" then
        horizon = 10
        horizon_label = "短線 5 日後續推估"
        pattern_len = 10
    elseif series.timeframe == "6m" then
        horizon = 12
        horizon_label = "未來 12 交易日推估"
        pattern_len = 12
    elseif series.timeframe == "3m" then
        horizon = 10
        horizon_label = "未來 10 交易日推估"
        pattern_len = 10
    else
        horizon = 7
        horizon_label = "未來 7 交易日推估"
        pattern_len = 8
    end

    -- Run the 3 trajectory sub-models
    local knn = TrendEngine.knnAnalogForecast(closes, returns, horizon, pattern_len, 7, ewma_sigma)
    local holt_path = TrendEngine.holtMeanRevertPath(closes, horizon, boll, ewma_sigma)
    local mom_path = TrendEngine.momentumCurvaturePath(closes, horizon, macd, rsi, ewma_sigma)

    -- Ensemble blend weights
    local w_knn, w_holt, w_mom
    if knn then
        -- Scale k-NN weight dynamically by match quality (0.38..0.52)
        w_knn = clamp(0.35 + (knn.avg_sim - 0.5) * 0.4, 0.35, 0.50)
        w_holt = (1.0 - w_knn) * 0.62
        w_mom = 1.0 - w_knn - w_holt
    else
        w_knn, w_holt, w_mom = 0.0, 0.65, 0.35
    end

    -- Combine step-by-step curved trajectory + two-tier volatility fan (50% core + 80% outer)
    local forecast = {}
    for k = 1, horizon do
        local knn_r = knn and knn.path_cum[k] or 0
        local ens_r = w_knn * knn_r + w_holt * holt_path[k] + w_mom * mom_path[k]
        local mid_p = math.max(0.01, last_price * math.exp(ens_r))

        -- Dynamic volatility cone: EWMA sqrt(k) blended with empirical k-NN path dispersion
        local ewma_step = ewma_sigma * math.sqrt(k)
        local emp_step = (knn and knn.spread[k]) or ewma_step
        local combined_sig = knn and (0.55 * ewma_step + 0.45 * emp_step) or ewma_step
        combined_sig = math.max(combined_sig, 0.0025 * math.sqrt(k))

        -- 50% core quantile (±0.674σ) and 80% outer corridor (±1.28σ)
        local inner_hi = mid_p * math.exp(0.674 * combined_sig)
        local inner_lo = math.max(0.01, mid_p * math.exp(-0.674 * combined_sig))
        local outer_hi = mid_p * math.exp(1.28 * combined_sig)
        local outer_lo = math.max(0.01, mid_p * math.exp(-1.28 * combined_sig))

        forecast[k] = {
            step = k,
            mid = mid_p,
            inner_high = inner_hi,
            inner_low = inner_lo,
            upper = outer_hi,
            lower = outer_lo,
            knn_mid = knn and (last_price * math.exp(knn_r)) or nil,
        }
    end

    -- Composite trend score (-100..+100) from ensemble return + k-NN win-rate + MA/MACD/RSI
    local end_fc = forecast[horizon]
    local end_pct = (last_price > 0) and (((end_fc.mid - last_price) / last_price) * 100.0) or 0
    local norm_proj = (ewma_sigma > 0) and (math.log(end_fc.mid / last_price) / (ewma_sigma * math.sqrt(horizon))) or 0

    local proj_score = clamp(norm_proj * 1.15, -1, 1) * 40
    local knn_score = knn and clamp((knn.up_prob - 0.5) * 2.2, -1, 1) * 20 or 0
    local ma_score = 0
    if ma5 and ma20 and ma20 > 0 then
        local c_ma = ((last_price - ma5) / ma5) * 16 + ((ma5 - ma20) / ma20) * 12
        ma_score = clamp(c_ma, -1, 1) * 22
    end
    local rsi_score = rsi and clamp((rsi - 50) / 25, -1, 1) * 10 or 0
    local macd_score = (last_price > 0) and clamp((macd.hist / last_price) * 45, -1, 1) * 8 or 0

    local score = math.floor(proj_score + knn_score + ma_score + rsi_score + macd_score + 0.5)
    score = clamp(score, -100, 100)

    local rsi_note = nil
    if rsi then
        if rsi >= 72 then rsi_note = "偏熱"
        elseif rsi <= 28 then rsi_note = "超賣" end
    end

    local label, arrow, direction
    if score >= 44 then
        label, arrow, direction = "偏多上行", "▲", 1
    elseif score >= 18 then
        label, arrow, direction = "震盪偏多", "↗", 1
    elseif score > -18 then
        label, arrow, direction = "區間盤整", "━", 0
    elseif score > -44 then
        label, arrow, direction = "震盪偏空", "↘", -1
    else
        label, arrow, direction = "偏空下行", "▼", -1
    end

    return {
        timeframe = series.timeframe,
        is_intraday = is_intraday,
        last_price = last_price,
        sample_size = n,
        ma5 = ma5,
        ma20 = ma20,
        ma20_period = ma20_period,
        ma20_series = ma20_display,
        rsi = rsi,
        rsi_note = rsi_note,
        macd_hist = macd.hist,
        macd_delta = macd.hist_delta,
        boll_z = boll.z,
        ewma_vol_pct = ewma_sigma * 100.0,
        knn = knn,
        weights = { knn = w_knn, holt = w_holt, mom = w_mom },
        score = score,
        direction = direction,
        label = label,
        arrow = arrow,
        horizon = horizon,
        horizon_label = horizon_label,
        forecast = forecast,
        target_mid = end_fc.mid,
        target_core_low = end_fc.inner_low,
        target_core_high = end_fc.inner_high,
        target_low = end_fc.lower,
        target_high = end_fc.upper,
        target_pct = end_pct,
    }
end

return TrendEngine
