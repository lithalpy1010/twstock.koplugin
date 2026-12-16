--[[--
TWSE / TPEx MIS API client, data formatting, Taiwan market hours,
and price/percentage alert evaluation engine.

Pure Lua logic (with lazy-loaded KOReader network/JSON modules) so it can
be tested standalone under LuaJIT as well as on Kindle KOReader.
--]]

local TwseApi = {}

TwseApi.API_BASE = "https://mis.twse.com.tw/stock/api/getStockInfo.jsp"
TwseApi.REFERER = "https://mis.twse.com.tw/stock/fibest.jsp"
TwseApi.USER_AGENT = "Mozilla/5.0 (Linux; Kindle) KOReader-TWStock/1.0"

TwseApi.INDEX_TSE = "t00"
TwseApi.INDEX_OTC = "o00"
TwseApi.INDEX_TXF_NIGHT = "TXF_NIGHT"
TwseApi.INDEX_TOPIX = ".TOPX"

TwseApi.DEFAULT_WATCHLIST = {
    { code = "2330",   ex = "tse", name = "台積電" },
    { code = "0050",   ex = "tse", name = "元大台灣50" },
    { code = "2317",   ex = "tse", name = "鴻海" },
    { code = "2454",   ex = "tse", name = "聯發科" },
    { code = "6640",   ex = "otc", name = "均華" },
    { code = "3189",   ex = "tse", name = "景碩" },
    { code = "8039",   ex = "tse", name = "台虹" },
    { code = "3036",   ex = "tse", name = "文曄" },
    { code = "00406A", ex = "tse", name = "主動中信台灣收益" },
    { code = "00981A", ex = "tse", name = "主動統一台股增長" },
    { code = "4958",   ex = "tse", name = "臻鼎-KY" },
}

-- Taiwan Standard Time offset (UTC+8, no DST)
local TST_OFFSET_SEC = 8 * 3600

