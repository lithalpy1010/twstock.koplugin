--[[--
股市看盤168 — Stock & Market Index Detail Modal (v2.0.0).

Works for ALL Taiwan stocks/ETFs, Global peer stocks, and ALL Market Indices
(加權指數 t00, 櫃買指數 o00, 台指期夜盤 TXF_NIGHT, 日本東證指 .TOPX, 美/日/韓/中/港指數):
- Top 3-Tab Mode Bar:
  1. 「走勢預測」: 5 timeframes (當日 | 5天 | 1月 | 3月 | 6月) + 4-model ensemble forecast
     + OHLC details + Price/Percentage Alert settings
  2. 「K線圖」: Native E-Ink 3-panel candlestick chart (Fig1–Fig5 style: hollow black box = red/up K,
     solid black box = green/down K + SMA5/20/60/120 + Volume + KD(9,3)) with
     日線 / 週線 / 月線 / 還原日 / 5分 / 10分 / 30分 / 60分 switching
  3. 「相關新聞」: Stock-specific or market-wide Traditional Chinese news feed with tap-to-read summary
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local NetworkMgr = require("ui/network/manager")
local RightContainer = require("ui/widget/container/rightcontainer")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local AsyncTask = require("async_task")
local ChartWidget = require("chart_widget")
local GlobalCatalog = require("global_catalog")
local IconButton = require("icon_button")
local KlineWidget = require("kline_widget")
local TrendEngine = require("trend_engine")
local TwseApi = require("twse_api")

local Input = Device.input
local Screen = Device.screen

local function getTrendColor(change)
    if Screen:isColorScreen() and Blitbuffer.colorFromString then
        if change and change > 0 then
            return Blitbuffer.colorFromString("#C62828")
        elseif change and change < 0 then
            return Blitbuffer.colorFromString("#1B5E20")
        end
    end
    if change and change < 0 then
        return Blitbuffer.COLOR_DARK_GRAY
    end
    return Blitbuffer.COLOR_BLACK
end

-- Simple tappable news item container
local NewsRow = InputContainer:extend{
    content = nil,
    on_tap = nil,
    show_parent = nil,
}

function NewsRow:init()
    self.frame = FrameContainer:new{
        bordersize = 0,
        margin = 0,
        padding = 0,
        background = Blitbuffer.COLOR_WHITE,
        show_parent = self.show_parent,
        self.content,
    }
    self[1] = self.frame
    self.dimen = self.frame:getSize()
    if self.on_tap then
        self.ges_events = {
            TapNewsRow = {
                GestureRange:new{
                    ges = "tap",
                    range = self.dimen,
                },
            },
        }
    end
end

function NewsRow:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    if bb.getHeight and (y + (self.dimen.h or 0) <= 0 or y >= bb:getHeight()) then
        return
    end
    if self.frame then
        self.frame:paintTo(bb, x, y)
    end
end

function NewsRow:onTapNewsRow()
    if self.on_tap then
        self.on_tap()
        return true
    end
    return false
end

local StockDetail = InputContainer:extend{
    quote = nil,
    entry = nil,
    alert = nil,
    on_save_alert = nil,
    on_close_cb = nil,
    covers_fullscreen = true,
}

function StockDetail:init()
    self.dimen = Geom:new{
        x = 0, y = 0,
        w = Screen:getWidth(),
        h = Screen:getHeight(),
    }

    if Device:hasKeys() then
        self.key_events.Close = { { Input.group.Back } }
    end

    local code = (self.quote and self.quote.code) or (self.entry and self.entry.code) or ""
    local ex = (self.quote and self.quote.ex) or (self.entry and self.entry.ex) or ""
    self.is_global = (ex == "global" or ex == "cnbc")
        or (self.entry and self.entry.is_global)
        or (self.quote and self.quote.is_global)
        or false
    self.is_taifex = (ex == "taifex" or code == TwseApi.INDEX_TXF_NIGHT)
    self.is_index = (self.entry and self.entry.is_index)
        or (self.quote and self.quote.is_index)
        or (code == TwseApi.INDEX_TSE or code == TwseApi.INDEX_OTC or code == TwseApi.INDEX_TXF_NIGHT or code == TwseApi.INDEX_TOPIX)
        or (GlobalCatalog.getIndexInfo(code) ~= nil)
    self.decimals = (self.quote and self.quote.decimals ~= nil and self.quote.decimals)
        or (self.entry and self.entry.decimals ~= nil and self.entry.decimals)
        or (self.is_taifex and 0 or nil)

    -- Active top tab: "trend" (走勢預測) | "kline" (K線圖) | "news" (相關新聞)
    self.active_tab = "trend"

    -- Trend state: always default to 當日 ("intraday") for both Taiwan & international stocks/indices
    self.timeframe = "intraday"
    self.chart_loading = true
    self.chart_error = nil
    self.chart_series = nil
    self.chart_analysis = nil

    -- K-Line state
    self.kline_tf = "daily"
    self.kline_loading = false
    self.kline_error = nil
    self.kline_data = nil

    -- News state
    self.news_loading = false
    self.news_error = nil
    self.news_items = nil

    -- Non-blocking subprocess handles & per-modal parent caches (survive subprocess exit!)
    self._tasks = {}
    self._task_gen = {}
    self._chart_local_cache = {}
    self._kline_local_cache = {}
    self._news_local_cache = nil
    self._active_chart_widget = nil
    self._active_kline_widget = nil

    self._closed = false

    -- Initialize editable draft values from existing saved alert
    self.draft_pct = ""
    self.draft_price = ""
    if self.alert then
        if self.alert.pct_threshold then
            self.draft_pct = tostring(self.alert.pct_threshold)
        end
        if self.alert.target_price then
            self.draft_price = tostring(self.alert.target_price)
        end
    end

    self:buildUI()

    UIManager:nextTick(function()
        if not self._closed then
            self:loadChart(false)
        end
    end)
end

function StockDetail:cancelTask(slot)
    self._task_gen[slot] = (self._task_gen[slot] or 0) + 1
    local t = self._tasks[slot]
    if t then
        pcall(t.cancel, t)
        self._tasks[slot] = nil
    end
end

function StockDetail:cancelAllTasks()
    for _, slot in ipairs({ "chart", "kline", "news", "article" }) do
        self:cancelTask(slot)
    end
end

function StockDetail:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
    return true
end

function StockDetail:switchMainTab(tab)
    if self.active_tab == tab then return end
    self.active_tab = tab
    self:buildUI()
    UIManager:setDirty(self, "ui")

    if tab == "kline" and not self.kline_data and not self.kline_loading then
        self:loadKline(false)
    elseif tab == "news" and not self.news_items and not self.news_loading then
        self:loadNews(false)
    elseif tab == "trend" and not self.chart_series and not self.chart_loading then
        self:loadChart(false)
    end
end

function StockDetail:loadChart(force_refresh)
    if self._closed then return end
    local q = self.quote or {}
    local entry = self.entry or {}
    local code = q.code or entry.code
    local ex = q.ex or entry.ex or "tse"
    if not code then return end

    local tf = self.timeframe
    local now_ts = os.time()
    local ttl = (tf == "intraday" or tf == "5d") and 45 or 600
    local cached = (not force_refresh) and self._chart_local_cache[tf]
    if cached and (now_ts - cached.fetched_at) < ttl then
        self.chart_loading = false
        self.chart_series = cached.series
        self.chart_analysis = cached.analysis
        self.chart_error = nil
        self:rebuildPreservingScroll()
        return
    end

    local function doLoad()
        if self._closed then return end
        self:cancelTask("chart")
        local gen = self._task_gen["chart"]
        self.chart_loading = true
        self.chart_error = nil
        self:rebuildPreservingScroll()

        local quote_snap = self.quote
        self._tasks["chart"] = AsyncTask.run(function()
            local series, err = TwseApi.fetchChartSeries(code, ex, tf, quote_snap, force_refresh)
            if not series then
                return { err = err or "無法載入走勢資料" }
            end
            local analysis = TrendEngine.analyze(series)
            return { series = series, analysis = analysis }
        end, function(res, task_err)
            if self._closed or gen ~= self._task_gen["chart"] then return end
            self._tasks["chart"] = nil
            self.chart_loading = false
            if type(res) == "table" and res.series then
                self.chart_series = res.series
                self.chart_analysis = res.analysis
                self.chart_error = nil
                self._chart_local_cache[tf] = {
                    fetched_at = os.time(),
                    series = res.series,
                    analysis = res.analysis,
                }
            else
                self.chart_series = nil
                self.chart_analysis = nil
                self.chart_error = (type(res) == "table" and res.err) or task_err or "無法載入走勢資料"
            end
            self:rebuildPreservingScroll()
        end)
    end

    if NetworkMgr and NetworkMgr.runWhenOnline then
        NetworkMgr:runWhenOnline(doLoad)
    else
        doLoad()
    end
end

function StockDetail:loadKline(force_refresh)
    if self._closed then return end
    local q = self.quote or {}
    local entry = self.entry or {}
    local code = q.code or entry.code
    local ex = q.ex or entry.ex or "tse"
    if not code then return end

    local ktf = self.kline_tf
    local now_ts = os.time()
    local is_intra = (ktf == "5m" or ktf == "10m" or ktf == "30m" or ktf == "60m")
    local ttl = is_intra and 60 or 600
    local cached = (not force_refresh) and self._kline_local_cache[ktf]
    if cached and (now_ts - cached.fetched_at) < ttl then
        self.kline_loading = false
        self.kline_data = cached.kl
        self.kline_error = nil
        self:rebuildPreservingScroll()
        return
    end

    local function doLoad()
        if self._closed then return end
        self:cancelTask("kline")
        local gen = self._task_gen["kline"]
        self.kline_loading = true
        self.kline_error = nil
        self:rebuildPreservingScroll()

        local quote_snap = self.quote
        self._tasks["kline"] = AsyncTask.run(function()
            local kl, err = TwseApi.fetchKlineSeries(code, ex, ktf, quote_snap, force_refresh)
            if not kl then
                return { err = err or "無法載入 K 線資料" }
            end
            return { kl = kl }
        end, function(res, task_err)
            if self._closed or gen ~= self._task_gen["kline"] then return end
            self._tasks["kline"] = nil
            self.kline_loading = false
            if type(res) == "table" and res.kl then
                self.kline_data = res.kl
                self.kline_error = nil
                self._kline_local_cache[ktf] = {
                    fetched_at = os.time(),
                    kl = res.kl,
                }
            else
                self.kline_data = nil
                self.kline_error = (type(res) == "table" and res.err) or task_err or "無法載入 K 線資料"
            end
            self:rebuildPreservingScroll()
        end)
    end

    if NetworkMgr and NetworkMgr.runWhenOnline then
        NetworkMgr:runWhenOnline(doLoad)
    else
        doLoad()
    end
end

function StockDetail:loadNews(force_refresh)
    if self._closed then return end
    local q = self.quote or {}
    local entry = self.entry or {}
    local target = {
        code = q.code or entry.code,
        ex = q.ex or entry.ex,
        name = q.name or entry.name or entry.code,
        region = q.region or entry.region or "TW",
        is_index = self.is_index,
        is_global = self.is_global,
    }

    local now_ts = os.time()
    if (not force_refresh) and self._news_local_cache and (now_ts - self._news_local_cache.fetched_at) < 300 then
        self.news_loading = false
        self.news_items = self._news_local_cache.items
        self.news_error = nil
        self:rebuildPreservingScroll()
        return
    end

    local function doLoad()
        if self._closed then return end
        self:cancelTask("news")
        local gen = self._task_gen["news"]
        self.news_loading = true
        self.news_error = nil
        self:rebuildPreservingScroll()

        self._tasks["news"] = AsyncTask.run(function()
            local items, err = TwseApi.fetchNews(target, force_refresh)
            if items and #items > 0 then
                return { items = items }
            end
            return { err = err or "目前查無相關新聞" }
        end, function(res, task_err)
            if self._closed or gen ~= self._task_gen["news"] then return end
            self._tasks["news"] = nil
            self.news_loading = false
            if type(res) == "table" and res.items and #res.items > 0 then
                self.news_items = res.items
                self.news_error = nil
                self._news_local_cache = {
                    fetched_at = os.time(),
                    items = res.items,
                }
            else
                self.news_items = nil
                self.news_error = (type(res) == "table" and res.err) or task_err or "目前查無相關新聞"
            end
            self:rebuildPreservingScroll()
        end)
    end

    if NetworkMgr and NetworkMgr.runWhenOnline then
        NetworkMgr:runWhenOnline(doLoad)
    else
        doLoad()
    end
end

function StockDetail:switchTimeframe(tf)
    if self.timeframe == tf and self.chart_series and not self.chart_error then
        return
    end
    self.timeframe = tf
    self:loadChart(false)
end

function StockDetail:switchKlineTimeframe(ktf)
    if self.kline_tf == ktf and self.kline_data and not self.kline_error then
        return
    end
    self.kline_tf = ktf
    self:loadKline(false)
end

function StockDetail:showArticleModal(item, body_text)
    if self._closed or not item then return end
    local meta_line = string.format("來源：%s　時間：%s", item.source or "--", item.pub_str or "--")
    local content_lines = { meta_line }
    if body_text and body_text ~= "" and body_text ~= item.title then
        content_lines[#content_lines + 1] = ""
        content_lines[#content_lines + 1] = body_text
    else
        content_lines[#content_lines + 1] = ""
        content_lines[#content_lines + 1] = "（此則新聞暫無內文）"
    end
    local full_body = table.concat(content_lines, "\n")

    local ok_tv, TextViewer = pcall(require, "ui/widget/textviewer")
    if ok_tv and TextViewer then
        UIManager:show(TextViewer:new{
            title = item.title or "財經新聞",
            text = full_body,
            width = math.floor(Screen:getWidth() * 0.92),
            height = math.floor(Screen:getHeight() * 0.84),
        })
    else
        UIManager:show(InfoMessage:new{
            text = (item.title or "") .. "\n\n" .. full_body,
            show_icon = false,
        })
    end
end

function StockDetail:openNewsReader(item)
    if not item or self._closed then return end

    -- If full article or rich summary is already loaded, show immediately in scrollable TextViewer
    if item.summary and item.summary ~= "" and item.summary ~= item.title then
        UIManager:nextTick(function()
            self:showArticleModal(item, item.summary)
        end)
        return
    end

    -- On-demand non-blocking full article fetch (e.g. MoneyDJ newsviewer.aspx)
    local url = item.url or ""
    if (item.has_full_article or url:lower():find("moneydj%.com")) and url ~= "" then
        local cached_article = TwseApi._article_cache and TwseApi._article_cache[url]
        if cached_article and cached_article.text and cached_article.text ~= "" then
            item.summary = cached_article.text
            UIManager:nextTick(function()
                self:showArticleModal(item, item.summary)
            end)
            return
        end

        self:cancelTask("article")
        local gen = self._task_gen["article"]
        local loading_msg = InfoMessage:new{
            text = "載入完整新聞內文中…",
            show_icon = false,
        }
        UIManager:show(loading_msg)

        local tag = item.article_tag
        self._tasks["article"] = AsyncTask.run(function()
            local txt, err = TwseApi.fetchNewsArticle(url, tag)
            return { text = txt, err = err }
        end, function(res, task_err)
            UIManager:close(loading_msg)
            if self._closed or gen ~= self._task_gen["article"] then return end
            self._tasks["article"] = nil
            local txt = type(res) == "table" and res.text or nil
            if txt and txt ~= "" then
                item.summary = txt
                if TwseApi._article_cache then
                    TwseApi._article_cache[url] = { fetched_at = os.time(), text = txt }
                end
                self:showArticleModal(item, txt)
            else
                local err_msg = (type(res) == "table" and res.err) or task_err or "無法載入新聞內文"
                self:showArticleModal(item, "無法取得完整內文：" .. tostring(err_msg))
            end
        end)
        return
    end

    UIManager:nextTick(function()
        self:showArticleModal(item, item.summary)
    end)
end

function StockDetail:rebuildPreservingScroll()
    local saved_offset = nil
    if self.scroll_container and self.scroll_container.getScrolledOffset then
        saved_offset = self.scroll_container:getScrolledOffset()
    end
    self:buildUI()
    if saved_offset and self.scroll_container and self.scroll_container.setScrolledOffset then
        self.scroll_container:setScrolledOffset(saved_offset)
    end
    UIManager:setDirty(self, "ui")
end

function StockDetail:getMarketBgColor()
    local target = self.entry or self.quote
    local is_live = TwseApi.isEntryActivelyTrading(target, self.quote)
    return is_live and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_GRAY_E
end

function StockDetail:buildKeyValueRow(label, value_text, row_width, font_size, value_color)
    local row_h = Screen:scaleBySize(36)
    local label_w = math.floor(row_width * 0.46)
    local val_w = row_width - label_w

    local label_widget = LeftContainer:new{
        dimen = Geom:new{ w = label_w, h = row_h },
        TextWidget:new{
            text = label,
            face = Font:getFace("cfont", font_size),
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = label_w - Screen:scaleBySize(8),
        },
    }
    -- Left-align values starting right at screen center (~46%) instead of far right edge (Fig9/Fig10)
    local value_widget = LeftContainer:new{
        dimen = Geom:new{ w = val_w, h = row_h },
        TextWidget:new{
            text = value_text or "--",
            face = Font:getFace("cfont", font_size),
            bold = false,
            fgcolor = value_color or Blitbuffer.COLOR_BLACK,
            max_width = val_w,
        },
    }

    return VerticalGroup:new{
        align = "left",
        HorizontalGroup:new{
            align = "center",
            label_widget,
            value_widget,
        },
        LineWidget:new{
            background = Blitbuffer.COLOR_GRAY_B,
            dimen = Geom:new{ w = row_width, h = Size.line.thin },
        },
    }
end

--------------------------------------------------------------------------------
-- Tab 1: 走勢預測 (當日 | 5天 | 1月 | 3月 | 6月)
--------------------------------------------------------------------------------

function StockDetail:buildChartAndTrendCard(content_w)
    local card_pad = Screen:scaleBySize(6)
    local inner_w = content_w - card_pad * 2 - Size.border.default * 2
    local chart_h = Screen:scaleBySize(215)

    local function makeTab(label, tf_key)
        local active = (self.timeframe == tf_key)
        return Button:new{
            text = label,
            text_font_size = 13,
            text_font_bold = active,
            preselect = active,
            bordersize = Size.border.default,
            radius = Size.radius.button,
            padding_h = Screen:scaleBySize(8),
            padding_v = Screen:scaleBySize(5),
            show_parent = self,
            callback = function()
                self:switchTimeframe(tf_key)
            end,
        }
    end

    local gap = Screen:scaleBySize(4)
    local tabs_row = HorizontalGroup:new{
        align = "center",
        makeTab("當日", "intraday"),
        HorizontalSpan:new{ width = gap },
        makeTab("5天", "5d"),
        HorizontalSpan:new{ width = gap },
        makeTab("1月", "1m"),
        HorizontalSpan:new{ width = gap },
        makeTab("3月", "3m"),
        HorizontalSpan:new{ width = gap },
        makeTab("6月", "6m"),
    }

    local reload_btn = IconButton:new{
        icon_name = "refresh",
        icon_size = Screen:scaleBySize(19),
        bordersize = Size.border.thin,
        radius = Size.radius.button,
        padding_h = Screen:scaleBySize(7),
        padding_v = Screen:scaleBySize(4),
        show_parent = self,
        callback = function()
            self:loadChart(true)
        end,
    }

    local tabs_w = tabs_row:getSize().w
    local reload_w = reload_btn:getSize().w
    local top_h = math.max(tabs_row:getSize().h, reload_btn:getSize().h)
    local top_bar = HorizontalGroup:new{
        align = "center",
        LeftContainer:new{
            dimen = Geom:new{ w = math.max(tabs_w, inner_w - reload_w), h = top_h },
            tabs_row,
        },
        RightContainer:new{
            dimen = Geom:new{ w = reload_w, h = top_h },
            reload_btn,
        },
    }

    local chart_body
    if self.chart_loading then
        chart_body = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = chart_h },
            TextWidget:new{
                text = "載入走勢圖與趨勢分析中…",
                face = Font:getFace("cfont", 15),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                max_width = inner_w,
            },
        }
    elseif self.chart_error then
        chart_body = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = chart_h },
            TextBoxWidget:new{
                text = "走勢圖載入失敗：" .. tostring(self.chart_error),
                face = Font:getFace("cfont", 14),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                width = inner_w - Screen:scaleBySize(16),
                alignment = "center",
            },
        }
    else
        chart_body = ChartWidget:new{
            width = inner_w,
            height = chart_h,
            series = self.chart_series,
            analysis = self.chart_analysis,
            bg_color = self:getMarketBgColor(),
        }
        self._active_chart_widget = chart_body
    end

    local legend_text = (self.timeframe == "intraday")
        and "圖例：━━ 走勢  ··· 前收  ┅┅ 集成預測（深灰50%／虛線80%區間）"
        or "圖例：━━ 走勢  ── MA20  ┅┅ 集成預測（深灰50%／虛線80%區間）"

    local card_children = {
        align = "left",
        top_bar,
        VerticalSpan:new{ width = Screen:scaleBySize(6) },
        TextBoxWidget:new{
            text = legend_text,
            face = Font:getFace("cfont", 12),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            width = inner_w,
        },
        VerticalSpan:new{ width = Screen:scaleBySize(6) },
        chart_body,
    }

    local a = self.chart_analysis
    if a and not self.chart_loading and not self.chart_error then
        local score_sign = (a.score > 0) and ("+" .. tostring(a.score)) or tostring(a.score)
        local headline = string.format(
            "集成趨勢預測：%s %s（綜合評分 %s）· %s",
            a.label, a.arrow, score_sign, a.horizon_label
        )
        local range_line = string.format(
            "50%% 核心區間：%s ～ %s（終點中軸 %s，%s）",
            self:fmtPrice(a.target_core_low or a.target_low),
            self:fmtPrice(a.target_core_high or a.target_high),
            self:fmtPrice(a.target_mid),
            TwseApi.formatPercent(a.target_pct)
        )

        local knn_line = nil
        if a.knn then
            local up_pct = math.floor(a.knn.up_prob * 100 + 0.5)
            local dn_pct = 100 - up_pct
            local sim_pct = math.floor(a.knn.avg_sim * 100 + 0.5)
            knn_line = string.format(
                "歷史相似型態：比對 %d 筆走勢，檢索 %d 段相似型態（相似度 %d%%，歷史後續偏多 %d%%／偏空 %d%%）",
                a.knn.sample_size or a.sample_size or 0,
                a.knn.match_count or 0,
                sim_pct,
                up_pct,
                dn_pct
            )
        end

        local ind_parts = {}
        if a.ma5 then
            table.insert(ind_parts, "MA5 " .. self:fmtPrice(a.ma5))
        end
        if a.ma20 then
            table.insert(ind_parts, string.format("MA%d %s", a.ma20_period or 20, self:fmtPrice(a.ma20)))
        end
        if a.rsi then
            local rsi_str = string.format("RSI %.1f", a.rsi)
            if a.rsi_note then rsi_str = rsi_str .. "(" .. a.rsi_note .. ")" end
            table.insert(ind_parts, rsi_str)
        end
        if a.ewma_vol_pct then
            table.insert(ind_parts, string.format("波動率 %.1f%%", a.ewma_vol_pct))
        end
        local ind_line = "技術因子：" .. (#ind_parts > 0 and table.concat(ind_parts, " · ") or "--")

        local w_k = a.weights and math.floor(a.weights.knn * 100 + 0.5) or 0
        local w_h = a.weights and math.floor(a.weights.holt * 100 + 0.5) or 65
        local w_m = 100 - w_k - w_h
        local model_line
        if w_k > 0 then
            model_line = string.format("模型：k-NN歷史型態(%d%%)＋阻尼平滑(%d%%)＋MACD/RSI動能(%d%%) ※ 僅供參考，非投資建議", w_k, w_h, w_m)
        else
            model_line = string.format("模型：阻尼指數平滑(%d%%)＋MACD/RSI動能(%d%%) ※ 僅供參考，非投資建議", w_h, w_m)
        end

        table.insert(card_children, VerticalSpan:new{ width = Screen:scaleBySize(8) })
        table.insert(card_children, LineWidget:new{
            background = Blitbuffer.COLOR_GRAY_B,
            dimen = Geom:new{ w = inner_w, h = Size.line.thin },
        })
        table.insert(card_children, VerticalSpan:new{ width = Screen:scaleBySize(8) })
        table.insert(card_children, TextBoxWidget:new{
            text = headline,
            face = Font:getFace("tfont", 15),
            bold = true,
            fgcolor = getTrendColor(a.direction),
            width = inner_w,
        })
        table.insert(card_children, VerticalSpan:new{ width = Screen:scaleBySize(4) })
        table.insert(card_children, TextBoxWidget:new{
            text = range_line,
            face = Font:getFace("cfont", 14),
            fgcolor = Blitbuffer.COLOR_BLACK,
            width = inner_w,
        })
        if knn_line then
            table.insert(card_children, VerticalSpan:new{ width = Screen:scaleBySize(3) })
            table.insert(card_children, TextBoxWidget:new{
                text = knn_line,
                face = Font:getFace("cfont", 13),
                fgcolor = Blitbuffer.COLOR_BLACK,
                width = inner_w,
            })
        end
        table.insert(card_children, VerticalSpan:new{ width = Screen:scaleBySize(3) })
        table.insert(card_children, TextBoxWidget:new{
            text = ind_line,
            face = Font:getFace("cfont", 13),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            width = inner_w,
        })
        table.insert(card_children, VerticalSpan:new{ width = Screen:scaleBySize(3) })
        table.insert(card_children, TextBoxWidget:new{
            text = model_line,
            face = Font:getFace("cfont", 12),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            width = inner_w,
        })
    end

    return FrameContainer:new{
        bordersize = Size.border.default,
        radius = Size.radius.window,
        color = Blitbuffer.COLOR_DARK_GRAY,
        background = Blitbuffer.COLOR_WHITE,
        padding = card_pad,
        width = content_w,
        VerticalGroup:new(card_children),
    }
end

--------------------------------------------------------------------------------
-- Tab 2: K線圖 (Fig1–Fig5 E-Ink 3-Panel Candlesticks + Volume + KD(9,3))
--------------------------------------------------------------------------------

function StockDetail:buildKlineCard(content_w)
    local card_pad = Screen:scaleBySize(6)
    local inner_w = content_w - card_pad * 2 - Size.border.default * 2
    local kline_h = Screen:scaleBySize(410)

    local tf_defs
    if self.is_index then
        tf_defs = {
            { id = "5m",      label = "5分鐘" },
            { id = "10m",     label = "10分鐘" },
            { id = "30m",     label = "30分鐘" },
            { id = "60m",     label = "60分鐘" },
            { id = "daily",   label = "日線" },
            { id = "weekly",  label = "週線" },
            { id = "monthly", label = "月線" },
        }
    else
        tf_defs = {
            { id = "5m",        label = "5分鐘" },
            { id = "10m",       label = "10分鐘" },
            { id = "30m",       label = "30分鐘" },
            { id = "60m",       label = "60分鐘" },
            { id = "daily",     label = "日線" },
            { id = "weekly",    label = "週線" },
            { id = "monthly",   label = "月線" },
            { id = "adj_daily", label = "還原日" },
        }
    end

    local gap = Screen:scaleBySize(5)
    local cols = 4
    local bw = math.floor((inner_w - gap * (cols - 1)) / cols)
    local tf_rows = VerticalGroup:new{ align = "left" }
    for start_i = 1, #tf_defs, cols do
        if start_i > 1 then
            tf_rows[#tf_rows + 1] = VerticalSpan:new{ width = Screen:scaleBySize(4) }
        end
        local h_items = { align = "center" }
        for j = 0, cols - 1 do
            local def = tf_defs[start_i + j]
            if def then
                if j > 0 then h_items[#h_items + 1] = HorizontalSpan:new{ width = gap } end
                local active = (self.kline_tf == def.id)
                local w_cur = (j == cols - 1) and (inner_w - bw * (cols - 1) - gap * (cols - 1)) or bw
                h_items[#h_items + 1] = Button:new{
                    text = def.label,
                    width = w_cur,
                    text_font_size = 13,
                    text_font_bold = active,
                    preselect = active,
                    bordersize = Size.border.thin,
                    radius = Size.radius.button,
                    padding_h = Screen:scaleBySize(4),
                    padding_v = Screen:scaleBySize(5),
                    show_parent = self,
                    callback = function()
                        self:switchKlineTimeframe(def.id)
                    end,
                }
            end
        end
        tf_rows[#tf_rows + 1] = HorizontalGroup:new(h_items)
    end

    -- Legend + latest OHLC bar info
    local legend = "電子紙 K 線圖例：□ 空心黑框＝紅K(漲)  ■ 實心黑盒＝綠K(跌)  ── MA5/20  ┅ MA60"
    local bar_info = ""
    if self.kline_data and self.kline_data.bars and #self.kline_data.bars > 0 then
        local lb = self.kline_data.bars[#self.kline_data.bars]
        bar_info = string.format(
            "最新K棒(%s)：開 %s  高 %s  低 %s  收 %s",
            lb.label or "--",
            self:fmtPrice(lb.open),
            self:fmtPrice(lb.high),
            self:fmtPrice(lb.low),
            self:fmtPrice(lb.close)
        )
    end

    local chart_body
    if self.kline_loading then
        chart_body = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = kline_h },
            TextWidget:new{
                text = "載入 K 線圖與 KD(9,3) 指標中…",
                face = Font:getFace("cfont", 15),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                max_width = inner_w,
            },
        }
    elseif self.kline_error then
        chart_body = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = kline_h },
            TextBoxWidget:new{
                text = "K 線圖載入失敗：" .. tostring(self.kline_error),
                face = Font:getFace("cfont", 14),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                width = inner_w - Screen:scaleBySize(16),
                alignment = "center",
            },
        }
    else
        chart_body = KlineWidget:new{
            width = inner_w,
            height = kline_h,
            kline = self.kline_data,
            bg_color = self:getMarketBgColor(),
        }
        self._active_kline_widget = chart_body
    end

    local reload_btn = IconButton:new{
        icon_name = "refresh",
        icon_size = Screen:scaleBySize(20),
        bordersize = Size.border.thin,
        radius = Size.radius.button,
        padding_h = Screen:scaleBySize(9),
        padding_v = Screen:scaleBySize(5),
        show_parent = self,
        callback = function() self:loadKline(true) end,
    }

    local children = {
        align = "left",
        tf_rows,
        VerticalSpan:new{ width = Screen:scaleBySize(6) },
        TextBoxWidget:new{
            text = legend,
            face = Font:getFace("cfont", 11),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            width = inner_w,
        },
    }
    if bar_info ~= "" then
        children[#children + 1] = VerticalSpan:new{ width = Screen:scaleBySize(3) }
        children[#children + 1] = TextBoxWidget:new{
            text = bar_info,
            face = Font:getFace("cfont", 12),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            width = inner_w,
        }
    end
    children[#children + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
    children[#children + 1] = chart_body
    children[#children + 1] = VerticalSpan:new{ width = Screen:scaleBySize(8) }
    children[#children + 1] = reload_btn

    return FrameContainer:new{
        bordersize = Size.border.default,
        radius = Size.radius.window,
        color = Blitbuffer.COLOR_DARK_GRAY,
        background = Blitbuffer.COLOR_WHITE,
        padding = card_pad,
        width = content_w,
        VerticalGroup:new(children),
    }
end

--------------------------------------------------------------------------------
-- Tab 3: 相關新聞 (個股新聞 / 各國大盤新聞)
--------------------------------------------------------------------------------

function StockDetail:buildNewsCard(content_w)
    local card_pad = Screen:scaleBySize(12)
    local inner_w = content_w - card_pad * 2 - Size.border.default * 2

    local q = self.quote or {}
    local entry = self.entry or {}
    local nm = q.name or entry.name or entry.code or ""
    local heading = self.is_index and (nm .. " · 市場相關新聞") or (nm .. " · 個股即時新聞")

    local reload_btn = IconButton:new{
        icon_name = "refresh",
        icon_size = Screen:scaleBySize(19),
        bordersize = Size.border.thin,
        radius = Size.radius.button,
        padding_h = Screen:scaleBySize(8),
        padding_v = Screen:scaleBySize(4),
        show_parent = self,
        callback = function() self:loadNews(true) end,
    }
    local rw = reload_btn:getSize().w
    local rh = reload_btn:getSize().h
    local top_row = HorizontalGroup:new{
        align = "center",
        LeftContainer:new{
            dimen = Geom:new{ w = math.max(80, inner_w - rw - 6), h = rh },
            TextWidget:new{
                text = heading,
                face = Font:getFace("tfont", 16),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
                max_width = math.max(80, inner_w - rw - 6),
            },
        },
        RightContainer:new{
            dimen = Geom:new{ w = rw, h = rh },
            reload_btn,
        },
    }

    local children = {
        align = "left",
        top_row,
        VerticalSpan:new{ width = Screen:scaleBySize(6) },
        LineWidget:new{
            background = Blitbuffer.COLOR_BLACK,
            dimen = Geom:new{ w = inner_w, h = Size.line.thin },
        },
    }

    if self.news_loading then
        children[#children + 1] = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = Screen:scaleBySize(120) },
            TextWidget:new{
                text = "載入最新財經新聞中…",
                face = Font:getFace("cfont", 15),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                max_width = inner_w,
            },
        }
    elseif self.news_error then
        children[#children + 1] = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = Screen:scaleBySize(120) },
            TextBoxWidget:new{
                text = "新聞載入失敗：" .. tostring(self.news_error),
                face = Font:getFace("cfont", 14),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                width = inner_w - Screen:scaleBySize(16),
                alignment = "center",
            },
        }
    elseif self.news_items and #self.news_items > 0 then
        children[#children + 1] = VerticalSpan:new{ width = Screen:scaleBySize(4) }
        children[#children + 1] = TextWidget:new{
            text = "點選任一標題可閱讀完整新聞內容：",
            face = Font:getFace("cfont", 12),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = inner_w,
        }
        for idx, item in ipairs(self.news_items) do
            local meta_str = string.format("%s · %s", item.source or "新聞", item.pub_str or "--")
            local row_box = VerticalGroup:new{
                align = "left",
                VerticalSpan:new{ width = Screen:scaleBySize(8) },
                TextBoxWidget:new{
                    text = string.format("%d. %s", idx, item.title or ""),
                    face = Font:getFace("cfont", 15),
                    bold = true,
                    fgcolor = Blitbuffer.COLOR_BLACK,
                    width = inner_w,
                },
                VerticalSpan:new{ width = Screen:scaleBySize(3) },
                TextWidget:new{
                    text = meta_str,
                    face = Font:getFace("cfont", 12),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    max_width = inner_w,
                },
                VerticalSpan:new{ width = Screen:scaleBySize(8) },
                LineWidget:new{
                    background = Blitbuffer.COLOR_GRAY_B,
                    dimen = Geom:new{ w = inner_w, h = Size.line.thin },
                },
            }
            children[#children + 1] = NewsRow:new{
                content = row_box,
                show_parent = self,
                on_tap = function()
                    self:openNewsReader(item)
                end,
            }
        end
    else
        children[#children + 1] = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = Screen:scaleBySize(100) },
            TextWidget:new{
                text = "目前查無相關新聞",
                face = Font:getFace("cfont", 14),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            },
        }
    end

    return FrameContainer:new{
        bordersize = Size.border.default,
        radius = Size.radius.window,
        color = Blitbuffer.COLOR_DARK_GRAY,
        background = Blitbuffer.COLOR_WHITE,
        padding = card_pad,
        width = content_w,
        VerticalGroup:new(children),
    }
end

--------------------------------------------------------------------------------
-- Alert Settings Helpers
--------------------------------------------------------------------------------

function StockDetail:openNumberInput(title, description, current_val, hint, on_confirm)
    local dialog
    dialog = InputDialog:new{
        title = title,
        description = description,
        input = current_val or "",
        input_hint = hint or "",
        input_type = "number",
        buttons = {
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = "清空",
                    callback = function()
                        UIManager:close(dialog)
                        on_confirm("")
                    end,
                },
                {
                    text = "確定",
                    is_enter_default = true,
                    callback = function()
                        local txt = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if txt ~= "" then
                            local num = TwseApi.parseNumber(txt)
                            if not num or num <= 0 then
                                UIManager:show(InfoMessage:new{
                                    text = "請輸入大於 0 的數字。",
                                    timeout = 2,
                                })
                                return
                            end
                        end
                        UIManager:close(dialog)
                        on_confirm(txt)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function StockDetail:saveAlertSettings()
    local q = self.quote
    local code = (q and q.code) or (self.entry and self.entry.code)
    if not code then return end

    local cur_price = q and (q.price or q.prev_close) or nil
    local cfg = TwseApi.createAlertConfig(self.draft_pct, self.draft_price, cur_price)

    self.alert = cfg
    if self.on_save_alert then
        self.on_save_alert(code, cfg)
    end

    local msg
    if cfg then
        local parts = {}
        if cfg.pct_threshold then
            table.insert(parts, string.format("漲跌幅達 ±%s%%", tostring(cfg.pct_threshold)))
        end
        if cfg.target_price then
            local dir_text = (cfg.target_direction == "down") and "跌到" or "漲到"
            local unit_lbl = self.is_index and "指數" or "價格"
            table.insert(parts, string.format("%s%s %s", unit_lbl, dir_text, self:fmtPrice(cfg.target_price)))
        end
        msg = "已儲存提醒：\n" .. table.concat(parts, "\n")
    else
        msg = "已清除此標的的提醒設定。"
    end

    self:rebuildPreservingScroll()
    UIManager:show(InfoMessage:new{ text = msg, timeout = 2.5 })
end

function StockDetail:clearAlertSettings()
    local code = (self.quote and self.quote.code) or (self.entry and self.entry.code)
    self.draft_pct = ""
    self.draft_price = ""
    self.alert = nil
    if code and self.on_save_alert then
        self.on_save_alert(code, nil)
    end
    self:rebuildPreservingScroll()
    UIManager:show(InfoMessage:new{ text = "已清除此標的的提醒設定。", timeout = 2 })
end

function StockDetail:onLiveQuoteUpdated(latest_quote)
    if self._closed or not latest_quote then return end
    local prev = self.quote
    if prev and prev.price == latest_quote.price
        and prev.change == latest_quote.change
        and prev.volume == latest_quote.volume
        and prev.data_time == latest_quote.data_time
    then
        self.quote = latest_quote
        return
    end
    self.quote = latest_quote
    if self.chart_series and not self.chart_loading and not self.chart_error then
        TwseApi.stitchLiveQuote(self.chart_series, latest_quote)
        self.chart_analysis = TrendEngine.analyze(self.chart_series)
    end
    self:rebuildPreservingScroll()
end

function StockDetail:fmtPrice(val)
    return TwseApi.formatPrice(val, self.is_index, self.decimals)
end

--------------------------------------------------------------------------------
-- Master Layout Builder
--------------------------------------------------------------------------------

function StockDetail:freeChartCaches()
    if self._active_chart_widget and self._active_chart_widget.free then
        pcall(self._active_chart_widget.free, self._active_chart_widget)
    end
    self._active_chart_widget = nil
    if self._active_kline_widget and self._active_kline_widget.free then
        pcall(self._active_kline_widget.free, self._active_kline_widget)
    end
    self._active_kline_widget = nil
end

function StockDetail:buildUI()
    self:freeChartCaches()
    if self.scroll_container and self.scroll_container.onCloseWidget then
        self.scroll_container:onCloseWidget()
    end
    if self[1] and self[1].free then
        pcall(self[1].free, self[1])
    end

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local pad_h = Screen:scaleBySize(6)
    local pad_v = Screen:scaleBySize(10)
    local content_w = screen_w - pad_h * 2
    local sb_reserve = Screen:scaleBySize(6)
    local inner_content_w = content_w - sb_reserve

    local q = self.quote or {}
    local entry = self.entry or {}
    local stock_name = q.name or entry.name or entry.code or "--"
    local stock_code = q.code or entry.code or ""
    local market_ex = q.ex or entry.ex or ""
    local region = q.region or entry.region
    local currency = q.currency or entry.currency
    local market_label = ""
    if self.is_taifex then
        market_label = q.contract_label and ("期交所夜盤 · " .. q.contract_label) or "台灣期交所夜盤"
    elseif self.is_global then
        local r_lbl = GlobalCatalog.REGION_LABEL[region] or region or "國際"
        market_label = self.is_index and (r_lbl .. "大盤") or r_lbl
        if currency and currency ~= "" then
            market_label = market_label .. " · " .. currency
        end
    elseif self.is_index then
        market_label = (market_ex == "otc") and "上櫃大盤" or "上市大盤"
    elseif market_ex == "tse" then
        market_label = "上市"
    elseif market_ex == "otc" then
        market_label = "上櫃"
    end

    -- 1. Header Row (top-right Return icon replacing "✕ 關閉")
    local close_btn = IconButton:new{
        icon_name = "return",
        icon_size = Screen:scaleBySize(24),
        bordersize = Size.border.default,
        radius = Size.radius.window,
        padding_h = Screen:scaleBySize(12),
        padding_v = Screen:scaleBySize(6),
        show_parent = self,
        callback = function() self:onClose() end,
    }
    local close_btn_w = close_btn:getSize().w
    local title_area_w = content_w - close_btn_w - Screen:scaleBySize(10)
    local code_suffix = self.is_index and market_label or (market_label ~= "" and (stock_code .. " · " .. market_label) or stock_code)

    local title_group = HorizontalGroup:new{
        align = "bottom",
        TextWidget:new{
            text = stock_name,
            face = Font:getFace("tfont", 22),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = math.floor(title_area_w * 0.54),
        },
        HorizontalSpan:new{ width = Screen:scaleBySize(8) },
        TextWidget:new{
            text = code_suffix,
            face = Font:getFace("cfont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = math.floor(title_area_w * 0.46),
        },
    }

    local header_h = math.max(close_btn:getSize().h, title_group:getSize().h)
    local header_row = HorizontalGroup:new{
        align = "center",
        LeftContainer:new{
            dimen = Geom:new{ w = content_w - close_btn_w, h = header_h },
            title_group,
        },
        RightContainer:new{
            dimen = Geom:new{ w = close_btn_w, h = header_h },
            close_btn,
        },
    }

    -- 2. Top 3-Tab Mode Switcher: [走勢預測] | [K線圖] | [相關新聞]
    local tab_gap = Screen:scaleBySize(6)
    local tab_w = math.floor((content_w - tab_gap * 2) / 3)
    local function makeMainTab(lbl, id, w_cur)
        local active = (self.active_tab == id)
        return Button:new{
            text = lbl,
            width = w_cur,
            text_font_size = 15,
            text_font_bold = active,
            preselect = active,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(8),
            padding_v = Screen:scaleBySize(6),
            show_parent = self,
            callback = function() self:switchMainTab(id) end,
        }
    end
    local mode_tab_row = HorizontalGroup:new{
        align = "center",
        makeMainTab("走勢預測", "trend", tab_w),
        HorizontalSpan:new{ width = tab_gap },
        makeMainTab("K線圖", "kline", tab_w),
        HorizontalSpan:new{ width = tab_gap },
        makeMainTab("相關新聞", "news", content_w - tab_w * 2 - tab_gap * 2),
    }

    -- 3. Hero Price & Change Block
    local price_str = self:fmtPrice(q.price)
    local change_str = (self.is_global or self.is_taifex)
        and TwseApi.formatQuoteChange(q, q.change)
        or TwseApi.formatChange(q.change, q.price, self.is_index)
    local pct_str = TwseApi.formatPercent(q.change_pct)
    local change_line_text = string.format("%s (%s)", change_str, pct_str)
    if (not self.is_index) and (not self.is_global) then
        if q.is_limit_up then
            change_line_text = change_line_text .. "  [漲停]"
        elseif q.is_limit_down then
            change_line_text = change_line_text .. "  [跌停]"
        end
    end

    local trend_color = getTrendColor(q.change)
    local price_block = HorizontalGroup:new{
        align = "bottom",
        TextWidget:new{
            text = price_str,
            face = Font:getFace("tfont", 30),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = math.floor(inner_content_w * 0.48),
        },
        HorizontalSpan:new{ width = Screen:scaleBySize(10) },
        TextWidget:new{
            text = change_line_text,
            face = Font:getFace("cfont", 17),
            bold = true,
            fgcolor = trend_color,
            max_width = math.floor(inner_content_w * 0.50),
        },
    }

    -- 4. Build Tab-Specific Scrollable Body
    local body_items = {
        align = "left",
        price_block,
        VerticalSpan:new{ width = Screen:scaleBySize(8) },
    }

    if self.active_tab == "kline" then
        body_items[#body_items + 1] = self:buildKlineCard(inner_content_w)
        body_items[#body_items + 1] = VerticalSpan:new{ width = Screen:scaleBySize(12) }
    elseif self.active_tab == "news" then
        body_items[#body_items + 1] = self:buildNewsCard(inner_content_w)
        body_items[#body_items + 1] = VerticalSpan:new{ width = Screen:scaleBySize(12) }
    else
        -- Default Tab 1: 走勢預測 + Quote Details + Alerts
        body_items[#body_items + 1] = self:buildChartAndTrendCard(inner_content_w)
        body_items[#body_items + 1] = VerticalSpan:new{ width = Screen:scaleBySize(10) }

        local kv_font_size = 16
        local detail_rows = {
            align = "left",
            self:buildKeyValueRow("開盤", self:fmtPrice(q.open), inner_content_w, kv_font_size),
            self:buildKeyValueRow("最高", self:fmtPrice(q.high), inner_content_w, kv_font_size),
            self:buildKeyValueRow("最低", self:fmtPrice(q.low), inner_content_w, kv_font_size),
            self:buildKeyValueRow("前收／參考", self:fmtPrice(q.prev_close), inner_content_w, kv_font_size),
        }
        if self.is_taifex then
            table.insert(detail_rows, self:buildKeyValueRow("夜盤成交量(口)", TwseApi.formatInt(q.volume), inner_content_w, kv_font_size))
        elseif self.is_global then
            if currency and currency ~= "" then
                table.insert(detail_rows, self:buildKeyValueRow("計價幣別", currency, inner_content_w, kv_font_size))
            end
        elseif not self.is_index then
            table.insert(detail_rows, self:buildKeyValueRow("漲停價", TwseApi.formatPrice(q.limit_up, false), inner_content_w, kv_font_size))
            table.insert(detail_rows, self:buildKeyValueRow("跌停價", TwseApi.formatPrice(q.limit_down, false), inner_content_w, kv_font_size))
            table.insert(detail_rows, self:buildKeyValueRow("成交量(張)", TwseApi.formatInt(q.volume), inner_content_w, kv_font_size))
        end
        table.insert(detail_rows, self:buildKeyValueRow("資料時間", q.data_time or "--", inner_content_w, kv_font_size))
        body_items[#body_items + 1] = VerticalGroup:new(detail_rows)
        body_items[#body_items + 1] = VerticalSpan:new{ width = Screen:scaleBySize(12) }

        -- Alert Settings Card
        local card_pad = Screen:scaleBySize(12)
        local card_inner_w = inner_content_w - card_pad * 2 - Size.border.default * 2
        local input_box_w = math.min(Screen:scaleBySize(150), math.floor(card_inner_w * 0.36))

        local pct_display = (self.draft_pct ~= "") and self.draft_pct or "例如 3"
        local pct_input_btn = Button:new{
            text = pct_display,
            align = "left",
            width = input_box_w,
            text_font_size = 16,
            text_font_bold = (self.draft_pct ~= ""),
            bordersize = Size.border.default,
            radius = Size.radius.button,
            padding_h = Screen:scaleBySize(10),
            padding_v = Screen:scaleBySize(6),
            show_parent = self,
            callback = function()
                self:openNumberInput(
                    "漲跌幅提醒設定",
                    "當日漲跌幅達到 ±幾 % 時跳出提醒（留空則不啟用）：",
                    self.draft_pct,
                    "例如 3",
                    function(val)
                        self.draft_pct = val
                        self:rebuildPreservingScroll()
                    end
                )
            end,
        }

        local price_placeholder = self.is_index and "例如 37000" or "例如 2100"
        local price_display = (self.draft_price ~= "") and self.draft_price or price_placeholder
        local price_label = self.is_index and "指數到" or "價格到"
        local price_input_btn = Button:new{
            text = price_display,
            align = "left",
            width = input_box_w,
            text_font_size = 16,
            text_font_bold = (self.draft_price ~= ""),
            bordersize = Size.border.default,
            radius = Size.radius.button,
            padding_h = Screen:scaleBySize(10),
            padding_v = Screen:scaleBySize(6),
            show_parent = self,
            callback = function()
                local cur_hint = q.price and ("目前參考：" .. self:fmtPrice(q.price)) or "自動判斷漲到或跌到"
                self:openNumberInput(
                    "到價提醒設定",
                    "輸入目標數值（" .. cur_hint .. "，自動判斷漲到／跌到）：",
                    self.draft_price,
                    price_placeholder,
                    function(val)
                        self.draft_price = val
                        self:rebuildPreservingScroll()
                    end
                )
            end,
        }

        local price_hint_text = "（依現價自動判斷漲到／跌到；回到範圍內會重新待命）"
        if self.alert then
            local active_parts = {}
            if self.alert.pct_threshold then
                table.insert(active_parts, string.format("漲跌幅 ±%s%%", tostring(self.alert.pct_threshold)))
            end
            if self.alert.target_price then
                local dir_s = (self.alert.target_direction == "down") and "跌到 ≤" or "漲到 ≥"
                table.insert(active_parts, string.format("%s %s", dir_s, self:fmtPrice(self.alert.target_price)))
            end
            if #active_parts > 0 then
                price_hint_text = "目前啟用中：" .. table.concat(active_parts, " · ")
            end
        end

        local alert_card = FrameContainer:new{
            bordersize = Size.border.default,
            radius = Size.radius.window,
            color = Blitbuffer.COLOR_DARK_GRAY,
            background = Blitbuffer.COLOR_WHITE,
            padding = card_pad,
            width = inner_content_w,
            VerticalGroup:new{
                align = "left",
                TextWidget:new{
                    text = "提醒設定",
                    face = Font:getFace("tfont", 17),
                    bold = true,
                    fgcolor = Blitbuffer.COLOR_BLACK,
                },
                VerticalSpan:new{ width = Screen:scaleBySize(8) },
                HorizontalGroup:new{
                    align = "center",
                    TextWidget:new{ text = "漲跌幅達 ±", face = Font:getFace("cfont", 15), fgcolor = Blitbuffer.COLOR_BLACK },
                    HorizontalSpan:new{ width = Screen:scaleBySize(8) },
                    pct_input_btn,
                    HorizontalSpan:new{ width = Screen:scaleBySize(8) },
                    TextWidget:new{ text = "% 時提醒", face = Font:getFace("cfont", 15), fgcolor = Blitbuffer.COLOR_BLACK },
                },
                VerticalSpan:new{ width = Screen:scaleBySize(8) },
                HorizontalGroup:new{
                    align = "center",
                    TextWidget:new{ text = price_label, face = Font:getFace("cfont", 15), fgcolor = Blitbuffer.COLOR_BLACK },
                    HorizontalSpan:new{ width = Screen:scaleBySize(8) },
                    price_input_btn,
                    HorizontalSpan:new{ width = Screen:scaleBySize(8) },
                    TextWidget:new{ text = "時提醒", face = Font:getFace("cfont", 15), fgcolor = Blitbuffer.COLOR_BLACK },
                },
                VerticalSpan:new{ width = Screen:scaleBySize(6) },
                TextBoxWidget:new{
                    text = price_hint_text,
                    face = Font:getFace("cfont", 12),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    width = card_inner_w,
                },
                VerticalSpan:new{ width = Screen:scaleBySize(8) },
                HorizontalGroup:new{
                    align = "center",
                    Button:new{
                        text = "儲存",
                        text_font_size = 15,
                        text_font_bold = true,
                        bordersize = Size.border.default,
                        radius = Size.radius.window,
                        padding_h = Screen:scaleBySize(14),
                        padding_v = Screen:scaleBySize(7),
                        show_parent = self,
                        callback = function() self:saveAlertSettings() end,
                    },
                    HorizontalSpan:new{ width = Screen:scaleBySize(10) },
                    Button:new{
                        text = "清除",
                        text_font_size = 15,
                        bordersize = Size.border.default,
                        radius = Size.radius.window,
                        padding_h = Screen:scaleBySize(14),
                        padding_v = Screen:scaleBySize(7),
                        show_parent = self,
                        callback = function() self:clearAlertSettings() end,
                    },
                },
            },
        }
        body_items[#body_items + 1] = alert_card
        body_items[#body_items + 1] = VerticalSpan:new{ width = Screen:scaleBySize(12) }
    end

    local body = VerticalGroup:new(body_items)
    local top_h = header_h + Screen:scaleBySize(8) + mode_tab_row:getSize().h + Screen:scaleBySize(8)
    local scroll_h = math.max(Screen:scaleBySize(200), screen_h - pad_v * 2 - top_h)

    self.scroll_container = ScrollableContainer:new{
        dimen = Geom:new{ w = content_w, h = scroll_h },
        show_parent = self,
        body,
    }
    self.cropping_widget = self.scroll_container

    self[1] = FrameContainer:new{
        width = screen_w,
        height = screen_h,
        bordersize = 0,
        margin = 0,
        padding_left = pad_h,
        padding_right = pad_h,
        padding_top = pad_v,
        padding_bottom = pad_v,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            header_row,
            VerticalSpan:new{ width = Screen:scaleBySize(8) },
            mode_tab_row,
            VerticalSpan:new{ width = Screen:scaleBySize(8) },
            self.scroll_container,
        },
    }
end

function StockDetail:onScreenResize()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self:rebuildPreservingScroll()
    return false
end

function StockDetail:onClose()
    self._closed = true
    self:cancelAllTasks()
    UIManager:close(self)
    if self.on_close_cb then
        self.on_close_cb()
    end
    return true
end

function StockDetail:onCloseWidget()
    self._closed = true
    self:cancelAllTasks()
    self:freeChartCaches()
    if self.scroll_container and self.scroll_container.onCloseWidget then
        self.scroll_container:onCloseWidget()
    end
    if self[1] and self[1].free then
        pcall(self[1].free, self[1])
    end
    UIManager:setDirty(nil, "ui")
end

return StockDetail