--- Normalize and validate a Taiwan stock/ETF code (e.g. "2330", "0050", "00406A").
function TwseApi.normalizeCode(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local cleaned = raw:gsub("^%s+", ""):gsub("%s+$", ""):upper()
    if cleaned == "" then
        return nil
    end
    -- Taiwan stock / ETF / warrant / DR codes are 4-6 alphanumeric characters
    if not cleaned:match("^[0-9A-Z]+$") or #cleaned < 2 or #cleaned > 10 then
        return nil
    end
    return cleaned
end

--- Parse a numeric field from TWSE MIS JSON (returns nil for "-", "", nil).
function TwseApi.parseNumber(val)
    if val == nil then
        return nil
    end
    if type(val) == "number" then
        if val ~= val then return nil end -- NaN guard
        return val
    end
    if type(val) ~= "string" then
        return nil
    end
    local s = val:gsub(",", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" or s == "-" or s == "--" then
        return nil
    end
    return tonumber(s)
end

--- Extract the first valid numeric price from an underscore-delimited five-level order book string.
-- Example: "2010.0000_2005.0000_2000.0000_" -> 2010.0
function TwseApi.firstOrderBookPrice(book_str)
    if type(book_str) ~= "string" or book_str == "" or book_str == "-" then
        return nil
    end
    for token in book_str:gmatch("[^_]+") do
        local num = TwseApi.parseNumber(token)
        if num and num > 0 then
            return num
        end
    end
    return nil
end

--- Format an integer with thousands separators (e.g. 32658 -> "32,658").
function TwseApi.formatInt(val)
    local n = TwseApi.parseNumber(val)
    if not n then
        return "--"
    end
    local sign = ""
    if n < 0 then
        sign = "-"
        n = -n
    end
    local s = string.format("%.0f", math.floor(n + 0.5))
    local formatted = s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
    return sign .. formatted
end

--- Add thousands commas to a numeric string with optional fractional part.
local function addCommas(num_str)
    local sign, int_part, frac_part = num_str:match("^([+-]?)(%d+)(%.?%d*)$")
    if not int_part then
        return num_str
    end
    local grouped = int_part:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
    return sign .. grouped .. frac_part
end

--- Choose display decimal precision matching Taiwan stock tick sizes and Fig2 conventions.
function TwseApi.getPriceDecimals(price, is_index)
    if is_index then
        return 2
    end
    local abs_p = math.abs(price or 0)
    if abs_p >= 1000 then
        -- Whole number prices >= 1000 display without decimals (e.g., 2,010, 3,485)
        if math.abs(abs_p - math.floor(abs_p + 0.5)) < 1e-6 then
            return 0
        end
        return 1
    elseif abs_p >= 100 then
        -- Tick size 0.5 or 1.0 -> 1 decimal (e.g., 206.0, 427.5, 633.0)
        -- Preserve 2 decimals only if there is a non-zero hundredth digit
        local rounded1 = math.floor(abs_p * 10 + 0.5) / 10
        if math.abs(abs_p - rounded1) > 1e-4 then
            return 2
        end
        return 1
    else
        -- Below 100 (stocks & ETFs): 2 decimals (e.g., 86.15, 6.05, 19.65)
        return 2
    end
end

--- Format a price or index value cleanly with commas and appropriate decimals.
function TwseApi.formatPrice(val, is_index, forced_decimals)
    local n = TwseApi.parseNumber(val)
    if not n then
        return "--"
    end
    local decimals = forced_decimals
    if decimals == nil then
        decimals = TwseApi.getPriceDecimals(n, is_index)
    end
    local raw = string.format("%." .. tostring(decimals) .. "f", n)
    -- Avoid "-0.00"
    if raw == "-0" or raw == "-0.0" or raw == "-0.00" then
        raw = raw:sub(2)
    end
    return addCommas(raw)
end

--- Format price change with direction symbol ("▲", "▼", or "").
function TwseApi.formatChange(change, ref_price, is_index)
    if change == nil then
        return "--"
    end
    local decimals = TwseApi.getPriceDecimals(ref_price or math.abs(change), is_index)
    -- For stocks >= 1000 where change has fractional .5 (rare), keep 1 decimal
    if not is_index and decimals == 0 and math.abs(change - math.floor(change + 0.5)) > 1e-6 then
        decimals = 1
    end
    if math.abs(change) < 1e-6 then
        return TwseApi.formatPrice(0, is_index, decimals)
    end
    local prefix = change > 0 and "▲" or "▼"
    return prefix .. TwseApi.formatPrice(math.abs(change), is_index, decimals)
end

--- Format percentage change (e.g. "+1.25%", "-4.74%", "0.00%").
function TwseApi.formatPercent(pct)
    if pct == nil then
        return "--"
    end
    if math.abs(pct) < 0.005 then
        return "0.00%"
    end
    if pct > 0 then
        return string.format("+%.2f%%", pct)
    else
        return string.format("%.2f%%", pct)
    end
end

--- Format TWSE MIS date+time ("20261215", "13:30:00") -> "12/15 13:30" (consistent with global indices).
function TwseApi.formatDataTime(d, t)
    local d_str = (type(d) == "string") and d:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local t_str = (type(t) == "string") and t:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if #d_str == 8 and d_str:match("^%d%d%d%d%d%d%d%d$") then
        d_str = d_str:sub(5, 6) .. "/" .. d_str:sub(7, 8)
    end
    local hhmm = t_str:match("^(%d%d:%d%d):%d%d$")
    if hhmm then
        t_str = hhmm
    end
    if d_str ~= "" and t_str ~= "" then
        return string.format("%s %s", d_str, t_str)
    elseif t_str ~= "" then
        return t_str
    elseif d_str ~= "" then
        return d_str
    end
    return "--"
end

--- Return Taiwan local time table (UTC+8), independent of Kindle OS timezone.
function TwseApi.getTaiwanTime(now_utc)
    local ts = now_utc or os.time()
    return os.date("!*t", ts + TST_OFFSET_SEC)
end

--- Format current Taiwan clock time as "HH:MM".
function TwseApi.formatTaiwanClock(now_utc)
    local tw = TwseApi.getTaiwanTime(now_utc)
    return string.format("%02d:%02d", tw.hour, tw.min)
end

--- Format current Taiwan clock time as "HH:MM:SS".
function TwseApi.formatTaiwanClockSec(now_utc)
    local tw = TwseApi.getTaiwanTime(now_utc)
    return string.format("%02d:%02d:%02d", tw.hour, tw.min, tw.sec)
end

--- Determine whether US Eastern Time is currently observing Daylight Saving Time (EDT = UTC-4).
-- US DST: 2nd Sunday of March 07:00 UTC to 1st Sunday of November 06:00 UTC.
function TwseApi.isUsDst(now_utc)
    local ts = now_utc or os.time()
    local u = os.date("!*t", ts)
    if u.month < 3 or u.month > 11 then return false end
    if u.month > 3 and u.month < 11 then return true end
    local first_wday = ((u.wday - (u.day - 1) - 1) % 7) + 1 -- 1=Sun..7=Sat
    local first_sun = 1 + ((8 - first_wday) % 7)
    if u.month == 3 then
        local second_sun = first_sun + 7
        return (u.day > second_sun) or (u.day == second_sun and u.hour >= 7)
    else
        -- November
        return (u.day < first_sun) or (u.day == first_sun and u.hour < 6)
    end
end

--------------------------------------------------------------------------------
-- Configurable & Online-Syncable Global Market Trading Hours (v2.5)
--------------------------------------------------------------------------------

TwseApi.MARKET_ORDER = { "TW", "TW_NIGHT", "US", "US_FUTURES", "JP", "KR", "CN", "HK", "EU" }

TwseApi.DEFAULT_MARKET_HOURS = {
    TW = {
        label = "台灣日盤",
        tz_label = "TST",
        tz_type = "fixed",
        tz_offset = 8 * 3600,
        open_min = 8 * 60 + 55,
        close_min = 13 * 60 + 35,
        session_open = 9 * 60,
        session_close = 13 * 60 + 30,
        delay_grace = 0,
        probe_symbol = "^TWII",
    },
    TW_NIGHT = {
        label = "台指期夜盤",
        tz_label = "TST",
        tz_type = "fixed",
        tz_offset = 8 * 3600,
        open_min = 15 * 60,
        close_min = 5 * 60 + 5,
        session_open = 15 * 60,
        session_close = 5 * 60,
        crosses_midnight = true,
        delay_grace = 0,
    },
    US = {
        label = "美股（美東）",
        tz_label = "ET",
        tz_type = "us_et",
        tz_offset = -5 * 3600,
        open_min = 9 * 60 + 30,
        close_min = 16 * 60 + 5,
        session_open = 9 * 60 + 30,
        session_close = 16 * 60,
        delay_grace = 0,
        probe_symbol = "^GSPC",
    },
    US_FUTURES = {
        label = "美股期貨夜盤（美東）",
        tz_label = "ET",
        tz_type = "us_et",
        tz_offset = -5 * 3600,
        open_min = 18 * 60,
        close_min = 17 * 60,
        session_open = 18 * 60,
        session_close = 17 * 60,
        crosses_midnight = true,
        sun_open = true,
        delay_grace = 0,
        probe_symbol = "ES=F",
    },
    JP = {
        label = "日股（東京）",
        tz_label = "JST",
        tz_type = "fixed",
        tz_offset = 9 * 3600,
        open_min = 9 * 60,
        close_min = 15 * 60 + 35,
        session_open = 9 * 60,
        session_close = 15 * 60 + 30,
        delay_grace = 35,
        probe_symbol = "^N225",
    },
    KR = {
        label = "韓股（首爾）",
        tz_label = "KST",
        tz_type = "fixed",
        tz_offset = 9 * 3600,
        open_min = 9 * 60,
        close_min = 15 * 60 + 35,
        session_open = 9 * 60,
        session_close = 15 * 60 + 30,
        delay_grace = 35,
        probe_symbol = "^KS11",
    },
    CN = {
        label = "陸股（滬深）",
        tz_label = "CST",
        tz_type = "fixed",
        tz_offset = 8 * 3600,
        open_min = 9 * 60 + 10,
        close_min = 15 * 60 + 5,
        session_open = 9 * 60 + 30,
        session_close = 15 * 60,
        delay_grace = 25,
        probe_symbol = "000001.SS",
    },
    HK = {
        label = "港股（香港）",
        tz_label = "HKT",
        tz_type = "fixed",
        tz_offset = 8 * 3600,
        open_min = 9 * 60,
        close_min = 16 * 60 + 10,
        session_open = 9 * 60 + 30,
        session_close = 16 * 60,
        delay_grace = 25,
        probe_symbol = "^HSI",
    },
    EU = {
        label = "歐股（法蘭克福/倫敦）",
        tz_label = "CET",
        tz_type = "fixed",
        tz_offset = 1 * 3600,
        open_min = 9 * 60,
        close_min = 17 * 60 + 35,
        session_open = 9 * 60,
        session_close = 17 * 60 + 30,
        delay_grace = 25,
        probe_symbol = "^GDAXI",
    },
}

local function cloneMarketCfg(src)
    local out = {}
    for k, v in pairs(src) do out[k] = v end
    return out
end

local function buildDefaultMarketHours()
    local m = {}
    for k, v in pairs(TwseApi.DEFAULT_MARKET_HOURS) do
        m[k] = cloneMarketCfg(v)
    end
    return m
end

TwseApi.MARKET_HOURS = buildDefaultMarketHours()

local function fmtMinOfDay(m)
    local norm = m % (24 * 60)
    return string.format("%02d:%02d", math.floor(norm / 60), norm % 60)
end

local function getMarketTzOffset(cfg, ts)
    if cfg.tz_type == "us_et" then
        return TwseApi.isUsDst(ts) and (-4 * 3600) or (-5 * 3600)
    end
    return cfg.tz_offset or TST_OFFSET_SEC
end

--- Parse a trading-hour range string like "09:30-16:00" or "04:00-20:00" into (open_min, close_min).
function TwseApi.parseHourRange(raw)
    if type(raw) ~= "string" then return nil, nil end
    local s = raw:gsub("%s+", ""):gsub("～", "-"):gsub("~", "-")
    local h1, m1, h2, m2 = s:match("^(%d%d?):(%d%d)%-(%d%d?):(%d%d)$")
    if not h1 then return nil, nil end
    h1, m1, h2, m2 = tonumber(h1), tonumber(m1), tonumber(h2), tonumber(m2)
    if not h1 or not m1 or not h2 or not m2 then return nil, nil end
    if h1 < 0 or h1 > 23 or m1 < 0 or m1 > 59 or h2 < 0 or h2 > 23 or m2 < 0 or m2 > 59 then
        return nil, nil
    end
    return h1 * 60 + m1, h2 * 60 + m2
end

--- Format a market's active open-close trading hours as "HH:MM-HH:MM".
function TwseApi.formatHourRange(market)
    local cfg = (type(market) == "table") and market or (TwseApi.MARKET_HOURS[market] or TwseApi.DEFAULT_MARKET_HOURS.TW)
    local o = cfg.session_open or cfg.open_min or (9 * 60)
    local c = cfg.session_close or cfg.close_min or (13 * 60 + 30)
    return string.format("%s-%s", fmtMinOfDay(o), fmtMinOfDay(c))
end

--- Export minimal custom market-hours override table (or all current ranges for persistence).
function TwseApi.getCustomMarketHoursMap()
    local out = {}
    for _, key in ipairs(TwseApi.MARKET_ORDER) do
        local cur = TwseApi.MARKET_HOURS[key]
        local def = TwseApi.DEFAULT_MARKET_HOURS[key]
        if cur and def then
            if cur.open_min ~= def.open_min or cur.close_min ~= def.close_min
                or cur.session_open ~= def.session_open or cur.session_close ~= def.session_close
                or (cur.tz_type == "fixed" and cur.tz_offset ~= def.tz_offset)
            then
                out[key] = {
                    open_min = cur.open_min,
                    close_min = cur.close_min,
                    session_open = cur.session_open,
                    session_close = cur.session_close,
                    crosses_midnight = cur.crosses_midnight == true,
                    tz_offset = cur.tz_offset,
                }
            end
        end
    end
    return out
end

--- Apply saved/user custom market-hours overrides on top of defaults (pass nil/{} to reset all).
function TwseApi.setCustomMarketHours(overrides)
    TwseApi.MARKET_HOURS = buildDefaultMarketHours()
    if type(overrides) ~= "table" then
        return TwseApi.MARKET_HOURS
    end
    for key, ov in pairs(overrides) do
        local cfg = TwseApi.MARKET_HOURS[key]
        if cfg and type(ov) == "table" then
            local s_open = tonumber(ov.session_open) or tonumber(ov.open_min)
            local s_close = tonumber(ov.session_close) or tonumber(ov.close_min)
            if s_open and s_close then
                cfg.session_open = s_open % (24 * 60)
                cfg.session_close = s_close % (24 * 60)
                cfg.open_min = tonumber(ov.open_min) and (tonumber(ov.open_min) % (24 * 60)) or cfg.session_open
                cfg.close_min = tonumber(ov.close_min) and (tonumber(ov.close_min) % (24 * 60)) or math.min(23 * 60 + 59, cfg.session_close + 5)
                cfg.crosses_midnight = (ov.crosses_midnight ~= nil) and (ov.crosses_midnight == true) or (cfg.open_min > cfg.close_min)
            end
            if cfg.tz_type == "fixed" and tonumber(ov.tz_offset) then
                cfg.tz_offset = tonumber(ov.tz_offset)
            end
        elseif cfg and type(ov) == "string" then
            local o_min, c_min = TwseApi.parseHourRange(ov)
            if o_min and c_min then
                cfg.session_open = o_min
                cfg.session_close = c_min
                cfg.open_min = o_min
                cfg.close_min = (o_min > c_min) and ((c_min + 5) % (24 * 60)) or math.min(23 * 60 + 59, c_min + 5)
                cfg.crosses_midnight = (o_min > c_min)
            end
        end
    end
    return TwseApi.MARKET_HOURS
end

--- Online-sync latest exchange trading hours from Yahoo Finance `meta.currentTradingPeriod`.
-- Returns { overrides = table, updated = count, lines = { ... } }, err
function TwseApi.syncMarketHoursFromExchange()
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local overrides = TwseApi.getCustomMarketHoursMap()
    local updated = 0
    local lines = {}

    for _, key in ipairs(TwseApi.MARKET_ORDER) do
        local def = TwseApi.DEFAULT_MARKET_HOURS[key]
        if def and def.probe_symbol and key ~= "US_FUTURES" then
            local sym = def.probe_symbol:gsub("%^", "%%5E"):gsub("=", "%%3D")
            local url = string.format("https://query1.finance.yahoo.com/v8/finance/chart/%s?interval=1d&range=1d", sym)
            local body = getter(url, 5, 8)
            if body then
                local decoded = TwseApi._decodeJson(body)
                local meta = decoded and decoded.chart and decoded.chart.result
                    and decoded.chart.result[1] and decoded.chart.result[1].meta
                local reg = meta and meta.currentTradingPeriod and meta.currentTradingPeriod.regular
                if reg and tonumber(reg.start) and tonumber(reg["end"]) then
                    local gmt_off = tonumber(reg.gmtoffset) or tonumber(meta.gmtoffset) or def.tz_offset
                    local st = os.date("!*t", tonumber(reg.start) + gmt_off)
                    local et = os.date("!*t", tonumber(reg["end"]) + gmt_off)
                    local s_open = st.hour * 60 + st.min
                    local s_close = et.hour * 60 + et.min
                    if s_open ~= s_close then
                        local poll_open = (key == "TW" or key == "CN" or key == "HK") and math.max(0, s_open - 5) or s_open
                        local poll_close = (s_open > s_close) and ((s_close + 5) % (24 * 60)) or math.min(23 * 60 + 59, s_close + 5)
                        overrides[key] = {
                            open_min = poll_open,
                            close_min = poll_close,
                            session_open = s_open,
                            session_close = s_close,
                            crosses_midnight = (s_open > s_close),
                            tz_offset = (def.tz_type == "fixed") and gmt_off or def.tz_offset,
                        }
                        updated = updated + 1
                        lines[#lines + 1] = string.format("%s：%s-%s", def.label, fmtMinOfDay(s_open), fmtMinOfDay(s_close))
                    end
                end
            end
        end
    end

    if updated == 0 then
        return nil, "無法從交易所同步交易時間，請確認 Wi-Fi 連線"
    end

    TwseApi.setCustomMarketHours(overrides)
    return {
        overrides = TwseApi.getCustomMarketHoursMap(),
        updated = updated,
        lines = lines,
    }, nil
end

--- Determine whether a specific country/exchange market is currently within trading hours.
-- Markets: "TW", "TW_NIGHT", "US", "US_FUTURES", "JP", "KR", "CN", "HK", "EU".
-- Weekends and off-hours return false so the viewer displays closing data without polling.
function TwseApi.isMarketOpen(market, now_utc)
    local ts = now_utc or os.time()
    local cfg = TwseApi.MARKET_HOURS[market] or TwseApi.MARKET_HOURS.TW or TwseApi.DEFAULT_MARKET_HOURS.TW
    local offset = getMarketTzOffset(cfg, ts)
    local loc = os.date("!*t", ts + offset)
    local mins = loc.hour * 60 + loc.min

    if cfg.crosses_midnight or cfg.open_min > cfg.close_min then
        if cfg.sun_open then
            -- CME Globex US Futures: Sun open_min .. Fri close_min (daily maintenance break close_min..open_min)
            if loc.wday == 1 then
                return mins >= cfg.open_min
            elseif loc.wday >= 2 and loc.wday <= 5 then
                return (mins >= cfg.open_min) or (mins <= cfg.close_min)
            elseif loc.wday == 6 then
                return mins <= cfg.close_min
            end
            return false
        else
            -- Overnight session (e.g. TAIFEX Night): Mon-Fri >= open_min, Tue-Sat <= close_min
            if loc.wday >= 2 and loc.wday <= 6 and mins >= cfg.open_min then
                return true
            end
            if loc.wday >= 3 and loc.wday <= 7 and mins <= cfg.close_min then
                return true
            end
            return false
        end
    end

    if loc.wday < 2 or loc.wday > 6 then
        return false
    end
    return mins >= cfg.open_min and mins <= cfg.close_min
end

--- Resolve which country market an index or stock entry belongs to.
function TwseApi.getEntryMarket(entry)
    if type(entry) ~= "table" then return "TW" end
    local code = tostring(entry.code or "")
    local ex = tostring(entry.ex or "")
    local region = tostring(entry.region or "")
    if code == TwseApi.INDEX_TXF_NIGHT or ex == "taifex" then
        return "TW_NIGHT"
    elseif code:match("=F$") then
        return "US_FUTURES"
    elseif code == "^HSI" or code:match("%.HK$") then
        return "HK"
    elseif code:match("%.SS$") or code:match("%.SZ$") then
        return "CN"
    elseif region == "EU" or code == "^GDAXI" or code == "^FTSE" or code == "^FCHI" then
        return "EU"
    elseif region == "JP" or ex == "cnbc" or code == TwseApi.INDEX_TOPIX or code == "^N225" or code:match("%.T$") then
        return "JP"
    elseif region == "KR" or code == "^KS11" or code == "^KQ11" or code:match("%.KS$") or code:match("%.KQ$") then
        return "KR"
    elseif region == "US" or code == "^SOX" or code == "^IXIC" or code == "^GSPC" or code == "^DJI" or code == "^RUT" or code == "^VIX" then
        return "US"
    elseif region == "CN" then
        return "CN"
    elseif ex == "global" then
        return "US"
    end
    return "TW"
end

--- Check whether a specific stock/index entry's home market is currently open.
function TwseApi.isEntryMarketOpen(entry, now_utc)
    return TwseApi.isMarketOpen(TwseApi.getEntryMarket(entry), now_utc)
end

local function getQuoteLocalMins(quote, tz_offset)
    if type(quote) ~= "table" then return nil end
    if type(quote.last_ts) == "number" and quote.last_ts > 0 then
        local loc = os.date("!*t", quote.last_ts + tz_offset)
        return loc.hour * 60 + loc.min
    end
    if type(quote.time) == "string" then
        local hh, mm = quote.time:match("^(%d%d):(%d%d)")
        if hh and mm then
            -- quote.time is stored in Taiwan time (UTC+8); convert to market local offset
            local tst_min = tonumber(hh) * 60 + tonumber(mm)
            local diff_min = math.floor((tz_offset - TST_OFFSET_SEC) / 60)
            return (tst_min + diff_min) % (24 * 60)
        end
    end
    return nil
end

--- Check whether a specific entry is actively trading right now (open hours AND not a national holiday).
-- Automatically detects:
-- 1) Weekday market holidays when >20 min past open and quote.date is still an earlier day.
-- 2) Delayed-feed catch-up (e.g. Yahoo JP/KR 15-30 min delay): stays active after local close
--    until the final closing bar (>= close-5m, e.g. 15:30 JST/KST) arrives or grace window expires.
function TwseApi.isEntryActivelyTrading(entry, quote, now_utc)
    local ts = now_utc or os.time()
    local market = TwseApi.getEntryMarket(entry)
    local is_open_now = TwseApi.isMarketOpen(market, ts)
    local cfg = TwseApi.MARKET_HOURS[market] or TwseApi.MARKET_HOURS.TW or TwseApi.DEFAULT_MARKET_HOURS.TW

    if cfg.crosses_midnight or cfg.open_min > cfg.close_min then
        -- Overnight sessions (TW_NIGHT / US_FUTURES) span midnight; rely on session open window directly
        return is_open_now
    end

    local offset = getMarketTzOffset(cfg, ts)
    local open_min = cfg.open_min or (9 * 60)
    local close_min = cfg.session_close or cfg.close_min or (13 * 60 + 30)
    local delay_grace = cfg.delay_grace or 0

    local loc = os.date("!*t", ts + offset)
    local mins = loc.hour * 60 + loc.min
    local tw = os.date("!*t", ts + TST_OFFSET_SEC)
    local loc_ymd = string.format("%04d%02d%02d", loc.year, loc.month, loc.day)
    local tw_ymd = string.format("%04d%02d%02d", tw.year, tw.month, tw.day)

    if is_open_now then
        if type(quote) == "table" and not quote._from_cache
            and type(quote._fetched_at) == "number" and quote._fetched_at > 0
            and type(quote.date) == "string" and #quote.date == 8
        then
            local f_loc = os.date("!*t", quote._fetched_at + offset)
            local f_ymd = string.format("%04d%02d%02d", f_loc.year, f_loc.month, f_loc.day)
            local f_mins = f_loc.hour * 60 + f_loc.min
            local holiday_wait = math.max(delay_grace, 20) + 15
            -- Only classify as a weekday national holiday after a LIVE fetch today past open + feed delay
            if f_ymd == loc_ymd and f_mins >= open_min + holiday_wait and mins >= open_min + holiday_wait then
                if quote.date < loc_ymd and quote.date < tw_ymd then
                    return false
                end
            end
        end
        return true
    end

    -- Post-close delayed-feed catch-up window (Mon-Fri): keep live & polling until final close bar arrives
    if delay_grace > 0 and loc.wday >= 2 and loc.wday <= 6
        and mins > close_min and mins <= (close_min + delay_grace)
    then
        if type(quote) == "table" and type(quote.date) == "string" and #quote.date == 8 then
            if quote.date == loc_ymd or quote.date == tw_ymd then
                local q_mins = getQuoteLocalMins(quote, offset)
                if q_mins and q_mins < (close_min - 5) then
                    return true
                end
            end
        end
    end

    return false
end

--- Return full trading-session time window (in Taiwan time UTC+8) for fixed intraday X-axis.
-- Returns { market, start_min, duration_min, start_label, mid_label, end_label }.
function TwseApi.getMarketSessionSpec(entry, ref_ts)
    local market = TwseApi.getEntryMarket(entry)
    local ts = ref_ts or os.time()
    local cfg = TwseApi.MARKET_HOURS[market] or TwseApi.MARKET_HOURS.TW or TwseApi.DEFAULT_MARKET_HOURS.TW
    local offset = getMarketTzOffset(cfg, ts)
    local s_open = cfg.session_open or cfg.open_min or (9 * 60)
    local s_close = cfg.session_close or cfg.close_min or (13 * 60 + 30)

    local dur_min
    if s_close > s_open then
        dur_min = s_close - s_open
    else
        dur_min = (24 * 60 - s_open) + s_close
    end
    if dur_min < 30 then dur_min = 390 end

    -- Convert market local open minute into Taiwan Time (UTC+8)
    local diff_min = math.floor((TST_OFFSET_SEC - offset) / 60)
    local start_min = (s_open + diff_min) % (24 * 60)

    return {
        market = market,
        start_min = start_min,
        duration_min = dur_min,
        start_label = fmtMinOfDay(start_min),
        mid_label = fmtMinOfDay(start_min + math.floor(dur_min / 2)),
        end_label = fmtMinOfDay(start_min + dur_min),
    }
end

--- Determine whether global markets are closed for the weekend.
-- Taiwan time (UTC+8): Saturday from 06:00 through Sunday 23:59.
function TwseApi.isWeekendClosed(now_utc)
    local tw = TwseApi.getTaiwanTime(now_utc)
    if tw.wday == 1 then
        return true
    end
    if tw.wday == 7 and tw.hour >= 6 then
        return true
    end
    return false
end

--- Determine whether Taiwan stock market is in active intraday monitoring hours.
function TwseApi.isTradingHours(now_utc)
    return TwseApi.isMarketOpen("TW", now_utc)
end

--- Return default auto-refresh interval when Taiwan market is open (0 when closed).
function TwseApi.getRefreshInterval(now_utc)
    if TwseApi.isMarketOpen("TW", now_utc) then
        return 10
    end
    return 0
end

--- Parse a single entry from TWSE MIS `msgArray` into a normalized quote table.
-- @tparam table item Raw JSON object from msgArray
-- @tparam table prev_quote Optional previous quote for fallback when snapshot `z == "-"`
function TwseApi.parseQuoteItem(item, prev_quote)
    if type(item) ~= "table" then
        return nil
    end
    local code = item.c
    if type(code) ~= "string" or code == "" then
        return nil
    end

    local ex = item.ex or ""
    local is_index = (code == TwseApi.INDEX_TSE or code == TwseApi.INDEX_OTC)
    local name = item.n or code
    if code == TwseApi.INDEX_TSE then
        name = "加權指數"
    elseif code == TwseApi.INDEX_OTC then
        name = "櫃買指數"
    end

    local prev_close = TwseApi.parseNumber(item.y)
    local open_p = TwseApi.parseNumber(item.o)
    local high_p = TwseApi.parseNumber(item.h)
    local low_p = TwseApi.parseNumber(item.l)
    local limit_up = TwseApi.parseNumber(item.u)
    local limit_down = TwseApi.parseNumber(item.w)
    local volume = TwseApi.parseNumber(item.v)

    -- Resolve current trade price robustly:
    -- During continuous trading, TWSE 5-second snapshots occasionally report z == "-".
    local price = TwseApi.parseNumber(item.z)
    local price_source = "z"
    if not price and type(item.trade) == "table" then
        price = TwseApi.parseNumber(item.trade.z)
        price_source = "trade"
    end
    if not price then
        price = TwseApi.parseNumber(item.pz)
        price_source = "pz"
    end
    if not price and prev_quote and prev_quote.price and (volume and volume > 0) then
        price = prev_quote.price
        price_source = "cached"
    end
    if not price then
        price = TwseApi.firstOrderBookPrice(item.b) or TwseApi.firstOrderBookPrice(item.a)
        price_source = "book"
    end
    if not price then
        price = prev_close
        price_source = "y"
    end

    local change = nil
    local change_pct = nil
    if price and prev_close and prev_close > 0 then
        change = price - prev_close
        change_pct = (change / prev_close) * 100.0
    end

    return {
        code = code,
        ex = ex,
        name = name,
        full_name = item.nf or name,
        is_index = is_index,
        price = price,
        price_source = price_source,
        prev_close = prev_close,
        change = change,
        change_pct = change_pct,
        open = open_p,
        high = high_p,
        low = low_p,
        limit_up = limit_up,
        limit_down = limit_down,
        volume = volume,
        date = item.d or "",
        time = item.t or "",
        data_time = TwseApi.formatDataTime(item.d, item.t),
        -- Keep limit-up / limit-down flags for visual emphasis
        is_limit_up = (price ~= nil and limit_up ~= nil and math.abs(price - limit_up) < 1e-4),
        is_limit_down = (price ~= nil and limit_down ~= nil and math.abs(price - limit_down) < 1e-4),
        _fetched_at = os.time(),
        _from_cache = false,
    }
end

--- Build the TWSE MIS `getStockInfo.jsp` request URL for a list of channels.
-- @tparam table channels Array of strings like "tse_2330.tw", "otc_6640.tw"
function TwseApi.buildUrl(channels, now_ms)
    local ex_ch = table.concat(channels, "%7C")
    local ts = now_ms or (os.time() * 1000)
    return string.format("%s?ex_ch=%s&json=1&delay=0&_=%d", TwseApi.API_BASE, ex_ch, ts)
end

--- Build channel list for indices + watchlist entries.
function TwseApi.buildWatchlistChannels(watchlist)
    local channels = {
        "tse_" .. TwseApi.INDEX_TSE .. ".tw",
        "otc_" .. TwseApi.INDEX_OTC .. ".tw",
    }
    local seen = {}
    for _, entry in ipairs(watchlist or {}) do
        local code = entry.code
        if code and not seen[code] then
            seen[code] = true
            if entry.ex == "tse" or entry.ex == "otc" then
                table.insert(channels, entry.ex .. "_" .. code .. ".tw")
            else
                -- Unknown market: query both TSE and OTC to auto-detect
                table.insert(channels, "tse_" .. code .. ".tw")
                table.insert(channels, "otc_" .. code .. ".tw")
            end
        end
    end
    return channels
end

--- Perform HTTPS GET request using KOReader's LuaSocket/LuaSec + socketutil.
-- Can be overridden in tests via `TwseApi._http_get`.
function TwseApi._defaultHttpGet(url, block_timeout, total_timeout)
    local http = require("socket.http")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local ltn12 = require("ltn12")

    local b_to = block_timeout or 5
    local t_to = total_timeout or 8
    socketutil:set_timeout(b_to, t_to)

    local sink = {}
    local req = {
        url = url,
        method = "GET",
        headers = {
            ["User-Agent"] = TwseApi.USER_AGENT,
            ["Referer"] = TwseApi.REFERER,
            ["Accept"] = "application/json, text/javascript, */*; q=0.01",
            ["Accept-Language"] = "zh-TW,zh;q=0.9,en;q=0.8",
            ["Connection"] = "close",
        },
        sink = socketutil.table_sink and socketutil.table_sink(sink) or ltn12.sink.table(sink),
    }

    local ok_call, code, headers, status = pcall(function()
        return socket.skip(1, http.request(req))
    end)
    socketutil:reset_timeout()

    if not ok_call then
        return nil, "連線異常：" .. tostring(code)
    end
    if code ~= 200 then
        local desc = socketutil.describe_error and socketutil.describe_error(code, b_to, t_to)
        return nil, desc or ("HTTP " .. tostring(code or status or "error"))
    end
    return table.concat(sink), nil
end

--- Decode JSON string using KOReader's bundled `json` (or `rapidjson`) module.
function TwseApi._decodeJson(body)
    if TwseApi._json_decode then
        return TwseApi._json_decode(body)
    end
    local ok_mod, JSON = pcall(require, "json")
    if ok_mod and JSON and JSON.decode then
        local ok_dec, data = pcall(JSON.decode, body)
        if ok_dec then
            return data, nil
        end
        return nil, "JSON 解析失敗：" .. tostring(data)
    end
    local ok_rj, rapidjson = pcall(require, "rapidjson")
    if ok_rj and rapidjson and rapidjson.decode then
        local ok_dec, data = pcall(rapidjson.decode, body)
        if ok_dec then
            return data, nil
        end
        return nil, "JSON 解析失敗：" .. tostring(data)
    end
    return nil, "找不到 JSON 解析模組"
end

--- Perform HTTPS POST JSON request using KOReader's LuaSocket/LuaSec + socketutil.
-- Can be overridden in tests via `TwseApi._http_post`.
function TwseApi._defaultHttpPost(url, payload_str, extra_headers, block_timeout, total_timeout)
    local http = require("socket.http")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local ltn12 = require("ltn12")

    local b_to = block_timeout or 6
    local t_to = total_timeout or 10
    socketutil:set_timeout(b_to, t_to)

    local body_str = payload_str or ""
    local headers = {
        ["User-Agent"] = TwseApi.USER_AGENT,
        ["Content-Type"] = "application/json",
        ["Content-Length"] = tostring(#body_str),
        ["Accept"] = "application/json, text/plain, */*",
        ["Accept-Language"] = "zh-TW,zh;q=0.9,en;q=0.8",
        ["Connection"] = "close",
    }
    if type(extra_headers) == "table" then
        for k, v in pairs(extra_headers) do
            headers[k] = v
        end
    end

    local sink = {}
    local req = {
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(body_str),
        sink = socketutil.table_sink and socketutil.table_sink(sink) or ltn12.sink.table(sink),
    }

    local ok_call, code, _, status = pcall(function()
        return socket.skip(1, http.request(req))
    end)
    socketutil:reset_timeout()

    if not ok_call then
        return nil, "連線異常：" .. tostring(code)
    end
    if code ~= 200 then
        local desc = socketutil.describe_error and socketutil.describe_error(code, b_to, t_to)
        return nil, desc or ("HTTP " .. tostring(code or status or "error"))
    end
    return table.concat(sink), nil
end

--- Encode Lua table to JSON string using KOReader's bundled `json` or `rapidjson`.
function TwseApi._encodeJson(tbl)
    if TwseApi._json_encode then
        return TwseApi._json_encode(tbl)
    end
    local ok_mod, JSON = pcall(require, "json")
    if ok_mod and JSON and JSON.encode then
        local ok_enc, s = pcall(JSON.encode, tbl)
        if ok_enc then return s, nil end
        return nil, "JSON 編碼失敗：" .. tostring(s)
    end
    local ok_rj, rapidjson = pcall(require, "rapidjson")
    if ok_rj and rapidjson and rapidjson.encode then
        local ok_enc, s = pcall(rapidjson.encode, tbl)
        if ok_enc then return s, nil end
        return nil, "JSON 編碼失敗：" .. tostring(s)
    end
    return nil, "找不到 JSON 編碼模組"
end

--- Fetch quotes for indices + all watchlist stocks (batched in chunks of 25 channels).
-- Returns { indices = { t00 = ..., o00 = ... }, quotes = { [code] = quote }, data_time = "..." }, err
function TwseApi.fetchQuotes(watchlist, prev_quotes)
    local all_channels = TwseApi.buildWatchlistChannels(watchlist)
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local batch_size = 25

    local result = {
        indices = {},
        quotes = {},
        data_time = nil,
    }
    local latest_stock_time = nil
    local latest_index_time = nil

    for start_idx = 1, #all_channels, batch_size do
        local chunk = {}
        local end_idx = math.min(#all_channels, start_idx + batch_size - 1)
        for i = start_idx, end_idx do
            table.insert(chunk, all_channels[i])
        end

        local url = TwseApi.buildUrl(chunk)
        local body, err = getter(url, 5, 8)
        if not body then
            return nil, err or "無法連線至證交所伺服器"
        end

        local decoded, jerr = TwseApi._decodeJson(body)
        if not decoded or type(decoded) ~= "table" then
            return nil, jerr or "證交所回傳格式錯誤"
        end
        if decoded.rtcode and decoded.rtcode ~= "0000" then
            return nil, "證交所回應異常 (" .. tostring(decoded.rtcode) .. ")"
        end

        for _, item in ipairs(decoded.msgArray or {}) do
            local prev_q = prev_quotes and item.c and prev_quotes[item.c] or nil
            local q = TwseApi.parseQuoteItem(item, prev_q)
            if q then
                if q.is_index then
                    result.indices[q.code] = q
                    if q.data_time ~= "--" then
                        latest_index_time = q.data_time
                    end
                else
                    result.quotes[q.code] = q
                    if q.data_time ~= "--" then
                        latest_stock_time = q.data_time
                    end
                end
            end
        end
    end

    result.data_time = latest_stock_time or latest_index_time or "--"
    return result, nil
end

--- Auto-detect whether a stock code is listed on TSE (上市) or OTC (上櫃).
-- Queries `tse_CODE.tw|otc_CODE.tw` in one request.
-- Returns parsed quote table (with `.ex` and `.name`) or nil, error_message.
function TwseApi.lookupStock(raw_code)
    local code = TwseApi.normalizeCode(raw_code)
    if not code then
        return nil, "股票代號格式不正確（例如：2330、0050、6640、00406A）"
    end

    local channels = {
        "tse_" .. code .. ".tw",
        "otc_" .. code .. ".tw",
    }
    local url = TwseApi.buildUrl(channels)
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet

    local body, err = getter(url, 5, 8)
    if not body then
        return nil, err or "查詢失敗，請確認 Wi-Fi 連線"
    end

    local decoded, jerr = TwseApi._decodeJson(body)
    if not decoded or type(decoded) ~= "table" then
        return nil, jerr or "回傳資料解析失敗"
    end

    for _, item in ipairs(decoded.msgArray or {}) do
        local q = TwseApi.parseQuoteItem(item, nil)
        if q and q.code == code and (q.ex == "tse" or q.ex == "otc") then
            return q, nil
        end
    end

    return nil, "輸入個股代號不存在"
end

--- Built-in offline directory of popular Taiwan stocks & ETFs for instant Chinese name lookup.
TwseApi.TW_COMMON_NAMES = {
    ["台積電"] = "2330", ["台積"] = "2330",
    ["鴻海"] = "2317",
    ["聯發科"] = "2454", ["發哥"] = "2454",
    ["台達電"] = "2308",
    ["廣達"] = "2382",
    ["富邦金"] = "2881",
    ["國泰金"] = "2882",
    ["中信金"] = "2891",
    ["玉山金"] = "2884",
    ["兆豐金"] = "2886",
    ["元大金"] = "2885",
    ["第一金"] = "2892",
    ["華南金"] = "2880",
    ["合庫金"] = "5880",
    ["永豐金"] = "2890",
    ["凱基金"] = "2883",
    ["台新金"] = "2887",
    ["日月光"] = "3711", ["日月光投控"] = "3711",
    ["聯電"] = "2303",
    ["中華電"] = "2412",
    ["台灣大"] = "3045",
    ["遠傳"] = "4904",
    ["長榮"] = "2603",
    ["陽明"] = "2609",
    ["萬海"] = "2615",
    ["長榮航"] = "2618",
    ["華航"] = "2610",
    ["台灣高鐵"] = "2633", ["高鐵"] = "2633",
    ["緯創"] = "3231",
    ["緯穎"] = "6669",
    ["技嘉"] = "2376",
    ["微星"] = "2377",
    ["華碩"] = "2357",
    ["宏碁"] = "2353",
    ["仁寶"] = "2324",
    ["和碩"] = "4938",
    ["英業達"] = "2356",
    ["光寶科"] = "2301",
    ["智邦"] = "2345",
    ["奇鋐"] = "3017",
    ["雙鴻"] = "3324",
    ["川湖"] = "2059",
    ["世芯"] = "3661", ["世芯-KY"] = "3661",
    ["信驊"] = "5274",
    ["大立光"] = "3008",
    ["力旺"] = "3529",
    ["創意"] = "3443",
    ["祥碩"] = "5269",
    ["譜瑞"] = "4966", ["譜瑞-KY"] = "4966",
    ["瑞昱"] = "2379",
    ["聯詠"] = "3034",
    ["矽力"] = "6415", ["矽力*-KY"] = "6415",
    ["群聯"] = "8299",
    ["威剛"] = "3260",
    ["南亞科"] = "2408",
    ["華邦電"] = "2344",
    ["旺宏"] = "2337",
    ["力積電"] = "6770",
    ["世界"] = "5347", ["世界先進"] = "5347",
    ["環球晶"] = "6488",
    ["中美晶"] = "5483",
    ["欣興"] = "3037",
    ["景碩"] = "3189",
    ["南電"] = "8046",
    ["台虹"] = "8039",
    ["文曄"] = "3036",
    ["臻鼎"] = "4958", ["臻鼎-KY"] = "4958",
    ["均華"] = "6640",
    ["弘塑"] = "3131",
    ["辛耘"] = "3583",
    ["萬潤"] = "6187",
    ["台光電"] = "2383",
    ["金像電"] = "2368",
    ["健策"] = "3653",
    ["華城"] = "1519",
    ["中興電"] = "1513",
    ["士電"] = "1503",
    ["亞力"] = "1514",
    ["群創"] = "3481",
    ["友達"] = "2409",
    ["台塑"] = "1301",
    ["南亞"] = "1303",
    ["台化"] = "1326",
    ["台塑化"] = "6505",
    ["統一"] = "1216",
    ["統一超"] = "2912",
    ["中鋼"] = "2002",
    ["台泥"] = "1101",
    ["亞泥"] = "1102",
    ["元大台灣50"] = "0050", ["台灣50"] = "0050",
    ["元大高股息"] = "0056", ["高股息"] = "0056",
    ["國泰永續高股息"] = "00878", ["永續高股息"] = "00878",
    ["群益台灣精選高息"] = "00919",
    ["復華台灣科技優息"] = "00929",
    ["元大台灣價值高息"] = "00940",
    ["富邦台50"] = "006208",
    ["元大美債20年"] = "00679B",
    ["主動中信台灣收益"] = "00406A",
    ["主動統一台股增長"] = "00981A",
}

TwseApi._tw_name_dir = nil
TwseApi._tw_name_dir_ts = 0

local function normalizeTwNameKey(s)
    if type(s) ~= "string" then return "" end
    local clean = s:gsub("%s+", ""):gsub("臺", "台"):upper()
    return clean
end

local function encodeQueryParam(str)
    if type(str) ~= "string" then return "" end
    return (str:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

--- Lazily fetch & cache full TWSE + TPEx Chinese name -> code directory (cached 24 hours).
function TwseApi._loadTwNameDirectory()
    local now_ts = os.time()
    if TwseApi._tw_name_dir and (now_ts - TwseApi._tw_name_dir_ts) < 86400 then
        return TwseApi._tw_name_dir
    end
    local dir = {}
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet

    -- 1. TWSE Listed stocks (OpenAPI)
    local b1 = getter("https://openapi.twse.com.tw/v1/exchangeReport/STOCK_DAY_ALL", 6, 10)
    if b1 then
        local arr = TwseApi._decodeJson(b1)
        if type(arr) == "table" then
            for _, row in ipairs(arr) do
                if type(row) == "table" and type(row.Code) == "string" and type(row.Name) == "string" then
                    local k = normalizeTwNameKey(row.Name)
                    if k ~= "" then dir[k] = row.Code:gsub("%s+", "") end
                end
            end
        end
    end

    -- 2. TPEx OTC stocks (OpenAPI)
    local b2 = getter("https://www.tpex.org.tw/openapi/v1/tpex_mainboard_quotes", 6, 10)
    if b2 then
        local arr = TwseApi._decodeJson(b2)
        if type(arr) == "table" then
            for _, row in ipairs(arr) do
                if type(row) == "table" and type(row.SecuritiesCompanyCode) == "string" and type(row.CompanyName) == "string" then
                    local k = normalizeTwNameKey(row.CompanyName)
                    if k ~= "" and not dir[k] then
                        dir[k] = row.SecuritiesCompanyCode:gsub("%s+", "")
                    end
                end
            end
        end
    end

    if next(dir) ~= nil then
        TwseApi._tw_name_dir = dir
        TwseApi._tw_name_dir_ts = now_ts
    end
    return dir
end

--- Resolve a Taiwan stock/ETF by EITHER ticker code (e.g. "2330", "0050") OR Chinese name (e.g. "台積電", "均華").
-- Returns parsed quote table or nil, error_message.
function TwseApi.lookupStockByCodeOrName(raw_input)
    if type(raw_input) ~= "string" then
        return nil, "請輸入台股代號或中文名稱"
    end
    local cleaned = raw_input:gsub("^%s+", ""):gsub("%s+$", "")
    if cleaned == "" then
        return nil, "請輸入台股代號或中文名稱"
    end

    -- 1. Pure alphanumeric ticker code -> direct MIS lookup
    local as_code = TwseApi.normalizeCode(cleaned)
    if as_code then
        return TwseApi.lookupStock(as_code)
    end

    -- 2. Chinese name lookup: built-in common directory (exact first)
    local key = normalizeTwNameKey(cleaned)
    local resolved_code = nil
    for nm, cd in pairs(TwseApi.TW_COMMON_NAMES) do
        if normalizeTwNameKey(nm) == key then
            resolved_code = cd
            break
        end
    end

    -- 3. Full TWSE + TPEx OpenAPI directory (exact match, then shortest substring match)
    if not resolved_code then
        local dir = TwseApi._loadTwNameDirectory()
        if dir and dir[key] then
            resolved_code = dir[key]
        elseif dir then
            local best_len = 9999
            for nm_key, cd in pairs(dir) do
                if nm_key:find(key, 1, true) and #nm_key < best_len then
                    best_len = #nm_key
                    resolved_code = cd
                end
            end
        end
    end

    -- 4. Partial match in built-in common directory if OpenAPI was unavailable
    if not resolved_code then
        local best_len = 9999
        for nm, cd in pairs(TwseApi.TW_COMMON_NAMES) do
            local nm_key = normalizeTwNameKey(nm)
            if nm_key:find(key, 1, true) and #nm_key < best_len then
                best_len = #nm_key
                resolved_code = cd
            end
        end
    end

    -- 5. Yahoo Finance TW search API fallback (covers new ETFs & warrants)
    if not resolved_code then
        local getter = TwseApi._http_get or TwseApi._defaultHttpGet
        local url = "https://query1.finance.yahoo.com/v1/finance/search?q="
            .. encodeQueryParam(cleaned) .. "&quotesCount=8&lang=zh-Hant-TW&region=TW"
        local body = getter(url, 5, 8)
        if body then
            local decoded = TwseApi._decodeJson(body)
            local quotes = decoded and decoded.quotes
            if type(quotes) == "table" then
                for _, item in ipairs(quotes) do
                    local sym = type(item.symbol) == "string" and item.symbol:upper() or ""
                    local tw_code = sym:match("^([0-9A-Z]+)%.TWO?$")
                    if tw_code then
                        resolved_code = tw_code
                        break
                    end
                end
            end
        end
    end

    if not resolved_code then
        return nil, "查無符合「" .. cleaned .. "」的台股標的（請確認名稱或改輸入代號）"
    end

    return TwseApi.lookupStock(resolved_code)
end


--- Build / update an alert configuration for a stock.
-- Automatically determines target_direction ("up" or "down") relative to current_price.
-- Returns alert table, or nil if both fields are empty.
function TwseApi.createAlertConfig(pct_threshold, target_price, current_price)
    local pct = TwseApi.parseNumber(pct_threshold)
    local price = TwseApi.parseNumber(target_price)

    if pct and pct <= 0 then
        pct = nil
    else
        if pct then pct = math.abs(pct) end
    end
    if price and price <= 0 then
        price = nil
    end

    if not pct and not price then
        return nil
    end

    local direction = nil
    if price then
        local ref = TwseApi.parseNumber(current_price)
        if ref and price < ref then
            direction = "down"
        else
            direction = "up"
        end
    end

    return {
        pct_threshold = pct,
        target_price = price,
        target_direction = direction,
        pct_triggered = false,
        price_triggered = false,
    }
end

--- Evaluate all configured alerts against fresh quotes.
-- Implements one-shot triggering + hysteresis re-arming when price/pct returns inside range.
-- Mutates `alerts[code].pct_triggered` and `alerts[code].price_triggered` in place.
-- Returns array of triggered alert event tables + boolean `state_changed`.
function TwseApi.evaluateAlerts(alerts, quotes)
    local triggered = {}
    local state_changed = false
    if type(alerts) ~= "table" or type(quotes) ~= "table" then
        return triggered, false
    end

    for code, alert in pairs(alerts) do
        local q = quotes[code]
        if q and type(alert) == "table" then
            -- 1. Percentage change alert: |change_pct| >= pct_threshold
            if alert.pct_threshold and alert.pct_threshold > 0 and q.change_pct ~= nil then
                local hit = math.abs(q.change_pct) >= alert.pct_threshold
                if hit and not alert.pct_triggered then
                    alert.pct_triggered = true
                    state_changed = true
                    table.insert(triggered, {
                        code = code,
                        name = q.name,
                        kind = "pct",
                        price = q.price,
                        change = q.change,
                        change_pct = q.change_pct,
                        threshold = alert.pct_threshold,
                        message = string.format(
                            "%s (%s) 漲跌幅達 %s（設定 ±%s%%），成交價 %s",
                            q.name,
                            code,
                            TwseApi.formatPercent(q.change_pct),
                            tostring(alert.pct_threshold),
                            TwseApi.formatPrice(q.price, q.is_index)
                        ),
                    })
                elseif (not hit) and alert.pct_triggered then
                    -- Returned inside range -> re-arm
                    alert.pct_triggered = false
                    state_changed = true
                end
            end

            -- 2. Target price alert (auto-determined up/down direction)
            if alert.target_price and alert.target_price > 0 and q.price ~= nil then
                local dir = alert.target_direction or "up"
                local hit
                if dir == "down" then
                    hit = q.price <= alert.target_price
                else
                    hit = q.price >= alert.target_price
                end

                if hit and not alert.price_triggered then
                    alert.price_triggered = true
                    state_changed = true
                    local dir_label = (dir == "down") and "跌到" or "漲到"
                    table.insert(triggered, {
                        code = code,
                        name = q.name,
                        kind = "price",
                        direction = dir,
                        price = q.price,
                        change = q.change,
                        change_pct = q.change_pct,
                        target_price = alert.target_price,
                        message = string.format(
                            "%s (%s) 價格已%s %s（現價 %s，%s）",
                            q.name,
                            code,
                            dir_label,
                            TwseApi.formatPrice(alert.target_price, q.is_index),
                            TwseApi.formatPrice(q.price, q.is_index),
                            TwseApi.formatPercent(q.change_pct)
                        ),
                    })
                elseif (not hit) and alert.price_triggered then
                    -- Returned inside range -> re-arm
                    alert.price_triggered = false
                    state_changed = true
                end
            end
        end
    end

    table.sort(triggered, function(a, b)
        if a.code ~= b.code then return a.code < b.code end
        return a.kind < b.kind
    end)

    return triggered, state_changed
end

--------------------------------------------------------------------------------
-- Historical & Intraday Chart Series Fetchers (Deep History for Ensemble Model)
--------------------------------------------------------------------------------

TwseApi._chart_cache = {}

function TwseApi.clearChartCache()
    TwseApi._chart_cache = {}
end

local function formatEpochLabel(ts_sec, is_intraday)
    local tw = TwseApi.getTaiwanTime(ts_sec)
    if is_intraday then
        return string.format("%02d:%02d", tw.hour, tw.min)
    end
    return string.format("%02d/%02d", tw.month, tw.day)
end

local function formatEpochDayKey(ts_sec)
    local tw = TwseApi.getTaiwanTime(ts_sec)
    return string.format("%04d%02d%02d", tw.year, tw.month, tw.day)
end

local function sliceLast(arr, count)
    local n = #arr
    if n <= count then
        local out = {}
        for i = 1, n do out[i] = arr[i] end
        return out
    end
    local out = {}
    for i = n - count + 1, n do
        out[#out + 1] = arr[i]
    end
    return out
end

--- Fetch intraday 1-minute series for TSE (t00) or OTC (o00) index from official TWSE MIS.
-- Keeps all ~270 1-min bars in `model_points` (resampled to 3-min steps for k-NN / MACD)
-- and smooth ~90 points in `points` for crisp e-ink plotting.
function TwseApi._fetchMisIndexIntraday(code, ex)
    local url = string.format(
        "https://mis.twse.com.tw/stock/api/getChartOhlcStatis.jsp?ex=%s&ch=%s.tw&fqy=1&_=%d",
        ex, code, os.time() * 1000
    )
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 6, 10)
    if not body then
        return nil, err
    end
    local decoded, jerr = TwseApi._decodeJson(body)
    if not decoded or type(decoded) ~= "table" or type(decoded.ohlcArray) ~= "table" then
        return nil, jerr or "大盤走勢格式錯誤"
    end

    local raw_arr = decoded.ohlcArray
    local all_pts = {}
    for _, bar in ipairs(raw_arr) do
        local close_val = TwseApi.parseNumber(bar.c)
        if close_val and close_val > 0 then
            local ts_ms = TwseApi.parseNumber(bar.t)
            local ts_sec = ts_ms and math.floor(ts_ms / 1000) or os.time()
            local lbl
            if type(bar.ts) == "string" and #bar.ts >= 4 then
                lbl = bar.ts:sub(1, 2) .. ":" .. bar.ts:sub(3, 4)
            else
                lbl = formatEpochLabel(ts_sec, true)
            end
            table.insert(all_pts, {
                t = ts_sec,
                day_key = formatEpochDayKey(ts_sec),
                label = lbl,
                close = close_val,
            })
        end
    end

    if #all_pts < 2 then
        return nil, "目前尚無當日走勢資料"
    end

    local display_pts = {}
    local step = (#all_pts > 120) and 3 or 1
    for i = 1, #all_pts do
        if i == 1 or i == #all_pts or ((i - 1) % step == 0) then
            display_pts[#display_pts + 1] = all_pts[i]
        end
    end

    return {
        code = code,
        ex = ex,
        timeframe = "intraday",
        is_index = true,
        source = "TWSE MIS",
        points = display_pts,
        model_points = all_pts,
    }, nil
end

--- Compute YYYY/MM/01 strings for the last `num_months` months (oldest first) in Taiwan time.
local function recentMonthDates(num_months, now_utc)
    local tw = TwseApi.getTaiwanTime(now_utc)
    local y, m = tw.year, tw.month
    local months = {}
    for _ = 1, num_months do
        table.insert(months, 1, string.format("%04d/%02d/01", y, m))
        m = m - 1
        if m < 1 then
            m = 12
            y = y - 1
        end
    end
    return months
end

--- Fetch multi-month daily history for OTC index (o00) from official TPEx.
function TwseApi._fetchTpexIndexDailyBase(num_months)
    local months = recentMonthDates(num_months or 8)
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet

    local all_pts = {}
    local seen_date = {}
    for _, date_str in ipairs(months) do
        local url = string.format(
            "https://www.tpex.org.tw/www/zh-tw/indexInfo/inx?date=%s&response=json",
            date_str
        )
        local body = getter(url, 6, 10)
        if body then
            local decoded = TwseApi._decodeJson(body)
            local tbl = decoded and decoded.tables and decoded.tables[1]
            if tbl and type(tbl.data) == "table" then
                for _, row in ipairs(tbl.data) do
                    local d_str = row[1]
                    local close_val = TwseApi.parseNumber(row[5])
                    if type(d_str) == "string" and close_val and close_val > 0 and not seen_date[d_str] then
                        seen_date[d_str] = true
                        local mm, dd = d_str:match("/(%d+)/(%d+)$")
                        local lbl = (mm and dd) and (mm .. "/" .. dd) or d_str
                        local dk = d_str:gsub("/", "")
                        table.insert(all_pts, {
                            date_key = d_str,
                            day_key = dk,
                            label = lbl,
                            open = TwseApi.parseNumber(row[2]),
                            high = TwseApi.parseNumber(row[3]),
                            low = TwseApi.parseNumber(row[4]),
                            close = close_val,
                        })
                    end
                end
            end
        end
    end

    if #all_pts < 2 then
        return nil, "無法取得櫃買指數歷史資料"
    end

    table.sort(all_pts, function(a, b) return a.date_key < b.date_key end)
    return {
        code = TwseApi.INDEX_OTC,
        ex = "otc",
        is_index = true,
        source = "TPEx 櫃買中心",
        all_points = all_pts,
    }, nil
end

--- Fetch raw chart series from Yahoo Finance v8 Chart API.
-- For daily charts: fetches 1 year (~243 trading days) in one fast request (~16 KB).
-- For intraday charts: fetches 5 days at 5m (~270 bars) so k-NN analog model learns recent intraday regimes.
function TwseApi._fetchYahooBase(symbol, code, ex, is_intraday)
    local interval = is_intraday and "5m" or "1d"
    local rng = is_intraday and "5d" or "1y"

    local encoded_sym = symbol:gsub("%^", "%%5E"):gsub("=", "%%3D")
    local url = string.format(
        "https://query1.finance.yahoo.com/v8/finance/chart/%s?interval=%s&range=%s",
        encoded_sym, interval, rng
    )
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 6, 10)
    if not body then
        return nil, err or "無法取得走勢資料"
    end

    local decoded, jerr = TwseApi._decodeJson(body)
    if not decoded or type(decoded) ~= "table" or not decoded.chart or not decoded.chart.result then
        return nil, jerr or "走勢資料格式錯誤"
    end

    local res = decoded.chart.result[1]
    if not res then
        return nil, "查無此標的走勢資料"
    end

    local timestamps = res.timestamp or {}
    local quote_arr = res.indicators and res.indicators.quote and res.indicators.quote[1] or {}
    local closes = quote_arr.close or {}
    local opens = quote_arr.open or {}
    local highs = quote_arr.high or {}
    local lows = quote_arr.low or {}
    local volumes = quote_arr.volume or {}
    local meta = res.meta or {}

    local all_pts = {}
    for i = 1, #timestamps do
        local c = TwseApi.parseNumber(closes[i])
        if c and c > 0 then
            local ts = timestamps[i]
            table.insert(all_pts, {
                t = ts,
                day_key = formatEpochDayKey(ts),
                label = formatEpochLabel(ts, is_intraday),
                open = TwseApi.parseNumber(opens[i]),
                high = TwseApi.parseNumber(highs[i]),
                low = TwseApi.parseNumber(lows[i]),
                volume = TwseApi.parseNumber(volumes[i]),
                close = c,
            })
        end
    end

    if #all_pts < 2 then
        return nil, "走勢資料點數不足"
    end

    return {
        code = code,
        ex = ex,
        is_index = (code == TwseApi.INDEX_TSE or code == TwseApi.INDEX_OTC),
        prev_close = TwseApi.parseNumber(meta.chartPreviousClose) or TwseApi.parseNumber(meta.previousClose),
        source = "Yahoo Finance",
        all_points = all_pts,
    }, nil
end

local function getSessionElapsedMin(pt, sess)
    if type(pt) ~= "table" or type(sess) ~= "table" or type(sess.start_min) ~= "number" then
        return nil
    end
    local hh, mm = tostring(pt.label or ""):match("(%d+):(%d+)")
    if not hh or not mm then return nil end
    local pm = tonumber(hh) * 60 + tonumber(mm)
    return (pm - sess.start_min) % (24 * 60)
end

--- Filter a multi-day 5m array down to the latest complete trading session
-- (handles overnight US sessions across midnight AND 23-hour CME US futures with 1-hour daily maintenance breaks).
local function extractLatestSession(all_pts, sess)
    local n = #all_pts
    if n == 0 then return {} end

    local dur_min = (type(sess) == "table" and type(sess.duration_min) == "number") and sess.duration_min or nil
    local is_long_session = (dur_min ~= nil and dur_min >= 20 * 60)
    -- 23h CME futures only pause 60 min daily (17:00-18:00 ET); standard markets may have 1-1.5h lunch breaks
    local gap_sec = is_long_session and (45 * 60) or (4 * 3600)
    local max_span_sec = dur_min and ((dur_min + 45) * 60) or (23.5 * 3600)

    local function sliceSessionEndingAt(end_idx)
        local last_t = all_pts[end_idx].t
        local start_i = end_idx
        while start_i > 1 do
            local prev_pt = all_pts[start_i - 1]
            local cur_pt = all_pts[start_i]
            local prev_t = prev_pt.t
            local cur_t = cur_pt.t
            if prev_t and cur_t then
                if last_t and (last_t - prev_t) > max_span_sec then
                    break
                end
                if (cur_t - prev_t) > gap_sec then
                    break
                end
                if is_long_session then
                    local prev_el = getSessionElapsedMin(prev_pt, sess)
                    local cur_el = getSessionElapsedMin(cur_pt, sess)
                    if prev_el and cur_el and prev_el > cur_el + 120 then
                        break
                    end
                end
            end
            start_i = start_i - 1
        end
        local session = {}
        for i = start_i, end_idx do
            session[#session + 1] = all_pts[i]
        end
        return session, start_i
    end

    -- Prefer timestamp-gap & session-window segmentation
    if all_pts[n].t then
        local session, start_i = sliceSessionEndingAt(n)
        if #session >= 2 then
            return session
        end
        -- If a brand-new 23h futures session literally has only 1 bar so far, show the just-completed session cleanly
        if start_i > 1 then
            local prev_sess = sliceSessionEndingAt(start_i - 1)
            if #prev_sess >= 2 then
                return prev_sess
            end
        end
    end

    local last_day = all_pts[n].day_key
    local session = {}
    for i = 1, n do
        if all_pts[i].day_key == last_day then
            session[#session + 1] = all_pts[i]
        end
    end
    if #session < 2 then
        return sliceLast(all_pts, math.min(55, n))
    end
    return session
end

--- Stitch a live MIS quote into a series' `model_points` and `points` so latest tick matches dashboard.
function TwseApi.stitchLiveQuote(series, live_quote)
    if not series or not live_quote then return end
    if live_quote.prev_close and live_quote.prev_close > 0 then
        series.prev_close = live_quote.prev_close
    end
    if not (live_quote.price and live_quote.price > 0) then
        return
    end

    local is_intraday = (series.timeframe == "intraday")
    local now_ts = os.time()

    local function stitchArray(arr)
        if type(arr) ~= "table" or #arr == 0 then return end
        local last_pt = arr[#arr]
        if is_intraday then
            local live_lbl = (live_quote.time and #live_quote.time >= 5)
                and live_quote.time:sub(1, 5) or TwseApi.formatTaiwanClock()
            if last_pt.label == live_lbl then
                last_pt.close = live_quote.price
            elseif math.abs(last_pt.close - live_quote.price) > 1e-4 then
                arr[#arr + 1] = {
                    t = now_ts,
                    day_key = live_quote.date or formatEpochDayKey(now_ts),
                    label = live_lbl,
                    close = live_quote.price,
                }
            end
        else
            local live_dk = live_quote.date
            if live_dk and #live_dk == 8 and last_pt.day_key and live_dk > last_pt.day_key then
                local lbl = live_dk:sub(5, 6) .. "/" .. live_dk:sub(7, 8)
                arr[#arr + 1] = {
                    t = now_ts,
                    day_key = live_dk,
                    label = lbl,
                    open = live_quote.open,
                    high = live_quote.high,
                    low = live_quote.low,
                    close = live_quote.price,
                }
            elseif math.abs(last_pt.close - live_quote.price) > 1e-4 then
                last_pt.close = live_quote.price
            end
        end
    end

    stitchArray(series.points)
    if series.model_points and series.model_points ~= series.points then
        stitchArray(series.model_points)
    end
end

--- Downsample a numeric array to at most `max_pts` evenly spaced points (preserving endpoints).
local function downsampleNumbers(arr, max_pts)
    local n = #(arr or {})
    if n <= max_pts then return arr end
    local out = {}
    local step = (n - 1) / (max_pts - 1)
    for k = 0, max_pts - 1 do
        local idx = math.floor(1 + k * step + 0.5)
        if idx > n then idx = n end
        out[#out + 1] = arr[idx]
    end
    return out
end

--- Unified chart series fetcher for all market indices (t00/o00/TXF_NIGHT/.TOPX/global) and stocks.
-- Supports timeframes: "intraday" (當日), "5d" (5天), "1m" (1月), "3m" (3月), "6m" (6月).
function TwseApi.fetchChartSeries(code, ex, timeframe, live_quote, force_refresh)
    timeframe = timeframe or "1m"
    local is_intraday = (timeframe == "intraday")
    local is_5d = (timeframe == "5d")
    local use_intraday_base = is_intraday or is_5d
    local bucket = use_intraday_base and "intraday" or "daily"
    local cache_key = string.format("%s:%s:%s", tostring(code), tostring(ex or ""), bucket)
    local ttl = use_intraday_base and 45 or 900
    local now_ts = os.time()

    local base_data = nil
    local cached = TwseApi._chart_cache[cache_key]
    if (not force_refresh) and cached and (now_ts - cached.fetched_at) < ttl then
        base_data = cached.data
    end

    local err = nil
    if not base_data then
        if use_intraday_base then
            if ex == "taifex" or code == TwseApi.INDEX_TXF_NIGHT then
                local cid = live_quote and live_quote.contract_id or nil
                base_data, err = TwseApi._fetchTaifexNightIntradayBase(cid)
            elseif ex == "cnbc" or code == TwseApi.INDEX_TOPIX then
                base_data, err = TwseApi._fetchCnbcTopixBase(true)
            elseif ex == "global" then
                base_data, err = TwseApi._fetchYahooBase(code, code, "global", true)
            elseif code == TwseApi.INDEX_TSE then
                local y_base = TwseApi._fetchYahooBase("^TWII", TwseApi.INDEX_TSE, "tse", true)
                if y_base then
                    base_data = y_base
                else
                    local mis, merr = TwseApi._fetchMisIndexIntraday(TwseApi.INDEX_TSE, "tse")
                    if mis then
                        base_data = {
                            code = mis.code, ex = mis.ex, is_index = true,
                            source = mis.source, all_points = mis.model_points,
                            display_override = mis.points,
                        }
                    else
                        err = merr
                    end
                end
            elseif code == TwseApi.INDEX_OTC then
                if is_5d then
                    -- TPEx MIS only holds 1 trading day intraday; for 5d show recent daily closes
                    base_data, err = TwseApi._fetchTpexIndexDailyBase(2)
                else
                    local mis, merr = TwseApi._fetchMisIndexIntraday(TwseApi.INDEX_OTC, "otc")
                    if mis then
                        base_data = {
                            code = mis.code, ex = mis.ex, is_index = true,
                            source = mis.source, all_points = mis.model_points,
                            display_override = mis.points,
                        }
                    else
                        err = merr
                    end
                end
            else
                local suffix = (ex == "otc") and ".TWO" or ".TW"
                base_data, err = TwseApi._fetchYahooBase(code .. suffix, code, ex, true)
                if not base_data then
                    local alt_suffix = (suffix == ".TW") and ".TWO" or ".TW"
                    base_data, err = TwseApi._fetchYahooBase(code .. alt_suffix, code, ex, true)
                end
            end
        else
            -- Daily history bucket (shared across 1m, 3m, 6m)
            if ex == "taifex" or code == TwseApi.INDEX_TXF_NIGHT then
                base_data, err = TwseApi._fetchYahooBase("^TWII", TwseApi.INDEX_TXF_NIGHT, "taifex", false)
                if base_data then
                    base_data.is_index = true
                    base_data.source = "TAIFEX + 加權日線參考"
                end
            elseif ex == "cnbc" or code == TwseApi.INDEX_TOPIX then
                base_data, err = TwseApi._fetchCnbcTopixBase(false)
            elseif ex == "global" then
                base_data, err = TwseApi._fetchYahooBase(code, code, "global", false)
            elseif code == TwseApi.INDEX_TSE then
                base_data, err = TwseApi._fetchYahooBase("^TWII", TwseApi.INDEX_TSE, "tse", false)
            elseif code == TwseApi.INDEX_OTC then
                base_data, err = TwseApi._fetchTpexIndexDailyBase(8)
            else
                local suffix = (ex == "otc") and ".TWO" or ".TW"
                base_data, err = TwseApi._fetchYahooBase(code .. suffix, code, ex, false)
                if not base_data then
                    local alt_suffix = (suffix == ".TW") and ".TWO" or ".TW"
                    base_data, err = TwseApi._fetchYahooBase(code .. alt_suffix, code, ex, false)
                end
            end
        end

        if not base_data then
            return nil, err or "無法載入走勢圖"
        end
        -- Separate OTC 5d cache from OTC intraday cache
        if not (code == TwseApi.INDEX_OTC and is_5d) then
            TwseApi._chart_cache[cache_key] = {
                fetched_at = now_ts,
                data = base_data,
            }
        end
    end

    -- Shallow copy arrays so live stitching doesn't mutate cached base arrays endlessly
    local model_pts = {}
    for i = 1, #base_data.all_points do
        local p = base_data.all_points[i]
        model_pts[i] = {
            t = p.t, day_key = p.day_key, label = p.label,
            open = p.open, high = p.high, low = p.low, volume = p.volume, close = p.close,
        }
    end

    local ref_ts = (model_pts[#model_pts] and model_pts[#model_pts].t) or os.time()
    local sess_spec = is_intraday and TwseApi.getMarketSessionSpec({
        code = code,
        ex = ex,
        region = live_quote and live_quote.region or nil,
    }, ref_ts) or nil

    local display_pts
    if is_intraday then
        if base_data.display_override then
            display_pts = {}
            for i = 1, #base_data.display_override do
                local p = base_data.display_override[i]
                display_pts[i] = { t = p.t, day_key = p.day_key, label = p.label, close = p.close }
            end
        else
            display_pts = extractLatestSession(model_pts, sess_spec)
        end
    elseif is_5d then
        if code == TwseApi.INDEX_OTC then
            display_pts = sliceLast(model_pts, 5)
        else
            -- Show full 5-day 5m trajectory, lightly downsampled if > 140 pts for crisp e-ink line
            if #model_pts > 140 then
                display_pts = {}
                local step = (#model_pts - 1) / 139
                for k = 0, 139 do
                    local idx = math.floor(1 + k * step + 0.5)
                    if idx > #model_pts then idx = #model_pts end
                    display_pts[#display_pts + 1] = model_pts[idx]
                end
            else
                display_pts = sliceLast(model_pts, #model_pts)
            end
        end
    else
        local view_len = 23
        if timeframe == "6m" then
            view_len = 126
        elseif timeframe == "3m" then
            view_len = 62
        end
        display_pts = sliceLast(model_pts, view_len)
    end

    local is_idx = base_data.is_index
        or (live_quote and live_quote.is_index)
        or (code:sub(1, 1) == "^")
        or (code:match("=F$") ~= nil)
        or (code == TwseApi.INDEX_TXF_NIGHT)
        or (code == TwseApi.INDEX_TOPIX)

    local series = {
        code = code,
        ex = ex,
        timeframe = timeframe,
        is_index = is_idx,
        decimals = live_quote and live_quote.decimals or nil,
        prev_close = base_data.prev_close,
        source = base_data.source,
        session_spec = sess_spec,
        points = display_pts,
        model_points = model_pts,
    }

    TwseApi.stitchLiveQuote(series, live_quote)
    return series, nil
end

--------------------------------------------------------------------------------
-- Global Market Indices & Peer Stocks Batch Quote Fetcher (Yahoo v8 Spark)
--------------------------------------------------------------------------------

local function urlEncodeSymbol(sym)
    return sym:gsub("%^", "%%5E"):gsub("%+", "%%2B"):gsub("=", "%%3D")
end

local function parseSparkEntry(entry, raw, is_intraday_spark)
    if type(raw) ~= "table" then return nil end
    local raw_closes = raw.close or {}
    local raw_ts = raw.timestamp or {}

    local closes = {}
    local last_ts = nil
    local min_p, max_p = nil, nil
    for i = 1, #raw_closes do
        local c = TwseApi.parseNumber(raw_closes[i])
        if c and c > 0 then
            closes[#closes + 1] = c
            if raw_ts[i] then last_ts = raw_ts[i] end
            if not min_p or c < min_p then min_p = c end
            if not max_p or c > max_p then max_p = c end
        end
    end

    if #closes == 0 then
        return nil
    end

    local price = closes[#closes]
    local prev_close
    if is_intraday_spark then
        prev_close = TwseApi.parseNumber(raw.chartPreviousClose) or TwseApi.parseNumber(raw.previousClose)
    else
        if #closes >= 2 then
            prev_close = closes[#closes - 1]
        else
            prev_close = TwseApi.parseNumber(raw.chartPreviousClose) or TwseApi.parseNumber(raw.previousClose)
        end
    end

    local change, change_pct = nil, nil
    if price and prev_close and prev_close > 0 then
        change = price - prev_close
        change_pct = (change / prev_close) * 100.0
    end

    local d_str, t_str, dt_str = "", "", "--"
    if last_ts then
        local tw = TwseApi.getTaiwanTime(last_ts)
        d_str = string.format("%04d%02d%02d", tw.year, tw.month, tw.day)
        t_str = string.format("%02d:%02d:00", tw.hour, tw.min)
        dt_str = string.format("%02d/%02d %02d:%02d", tw.month, tw.day, tw.hour, tw.min)
    end

    return {
        code = entry.code,
        ex = "global",
        name = entry.name or entry.code,
        region = entry.region or "US",
        currency = entry.currency or "USD",
        decimals = entry.decimals,
        is_global = true,
        is_index = entry.is_index == true,
        price = price,
        prev_close = prev_close,
        change = change,
        change_pct = change_pct,
        open = is_intraday_spark and closes[1] or nil,
        high = is_intraday_spark and max_p or nil,
        low = is_intraday_spark and min_p or nil,
        date = d_str,
        time = t_str,
        data_time = dt_str,
        last_ts = last_ts,
        spark = downsampleNumbers(closes, 48),
        _fetched_at = os.time(),
        _from_cache = false,
    }
end

local TENCENT_CNHK_MAP = {
    ["000001.SS"] = "sh000001",
    ["399001.SZ"] = "sz399001",
    ["000300.SS"] = "sh000300",
    ["^HSI"]      = "hkHSI",
}

local TENCENT_KEY_TO_SYM = {
    ["sh000001"] = "000001.SS",
    ["sz399001"] = "399001.SZ",
    ["sh000300"] = "000300.SS",
    ["hkHSI"]    = "^HSI",
}

local function fetchYahooWithFailover(getter, path_and_query)
    local body, err = getter("https://query1.finance.yahoo.com" .. path_and_query, 6, 10)
    if body then return body, nil end
    local body2, err2 = getter("https://query2.finance.yahoo.com" .. path_and_query, 6, 10)
    if body2 then return body2, nil end
    return nil, err2 or err
end

--- Overlay fast real-time China/HK index quotes from Tencent CDN (qt.gtimg.cn) while keeping Yahoo sparklines.
local function overlayTencentCnHkIndices(out, entries, getter)
    local keys = {}
    local entry_by_code = {}
    for _, e in ipairs(entries) do
        local tk = e and e.code and TENCENT_CNHK_MAP[e.code]
        if tk and not entry_by_code[e.code] then
            if (not out[e.code]) or TwseApi.isEntryMarketOpen(e) then
                keys[#keys + 1] = tk
                entry_by_code[e.code] = e
            end
        end
    end
    if #keys == 0 then return end

    local url = "https://qt.gtimg.cn/q=" .. table.concat(keys, ",")
    local body = getter(url, 3, 5)
    if not body or body == "" then return end

    local now_ts = os.time()
    local sys_off = now_ts - os.time(os.date("!*t", now_ts))

    for tkey, payload in body:gmatch('v_([%w_]+)="([^"]+)";') do
        local sym = TENCENT_KEY_TO_SYM[tkey]
        local e = sym and entry_by_code[sym]
        if e then
            local f = {}
            local pos = 1
            while true do
                local sep = payload:find("~", pos, true)
                if not sep then
                    f[#f + 1] = payload:sub(pos)
                    break
                end
                f[#f + 1] = payload:sub(pos, sep - 1)
                pos = sep + 1
            end
            local price = TwseApi.parseNumber(f[4])
            local prev_close = TwseApi.parseNumber(f[5])
            local open_p = TwseApi.parseNumber(f[6])
            local raw_dt = tostring(f[31] or "")
            local change = TwseApi.parseNumber(f[32])
            local change_pct = TwseApi.parseNumber(f[33])
            local high_p = TwseApi.parseNumber(f[34])
            local low_p = TwseApi.parseNumber(f[35])

            if price and price > 0 then
                if prev_close and prev_close > 0 then
                    if not change then change = price - prev_close end
                    if not change_pct then change_pct = (change / prev_close) * 100.0 end
                end
                local d_str, t_str, dt_str, last_ts = "", "", "--", nil
                local y, mo, d, hh, mi, ss = raw_dt:match("^(%d%d%d%d)(%d%d)(%d%d)(%d%d)(%d%d)(%d%d)$")
                if not y then
                    y, mo, d, hh, mi, ss = raw_dt:match("^(%d%d%d%d)/(%d%d)/(%d%d)%s+(%d%d):(%d%d):(%d%d)$")
                end
                if y and mo and d and hh and mi then
                    d_str = y .. mo .. d
                    t_str = hh .. ":" .. mi .. ":" .. (ss or "00")
                    dt_str = mo .. "/" .. d .. " " .. hh .. ":" .. mi
                    local raw_ts = os.time({
                        year = tonumber(y), month = tonumber(mo), day = tonumber(d),
                        hour = tonumber(hh), min = tonumber(mi), sec = tonumber(ss) or 0,
                    }) + sys_off
                    last_ts = raw_ts - TST_OFFSET_SEC
                end

                local existing = out[sym]
                local spark = existing and existing.spark or nil
                if spark and #spark >= 2 then
                    spark[#spark] = price
                end
                out[sym] = {
                    code = sym,
                    ex = "global",
                    name = e.name or sym,
                    region = e.region or "CN",
                    currency = e.currency or "CNY",
                    decimals = e.decimals,
                    is_global = true,
                    is_index = true,
                    price = price,
                    prev_close = prev_close or (existing and existing.prev_close),
                    change = change,
                    change_pct = change_pct,
                    open = (open_p and open_p > 0) and open_p or (existing and existing.open),
                    high = (high_p and high_p > 0) and high_p or (existing and existing.high),
                    low = (low_p and low_p > 0) and low_p or (existing and existing.low),
                    date = d_str ~= "" and d_str or (existing and existing.date or ""),
                    time = t_str ~= "" and t_str or (existing and existing.time or ""),
                    data_time = dt_str ~= "--" and dt_str or (existing and existing.data_time or "--"),
                    last_ts = last_ts or (existing and existing.last_ts),
                    spark = spark,
                    is_delayed = (sym == "^HSI"),
                    delay_min = (sym == "^HSI") and 15 or 0,
                    _fetched_at = now_ts,
                    _from_cache = false,
                }
            end
        end
    end
end

--- Batch-fetch live or closing quotes for global indices and US/CN/JP/KR peer stocks.
-- Uses Yahoo Finance v8 spark (with automatic query1 -> query2 failover), Tencent real-time
-- overlay for CN/HK indices, and 5d/1d holiday fallback.
function TwseApi.fetchGlobalQuotes(entries)
    local out = {}
    if type(entries) ~= "table" or #entries == 0 then
        return out, nil
    end

    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local batch_size = 20
    local missing_entries = {}
    local last_err = nil

    for start_idx = 1, #entries, batch_size do
        local end_idx = math.min(#entries, start_idx + batch_size - 1)
        local syms = {}
        local batch_entries = {}
        for i = start_idx, end_idx do
            local e = entries[i]
            if e and e.code then
                syms[#syms + 1] = urlEncodeSymbol(e.code)
                batch_entries[#batch_entries + 1] = e
            end
        end

        if #syms > 0 then
            local path_q = "/v8/finance/spark?symbols="
                .. table.concat(syms, "%2C") .. "&range=1d&interval=5m"
            local body, err = fetchYahooWithFailover(getter, path_q)
            if body then
                local decoded = TwseApi._decodeJson(body)
                if type(decoded) == "table" then
                    for _, e in ipairs(batch_entries) do
                        local q = parseSparkEntry(e, decoded[e.code], true)
                        if q then
                            out[e.code] = q
                        else
                            missing_entries[#missing_entries + 1] = e
                        end
                    end
                else
                    last_err = "國際報價解析失敗"
                end
            else
                last_err = err
            end
        end
    end

    -- Fallback 5d/1d fetch for symbols with no intraday points (e.g. market holiday)
    if #missing_entries > 0 then
        for start_idx = 1, #missing_entries, batch_size do
            local end_idx = math.min(#missing_entries, start_idx + batch_size - 1)
            local syms = {}
            local batch_entries = {}
            for i = start_idx, end_idx do
                local e = missing_entries[i]
                syms[#syms + 1] = urlEncodeSymbol(e.code)
                batch_entries[#batch_entries + 1] = e
            end
            local path_q = "/v8/finance/spark?symbols="
                .. table.concat(syms, "%2C") .. "&range=5d&interval=1d"
            local body = fetchYahooWithFailover(getter, path_q)
            if body then
                local decoded = TwseApi._decodeJson(body)
                if type(decoded) == "table" then
                    for _, e in ipairs(batch_entries) do
                        local q = parseSparkEntry(e, decoded[e.code], false)
                        if q then
                            out[e.code] = q
                        end
                    end
                end
            end
        end
    end

    -- Overlay fast real-time CN/HK indices (000001.SS / 399001.SZ / 000300.SS / ^HSI)
    pcall(overlayTencentCnHkIndices, out, entries, getter)

    return out, last_err
end

--- Validate and fetch a single custom global ticker (e.g., "PLTR", "NQ=F", "9984.T", "035720.KS", "0941.HK").
function TwseApi.lookupGlobalStock(raw_code, display_name)
    if type(raw_code) ~= "string" then
        return nil, "代號格式不正確"
    end
    local code = raw_code:gsub("^%s+", ""):gsub("%s+$", ""):upper()
    if code == "" or not code:match("^[%^0-9A-Z%.%-=]+$") then
        return nil, "代號格式不正確（範例：NVDA、TSM、NQ=F、8035.T、005930.KS、0981.HK）"
    end

    local GlobalCatalog = require("global_catalog")
    local region, currency, decimals = GlobalCatalog.inferRegionAndCurrency(code)
    local info = GlobalCatalog.getStockInfo(code)
    local entry = {
        code = code,
        ex = "global",
        name = (display_name and display_name ~= "") and display_name or (info and info.name) or code,
        region = region,
        currency = currency,
        decimals = decimals,
        is_index = (code:sub(1, 1) == "^" or code:match("=F$") ~= nil),
    }

    local quotes, err = TwseApi.fetchGlobalQuotes({ entry })
    local q = quotes and quotes[code]
    if not q then
        if not err or tostring(err):find("404", 1, true) or tostring(err):find("400", 1, true) or tostring(err):find("422", 1, true) then
            return nil, "輸入個股代號不存在"
        end
        return nil, "輸入個股代號不存在"
    end
    return q, nil
end

--- Format a quote's price respecting explicit currency/contract decimals (e.g. TXF=0, JPY/KRW=0, USD=2).
function TwseApi.formatQuotePrice(quote, val)
    if quote and quote.decimals ~= nil then
        return TwseApi.formatPrice(val, quote.is_index, quote.decimals)
    end
    return TwseApi.formatPrice(val, quote and quote.is_index or false)
end

--- Format a quote's change respecting explicit decimals.
function TwseApi.formatQuoteChange(quote, change)
    if change == nil then return "--" end
    if quote and quote.decimals ~= nil then
        local dec = quote.decimals
        if math.abs(change) < 1e-6 then
            return TwseApi.formatPrice(0, quote.is_index, dec)
        end
        local prefix = change > 0 and "▲" or "▼"
        return prefix .. TwseApi.formatPrice(math.abs(change), quote.is_index, dec)
    end
    return TwseApi.formatChange(change, quote and quote.price or nil, quote and quote.is_index or false)
end

--------------------------------------------------------------------------------
-- TAIFEX Night Futures (台指期夜盤) Quote & 1-Minute OHLCV API
--------------------------------------------------------------------------------

TwseApi._taifex_chart_cache = {}
TwseApi._cnbc_bars_cache = {}
TwseApi._tw_spark_cache = {}
TwseApi._kline_cache = {}
TwseApi._news_cache = {}

local TAIFEX_HEADERS = {
    ["Origin"] = "https://mis.taifex.com.tw",
    ["Referer"] = "https://mis.taifex.com.tw/futures/",
}

--- Fetch live or previous-night TAIFEX TXF Night Session quote (MarketType = 1).
function TwseApi.fetchTaifexNightQuote(skip_spark)
    local poster = TwseApi._http_post or TwseApi._defaultHttpPost
    local payload = '{"MarketType":"1","SymbolType":"F","KindID":"1","CID":"TXF","ExpireMonth":"","RowSize":"全部","PageNo":"","SortColumn":"","AscDesc":"A"}'
    local body, err = poster("https://mis.taifex.com.tw/futures/api/getQuoteList", payload, TAIFEX_HEADERS, 4, 7)
    if not body then
        return nil, err or "無法連線至期交所伺服器"
    end
    local decoded, jerr = TwseApi._decodeJson(body)
    if not decoded or type(decoded) ~= "table" or not decoded.RtData then
        return nil, jerr or "期交所回傳格式錯誤"
    end

    local qlist = decoded.RtData.QuoteList or {}
    local best = nil
    local best_vol = -1
    for _, item in ipairs(qlist) do
        local sid = item.SymbolID or ""
        -- Match active TXF night contracts (e.g. TXFL6-M, TXFA7-M), skip TXF-P spot line
        if sid:match("^TXF.+%-M$") and not sid:match("^TXF%-") then
            local last_p = TwseApi.parseNumber(item.CLastPrice)
            local ref_p = TwseApi.parseNumber(item.CRefPrice)
            local vol = TwseApi.parseNumber(item.CTotalVolume) or 0
            if (last_p and last_p > 0) or (ref_p and ref_p > 0) then
                if not best or vol > best_vol then
                    best = item
                    best_vol = vol
                end
            end
        end
    end

    if not best then
        return nil, "查無台指期夜盤報價"
    end

    local price = TwseApi.parseNumber(best.CLastPrice) or TwseApi.parseNumber(best.CRefPrice)
    local prev_close = TwseApi.parseNumber(best.CRefPrice)
    local change = TwseApi.parseNumber(best.CDiff)
    local change_pct = TwseApi.parseNumber(best.CDiffRate)
    if price and prev_close and prev_close > 0 then
        if not change then change = price - prev_close end
        if not change_pct then change_pct = (change / prev_close) * 100.0 end
    end

    local raw_d = tostring(best.CDate or "")
    local raw_t = tostring(best.CTime or "")
    local t_fmt = ""
    if #raw_t >= 6 then
        t_fmt = raw_t:sub(1, 2) .. ":" .. raw_t:sub(3, 4) .. ":" .. raw_t:sub(5, 6)
    end
    local dt_str = "--"
    if #raw_d == 8 then
        dt_str = raw_d:sub(5, 6) .. "/" .. raw_d:sub(7, 8) .. (t_fmt ~= "" and (" " .. t_fmt:sub(1, 5)) or " 夜盤")
    elseif t_fmt ~= "" then
        dt_str = t_fmt
    end

    local contract_id = best.SymbolID
    local q = {
        code = TwseApi.INDEX_TXF_NIGHT,
        ex = "taifex",
        name = "台指期夜盤",
        contract_id = contract_id,
        contract_label = best.DispCName or contract_id,
        region = "TW",
        currency = "TWD",
        decimals = 0,
        is_index = true,
        is_global = false,
        price = price,
        prev_close = prev_close,
        change = change,
        change_pct = change_pct,
        open = TwseApi.parseNumber(best.COpenPrice),
        high = TwseApi.parseNumber(best.CHighPrice),
        low = TwseApi.parseNumber(best.CLowPrice),
        volume = TwseApi.parseNumber(best.CTotalVolume),
        date = raw_d,
        time = t_fmt,
        data_time = dt_str,
        _fetched_at = os.time(),
        _from_cache = false,
    }

    -- Attach mini intraday sparkline (skip on fast 10s ticks when parent already has fresh sparkline)
    if not skip_spark then
        local base = TwseApi._fetchTaifexNightIntradayBase(contract_id)
        if base and base.all_points and #base.all_points >= 2 then
            local sp = {}
            for i = 1, #base.all_points do
                sp[i] = base.all_points[i].close
            end
            q.spark = downsampleNumbers(sp, 48)
        end
    end

    return q, nil
end

--- Fetch 1-minute OHLCV ticks for TAIFEX Night Session (15:00 - 05:00).
function TwseApi._fetchTaifexNightIntradayBase(contract_id)
    local now_ts = os.time()
    local key = contract_id or "TXF_NIGHT_AUTO"
    local cached = TwseApi._taifex_chart_cache[key]
    if cached and (now_ts - cached.fetched_at) < 180 then
        return cached.data, nil
    end

    if not contract_id then
        local q = TwseApi.fetchTaifexNightQuote()
        contract_id = q and q.contract_id
    end
    if not contract_id then
        return nil, "找不到台指期夜盤近月合約"
    end

    local poster = TwseApi._http_post or TwseApi._defaultHttpPost
    local payload = string.format('{"SymbolID":"%s"}', contract_id)
    local body, err = poster("https://mis.taifex.com.tw/futures/api/getChartData1M", payload, TAIFEX_HEADERS, 6, 10)
    if not body then
        return nil, err or "無法取得台指期夜盤走勢"
    end
    local decoded = TwseApi._decodeJson(body)
    local rt = decoded and decoded.RtData
    local ticks = rt and rt.Ticks
    if type(ticks) ~= "table" or #ticks < 2 then
        return nil, "台指期夜盤走勢點數不足"
    end

    local q_meta = rt.Quote or {}
    local ref_p = TwseApi.parseNumber(q_meta.CRefPrice)
    local cdate = tostring(q_meta.CDate or "")
    local all_1m = {}
    for _, tk in ipairs(ticks) do
        if type(tk) == "table" and #tk >= 5 then
            local t_raw = tostring(tk[1] or "")
            local o = TwseApi.parseNumber(tk[2])
            local h = TwseApi.parseNumber(tk[3])
            local l = TwseApi.parseNumber(tk[4])
            local c = TwseApi.parseNumber(tk[5])
            local v = TwseApi.parseNumber(tk[6]) or 0
            if c and c > 0 then
                local lbl = (#t_raw >= 4) and (t_raw:sub(1, 2) .. ":" .. t_raw:sub(3, 4)) or t_raw
                all_1m[#all_1m + 1] = {
                    day_key = cdate,
                    label = lbl,
                    open = o or c,
                    high = h or c,
                    low = l or c,
                    close = c,
                    volume = v,
                }
            end
        end
    end
    if #all_1m < 2 then
        return nil, "台指期夜盤有效走勢點數不足"
    end

    -- Downsample 1m -> 5m for trend display while keeping full 1m in `raw_1m` for K-line aggregation
    local display_5m = {}
    for i = 1, #all_1m do
        if i == 1 or i == #all_1m or ((i - 1) % 5 == 0) then
            display_5m[#display_5m + 1] = all_1m[i]
        end
    end

    local data = {
        code = TwseApi.INDEX_TXF_NIGHT,
        ex = "taifex",
        is_index = true,
        prev_close = ref_p,
        source = "TAIFEX 期交所夜盤",
        all_points = display_5m,
        display_override = display_5m,
        raw_1m = all_1m,
    }
    TwseApi._taifex_chart_cache[key] = { fetched_at = now_ts, data = data }
    TwseApi._taifex_chart_cache[contract_id] = { fetched_at = now_ts, data = data }
    return data, nil
end

--------------------------------------------------------------------------------
-- CNBC Japan TOPIX (.TOPX) Live Quote & 5M / 1D OHLCV API
--------------------------------------------------------------------------------

--- Fetch live or closing quote for Japan TOPIX (.TOPX) from CNBC.
function TwseApi.fetchCnbcTopixQuote(skip_spark)
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local url = "https://quote.cnbc.com/quote-html-webservice/restQuote/symbolType/symbol?symbols=.TOPX&requestMethod=itv&noform=1&partnerId=2&fund=1&exthrs=1&output=json&events=1"
    local body, err = getter(url, 4, 7)
    if not body then
        return nil, err or "無法取得日本東證指數報價"
    end
    local decoded = TwseApi._decodeJson(body)
    local arr = decoded and decoded.FormattedQuoteResult and decoded.FormattedQuoteResult.FormattedQuote
    local fq = type(arr) == "table" and arr[1] or nil
    if not fq then
        return nil, "日本東證指數資料格式錯誤"
    end

    local price = TwseApi.parseNumber(fq.last)
    local prev_close = TwseApi.parseNumber(fq.previous_day_closing)
    local change = TwseApi.parseNumber(fq.change)
    local pct_str = tostring(fq.change_pct or ""):gsub("%%", "")
    local change_pct = TwseApi.parseNumber(pct_str)
    if price and prev_close and prev_close > 0 then
        if not change then change = price - prev_close end
        if not change_pct then change_pct = (change / prev_close) * 100.0 end
    end

    local lt = tostring(fq.last_time or fq.last_timedate or "--")
    local date_str = lt:gsub("%-", ""):sub(1, 8)
    local time_str = ""
    local dt_str = lt
    local last_ts = nil
    local y, mo, d, hh, mi, rest = lt:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d)(.*)$")
    if y and mo and d and hh and mi then
        local ss = rest and rest:match("^:(%d%d)") or "00"
        local local_now = os.time()
        local sys_tz_off = local_now - os.time(os.date("!*t", local_now))
        local raw_ts = os.time({
            year = tonumber(y), month = tonumber(mo), day = tonumber(d),
            hour = tonumber(hh), min = tonumber(mi), sec = tonumber(ss) or 0,
        }) + sys_tz_off
        -- Parse explicit timezone offset (+0900 / +09:00 / -0500 / Z), defaulting to JST (+09:00)
        local src_off = 9 * 3600
        if rest then
            local tz_s, tz_h, tz_m = rest:match("([%+%-])(%d%d):?(%d%d)")
            if tz_s and tz_h and tz_m then
                local sign = (tz_s == "-") and -1 or 1
                src_off = sign * (tonumber(tz_h) * 3600 + tonumber(tz_m) * 60)
            elseif rest:find("Z", 1, true) then
                src_off = 0
            end
        end
        last_ts = raw_ts - src_off
        local tw = TwseApi.getTaiwanTime(last_ts)
        date_str = string.format("%04d%02d%02d", tw.year, tw.month, tw.day)
        time_str = string.format("%02d:%02d:00", tw.hour, tw.min)
        dt_str = string.format("%02d/%02d %02d:%02d", tw.month, tw.day, tw.hour, tw.min)
    end
    local q = {
        code = TwseApi.INDEX_TOPIX,
        ex = "cnbc",
        name = "日本東證指",
        region = "JP",
        currency = "JPY",
        decimals = 2,
        is_index = true,
        is_global = true,
        price = price,
        prev_close = prev_close,
        change = change,
        change_pct = change_pct,
        open = TwseApi.parseNumber(fq.open),
        high = TwseApi.parseNumber(fq.high),
        low = TwseApi.parseNumber(fq.low),
        volume = TwseApi.parseNumber(fq.volume),
        date = date_str,
        time = time_str,
        data_time = dt_str,
        last_ts = last_ts,
        is_delayed = (tostring(fq.realTime or "") == "false"),
        delay_min = (tostring(fq.realTime or "") == "false") and 15 or 0,
        _fetched_at = os.time(),
        _from_cache = false,
    }

    -- Attach mini intraday sparkline (skip on fast ticks when parent already has fresh sparkline)
    if not skip_spark then
        local base = TwseApi._fetchCnbcTopixBase(true)
        if base and base.all_points and #base.all_points >= 2 then
            local last_sess = extractLatestSession(base.all_points)
            local sp = {}
            for i = 1, #last_sess do
                sp[i] = last_sess[i].close
            end
            q.spark = downsampleNumbers(sp, 48)
        end
    end

    return q, nil
end

--- Fetch CNBC Harmony OHLCV bars for .TOPX ("5M" for intraday/5d or "1D" for daily/kline).
function TwseApi._fetchCnbcTopixBase(is_intraday, lookback_days)
    local now_ts = os.time()
    local bar_type = is_intraday and "5M" or "1D"
    local days = lookback_days or (is_intraday and 8 or 540)
    local cache_key = string.format("TOPX:%s:%d", bar_type, days)
    local ttl = is_intraday and 300 or 1800
    local cached = TwseApi._cnbc_bars_cache[cache_key]
    if cached and (now_ts - cached.fetched_at) < ttl then
        return cached.data, nil
    end

    local start_t = os.date("!*t", now_ts - days * 86400)
    local end_t = os.date("!*t", now_ts + 86400)
    local start_str = string.format("%04d%02d%02d000000", start_t.year, start_t.month, start_t.day)
    local end_str = string.format("%04d%02d%02d235959", end_t.year, end_t.month, end_t.day)

    local url = string.format(
        "https://ts-api.cnbc.com/harmony/app/bars/.TOPX/%s/%s/%s/adjusted/EST5EDT.json",
        bar_type, start_str, end_str
    )
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 6, 12)
    if not body then
        return nil, err or "無法取得日本東證指數走勢"
    end
    local decoded = TwseApi._decodeJson(body)
    local bars = decoded and decoded.barData and decoded.barData.priceBars
    if type(bars) ~= "table" or #bars < 2 then
        return nil, "日本東證指數走勢點數不足"
    end

    local all_pts = {}
    for _, b in ipairs(bars) do
        local c = TwseApi.parseNumber(b.close)
        if c and c > 0 then
            local ms = TwseApi.parseNumber(b.tradeTimeinMills)
            local ts = ms and math.floor(ms / 1000) or nil
            local tt = tostring(b.tradeTime or "")
            local dk = (#tt >= 8) and tt:sub(1, 8) or (ts and formatEpochDayKey(ts) or "")
            local lbl
            if is_intraday then
                if ts then
                    lbl = formatEpochLabel(ts, true)
                elseif #tt >= 12 then
                    lbl = tt:sub(9, 10) .. ":" .. tt:sub(11, 12)
                else
                    lbl = dk
                end
            else
                if #dk == 8 then
                    lbl = dk:sub(5, 6) .. "/" .. dk:sub(7, 8)
                else
                    lbl = dk
                end
            end
            all_pts[#all_pts + 1] = {
                t = ts,
                day_key = dk,
                label = lbl,
                open = TwseApi.parseNumber(b.open) or c,
                high = TwseApi.parseNumber(b.high) or c,
                low = TwseApi.parseNumber(b.low) or c,
                close = c,
                volume = TwseApi.parseNumber(b.volume) or 0,
            }
        end
    end

    if #all_pts < 2 then
        return nil, "日本東證指數有效走勢點數不足"
    end

    local data = {
        code = TwseApi.INDEX_TOPIX,
        ex = "cnbc",
        is_index = true,
        source = "CNBC / JPX TOPIX",
        all_points = all_pts,
    }
    TwseApi._cnbc_bars_cache[cache_key] = { fetched_at = now_ts, data = data }
    return data, nil
end

--- Append or update the tail of an existing sparkline array with a live quote price (capped at 48 pts).
function TwseApi.appendSparkPoint(existing_spark, price)
    if type(existing_spark) ~= "table" or #existing_spark < 2 then
        return existing_spark
    end
    if type(price) ~= "number" or price <= 0 then
        return existing_spark
    end
    local n = #existing_spark
    if math.abs(existing_spark[n] - price) < 1e-4 then
        return existing_spark
    end
    local copy = {}
    for i = 1, n do copy[i] = existing_spark[i] end
    if n >= 48 then
        copy[n] = price
    else
        copy[n + 1] = price
    end
    return copy
end

--- Attach intraday mini-sparkline arrays onto Taiwan TSE (t00) & OTC (o00) index quotes (cached).
function TwseApi.attachTwIndexSparklines(indices_map, force_refresh)
    if type(indices_map) ~= "table" then return end
    local now_ts = os.time()
    local tw_open = TwseApi.isMarketOpen("TW", now_ts)
    local ttl = tw_open and 180 or 3600

    local function fillSpark(code, ex)
        local q = indices_map[code]
        if not q then return end
        if (not force_refresh) and q.spark and #q.spark >= 2 and not tw_open then
            TwseApi._tw_spark_cache[code] = { fetched_at = now_ts, spark = q.spark }
            return
        end
        local cached = TwseApi._tw_spark_cache[code]
        if (not force_refresh) and cached and (now_ts - cached.fetched_at) < ttl and cached.spark then
            q.spark = cached.spark
            return
        end
        local sp = nil
        if code == TwseApi.INDEX_TSE then
            local gq = TwseApi.fetchGlobalQuotes({ { code = "^TWII", name = "加權指數", is_index = true } })
            if gq and gq["^TWII"] and gq["^TWII"].spark and #gq["^TWII"].spark >= 2 then
                sp = gq["^TWII"].spark
            end
        end
        if not sp then
            local mis = TwseApi._fetchMisIndexIntraday(code, ex)
            if mis and mis.points and #mis.points >= 2 then
                local arr = {}
                for i = 1, #mis.points do
                    arr[i] = mis.points[i].close
                end
                sp = downsampleNumbers(arr, 48)
            end
        end
        if sp and #sp >= 2 then
            q.spark = sp
            TwseApi._tw_spark_cache[code] = { fetched_at = now_ts, spark = sp }
        end
    end

    fillSpark(TwseApi.INDEX_TSE, "tse")
    fillSpark(TwseApi.INDEX_OTC, "otc")
end

--------------------------------------------------------------------------------
-- Full OHLCV K-Line Data Fetcher (日線/週線/月線/還原日線/5/10/30/60分)
--------------------------------------------------------------------------------

--- Aggregate fine OHLCV bars into groups of `group_size` (e.g. 5m->10m, 1m->5m/10m/30m/60m).
local function aggregateBarsByCount(bars, group_size)
    if group_size <= 1 then return bars end
    local out = {}
    local n = #bars
    local i = 1
    while i <= n do
        local j_end = math.min(n, i + group_size - 1)
        local first = bars[i]
        local last = bars[j_end]
        local hi = first.high or first.close
        local lo = first.low or first.close
        local vol = 0
        for j = i, j_end do
            local b = bars[j]
            local bh = b.high or b.close
            local bl = b.low or b.close
            if bh and bh > hi then hi = bh end
            if bl and bl < lo then lo = bl end
            vol = vol + (b.volume or 0)
        end
        out[#out + 1] = {
            t = last.t,
            day_key = last.day_key,
            label = last.label,
            open = first.open or first.close,
            high = hi,
            low = lo,
            close = last.close,
            volume = vol,
        }
        i = j_end + 1
    end
    return out
end

--- Aggregate daily OHLCV bars into weekly ("week") or monthly ("month") candles.
local function aggregateDailyBars(bars, mode)
    local out = {}
    local cur = nil
    local cur_bucket = nil
    for _, b in ipairs(bars) do
        local dk = tostring(b.day_key or "")
        local bucket
        if mode == "month" then
            bucket = (#dk >= 6) and dk:sub(1, 6) or b.label
        else
            if b.t then
                bucket = tostring(math.floor((b.t + TST_OFFSET_SEC + 3 * 86400) / (7 * 86400)))
            elseif #dk == 8 then
                local y = tonumber(dk:sub(1, 4)) or 2026
                local m = tonumber(dk:sub(5, 6)) or 1
                local d = tonumber(dk:sub(7, 8)) or 1
                local ts = os.time({ year = y, month = m, day = d, hour = 12 })
                bucket = tostring(math.floor((ts + 3 * 86400) / (7 * 86400)))
            else
                bucket = dk
            end
        end
        if bucket ~= cur_bucket then
            if cur then out[#out + 1] = cur end
            cur_bucket = bucket
            local lbl = (mode == "month" and #dk >= 6) and (dk:sub(1, 4) .. "/" .. dk:sub(5, 6)) or b.label
            cur = {
                t = b.t,
                day_key = dk,
                label = lbl,
                open = b.open or b.close,
                high = b.high or b.close,
                low = b.low or b.close,
                close = b.close,
                volume = b.volume or 0,
            }
        else
            local bh = b.high or b.close
            local bl = b.low or b.close
            if bh and bh > cur.high then cur.high = bh end
            if bl and bl < cur.low then cur.low = bl end
            cur.close = b.close
            cur.t = b.t
            cur.day_key = dk
            if mode == "week" then cur.label = b.label end
            cur.volume = (cur.volume or 0) + (b.volume or 0)
        end
    end
    if cur then out[#out + 1] = cur end
    return out
end

--- Fetch raw Yahoo Finance OHLCV bars for any range/interval, with optional dividend/split adjclose scaling.
function TwseApi._fetchYahooOhlcv(symbol, rng, interval, use_adj)
    local encoded_sym = symbol:gsub("%^", "%%5E"):gsub("=", "%%3D")
    local url = string.format(
        "https://query1.finance.yahoo.com/v8/finance/chart/%s?interval=%s&range=%s",
        encoded_sym, interval, rng
    )
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 6, 12)
    if not body then return nil, err or "無法取得 K 線資料" end

    local decoded, jerr = TwseApi._decodeJson(body)
    local res = decoded and decoded.chart and decoded.chart.result and decoded.chart.result[1]
    if not res then return nil, jerr or "查無 K 線資料" end

    local timestamps = res.timestamp or {}
    local q_arr = res.indicators and res.indicators.quote and res.indicators.quote[1] or {}
    local adj_arr = use_adj and res.indicators and res.indicators.adjclose and res.indicators.adjclose[1] and res.indicators.adjclose[1].adjclose or nil
    local opens = q_arr.open or {}
    local highs = q_arr.high or {}
    local lows = q_arr.low or {}
    local closes = q_arr.close or {}
    local vols = q_arr.volume or {}
    local is_intra = (interval == "5m" or interval == "15m" or interval == "30m" or interval == "60m")
    local is_monthly = (interval == "1mo")

    local bars = {}
    for i = 1, #timestamps do
        local c = TwseApi.parseNumber(closes[i])
        if c and c > 0 then
            local o = TwseApi.parseNumber(opens[i]) or c
            local h = TwseApi.parseNumber(highs[i]) or math.max(o, c)
            local l = TwseApi.parseNumber(lows[i]) or math.min(o, c)
            if use_adj and adj_arr then
                local ac = TwseApi.parseNumber(adj_arr[i])
                if ac and ac > 0 then
                    local ratio = ac / c
                    o, h, l, c = o * ratio, h * ratio, l * ratio, ac
                end
            end
            local ts = timestamps[i]
            local tw = TwseApi.getTaiwanTime(ts)
            local dk = string.format("%04d%02d%02d", tw.year, tw.month, tw.day)
            local lbl
            if is_intra then
                lbl = string.format("%02d/%02d %02d:%02d", tw.month, tw.day, tw.hour, tw.min)
            elseif is_monthly then
                lbl = string.format("%04d/%02d", tw.year, tw.month)
            else
                lbl = string.format("%02d/%02d", tw.month, tw.day)
            end
            bars[#bars + 1] = {
                t = ts,
                day_key = dk,
                label = lbl,
                open = o,
                high = math.max(h, o, c),
                low = math.min(l, o, c),
                close = c,
                volume = TwseApi.parseNumber(vols[i]) or 0,
            }
        end
    end

    if #bars < 2 then
        return nil, "K 線資料筆數不足"
    end
    return bars, nil
end

--- Fetch complete K-Line OHLCV series + SMA5/20/60/120/240 + Vol MA5/10 + KD(9,3).
-- kline_tf: "daily" | "weekly" | "monthly" | "adj_daily" | "5m" | "10m" | "30m" | "60m"
function TwseApi.fetchKlineSeries(code, ex, kline_tf, live_quote, force_refresh)
    kline_tf = kline_tf or "daily"
    local is_intra = (kline_tf == "5m" or kline_tf == "10m" or kline_tf == "30m" or kline_tf == "60m")
    local cache_key = string.format("K:%s:%s:%s", tostring(code), tostring(ex or ""), kline_tf)
    local ttl = is_intra and 60 or 900
    local now_ts = os.time()

    local all_bars = nil
    local source_lbl = "Yahoo Finance"
    local cached = TwseApi._kline_cache[cache_key]
    if (not force_refresh) and cached and (now_ts - cached.fetched_at) < ttl then
        all_bars = cached.bars
        source_lbl = cached.source
    end

    local err = nil
    if not all_bars then
        if ex == "taifex" or code == TwseApi.INDEX_TXF_NIGHT then
            if is_intra then
                local cid = live_quote and live_quote.contract_id or nil
                local base, berr = TwseApi._fetchTaifexNightIntradayBase(cid)
                if base and base.raw_1m then
                    local grp = (kline_tf == "5m" and 5) or (kline_tf == "10m" and 10) or (kline_tf == "30m" and 30) or 60
                    all_bars = aggregateBarsByCount(base.raw_1m, grp)
                    source_lbl = "TAIFEX 期交所夜盤"
                else
                    err = berr
                end
            else
                local rng = (kline_tf == "monthly") and "10y" or ((kline_tf == "weekly") and "5y" or "2y")
                local iv = (kline_tf == "monthly") and "1mo" or ((kline_tf == "weekly") and "1wk" or "1d")
                all_bars, err = TwseApi._fetchYahooOhlcv("^TWII", rng, iv, false)
                source_lbl = "加權日線參考"
            end
        elseif ex == "cnbc" or code == TwseApi.INDEX_TOPIX then
            source_lbl = "CNBC / JPX TOPIX"
            if is_intra then
                local base, berr = TwseApi._fetchCnbcTopixBase(true, 10)
                if base and base.all_points then
                    local grp = (kline_tf == "5m" and 1) or (kline_tf == "10m" and 2) or (kline_tf == "30m" and 6) or 12
                    all_bars = aggregateBarsByCount(base.all_points, grp)
                else
                    err = berr
                end
            else
                local days = (kline_tf == "monthly") and 2500 or ((kline_tf == "weekly") and 1400 or 730)
                local base, berr = TwseApi._fetchCnbcTopixBase(false, days)
                if base and base.all_points then
                    if kline_tf == "weekly" then
                        all_bars = aggregateDailyBars(base.all_points, "week")
                    elseif kline_tf == "monthly" then
                        all_bars = aggregateDailyBars(base.all_points, "month")
                    else
                        all_bars = base.all_points
                    end
                else
                    err = berr
                end
            end
        elseif code == TwseApi.INDEX_OTC then
            if is_intra then
                local mis, merr = TwseApi._fetchMisIndexIntraday(TwseApi.INDEX_OTC, "otc")
                if mis and mis.model_points then
                    local raw1m = {}
                    for _, p in ipairs(mis.model_points) do
                        raw1m[#raw1m + 1] = { label = p.label, day_key = p.day_key, open = p.close, high = p.close, low = p.close, close = p.close, volume = 0 }
                    end
                    local grp = (kline_tf == "5m" and 5) or (kline_tf == "10m" and 10) or (kline_tf == "30m" and 30) or 60
                    all_bars = aggregateBarsByCount(raw1m, grp)
                    source_lbl = "TPEx MIS"
                else
                    err = merr
                end
            else
                local months = (kline_tf == "monthly") and 24 or ((kline_tf == "weekly") and 18 or 12)
                local base, berr = TwseApi._fetchTpexIndexDailyBase(months)
                if base and base.all_points then
                    if kline_tf == "weekly" then
                        all_bars = aggregateDailyBars(base.all_points, "week")
                    elseif kline_tf == "monthly" then
                        all_bars = aggregateDailyBars(base.all_points, "month")
                    else
                        all_bars = base.all_points
                    end
                    source_lbl = "TPEx 櫃買中心"
                else
                    err = berr
                end
            end
        else
            local y_sym
            if ex == "global" then
                y_sym = code
            elseif code == TwseApi.INDEX_TSE then
                y_sym = "^TWII"
            else
                local suffix = (ex == "otc") and ".TWO" or ".TW"
                y_sym = code .. suffix
            end

            local rng, iv, use_adj, grp = "2y", "1d", false, 1
            if kline_tf == "adj_daily" then
                rng, iv, use_adj = "2y", "1d", true
            elseif kline_tf == "weekly" then
                rng, iv = "5y", "1wk"
            elseif kline_tf == "monthly" then
                rng, iv = "10y", "1mo"
            elseif kline_tf == "5m" then
                rng, iv = "5d", "5m"
            elseif kline_tf == "10m" then
                rng, iv, grp = "5d", "5m", 2
            elseif kline_tf == "30m" then
                rng, iv = "1mo", "30m"
            elseif kline_tf == "60m" then
                rng, iv = "3mo", "60m"
            end

            local raw_bars, yerr = TwseApi._fetchYahooOhlcv(y_sym, rng, iv, use_adj)
            if (not raw_bars) and ex ~= "global" and code ~= TwseApi.INDEX_TSE then
                local alt_sym = y_sym:match("%.TW$") and (code .. ".TWO") or (code .. ".TW")
                raw_bars, yerr = TwseApi._fetchYahooOhlcv(alt_sym, rng, iv, use_adj)
            end
            if raw_bars then
                all_bars = (grp > 1) and aggregateBarsByCount(raw_bars, grp) or raw_bars
            else
                err = yerr
            end
        end

        if not all_bars or #all_bars < 2 then
            return nil, err or "無法載入 K 線資料"
        end
        TwseApi._kline_cache[cache_key] = { fetched_at = now_ts, bars = all_bars, source = source_lbl }
    end

    -- Compute technical indicators on the FULL fetched history so SMA20/60/120/240 & KD(9,3) are accurate
    local TrendEngine = require("trend_engine")
    local n_all = #all_bars
    local closes, vols = {}, {}
    for i = 1, n_all do
        closes[i] = all_bars[i].close
        vols[i] = all_bars[i].volume or 0
    end

    local sma5 = TrendEngine.computeSMA(closes, 5)
    local sma20 = TrendEngine.computeSMA(closes, 20)
    local sma60 = TrendEngine.computeSMA(closes, 60)
    local sma120 = TrendEngine.computeSMA(closes, 120)
    local sma240 = TrendEngine.computeSMA(closes, 240)
    local vma5 = TrendEngine.computeSMA(vols, 5)
    local vma10 = TrendEngine.computeSMA(vols, 10)
    local kd_k, kd_d = TrendEngine.computeKD(all_bars, 9)

    local max_view = 65
    local start_idx = math.max(1, n_all - max_view + 1)
    local view_bars = {}
    local function sliceSeries(arr)
        local out = {}
        for i = start_idx, n_all do
            out[#out + 1] = arr[i]
        end
        return out
    end
    for i = start_idx, n_all do
        view_bars[#view_bars + 1] = all_bars[i]
    end

    local is_idx = (live_quote and live_quote.is_index)
        or (code == TwseApi.INDEX_TSE or code == TwseApi.INDEX_OTC or code == TwseApi.INDEX_TXF_NIGHT or code == TwseApi.INDEX_TOPIX)
        or (code:sub(1, 1) == "^")

    return {
        code = code,
        ex = ex,
        kline_tf = kline_tf,
        is_index = is_idx,
        decimals = live_quote and live_quote.decimals or nil,
        source = source_lbl,
        bars = view_bars,
        sma5 = sliceSeries(sma5),
        sma20 = sliceSeries(sma20),
        sma60 = sliceSeries(sma60),
        sma120 = sliceSeries(sma120),
        sma240 = sliceSeries(sma240),
        vol_ma5 = sliceSeries(vma5),
        vol_ma10 = sliceSeries(vma10),
        kd_k = sliceSeries(kd_k),
        kd_d = sliceSeries(kd_d),
        latest_idx = #view_bars,
    }, nil
end

--------------------------------------------------------------------------------
-- Stock & Market News Fetcher (cnyes 鉅亨網 JSON + Google News zh-TW RSS)
--------------------------------------------------------------------------------

local function urlEncodeUTF8(str)
    if type(str) ~= "string" then return "" end
    return (str:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function cleanHtmlText(s)
    if type(s) ~= "string" then return "" end
    s = s:gsub("^%s*<!%[CDATA%[", ""):gsub("%]%]>%s*$", "")
    for _ = 1, 2 do
        s = s:gsub("&amp;", "&")
             :gsub("&lt;", "<")
             :gsub("&gt;", ">")
             :gsub("&quot;", '"')
             :gsub("&#39;", "'")
             :gsub("&apos;", "'")
             :gsub("&nbsp;", " ")
             :gsub("&#10;", "\n")
             :gsub("&#13;", "")
    end
    s = s:gsub("<br%s*/?>", "\n"):gsub("</p>", "\n"):gsub("<[^>]+>", "")
    s = s:gsub("[ \t]+", " "):gsub("\n%s*\n+", "\n\n"):gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

local MONTH_MAP = {
    Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
    Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12,
}

local function parseRssPubDate(raw)
    if type(raw) ~= "string" then return 0, "--" end
    local dd, mon, yyyy, hh, mm, ss = raw:match("(%d+)%s+(%a+)%s+(%d+)%s+(%d+):(%d+):(%d+)")
    if dd and MONTH_MAP[mon] then
        local utc_t = os.time({
            year = tonumber(yyyy), month = MONTH_MAP[mon], day = tonumber(dd),
            hour = tonumber(hh), min = tonumber(mm), sec = tonumber(ss),
        })
        local local_now = os.time()
        local utc_now = os.time(os.date("!*t", local_now))
        local tz_diff = local_now - utc_now
        local real_utc = utc_t + tz_diff
        local tw = TwseApi.getTaiwanTime(real_utc)
        return real_utc, string.format("%02d/%02d %02d:%02d", tw.month, tw.day, tw.hour, tw.min)
    end
    return 0, raw:sub(1, 16)
end

--------------------------------------------------------------------------------
-- Configurable Multi-Driver News Engine (MoneyDJ / 鉅亨網 / 通用 RSS)
--------------------------------------------------------------------------------

TwseApi.NEWS_SCOPE_ORDER = {
    "index_TW", "index_US", "index_CN", "index_JP", "index_KR", "index_OTHER",
    "stock_TW", "stock_GLOBAL",
}

TwseApi.NEWS_SCOPE_LABELS = {
    index_TW = "台股大盤",
    index_US = "美股大盤",
    index_CN = "陸港大盤",
    index_JP = "日股大盤",
    index_KR = "韓股大盤",
    index_OTHER = "其他大盤",
    stock_TW = "台股個股",
    stock_GLOBAL = "國際個股",
}

TwseApi.NEWS_VALID_DRIVERS = {
    moneydj_search = true,
    cnyes_category = true,
    cnyes_search = true,
    rss = true,
}

TwseApi.DEFAULT_NEWS_SOURCES = {
    {
        enabled = true, scope = "index_TW", priority = 1,
        name = "鉅亨網", driver = "cnyes_category",
        url_template = "https://api.cnyes.com/media/api/v1/newslist/category/tw_stock?limit={limit}",
        article_tag = "", note = "台股大盤即時新聞（自帶全文摘要）",
    },
    {
        enabled = true, scope = "index_TW", priority = 2,
        name = "MoneyDJ理財網", driver = "moneydj_search",
        url_template = "https://www.moneydj.com/KMDJ/Search/List.aspx?_Query_={query}&_QueryType_=NW",
        article_tag = "article", note = "台股大盤備援（點標題抓完整全文）",
    },
    {
        enabled = true, scope = "index_US", priority = 1,
        name = "鉅亨網", driver = "cnyes_category",
        url_template = "https://api.cnyes.com/media/api/v1/newslist/category/us_stock?limit={limit}",
        article_tag = "", note = "美股大盤即時新聞",
    },
    {
        enabled = true, scope = "index_US", priority = 2,
        name = "MoneyDJ理財網", driver = "moneydj_search",
        url_template = "https://www.moneydj.com/KMDJ/Search/List.aspx?_Query_={query}&_QueryType_=NW",
        article_tag = "article", note = "美股大盤備援",
    },
    {
        enabled = true, scope = "index_CN", priority = 1,
        name = "鉅亨網", driver = "cnyes_category",
        url_template = "https://api.cnyes.com/media/api/v1/newslist/category/cn_stock?limit={limit}",
        article_tag = "", note = "陸港大盤即時新聞",
    },
    {
        enabled = true, scope = "index_CN", priority = 2,
        name = "MoneyDJ理財網", driver = "moneydj_search",
        url_template = "https://www.moneydj.com/KMDJ/Search/List.aspx?_Query_={query}&_QueryType_=NW",
        article_tag = "article", note = "陸港大盤備援",
    },
    {
        enabled = true, scope = "index_JP", priority = 1,
        name = "MoneyDJ理財網", driver = "moneydj_search",
        url_template = "https://www.moneydj.com/KMDJ/Search/List.aspx?_Query_={query}&_QueryType_=NW",
        article_tag = "article", note = "日股大盤全文新聞",
    },
    {
        enabled = true, scope = "index_JP", priority = 2,
        name = "鉅亨網", driver = "cnyes_category",
        url_template = "https://api.cnyes.com/media/api/v1/newslist/category/wd_stock?limit={limit}",
        article_tag = "", note = "國際股備援",
    },
    {
        enabled = true, scope = "index_KR", priority = 1,
        name = "MoneyDJ理財網", driver = "moneydj_search",
        url_template = "https://www.moneydj.com/KMDJ/Search/List.aspx?_Query_={query}&_QueryType_=NW",
        article_tag = "article", note = "韓股大盤全文新聞",
    },
    {
        enabled = true, scope = "index_KR", priority = 2,
        name = "鉅亨網", driver = "cnyes_category",
        url_template = "https://api.cnyes.com/media/api/v1/newslist/category/wd_stock?limit={limit}",
        article_tag = "", note = "國際股備援",
    },
    {
        enabled = true, scope = "index_OTHER", priority = 1,
        name = "鉅亨網", driver = "cnyes_category",
        url_template = "https://api.cnyes.com/media/api/v1/newslist/category/wd_stock?limit={limit}",
        article_tag = "", note = "歐股／全球大盤新聞",
    },
    {
        enabled = true, scope = "stock_TW", priority = 1,
        name = "MoneyDJ理財網", driver = "moneydj_search",
        url_template = "https://www.moneydj.com/KMDJ/Search/List.aspx?_Query_={query}&_QueryType_=NW",
        article_tag = "article", note = "台股個股全文（自動過濾無內文與權證表）",
    },
    {
        enabled = true, scope = "stock_TW", priority = 2,
        name = "鉅亨網", driver = "cnyes_search",
        url_template = "https://api.cnyes.com/media/api/v1/search?q={query}&limit={limit}",
        article_tag = "", note = "不足 3 則時自動補齊（自帶內文）",
    },
    {
        enabled = false, scope = "stock_TW", priority = 3,
        name = "Yahoo奇摩股市", driver = "rss",
        url_template = "https://tw.stock.yahoo.com/rss?s={code}.TW",
        article_tag = "article", note = "範例來源：將啟用改為「是」即可開啟",
    },
    {
        enabled = true, scope = "stock_TW", priority = 4,
        name = "Google新聞", driver = "rss",
        url_template = "https://news.google.com/rss/search?q={query}&hl=zh-TW&gl=TW&ceid=TW:zh-Hant",
        article_tag = "", note = "最後保底來源",
    },
    {
        enabled = true, scope = "stock_GLOBAL", priority = 1,
        name = "MoneyDJ理財網", driver = "moneydj_search",
        url_template = "https://www.moneydj.com/KMDJ/Search/List.aspx?_Query_={query}&_QueryType_=NW",
        article_tag = "article", note = "美／日／韓／陸個股全文新聞",
    },
    {
        enabled = true, scope = "stock_GLOBAL", priority = 2,
        name = "鉅亨網", driver = "cnyes_search",
        url_template = "https://api.cnyes.com/media/api/v1/search?q={query}&limit={limit}",
        article_tag = "", note = "不足 3 則時自動補齊",
    },
    {
        enabled = true, scope = "stock_GLOBAL", priority = 3,
        name = "Google新聞", driver = "rss",
        url_template = "https://news.google.com/rss/search?q={query}&hl=zh-TW&gl=TW&ceid=TW:zh-Hant",
        article_tag = "", note = "最後保底來源",
    },
}

function TwseApi.cloneNewsSources(src_list)
    local out = {}
    for idx, s in ipairs(src_list or TwseApi.DEFAULT_NEWS_SOURCES) do
        if type(s) == "table" and type(s.url_template) == "string" and s.url_template ~= "" then
            out[#out + 1] = {
                enabled = (s.enabled ~= false),
                scope = tostring(s.scope or "stock_TW"),
                priority = tonumber(s.priority) or idx,
                name = tostring(s.name or "自訂新聞"),
                driver = tostring(s.driver or "rss"),
                url_template = tostring(s.url_template),
                article_tag = tostring(s.article_tag or ""),
                note = tostring(s.note or ""),
            }
        end
    end
    return out
end

TwseApi.NEWS_SOURCES = TwseApi.cloneNewsSources(TwseApi.DEFAULT_NEWS_SOURCES)
TwseApi._article_cache = {}

function TwseApi.getNewsSources()
    return TwseApi.cloneNewsSources(TwseApi.NEWS_SOURCES)
end

function TwseApi.setCustomNewsSources(list)
    if type(list) == "table" and #list > 0 then
        TwseApi.NEWS_SOURCES = TwseApi.cloneNewsSources(list)
    else
        TwseApi.NEWS_SOURCES = TwseApi.cloneNewsSources(TwseApi.DEFAULT_NEWS_SOURCES)
    end
    TwseApi._news_cache = {}
    TwseApi._article_cache = {}
    return TwseApi.NEWS_SOURCES
end

local function expandNewsUrl(tpl, vars)
    if type(tpl) ~= "string" then return "" end
    local out = tpl
    out = out:gsub("{query}", function() return urlEncodeUTF8(vars.query or "") end)
    out = out:gsub("{code}", function() return urlEncodeUTF8(vars.code or "") end)
    out = out:gsub("{name}", function() return urlEncodeUTF8(vars.name or "") end)
    out = out:gsub("{limit}", tostring(vars.limit or 15))
    return out
end

local function fetchCnyesCategoryUrl(url, src_name, limit)
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 5, 9)
    if not body then return nil, err end
    local decoded = TwseApi._decodeJson(body)
    local rows = decoded and decoded.items and decoded.items.data
    if type(rows) ~= "table" then return nil, "鉅亨網新聞格式異常" end

    local items = {}
    local max_n = limit or 15
    for _, r in ipairs(rows) do
        local title = cleanHtmlText(r.title or "")
        if title ~= "" then
            local ts = TwseApi.parseNumber(r.publishAt) or 0
            local pub_str = "--"
            if ts > 0 then
                local tw = TwseApi.getTaiwanTime(ts)
                pub_str = string.format("%02d/%02d %02d:%02d", tw.month, tw.day, tw.hour, tw.min)
            end
            local summary = cleanHtmlText(r.summary or "")
            if summary == "" and r.content then
                summary = cleanHtmlText(r.content)
                if #summary > 1800 then
                    summary = summary:sub(1, 1800) .. "…"
                end
            end
            items[#items + 1] = {
                title = title,
                source = src_name or "鉅亨網",
                pub_ts = ts,
                pub_str = pub_str,
                summary = summary,
                url = r.newsId and ("https://news.cnyes.com/news/id/" .. tostring(r.newsId)) or "",
            }
            if #items >= max_n then break end
        end
    end
    return items, nil
end

--- Generic RSS driver: supports Yahoo奇摩股市, 經濟日報, 工商時報, Google新聞, or any standard RSS feed.
local function fetchGenericRssUrl(url, default_src_name, article_tag, limit)
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 5, 9)
    if not body then return nil, err end

    local items = {}
    local max_n = limit or 15
    local has_tag = (type(article_tag) == "string" and article_tag ~= "")
    for block in body:gmatch("<item[^>]*>(.-)</item>") do
        local raw_title = block:match("<title[^>]*>(.-)</title>") or ""
        local raw_pub = block:match("<pubDate[^>]*>(.-)</pubDate>") or ""
        local raw_src = block:match("<source[^>]*>(.-)</source>") or ""
        local raw_desc = block:match("<description[^>]*>(.-)</description>") or ""
        local raw_link = block:match("<link[^>]*>(.-)</link>") or ""

        local title = cleanHtmlText(raw_title)
        local source = cleanHtmlText(raw_src)
        if source ~= "" then
            local suffix = " - " .. source
            if #title > #suffix and title:sub(-#suffix) == suffix then
                title = title:sub(1, -#suffix - 1)
            end
        else
            source = (default_src_name and default_src_name ~= "") and default_src_name or "RSS 新聞"
        end

        if title ~= "" then
            local ts, pub_str = parseRssPubDate(raw_pub)
            local summary = cleanHtmlText(raw_desc)
            -- Drop useless Google-style descriptions that merely repeat the title
            if summary == title or summary == (title .. " " .. source) then
                summary = ""
            end
            items[#items + 1] = {
                title = title,
                source = source,
                pub_ts = ts,
                pub_str = pub_str,
                summary = summary,
                has_full_article = has_tag,
                article_tag = has_tag and article_tag or nil,
                url = cleanHtmlText(raw_link),
            }
            if #items >= max_n then break end
        end
    end
    return items, nil
end

local function parseMoneyDjDate(raw)
    if type(raw) ~= "string" then return 0, "--" end
    local y, mo, d, hh, mm, ss = raw:match("(%d%d%d%d)%-(%d%d)%-(%d%d)%s+(%d%d):(%d%d):?(%d*)")
    if y and mo and d and hh and mm then
        local local_now = os.time()
        local sys_tz_off = local_now - os.time(os.date("!*t", local_now))
        local ts = os.time({
            year = tonumber(y), month = tonumber(mo), day = tonumber(d),
            hour = tonumber(hh), min = tonumber(mm), sec = tonumber(ss) or 0,
        }) + sys_tz_off - (8 * 3600)
        return ts, string.format("%s/%s %s:%s", mo, d, hh, mm)
    end
    return 0, raw:sub(1, 16)
end

local function isMoneyDjSpamTitle(title, exclude_tw_filings)
    if title:find("無內文", 1, true) then
        return true
    end
    if title:find("權證", 1, true)
        and (title:find("彙總表", 1, true) or title:find("掛牌", 1, true)
             or title:find("審核", 1, true) or title:find("上市", 1, true))
    then
        return true
    end
    if title:find("前20名排行", 1, true) or title:find("前30名合計表", 1, true) then
        return true
    end
    if exclude_tw_filings then
        if title:find("公告本公司", 1, true)
            or title:find("現金增資", 1, true)
            or title:find("認股基準日", 1, true)
            or title:find("董事會決議", 1, true)
            or title:find("限制員工權利", 1, true)
            or title:find("澄清", 1, true)
            or title:find("《台股", 1, true)
            or title:find("〈台股", 1, true)
        then
            return true
        end
    end
    return false
end

--- Fetch Traditional Chinese stock/market news from MoneyDJ理財網 (UTF-8, full articles available).
local function fetchMoneyDjNewsUrl(url, src_name, article_tag, match_keywords, limit, opts)
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 5, 9)
    if not body then return nil, err end

    local strict_match = (type(opts) == "table" and opts.strict_match == true)
    local exclude_tw = (type(opts) == "table" and opts.exclude_tw_filings == true)

    local base_origin = url:match("^(https?://[^/]+)") or "https://www.moneydj.com"
    local direct_items = {}
    local other_items = {}
    local seen_url = {}
    local max_n = limit or 15

    for tr in body:gmatch("<tr[^>]*>(.-)</tr>") do
        local href, raw_title, raw_dt = tr:match('<td[^>]*>%s*<a[^>]+href="([^"]*[nN]ews[vV]iewer%.aspx[^"]*)"[^>]*>(.-)</a>%s*</td>%s*<td[^>]*>(.-)</td>')
        if href and raw_title then
            local title = cleanHtmlText(raw_title)
            if title ~= "" and not isMoneyDjSpamTitle(title, exclude_tw) then
                local clean_href = href:gsub("&amp;", "&")
                local full_url
                if clean_href:match("^https?://") then
                    full_url = clean_href
                elseif clean_href:sub(1, 1) == "/" then
                    full_url = base_origin .. clean_href
                else
                    clean_href = clean_href:gsub("^%.%./", "")
                    full_url = base_origin .. "/KMDJ/" .. clean_href
                end
                if not seen_url[full_url] then
                    seen_url[full_url] = true
                    local ts, pub_str = parseMoneyDjDate(cleanHtmlText(raw_dt))
                    local item = {
                        title = title,
                        source = (src_name and src_name ~= "") and src_name or "MoneyDJ理財網",
                        pub_ts = ts,
                        pub_str = pub_str,
                        summary = "",
                        has_full_article = true,
                        article_tag = (article_tag and article_tag ~= "") and article_tag or "article",
                        url = full_url,
                    }
                    local is_direct = false
                    if type(match_keywords) == "table" then
                        -- Avoid false positive "15日經濟日報" matching "日經"
                        local tl = title:gsub("日經濟", ""):lower()
                        for _, kw in ipairs(match_keywords) do
                            if kw and kw ~= "" and tl:find(kw:lower(), 1, true) then
                                is_direct = true
                                break
                            end
                        end
                    end
                    if is_direct then
                        direct_items[#direct_items + 1] = item
                    else
                        other_items[#other_items + 1] = item
                    end
                end
            end
        end
    end

    local items = {}
    for _, it in ipairs(direct_items) do
        items[#items + 1] = it
        if #items >= max_n then break end
    end
    -- Never pad with unrelated headlines when strict_match is enabled or we already have >= 3 relevant hits!
    if (not strict_match) and #items < 3 then
        for _, it in ipairs(other_items) do
            items[#items + 1] = it
            if #items >= math.min(max_n, 6) then break end
        end
    end
    return items, nil
end

--- Fetch rich-summary stock news via cnyes (鉅亨網) Search API.
local function fetchCnyesSearchUrl(url, src_name, limit)
    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 5, 9)
    if not body then return nil, err end
    local decoded = TwseApi._decodeJson(body)
    local rows = decoded and decoded.items and decoded.items.data
    if type(rows) ~= "table" then return nil, "鉅亨網搜尋格式異常" end

    local items = {}
    local max_n = limit or 15
    for _, r in ipairs(rows) do
        local title = cleanHtmlText(r.title or "")
        if title ~= "" then
            local ts = TwseApi.parseNumber(r.publishAt) or 0
            local pub_str = "--"
            if ts > 0 then
                local tw = TwseApi.getTaiwanTime(ts)
                pub_str = string.format("%02d/%02d %02d:%02d", tw.month, tw.day, tw.hour, tw.min)
            end
            local summary = cleanHtmlText(r.content or r.summary or "")
            items[#items + 1] = {
                title = title,
                source = (src_name and src_name ~= "") and src_name or "鉅亨網",
                pub_ts = ts,
                pub_str = pub_str,
                summary = summary,
                url = r.newsId and ("https://news.cnyes.com/news/id/" .. tostring(r.newsId)) or "",
            }
            if #items >= max_n then break end
        end
    end
    return items, nil
end

local function makeCaseInsensitiveTagPattern(tag_name)
    local pat = {}
    for i = 1, #tag_name do
        local ch = tag_name:sub(i, i)
        if ch:match("%a") then
            pat[#pat + 1] = "[" .. ch:lower() .. ch:upper() .. "]"
        else
            pat[#pat + 1] = ch
        end
    end
    local tp = table.concat(pat)
    return "<" .. tp .. "[^>]*>(.-)</" .. tp .. ">"
end

--- Fetch complete article body on demand (MoneyDJ or any HTML article tag) with 15-min cache.
function TwseApi.fetchNewsArticle(url, article_tag)
    if type(url) ~= "string" or url == "" then
        return nil, "無新聞網址"
    end
    local tag = (type(article_tag) == "string" and article_tag:match("^[%w_%-]+$")) and article_tag or "article"
    local cache_key = url .. "|" .. tag
    local now_ts = os.time()
    local cached = TwseApi._article_cache[cache_key] or TwseApi._article_cache[url]
    if cached and (now_ts - cached.fetched_at) < 900 then
        return cached.text, nil
    end

    local getter = TwseApi._http_get or TwseApi._defaultHttpGet
    local body, err = getter(url, 5, 9)
    if not body then
        return nil, err or "無法載入新聞內文"
    end

    local raw_article = body:match(makeCaseInsensitiveTagPattern(tag))
    if (not raw_article or raw_article == "") and tag ~= "article" then
        raw_article = body:match(makeCaseInsensitiveTagPattern("article"))
    end
    if (not raw_article or raw_article == "") and url:lower():find("moneydj%.com", 1, false) then
        raw_article = body:match('id="MainContent_Contents_mainArticle"[^>]*>(.-)</div>')
    end

    if not raw_article or raw_article == "" then
        return nil, "無法解析新聞內文"
    end

    -- Strip embedded scripts/styles cleanly before converting HTML to readable paragraphs
    raw_article = raw_article:gsub("<[sS][cC][rR][iI][pP][tT][^>]*>.-</[sS][cC][rR][iI][pP][tT]>", "")
    raw_article = raw_article:gsub("<[sS][tT][yY][lL][eE][^>]*>.-</[sS][tT][yY][lL][eE]>", "")
    raw_article = raw_article:gsub("</[pP]>", "\n\n")
    raw_article = raw_article:gsub("<[bB][rR]%s*/?>", "\n")
    local text = cleanHtmlText(raw_article)
    if text == "" then
        return nil, "此則新聞暫無內文"
    end

    TwseApi._article_cache[cache_key] = { fetched_at = now_ts, text = text }
    TwseApi._article_cache[url] = { fetched_at = now_ts, text = text }
    return text, nil
end

local function resolveNewsScopeAndVars(entry)
    local code = entry.code or ""
    local name = entry.name or code
    local region = entry.region or "TW"
    local is_index = entry.is_index == true

    if is_index then
        if region == "TW" or code == TwseApi.INDEX_TSE or code == TwseApi.INDEX_OTC or code == TwseApi.INDEX_TXF_NIGHT then
            return "index_TW", { query = "台股", code = code, name = name, limit = 15, strict_match = true }, { "台股", "加權", "櫃買", "台指" }
        elseif region == "US" then
            return "index_US", { query = "美股", code = code, name = name, limit = 15, strict_match = true, exclude_tw_filings = true }, { "美股", "道瓊", "那指", "那斯達克", "費半", "標普", "Fed", "聯準會" }
        elseif region == "CN" or region == "HK" then
            return "index_CN", { query = "陸股", alt_query = "港股", code = code, name = name, limit = 15, strict_match = true, exclude_tw_filings = true }, { "陸股", "港股", "上證", "深證", "滬深", "恆生", "A股", "中國", "香港" }
        elseif region == "JP" then
            return "index_JP", { query = "日經", alt_query = "日本股市", code = code, name = name, limit = 15, strict_match = true, exclude_tw_filings = true }, { "日股", "日經", "東證", "日本", "日銀", "日圓", "日企", "東京", "軟銀", "豐田", "任天堂", "索尼", "夏普", "瑞薩", "村田" }
        elseif region == "KR" then
            return "index_KR", { query = "KOSPI", alt_query = "韓股", code = code, name = name, limit = 15, strict_match = true, exclude_tw_filings = true }, { "韓股", "KOSPI", "KOSDAQ", "韓國", "南韓", "韓元", "三星", "海力士", "現代" }
        else
            return "index_OTHER", { query = name, code = code, name = name, limit = 15, strict_match = true, exclude_tw_filings = true }, { name }
        end
    end

    local is_gl = (entry.is_global == true or entry.ex == "global")
    local clean_name = name:gsub("%s*ADR$", ""):gsub("%-港$", ""):gsub("%-A$", ""):gsub("%-KY$", "")
    local base_code = code:gsub("%.[A-Z]+$", "")
    local primary_q = (clean_name ~= "" and clean_name ~= code) and clean_name or base_code
    local kws = { clean_name, base_code }
    if #clean_name >= 6 then
        local b1, b2 = clean_name:byte(1), clean_name:byte(4)
        if b1 and b1 >= 0xE0 and b2 and b2 >= 0xE0 then
            kws[#kws + 1] = clean_name:sub(1, 6)
        end
    end
    local scope = is_gl and "stock_GLOBAL" or "stock_TW"
    return scope, {
        query = primary_q,
        alt_query = (base_code ~= "" and base_code ~= primary_q) and base_code or nil,
        rss_query = is_gl and (clean_name .. " " .. base_code .. " 股價") or (code .. " " .. clean_name),
        code = base_code,
        name = clean_name,
        limit = 15,
        exclude_tw_filings = is_gl,
    }, kws
end

local function runNewsDriver(src, vars, kws, limit)
    local driver = src.driver or "rss"
    local tpl = src.url_template or ""
    if driver == "cnyes_category" then
        return fetchCnyesCategoryUrl(expandNewsUrl(tpl, vars), src.name, limit)
    elseif driver == "cnyes_search" then
        return fetchCnyesSearchUrl(expandNewsUrl(tpl, vars), src.name, limit)
    elseif driver == "moneydj_search" then
        local opts = {
            strict_match = vars.strict_match == true,
            exclude_tw_filings = vars.exclude_tw_filings == true,
        }
        local url = expandNewsUrl(tpl, vars)
        local items, err = fetchMoneyDjNewsUrl(url, src.name, src.article_tag, kws, limit, opts)
        local want_merge = vars.strict_match and 10 or 3
        if vars.alt_query and (not items or #items < want_merge) then
            local alt_vars = { query = vars.alt_query, code = vars.code, name = vars.name, limit = limit }
            local extra = fetchMoneyDjNewsUrl(expandNewsUrl(tpl, alt_vars), src.name, src.article_tag, kws, limit, opts)
            if type(extra) == "table" and #extra > 0 then
                local merged = {}
                local seen = {}
                for _, it in ipairs(items or {}) do
                    local k = (it.url and it.url ~= "") and it.url or it.title
                    if k and not seen[k] then seen[k] = true; merged[#merged + 1] = it end
                end
                for _, it in ipairs(extra) do
                    local k = (it.url and it.url ~= "") and it.url or it.title
                    if k and not seen[k] then seen[k] = true; merged[#merged + 1] = it end
                end
                table.sort(merged, function(a, b) return (a.pub_ts or 0) > (b.pub_ts or 0) end)
                while #merged > (limit or 15) do table.remove(merged) end
                items = merged
            end
        end
        return items, err
    elseif driver == "rss" then
        local r_vars = {
            query = (tpl:find("news%.google%.com") and vars.rss_query) or vars.query,
            code = vars.code,
            name = vars.name,
            limit = limit,
        }
        return fetchGenericRssUrl(expandNewsUrl(tpl, r_vars), src.name, src.article_tag, limit)
    end
    return nil, "不支援的新聞解析類型：" .. tostring(driver)
end

--- Fetch relevant Traditional Chinese news for any market index or individual stock (cached 5 min).
-- Dynamically driven by `TwseApi.NEWS_SOURCES` (editable via Excel .xlsx -> .json!).
function TwseApi.fetchNews(entry, force_refresh)
    if type(entry) ~= "table" then return nil, "缺少標的資訊" end
    local code = entry.code or ""
    local is_index = entry.is_index == true
    local cache_key = string.format("NEWS:%s:%s", code, is_index and "IDX" or "STK")
    local now_ts = os.time()

    local cached = TwseApi._news_cache[cache_key]
    if (not force_refresh) and cached and (now_ts - cached.fetched_at) < 300 then
        return cached.items, nil
    end

    local scope, vars, kws = resolveNewsScopeAndVars(entry)
    local candidates = {}
    for _, s in ipairs(TwseApi.NEWS_SOURCES or TwseApi.DEFAULT_NEWS_SOURCES) do
        if s.enabled ~= false and s.scope == scope then
            candidates[#candidates + 1] = s
        end
    end
    table.sort(candidates, function(a, b)
        return (tonumber(a.priority) or 99) < (tonumber(b.priority) or 99)
    end)

    local combined = {}
    local seen_key = {}
    local last_err = nil
    local min_target = is_index and 1 or 3

    for _, src in ipairs(candidates) do
        local list, err = runNewsDriver(src, vars, kws, 15)
        if type(list) == "table" and #list > 0 then
            for _, it in ipairs(list) do
                local dedup = (it.url and it.url ~= "") and it.url or it.title
                if dedup and not seen_key[dedup] then
                    seen_key[dedup] = true
                    combined[#combined + 1] = it
                    if #combined >= 15 then break end
                end
            end
            if #combined >= min_target then
                break
            end
        elseif err then
            last_err = err
        end
    end

    if #combined == 0 then
        return nil, last_err or "目前查無相關新聞"
    end

    TwseApi._news_cache[cache_key] = { fetched_at = now_ts, items = combined }
    return combined, nil
end

return TwseApi



