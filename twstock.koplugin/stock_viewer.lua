--[[--
股市看盤168 — Main Multi-Market Dashboard Widget for KOReader (v2.0.0).

Architecture:
1. Two dedicated top-level pages (1-tap switch):
   - 「大盤總覽」: All selected global market indices (TW 加權/櫃買/台指期夜盤,
     US 費半/那指/標普/道瓊, JP 日經/東證指, KR KOSPI/KOSDAQ, CN/HK 上證/深證/滬深300/恆生)
     in a clean scrollable grid, each card displaying quote + embedded intraday mini sparkline!
     Tap any index card to open full detail (Trend Forecast, K-Line Chart, News, Alerts).
   - 「自選個股」: 8 customizable stock pages (user-renamable, export/import backup file)
     supporting two international peer display modes:
       * Mode 1 ("indent"): Foreign stocks shifted right under Taiwan stocks, no divider header.
       * Mode 2 ("grouped"): Taiwan stocks on top, foreign peers below divider (v1.3.0 style).
     Edit mode adds ▲ / ▼ row reordering, ✕ delete, page rename, and backup/restore.
2. Weekend Auto-Pause: On Sat (after 06:00 TST) & Sun, loads Friday closing data once and
   pauses background scheduled polling automatically.
3. Kindle E-Ink Single-Tap Fix: Implements onShow() and defers modal show via nextTick so
   Button highlight/unhighlight never swallows the first tap on Kindle 2022 e-ink.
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
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")

local AsyncTask = require("async_task")
local GlobalCatalog = require("global_catalog")
local IconButton = require("icon_button")
local MiniChartWidget = require("mini_chart_widget")
local PickerDialog = require("picker_dialog")
local StockDetail = require("stock_detail")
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

-- Tappable container row/card widget
local StockRow = InputContainer:extend{
    content = nil,
    on_tap = nil,
    show_parent = nil,
    bg_color = nil,
    tap_allow_micro_swipe = false,
}

function StockRow:init()
    self.frame = FrameContainer:new{
        bordersize = 0,
        margin = 0,
        padding = 0,
        background = self.bg_color or Blitbuffer.COLOR_WHITE,
        show_parent = self.show_parent,
        self.content,
    }
    self[1] = self.frame
    local fsz = self.frame:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = fsz.w, h = fsz.h }
    if self.on_tap then
        self.ges_events = {
            TapStockRow = {
                GestureRange:new{
                    ges = "tap",
                    range = self.dimen,
                },
            },
        }
        -- On high-DPI Kindle Scribe (300ppi), slight finger jitter during a quick tap often emits
        -- a short swipe instead of a pure tap; accept tiny swipes (<=42dp) as taps while letting
        -- real scroll swipes propagate cleanly to ScrollableContainer.
        if self.tap_allow_micro_swipe then
            self.ges_events.MicroSwipeStockRow = {
                GestureRange:new{
                    ges = "swipe",
                    range = self.dimen,
                },
            }
        end
    end
end

function StockRow:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    -- Viewport culling: skip off-screen card/row rendering during scroll on high-DPI Scribe!
    if bb.getHeight and (y + (self.dimen.h or 0) <= 0 or y >= bb:getHeight()) then
        return
    end
    if self.frame then
        self.frame:paintTo(bb, x, y)
    end
end

function StockRow:onTapStockRow(_, ges)
    if self.on_tap then
        self.on_tap(ges)
        return true
    end
    return false
end

function StockRow:onMicroSwipeStockRow(_, ges)
    if not self.tap_allow_micro_swipe or not self.on_tap or not ges then
        return false
    end
    local max_dist = Screen:scaleBySize(42)
    if type(ges.distance) == "number" and ges.distance <= max_dist then
        self.on_tap(ges)
        return true
    end
    return false
end

-- Custom Page Tab Button supporting crisp light-gray fill for empty pages (Fig11)
local PageTabButton = InputContainer:extend{
    text = "",
    width = nil,
    is_active = false,
    is_empty = false,
    show_parent = nil,
    callback = nil,
}

function PageTabButton:init()
    local bg = self.is_active and Blitbuffer.COLOR_BLACK
        or (self.is_empty and Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_WHITE)
    local fg = self.is_active and Blitbuffer.COLOR_WHITE
        or (self.is_empty and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK)
    local pad_h = Screen:scaleBySize(4)
    local pad_v = Screen:scaleBySize(5)
    local inner_w = math.max(Screen:scaleBySize(30), (self.width or Screen:scaleBySize(100)) - pad_h * 2 - Size.border.thin * 2)
    local h_inner = Screen:scaleBySize(22)

    self.frame = FrameContainer:new{
        width = self.width,
        bordersize = Size.border.thin,
        radius = Size.radius.button,
        color = Blitbuffer.COLOR_DARK_GRAY,
        background = bg,
        padding_left = pad_h,
        padding_right = pad_h,
        padding_top = pad_v,
        padding_bottom = pad_v,
        show_parent = self.show_parent,
        CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = h_inner },
            TextWidget:new{
                text = self.text or "",
                face = Font:getFace("cfont", 13),
                bold = self.is_active,
                fgcolor = fg,
                max_width = inner_w,
            },
        },
    }
    self[1] = self.frame
    self.dimen = self.frame:getSize()
    self.ges_events = {
        TapPageTab = {
            GestureRange:new{
                ges = "tap",
                range = function() return self.frame and self.frame.dimen or self.dimen end,
            },
        },
    }
end

function PageTabButton:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    if self.frame then
        self.frame:paintTo(bb, x, y)
    end
end

function PageTabButton:onTapPageTab()
    if self.callback then
        self.callback()
    end
    return true
end

-- Compact high-contrast corner insert button ("←" / "→") for index card insertion reordering
local InsertSlotButton = InputContainer:extend{
    text = "",
    width = nil,
    height = nil,
    show_parent = nil,
    callback = nil,
}

function InsertSlotButton:init()
    local border_sz = Size.border.thin
    local pad_h = Screen:scaleBySize(2)
    local w = math.max(Screen:scaleBySize(24), self.width or Screen:scaleBySize(36))
    local h = math.max(Screen:scaleBySize(22), self.height or Screen:scaleBySize(26))
    local inner_w = math.max(Screen:scaleBySize(14), w - border_sz * 2 - pad_h * 2)
    local inner_h = math.max(Screen:scaleBySize(16), h - border_sz * 2)

    self.frame = FrameContainer:new{
        width = w,
        bordersize = border_sz,
        radius = Size.radius.button,
        color = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        padding_left = pad_h,
        padding_right = pad_h,
        padding_top = 0,
        padding_bottom = 0,
        show_parent = self.show_parent,
        CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            TextWidget:new{
                text = self.text or "",
                face = Font:getFace("cfont", 15),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
                max_width = inner_w,
            },
        },
    }
    self[1] = self.frame
    local fsz = self.frame:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = fsz.w, h = fsz.h }
    self.ges_events = {
        TapInsertSlot = {
            GestureRange:new{
                ges = "tap",
                range = self.dimen,
            },
        },
    }
end

function InsertSlotButton:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    if self.frame then
        self.frame:paintTo(bb, x, y)
    end
end

function InsertSlotButton:onTapInsertSlot()
    if self.callback then
        self.callback()
    end
    return true
end

-- Wrapper that records exact painted screen Y/height for pixel-accurate drag-and-drop on Kindle & Android
local RowMeasureWrapper = InputContainer:extend{
    content = nil,
    row_meta = nil,
}

function RowMeasureWrapper:init()
    self[1] = self.content
    self.dimen = self.content:getSize()
end

function RowMeasureWrapper:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    if self.row_meta then
        self.row_meta.screen_x = x
        self.row_meta.screen_y = y
        self.row_meta.screen_w = self.dimen.w
        self.row_meta.screen_h = self.dimen.h
    end
    -- Viewport culling: still record screen bounds above for drag hit-testing, but skip off-screen paint!
    if bb.getHeight and (y + (self.dimen.h or 0) <= 0 or y >= bb:getHeight()) then
        return
    end
    if self[1] then
        self[1]:paintTo(bb, x, y)
    end
end

-- Dedicated ≡ drag handle supporting:
-- 1) Immediate drag via pan + pan_release (no 500ms hold freeze needed on Kindle!)
-- 2) Quick flick via north/south swipe
-- 3) Single tap to pick/drop (2-tap reorder across scrolled pages)
local DragHandle = InputContainer:extend{
    code = nil,
    viewer = nil,
    width = nil,
    height = nil,
    is_moving = false,
    bg_color = nil,
    show_parent = nil,
}

function DragHandle:init()
    local w = self.width or Screen:scaleBySize(38)
    local h = self.height or Screen:scaleBySize(56)
    self.frame = FrameContainer:new{
        width = w,
        height = h,
        bordersize = 0,
        margin = 0,
        padding = 0,
        background = self.bg_color or Blitbuffer.COLOR_WHITE,
        show_parent = self.show_parent,
        CenterContainer:new{
            dimen = Geom:new{ w = w, h = h },
            TextWidget:new{
                text = "≡",
                face = Font:getFace("cfont", 22),
                bold = true,
                fgcolor = self.is_moving and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_DARK_GRAY,
            },
        },
    }
    self[1] = self.frame
    self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
    self._hit_rect = nil

    -- Use viewer's static fullscreen dimen so active pan/pan_release events remain captured
    -- even after the finger drags outside this single row's vertical bounds!
    local full_range = (self.viewer and self.viewer.dimen) or self.dimen
    self.ges_events = {
        TapGrip = {
            GestureRange:new{ ges = "tap", range = full_range },
        },
        PanGrip = {
            GestureRange:new{ ges = "pan", range = full_range },
        },
        PanGripRelease = {
            GestureRange:new{ ges = "pan_release", range = full_range },
        },
        SwipeGrip = {
            GestureRange:new{ ges = "swipe", range = full_range },
        },
    }
end

function DragHandle:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    local pad_l = Screen:scaleBySize(10)
    self._hit_rect = Geom:new{
        x = math.max(0, x - pad_l),
        y = y,
        w = self.dimen.w + pad_l + Screen:scaleBySize(4),
        h = self.dimen.h,
    }
    if self.frame then
        self.frame:paintTo(bb, x, y)
    end
end

function DragHandle:hitContains(pos)
    if not pos then return false end
    local r = self._hit_rect or self.dimen
    if not r or (r.w or 0) <= 0 or (r.h or 0) <= 0 then return false end
    return pos.x >= r.x and pos.x <= (r.x + r.w) and pos.y >= r.y and pos.y <= (r.y + r.h)
end

function DragHandle:onTapGrip(_, ges)
    if not self.viewer or not self.viewer.edit_mode then return false end
    if not ges or not self:hitContains(ges.pos) then return false end
    self.viewer:togglePickRow(self.code)
    return true
end

function DragHandle:onPanGrip(_, ges)
    if not self.viewer or not self.viewer.edit_mode or not ges or not ges.pos then
        return false
    end
    local v = self.viewer
    if v._pan_drag_code == nil then
        if not self:hitContains(ges.pos) then
            return false
        end
        v._pan_drag_code = self.code
        v._pan_drag_start_pos = { x = ges.pos.x, y = ges.pos.y }
        v._pan_drag_last_pos = { x = ges.pos.x, y = ges.pos.y }
        v._picked_code = nil
        return true
    elseif v._pan_drag_code == self.code then
        v._pan_drag_last_pos = { x = ges.pos.x, y = ges.pos.y }
        return true
    end
    return false
end

function DragHandle:onPanGripRelease(_, ges)
    local v = self.viewer
    if not v or v._pan_drag_code ~= self.code then
        return false
    end
    local start_pos = v._pan_drag_start_pos
    local last_pos = v._pan_drag_last_pos
    local drop_pos = (ges and ges.pos) or last_pos
    if drop_pos and start_pos and last_pos then
        if math.abs(drop_pos.y - start_pos.y) < 8 and math.abs(last_pos.y - start_pos.y) >= 8 then
            drop_pos = last_pos
        end
    end
    v._pan_drag_code = nil
    v._pan_drag_start_pos = nil
    v._pan_drag_last_pos = nil

    local target_row = drop_pos and v:findRenderedRowAtY(drop_pos.y, true) or nil
    if target_row and target_row.code and target_row.code ~= self.code then
        v:reorderStockItemTo(self.code, target_row.code)
    else
        v:togglePickRow(self.code)
    end
    return true
end

function DragHandle:onSwipeGrip(_, ges)
    local v = self.viewer
    if not v or not v.edit_mode or not ges or not ges.pos then
        return false
    end
    if not self:hitContains(ges.pos) then
        return false
    end
    if ges.direction ~= "north" and ges.direction ~= "south" then
        return false
    end
    local dist = tonumber(ges.distance) or Screen:scaleBySize(60)
    local end_y = (ges.direction == "north") and (ges.pos.y - dist) or (ges.pos.y + dist)
    v._pan_drag_code = nil
    v._pan_drag_start_pos = nil
    v._pan_drag_last_pos = nil
    v._picked_code = nil
    local target_row = v:findRenderedRowAtY(end_y, true)
    if target_row and target_row.code and target_row.code ~= self.code then
        v:reorderStockItemTo(self.code, target_row.code)
    end
    return true
end

local StockViewer = InputContainer:extend{
    plugin = nil,
    covers_fullscreen = true,
}

function StockViewer:init()
    self.dimen = Geom:new{
        x = 0, y = 0,
        w = Screen:getWidth(),
        h = Screen:getHeight(),
    }

    if Device:hasKeys() then
        self.key_events.Close = { { Input.group.Back } }
    end

    self.view_mode = (self.plugin and self.plugin.getViewMode) and self.plugin:getViewMode() or "indices"
    self.edit_mode = false
    self.index_edit_mode = false
    self.is_loading = false
    self.error_msg = nil
    self.indices = {}        -- TW + TAIFEX + CNBC + Global indices keyed by code
    self.quotes = {}         -- TW stocks + Global peer stocks keyed by code
    self.data_time = "--"
    self._stocks_fresh = false
    if self.plugin and self.plugin.loadQuoteCache then
        local cached = self.plugin:loadQuoteCache()
        if type(cached) == "table" then
            if type(cached.indices) == "table" then
                for k, v in pairs(cached.indices) do
                    if type(v) == "table" then
                        v._from_cache = true
                        v._fetched_at = nil
                    end
                    self.indices[k] = v
                end
            end
            if type(cached.quotes) == "table" then
                for k, v in pairs(cached.quotes) do
                    if type(v) == "table" then
                        v._from_cache = true
                        v._fetched_at = nil
                    end
                    self.quotes[k] = v
                end
            end
            if type(cached.data_time) == "string" and cached.data_time ~= "" then
                self.data_time = cached.data_time
            end
        end
    end
    self.updated_clock = "--:--:--"
    self.refresh_count = 0
    self._closed = false
    self._standby_prevented = false
    self._active_detail = nil
    self._drag_code = nil
    self._drag_start_pos = nil
    self._drag_last_pos = nil
    self._pan_drag_code = nil
    self._pan_drag_start_pos = nil
    self._pan_drag_last_pos = nil
    self._picked_code = nil
    self._rendered_rows = {}
    self._idx_drag_code = nil
    self._idx_drag_start_pos = nil
    self._idx_drag_last_pos = nil
    self._idx_picked_code = nil
    self._rendered_index_cards = {}
    self._draft_pages = nil
    self._draft_dirty = false
    self._edit_locked = false

    self._scroll_top_y = 0
    self._scroll_h = 0
    self._active_fetch_task = nil
    self._fetch_gen = 0
    self._spark_fetched_at = {}
    self._last_view_fp = nil

    -- Long-press drag-and-drop gestures + edit-mode card tap fallback using static fullscreen Geom range
    -- (no double_tap handler so Kindle Scribe never delays or merges single-tap selection)
    self.ges_events = {
        IndexEditTapFallback = {
            GestureRange:new{ ges = "tap", range = self.dimen },
        },
        HoldDragStart = {
            GestureRange:new{ ges = "hold", range = self.dimen },
        },
        HoldDragMove = {
            GestureRange:new{ ges = "hold_pan", range = self.dimen },
        },
        HoldDragEnd = {
            GestureRange:new{ ges = "hold_release", range = self.dimen },
        },
    }

    self._scheduled_refresh = function()
        if self._closed then return end
        self:refreshQuotes(false)
    end

    self:syncStandbyState()
    self:buildUI()

    UIManager:nextTick(function()
        if not self._closed then
            self:refreshQuotes(true)
        end
    end)
end

function StockViewer:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
    return true
end

local function cloneSinglePage(p)
    local items = {}
    for _, it in ipairs((p and p.items) or {}) do
        items[#items + 1] = {
            code = it.code,
            ex = it.ex,
            name = it.name,
            region = it.region,
            currency = it.currency,
            decimals = it.decimals,
            is_global = it.is_global,
        }
    end
    return {
        name = p and p.name or "",
        items = items,
    }
end

local function clonePages(pages)
    local out = {}
    for i, p in ipairs(pages or {}) do
        out[i] = cloneSinglePage(p)
    end
    return out
end

local function singlePageEqual(a, b)
    if (a and a.name or "") ~= (b and b.name or "") then
        return false
    end
    local ia = (a and a.items) or {}
    local ib = (b and b.items) or {}
    if #ia ~= #ib then
        return false
    end
    for i = 1, #ia do
        if ia[i].code ~= ib[i].code or ia[i].ex ~= ib[i].ex or ia[i].name ~= ib[i].name then
            return false
        end
    end
    return true
end

local function pagesEqual(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then
        return false
    end
    for i = 1, #a do
        if not singlePageEqual(a[i], b[i]) then
            return false
        end
    end
    return true
end

function StockViewer:getPages()
    if self.edit_mode and self._draft_pages then
        return self._draft_pages
    end
    return self.plugin:getPages()
end

function StockViewer:getActivePageIndex()
    return self.plugin:getActivePageIndex()
end

function StockViewer:getActivePage()
    local pages = self:getPages()
    return pages[self:getActivePageIndex()] or pages[1]
end

function StockViewer:getWatchlist()
    local page = self:getActivePage()
    local out = {}
    for _, it in ipairs(page and page.items or {}) do
        if it.ex ~= "global" and not it.is_global then
            out[#out + 1] = it
        end
    end
    return out
end

function StockViewer:getGlobalPeers()
    local page = self:getActivePage()
    local out = {}
    for _, it in ipairs(page and page.items or {}) do
        if it.ex == "global" or it.is_global then
            out[#out + 1] = it
        end
    end
    return out
end

function StockViewer:isEditLocked()
    return false
end

function StockViewer:syncDraftFromPlugin()
    if self.edit_mode then
        local cur = self.plugin:getPages()
        self._draft_pages = clonePages(cur)
        self._page_snapshots = clonePages(cur)
        self._draft_dirty = false
        self._edit_locked = false
    else
        self._draft_pages = nil
        self._page_snapshots = nil
        self._draft_dirty = false
        self._edit_locked = false
    end
end

function StockViewer:commitPageDraft(pages)
    if self.edit_mode then
        self._draft_pages = pages
        if self._page_snapshots then
            self._draft_dirty = not pagesEqual(self._draft_pages, self._page_snapshots)
        else
            self._draft_dirty = true
        end
    else
        self.plugin:savePages(pages)
        if self.plugin and self.plugin.markSettingsModified then
            self.plugin:markSettingsModified()
        end
    end
end

function StockViewer:enterStockEditMode()
    self.edit_mode = true
    local cur = self.plugin:getPages()
    self._draft_pages = clonePages(cur)
    self._page_snapshots = clonePages(cur)
    self._draft_dirty = false
    self._edit_locked = false
    self._drag_code = nil
    self._drag_last_pos = nil
    self._picked_code = nil
    self:rebuildAndRepaint("ui")
end

--- Undo (復原) ONLY the active page's changes back to its snapshot at edit-mode entry, staying in edit mode (fig35).
function StockViewer:undoActivePageEdits()
    if not self.edit_mode or not self._draft_pages or not self._page_snapshots then return end
    local p_idx = self:getActivePageIndex()
    local snap = self._page_snapshots[p_idx]
    if not snap then return end
    if singlePageEqual(self._draft_pages[p_idx], snap) then
        UIManager:show(InfoMessage:new{
            text = "本頁目前無變動可復原",
            timeout = 1.5,
        })
        return
    end
    self._draft_pages[p_idx] = cloneSinglePage(snap)
    self._draft_dirty = not pagesEqual(self._draft_pages, self._page_snapshots)
    self._drag_code = nil
    self._drag_last_pos = nil
    self._picked_code = nil
    self:rebuildAndRepaint("ui")
    UIManager:show(InfoMessage:new{
        text = string.format("已復原「%s」的變動", snap.name or ("頁面 " .. tostring(p_idx))),
        timeout = 1.5,
    })
end

--- Auto-exit stock edit mode and stage all 8 pages' changes into plugin settings (no export popup until X exit).
function StockViewer:commitAndExitStockEditMode(silent_no_repaint)
    if not self.edit_mode then return end
    local had_changes = self._draft_dirty
    if (not had_changes) and self._draft_pages and self._page_snapshots then
        had_changes = not pagesEqual(self._draft_pages, self._page_snapshots)
    end
    if had_changes and self._draft_pages then
        self.plugin:savePages(self._draft_pages)
        if self.plugin and self.plugin.markSettingsModified then
            self.plugin:markSettingsModified()
        end
    end
    self.edit_mode = false
    self._draft_pages = nil
    self._page_snapshots = nil
    self._draft_dirty = false
    self._edit_locked = false
    self._drag_code = nil
    self._drag_last_pos = nil
    self._picked_code = nil
    if not silent_no_repaint then
        self:rebuildAndRepaint("ui")
        -- Fetch quotes for any newly added tickers on active page lacking quote data
        local need_fetch = false
        local page = self:getActivePage()
        for _, it in ipairs(page and page.items or {}) do
            if it.code and not self.quotes[it.code] then
                need_fetch = true
                break
            end
        end
        if need_fetch then
            self:refreshQuotes(true)
        end
    end
end

function StockViewer:tryToggleEditMode()
    if not self.edit_mode then
        self:enterStockEditMode()
        return
    end
    self:commitAndExitStockEditMode(false)
end

function StockViewer:getPeerDisplayMode()
    if self.plugin and self.plugin.getPeerDisplayMode then
        return self.plugin:getPeerDisplayMode()
    end
    return "indent"
end

function StockViewer:getSelectedIndices()
    if self.plugin and self.plugin.getSelectedIndices then
        return self.plugin:getSelectedIndices()
    end
    return GlobalCatalog.DEFAULT_SELECTED_INDICES
end

function StockViewer:getAlerts()
    return self.plugin:getAlerts()
end

function StockViewer:isKeepAwake()
    return self.plugin:isKeepAwake()
end

function StockViewer:syncStandbyState()
    local want_awake = self:isKeepAwake() and (not self._closed)
    if want_awake and not self._standby_prevented then
        UIManager:preventStandby()
        self._standby_prevented = true
    elseif (not want_awake) and self._standby_prevented then
        UIManager:allowStandby()
        self._standby_prevented = false
    end
end

function StockViewer:toggleKeepAwake()
    local next_val = not self:isKeepAwake()
    self.plugin:setKeepAwake(next_val)
    self:syncStandbyState()
    self:rebuildAndRepaint("ui")
    UIManager:show(InfoMessage:new{
        text = next_val and "已開啟看盤防休眠（關閉看盤後會自動恢復休眠）" or "已關閉看盤防休眠",
        timeout = 2,
    })
end

function StockViewer:toggleIndexEditMode()
    self.index_edit_mode = not self.index_edit_mode
    self._idx_drag_code = nil
    self._idx_drag_start_pos = nil
    self._idx_drag_last_pos = nil
    self._idx_picked_code = nil
    self._last_view_fp = nil
    -- Defer rebuild out of IconButton's tap dispatch and immediately flush paintTo so
    -- all new StockRow/RowMeasureWrapper bounds are populated before the first card tap
    -- on high-refresh Android (Pixel 7 Pro) and Kindle Scribe alike.
    UIManager:nextTick(function()
        if self._closed then return end
        -- Full E-Ink waveform refresh when leaving index edit mode to eliminate Scribe ghosting (fig34)
        self:rebuildAndRepaint(self.index_edit_mode and "ui" or "full")
        UIManager:forceRePaint()
    end)
end

function StockViewer:switchViewMode(mode)
    if mode ~= "indices" and mode ~= "stocks" then return end
    if mode == "indices" and self.edit_mode then
        -- Fig35: Auto-exit edit mode and stage all 8 pages' changes before switching to 大盤總覽
        self:commitAndExitStockEditMode(true)
    end
    self:cancelActiveFetch()
    self._last_view_fp = nil
    self.view_mode = mode
    self._drag_code = nil
    self._drag_last_pos = nil
    self._picked_code = nil
    self._idx_drag_code = nil
    self._idx_drag_start_pos = nil
    self._idx_drag_last_pos = nil
    self._idx_picked_code = nil
    if mode ~= "indices" then
        self.index_edit_mode = false
    end
    if self.plugin and self.plugin.setViewMode then
        self.plugin:setViewMode(mode)
    end
    self:buildUI()
    UIManager:setDirty(self, "ui")
    self:scheduleNextRefresh()
    -- If switching to stocks and stocks haven't been refreshed yet or any item has no quote, fetch once
    if mode == "stocks" then
        local need_fetch = (not self._stocks_fresh)
        if not need_fetch then
            local page = self:getActivePage()
            for _, it in ipairs(page and page.items or {}) do
                if it.code and not self.quotes[it.code] then
                    need_fetch = true
                    break
                end
            end
        end
        if need_fetch then
            self:refreshQuotes(true)
        end
    end
end

function StockViewer:switchStockPage(page_idx)
    if page_idx == self:getActivePageIndex() then return end
    self._drag_code = nil
    self._drag_last_pos = nil
    self._picked_code = nil
    self.plugin:setActivePageIndex(page_idx)
    self:buildUI()
    UIManager:setDirty(self, "ui")
    self:scheduleNextRefresh()

    local page = self:getActivePage()
    local need_fetch = false
    for _, it in ipairs(page and page.items or {}) do
        if it.code and not self.quotes[it.code] then
            need_fetch = true
            break
        end
    end
    if need_fetch then
        self:refreshQuotes(true)
    end
end

function StockViewer:togglePeerDisplayMode()
    local cur = self:getPeerDisplayMode()
    local nxt = (cur == "indent") and "grouped" or "indent"
    self.plugin:setPeerDisplayMode(nxt)
    self:rebuildAndRepaint("ui")
end

function StockViewer:getEffectiveInterval()
    if self.plugin and self.plugin.getEffectiveRefreshInterval then
        return self.plugin:getEffectiveRefreshInterval()
    end
    return 10
end

--- Determine whether at least one symbol visible on the current view is actively trading
-- (including post-close delayed-feed catch-up for JP/KR/CN/HK until the final closing bar arrives).
function StockViewer:hasAnyOpenMarketOnView(now_utc)
    if self.view_mode == "indices" then
        for _, code in ipairs(self:getSelectedIndices()) do
            local info = GlobalCatalog.getIndexInfo(code)
            if info and TwseApi.isEntryActivelyTrading(info, self.indices[code], now_utc) then
                return true
            end
        end
        return false
    else
        local page = self:getActivePage()
        for _, it in ipairs(page and page.items or {}) do
            if TwseApi.isEntryActivelyTrading(it, self.quotes[it.code], now_utc) then
                return true
            end
        end
        return false
    end
end

function StockViewer:scheduleNextRefresh(now_utc)
    UIManager:unschedule(self._scheduled_refresh)
    if self._closed then
        return
    end
    local interval = self:getEffectiveInterval()
    if not interval or interval <= 0 then
        return
    end
    -- Only schedule background polling when at least one visible country's market is open
    if not self:hasAnyOpenMarketOnView(now_utc) then
        return
    end
    UIManager:scheduleIn(interval, self._scheduled_refresh)
end

function StockViewer:collectGlobalEntries(only_open, now_utc, scope)
    local list = {}
    local seen = {}
    local include_indices = (scope == nil or scope == "all" or scope == "indices")
    local include_peers = (scope == nil or scope == "all" or scope == "stocks")

    if include_indices then
        for _, code in ipairs(self:getSelectedIndices()) do
            local info = GlobalCatalog.getIndexInfo(code)
            if info and info.ex == "global" and not seen[code] then
                if (not only_open) or TwseApi.isEntryActivelyTrading(info, self.indices[code], now_utc) then
                    seen[code] = true
                    list[#list + 1] = {
                        code = info.code,
                        ex = "global",
                        name = info.name,
                        region = info.region,
                        currency = info.currency,
                        decimals = info.decimals,
                        is_index = true,
                    }
                end
            end
        end
        -- Piggyback ^TWII in the same single Yahoo Spark batch to get t00 mini-sparkline in 0 extra round-trips!
        if self:hasSelectedIndex(TwseApi.INDEX_TSE) and not seen["^TWII"] then
            local t00_q = self.indices[TwseApi.INDEX_TSE]
            if (not t00_q) or (not t00_q.spark) or TwseApi.isMarketOpen("TW", now_utc) then
                seen["^TWII"] = true
                list[#list + 1] = {
                    code = "^TWII",
                    ex = "global",
                    name = "加權指數",
                    region = "TW",
                    is_index = true,
                    _for_t00_spark = true,
                }
            end
        end
    end

    if include_peers then
        for _, peer in ipairs(self:getGlobalPeers()) do
            if peer.code and not seen[peer.code] then
                local cat = GlobalCatalog.getStockInfo(peer.code)
                local entry = {
                    code = peer.code,
                    ex = "global",
                    name = (peer.name and peer.name ~= "" and peer.name ~= peer.code)
                        and peer.name
                        or (cat and cat.name)
                        or peer.code,
                    region = peer.region or (cat and cat.region) or "US",
                    currency = peer.currency or (cat and cat.currency) or "USD",
                    decimals = peer.decimals ~= nil and peer.decimals or (cat and cat.decimals),
                    is_index = false,
                }
                if (not only_open) or TwseApi.isEntryActivelyTrading(entry, self.quotes[peer.code], now_utc) then
                    seen[peer.code] = true
                    list[#list + 1] = entry
                end
            end
        end
    end

    return list
end

function StockViewer:hasSelectedIndex(target_code)
    for _, c in ipairs(self:getSelectedIndices()) do
        if c == target_code then return true end
    end
    return false
end

function StockViewer:cancelActiveFetch()
    self._fetch_gen = (self._fetch_gen or 0) + 1
    if self._active_fetch_task then
        pcall(self._active_fetch_task.cancel, self._active_fetch_task)
        self._active_fetch_task = nil
    end
end

--- Compute a lightweight fingerprint of all visible quotes/indices on the active view.
-- Used to skip redundant full-screen widget rebuilds & E-Ink flashes when prices haven't changed.
function StockViewer:computeViewFingerprint()
    local parts = {
        tostring(self.view_mode),
        tostring(self.edit_mode),
        tostring(self.index_edit_mode),
        tostring(self._idx_drag_code or ""),
        tostring(self._idx_picked_code or ""),
        tostring(self.error_msg or ""),
        tostring(self:hasAnyOpenMarketOnView()),
    }
    local function addQuoteSig(code, q)
        if not q then
            parts[#parts + 1] = code .. ":nil"
            return
        end
        local sp = q.spark
        local sp_n = (type(sp) == "table") and #sp or 0
        local sp_last = (sp_n > 0) and tostring(sp[sp_n]) or ""
        parts[#parts + 1] = string.format(
            "%s|%s|%s|%s|%s|%s|%d:%s",
            tostring(code),
            tostring(q.price or ""),
            tostring(q.change or ""),
            tostring(q.change_pct or ""),
            tostring(q.volume or ""),
            tostring(q.data_time or ""),
            sp_n,
            sp_last
        )
    end
    if self.view_mode == "indices" then
        for _, code in ipairs(self:getSelectedIndices()) do
            addQuoteSig(code, self.indices[code])
        end
    else
        local page = self:getActivePage()
        parts[#parts + 1] = "p:" .. tostring(self:getActivePageIndex())
        for _, it in ipairs(page and page.items or {}) do
            addQuoteSig(it.code, self.quotes[it.code])
        end
    end
    return table.concat(parts, ";")
end

function StockViewer:refreshQuotes(interactive)
    if self._closed then return end
    UIManager:unschedule(self._scheduled_refresh)

    local function doFetch()
        if self._closed then return end

        local only_open = not interactive
        local now_utc = os.time()
        local is_idx_view = (self.view_mode == "indices")

        -- In background auto-refresh, skip completely if no visible market is currently open
        if only_open and not self:hasAnyOpenMarketOnView(now_utc) then
            local fp = self:computeViewFingerprint()
            if fp ~= self._last_view_fp then
                self._last_view_fp = fp
                self:rebuildAndRepaint("ui")
            end
            return
        end

        -- Avoid stacking overlapping background refreshes on slow Wi-Fi
        if (not interactive) and self._active_fetch_task and self._active_fetch_task:is_running() then
            return
        end

        self:cancelActiveFetch()
        local gen = self._fetch_gen

        -- Capture clean immutable inputs on parent before forking subprocess
        local need_tw = (not only_open) or TwseApi.isMarketOpen("TW", now_utc)
        local tw_watchlist = is_idx_view and {} or self:getWatchlist()
        if (not is_idx_view) and #tw_watchlist == 0 then
            need_tw = false
        end

        -- Snapshot only minimal prev_quotes fields needed by parseQuoteItem
        local prev_tw_snapshot = nil
        if need_tw and not is_idx_view then
            prev_tw_snapshot = {}
            for _, it in ipairs(tw_watchlist) do
                local pq = it.code and self.quotes[it.code]
                if pq then
                    prev_tw_snapshot[it.code] = { price = pq.price, volume = pq.volume, data_time = pq.data_time }
                end
            end
        end

        local scope = is_idx_view and "indices" or "stocks"
        local global_entries = self:collectGlobalEntries(only_open, now_utc, scope)

        local SPARK_TTL = 180
        local function sparkFresh(code)
            if interactive then return false end
            local q = self.indices[code]
            local ts = self._spark_fetched_at[code]
            return q and type(q.spark) == "table" and #q.spark >= 2 and ts and (now_utc - ts) < SPARK_TTL
        end

        local want_otc_spark = is_idx_view
            and self:hasSelectedIndex(TwseApi.INDEX_OTC)
            and (not sparkFresh(TwseApi.INDEX_OTC))
            and ((not only_open) or TwseApi.isMarketOpen("TW", now_utc) or not (self.indices[TwseApi.INDEX_OTC] and self.indices[TwseApi.INDEX_OTC].spark))

        local want_txf = is_idx_view
            and self:hasSelectedIndex(TwseApi.INDEX_TXF_NIGHT)
            and ((not only_open) or TwseApi.isMarketOpen("TW_NIGHT", now_utc))
        local txf_skip_spark = sparkFresh(TwseApi.INDEX_TXF_NIGHT)

        local topix_info = GlobalCatalog.getIndexInfo(TwseApi.INDEX_TOPIX)
        local want_topix = is_idx_view
            and self:hasSelectedIndex(TwseApi.INDEX_TOPIX)
            and ((not only_open) or TwseApi.isEntryActivelyTrading(topix_info, self.indices[TwseApi.INDEX_TOPIX], now_utc))
        local topix_skip_spark = sparkFresh(TwseApi.INDEX_TOPIX)

        local had_visible_data = (is_idx_view and next(self.indices) ~= nil)
            or ((not is_idx_view) and next(self.quotes) ~= nil)
        self.is_loading = true
        self.error_msg = nil
        -- Only show loading screen on cold empty start (never block/flash warm screens!)
        if interactive and not had_visible_data then
            self:rebuildAndRepaint("ui")
        end

        local prev_fp = self._last_view_fp or self:computeViewFingerprint()

        -- Execute ALL network fetches in a non-blocking KOReader subprocess so UI stays 100% responsive!
        self._active_fetch_task = AsyncTask.run(function()
            local payload = {
                tw_data = nil,
                tw_err = nil,
                gl_quotes = {},
                gl_err = nil,
                o00_spark = nil,
                txf_quote = nil,
                topix_quote = nil,
            }

            if need_tw then
                local ok_tw, td, te = pcall(TwseApi.fetchQuotes, tw_watchlist, prev_tw_snapshot)
                if ok_tw then
                    payload.tw_data = td
                    payload.tw_err = te
                else
                    payload.tw_err = tostring(td)
                end
            end

            if #global_entries > 0 then
                local ok_gl, gq, ge = pcall(TwseApi.fetchGlobalQuotes, global_entries)
                if ok_gl and type(gq) == "table" then
                    payload.gl_quotes = gq
                    payload.gl_err = ge
                elseif not ok_gl then
                    payload.gl_err = tostring(gq)
                else
                    payload.gl_err = ge
                end
            end

            if want_otc_spark then
                local ok_mis, mis = pcall(TwseApi._fetchMisIndexIntraday, TwseApi.INDEX_OTC, "otc")
                if ok_mis and mis and mis.points and #mis.points >= 2 then
                    local arr = {}
                    local pts = mis.points
                    local n = #pts
                    if n <= 48 then
                        for i = 1, n do arr[i] = pts[i].close end
                    else
                        local step = (n - 1) / 47
                        for k = 0, 47 do
                            local idx = math.min(n, math.floor(1 + k * step + 0.5))
                            arr[#arr + 1] = pts[idx].close
                        end
                    end
                    payload.o00_spark = arr
                end
            end

            if want_txf then
                local ok_txf, res_txf = pcall(TwseApi.fetchTaifexNightQuote, txf_skip_spark)
                if ok_txf and type(res_txf) == "table" then
                    payload.txf_quote = res_txf
                end
            end

            if want_topix then
                local ok_tpx, res_tpx = pcall(TwseApi.fetchCnbcTopixQuote, topix_skip_spark)
                if ok_tpx and type(res_tpx) == "table" then
                    payload.topix_quote = res_tpx
                end
            end

            return payload
        end, function(res, task_err)
            if self._closed or gen ~= self._fetch_gen then
                return
            end
            self._active_fetch_task = nil
            self.is_loading = false

            local done_ts = os.time()
            local any_ok = false
            local tw_err = task_err
            local gl_err = nil

            if type(res) == "table" then
                tw_err = res.tw_err
                gl_err = res.gl_err

                -- 1. Merge TWSE/TPEx quotes & indices
                if type(res.tw_data) == "table" then
                    any_ok = true
                    for code, q in pairs(res.tw_data.indices or {}) do
                        if not q.spark and self.indices[code] and self.indices[code].spark then
                            q.spark = TwseApi.appendSparkPoint(self.indices[code].spark, q.price)
                        end
                        self.indices[code] = q
                    end
                    for code, q in pairs(res.tw_data.quotes or {}) do
                        self.quotes[code] = q
                    end
                    if not is_idx_view then
                        self._stocks_fresh = true
                        local pages = self:getPages()
                        local p_idx = self:getActivePageIndex()
                        local p_dirty = false
                        for _, item in ipairs(pages[p_idx].items or {}) do
                            if item.ex ~= "global" and not item.is_global then
                                local q = self.quotes[item.code]
                                if q then
                                    if (not item.ex or item.ex == "") and (q.ex == "tse" or q.ex == "otc") then
                                        item.ex = q.ex
                                        p_dirty = true
                                    end
                                    if q.name and q.name ~= "" and item.name ~= q.name then
                                        item.name = q.name
                                        p_dirty = true
                                    end
                                end
                            end
                        end
                        if p_dirty then
                            self.plugin:savePages(pages)
                        end
                    end
                    self.data_time = res.tw_data.data_time or self.data_time
                end

                -- 2. Merge Yahoo Global Spark + Tencent CN/HK overlay
                if type(res.gl_quotes) == "table" then
                    if res.gl_quotes["^TWII"] and res.gl_quotes["^TWII"].spark and self.indices[TwseApi.INDEX_TSE] then
                        self.indices[TwseApi.INDEX_TSE].spark = res.gl_quotes["^TWII"].spark
                        self._spark_fetched_at[TwseApi.INDEX_TSE] = done_ts
                    end
                    for code, q in pairs(res.gl_quotes) do
                        if code ~= "^TWII" then
                            any_ok = true
                            if q.is_index then
                                if q.spark and #q.spark >= 2 then
                                    self._spark_fetched_at[code] = done_ts
                                elseif self.indices[code] and self.indices[code].spark then
                                    q.spark = TwseApi.appendSparkPoint(self.indices[code].spark, q.price)
                                end
                                self.indices[code] = q
                            else
                                self.quotes[code] = q
                                self._stocks_fresh = true
                            end
                        end
                    end
                end

                -- 3. Merge secondary index quotes & sparklines
                if type(res.o00_spark) == "table" and #res.o00_spark >= 2 and self.indices[TwseApi.INDEX_OTC] then
                    self.indices[TwseApi.INDEX_OTC].spark = res.o00_spark
                    self._spark_fetched_at[TwseApi.INDEX_OTC] = done_ts
                end
                if type(res.txf_quote) == "table" then
                    local txf_q = res.txf_quote
                    if txf_q.spark and #txf_q.spark >= 2 then
                        self._spark_fetched_at[TwseApi.INDEX_TXF_NIGHT] = done_ts
                    elseif self.indices[TwseApi.INDEX_TXF_NIGHT] and self.indices[TwseApi.INDEX_TXF_NIGHT].spark then
                        txf_q.spark = TwseApi.appendSparkPoint(self.indices[TwseApi.INDEX_TXF_NIGHT].spark, txf_q.price)
                    end
                    self.indices[TwseApi.INDEX_TXF_NIGHT] = txf_q
                    any_ok = true
                end
                if type(res.topix_quote) == "table" then
                    local tpx_q = res.topix_quote
                    if tpx_q.spark and #tpx_q.spark >= 2 then
                        self._spark_fetched_at[TwseApi.INDEX_TOPIX] = done_ts
                    elseif self.indices[TwseApi.INDEX_TOPIX] and self.indices[TwseApi.INDEX_TOPIX].spark then
                        tpx_q.spark = TwseApi.appendSparkPoint(self.indices[TwseApi.INDEX_TOPIX].spark, tpx_q.price)
                    end
                    self.indices[TwseApi.INDEX_TOPIX] = tpx_q
                    any_ok = true
                end
            end

            self.updated_clock = TwseApi.formatTaiwanClockSec()

            if any_ok then
                self.error_msg = nil
                self.refresh_count = self.refresh_count + 1

                if self.plugin and self.plugin.saveQuoteCache then
                    pcall(self.plugin.saveQuoteCache, self.plugin, self.indices, self.quotes, self.data_time, false)
                end

                local all_quotes = {}
                for k, v in pairs(self.quotes) do all_quotes[k] = v end
                for k, v in pairs(self.indices) do all_quotes[k] = v end

                local alerts = self:getAlerts()
                local triggered, state_changed = TwseApi.evaluateAlerts(alerts, all_quotes)
                if state_changed then
                    self.plugin:saveAlerts(alerts)
                end

                local refresh_mode = "ui"
                local full_every = self.plugin:getFullRefreshEvery()
                local need_full = (full_every > 0 and (self.refresh_count % full_every == 0))
                if need_full then
                    refresh_mode = "full"
                end

                local new_fp = self:computeViewFingerprint()
                self._last_view_fp = new_fp

                -- Skip expensive full widget rebuild & E-Ink flash on unchanged background ticks or mid-drag!
                if (not self._drag_code) and (not self._idx_drag_code) and (interactive or need_full or (new_fp ~= prev_fp)) then
                    self:rebuildAndRepaint(refresh_mode)
                end

                if self._active_detail and self._active_detail.entry then
                    local open_code = self._active_detail.entry.code
                    local latest_q = open_code and all_quotes[open_code]
                    if latest_q then
                        if self._active_detail.onLiveQuoteUpdated then
                            self._active_detail:onLiveQuoteUpdated(latest_q)
                        else
                            self._active_detail.quote = latest_q
                            self._active_detail:rebuildPreservingScroll()
                        end
                    end
                end

                if #triggered > 0 then
                    self:showAlertPopup(triggered)
                end
            else
                self.error_msg = tw_err or gl_err or "連線失敗"
                logger.warn("TWStock refresh failed:", self.error_msg)
                local new_fp = self:computeViewFingerprint()
                self._last_view_fp = new_fp
                if (not self._drag_code) and (not self._idx_drag_code) then
                    self:rebuildAndRepaint("ui")
                end
            end

            self:scheduleNextRefresh()
        end)
    end

    if interactive and NetworkMgr and NetworkMgr.runWhenOnline then
        NetworkMgr:runWhenOnline(doFetch)
    else
        doFetch()
    end
end

function StockViewer:showAlertPopup(triggered_list)
    local lines = { "【到價／漲跌幅提醒】", "" }
    for _, ev in ipairs(triggered_list) do
        table.insert(lines, "• " .. ev.message)
    end
    UIManager:setDirty(nil, "full")
    UIManager:show(InfoMessage:new{
        text = table.concat(lines, "\n"),
        show_icon = true,
    })
end

--- Open PickerDialog via nextTick + explicit dirty to guarantee 1-tap open on Kindle 2022 e-ink!
function StockViewer:openIndexPicker()
    UIManager:nextTick(function()
        if self._closed then return end
        local picker = PickerDialog:new{
            mode = "indices",
            selected_codes = self:getSelectedIndices(),
            on_confirm = function(new_codes)
                -- Preserve custom drag-reordered sequence for existing indices; append newly added ones
                local keep_set = {}
                for _, c in ipairs(new_codes or {}) do
                    keep_set[c] = true
                end
                local merged = {}
                local seen = {}
                for _, c in ipairs(self:getSelectedIndices()) do
                    if keep_set[c] and not seen[c] then
                        seen[c] = true
                        merged[#merged + 1] = c
                    end
                end
                for _, c in ipairs(new_codes or {}) do
                    if not seen[c] then
                        seen[c] = true
                        merged[#merged + 1] = c
                    end
                end
                self.plugin:saveSelectedIndices(merged)
                if self.plugin and self.plugin.markSettingsModified then
                    self.plugin:markSettingsModified()
                end
                self._last_view_fp = nil
                self:rebuildAndRepaint("ui")
                self:refreshQuotes(true)
            end,
        }
        UIManager:show(picker)
        UIManager:setDirty(picker, "ui")
    end)
end

--- Open Catalog Browser & Category Editor from top-left 「國際同業」 toolbar button.
function StockViewer:openCatalogBrowser()
    if self.edit_mode then
        -- Fig35: Auto-exit edit mode and stage all 8 pages' changes before entering 國際同業
        self:commitAndExitStockEditMode(false)
    end
    UIManager:nextTick(function()
        if self._closed then return end
        local sectors = (self.plugin and self.plugin.getCustomCatalogSectors)
            and self.plugin:getCustomCatalogSectors() or nil
        local picker = PickerDialog:new{
            mode = "catalog",
            plugin = self.plugin,
            sectors = sectors,
            on_sectors_changed = function(new_sectors)
                if self.plugin and self.plugin.saveCustomCatalogSectors then
                    self.plugin:saveCustomCatalogSectors(new_sectors)
                end
            end,
            on_import_restored = function()
                self:syncDraftFromPlugin()
                self:rebuildAndRepaint("ui")
                self:refreshQuotes(true)
            end,
        }
        UIManager:show(picker)
        UIManager:setDirty(picker, "ui")
    end)
end

--- Open international peer stock selector for the active page (from Fig23 「+ 國際同業」 button).
function StockViewer:openPeerPicker()
    UIManager:nextTick(function()
        if self._closed then return end
        local sectors = (self.plugin and self.plugin.getCustomCatalogSectors)
            and self.plugin:getCustomCatalogSectors() or nil
        local picker = PickerDialog:new{
            mode = "peers",
            plugin = self.plugin,
            selected_peers = self:getGlobalPeers(),
            sectors = sectors,
            on_sectors_changed = function(new_sectors)
                if self.plugin and self.plugin.saveCustomCatalogSectors then
                    self.plugin:saveCustomCatalogSectors(new_sectors)
                end
            end,
            on_confirm = function(new_peers)
                if self.edit_mode then
                    local pages = self:getPages()
                    local p_idx = self:getActivePageIndex()
                    local cur_items = pages[p_idx] and pages[p_idx].items or {}
                    local new_map = {}
                    for _, np in ipairs(new_peers or {}) do
                        if np.code then new_map[np.code] = np end
                    end
                    local next_items = {}
                    local kept = {}
                    for _, it in ipairs(cur_items) do
                        local is_gl = (it.ex == "global" or it.is_global == true)
                        if not is_gl then
                            next_items[#next_items + 1] = it
                        elseif new_map[it.code] then
                            local np = new_map[it.code]
                            next_items[#next_items + 1] = {
                                code = np.code, ex = "global", name = np.name or it.name,
                                region = np.region or it.region, currency = np.currency or it.currency,
                                decimals = np.decimals ~= nil and np.decimals or it.decimals,
                                is_global = true,
                            }
                            kept[it.code] = true
                        end
                    end
                    for _, np in ipairs(new_peers or {}) do
                        if np.code and not kept[np.code] then
                            next_items[#next_items + 1] = {
                                code = np.code, ex = "global", name = np.name or np.code,
                                region = np.region, currency = np.currency, decimals = np.decimals,
                                is_global = true,
                            }
                            kept[np.code] = true
                        end
                    end
                    pages[p_idx].items = next_items
                    self:commitPageDraft(pages)
                    self:rebuildAndRepaint("ui")
                else
                    self.plugin:updateActivePageGlobalPeers(new_peers)
                    self:rebuildAndRepaint("ui")
                    self:refreshQuotes(true)
                end
            end,
        }
        UIManager:show(picker)
        UIManager:setDirty(picker, "ui")
    end)
end

--- Unified quick ticker search in Fig23 edit mode (supports TW codes/Chinese names & global tickers).
function StockViewer:openQuickSymbolSearchDialog()
    local dialog
    dialog = InputDialog:new{
        title = "代號搜尋",
        description = "輸入台股代號或中文名稱（如 2330、台積電、均華）或國際代號（如 NVDA、8035.T、005930.KS、688981.SS）：",
        input = "",
        input_hint = "例如 2330、台積電 或 NVDA",
        buttons = {
            {
                { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = "搜尋並加入",
                    is_enter_default = true,
                    callback = function()
                        local raw = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if raw == "" then return end
                        local raw_code, custom_name = raw:match("^(%S+)%s+(.+)$")
                        if not raw_code then
                            raw_code = raw
                            custom_name = nil
                        end
                        UIManager:close(dialog)

                        local function doLookup()
                            local has_non_ascii = (raw_code:match("[\128-\255]") ~= nil)
                            local tw_code = TwseApi.normalizeCode(raw_code)
                            local try_tw = has_non_ascii or ((tw_code ~= nil) and (not raw_code:find("%.", 1, true)) and (not raw_code:match("^[A-Za-z]")))
                            local loading = InfoMessage:new{ text = "正在搜尋 " .. (has_non_ascii and raw or raw_code:upper()) .. "…" }
                            UIManager:show(loading)
                            UIManager:forceRePaint()

                            local q, is_gl = nil, false
                            local lookup_err = nil
                            if try_tw then
                                local ok, res, err
                                if has_non_ascii then
                                    ok, res, err = pcall(TwseApi.lookupStockByCodeOrName, raw)
                                else
                                    ok, res, err = pcall(TwseApi.lookupStock, tw_code)
                                end
                                if ok and res then
                                    q = res
                                    is_gl = false
                                elseif ok and err then
                                    lookup_err = err
                                end
                            end
                            if (not q) and (not has_non_ascii) then
                                local ok, res = pcall(TwseApi.lookupGlobalStock, raw_code, custom_name)
                                if ok and res then
                                    q = res
                                    is_gl = true
                                end
                            end
                            UIManager:close(loading)

                            if not q then
                                UIManager:show(InfoMessage:new{
                                    text = (has_non_ascii and lookup_err) and lookup_err or "輸入個股代號不存在",
                                    timeout = 3,
                                })
                                return
                            end

                            local cur_pages = self:getPages()
                            local cur_idx = self:getActivePageIndex()
                            for _, item in ipairs(cur_pages[cur_idx].items or {}) do
                                if item.code == q.code then
                                    UIManager:show(InfoMessage:new{
                                        text = string.format("%s（%s）已經在「%s」清單中。", item.name or q.code, q.code, cur_pages[cur_idx].name),
                                        timeout = 2,
                                    })
                                    return
                                end
                            end

                            if is_gl then
                                table.insert(cur_pages[cur_idx].items, {
                                    code = q.code,
                                    ex = "global",
                                    name = (custom_name and custom_name ~= "") and custom_name or q.name or q.code,
                                    region = q.region,
                                    currency = q.currency,
                                    decimals = q.decimals,
                                    is_global = true,
                                })
                            else
                                table.insert(cur_pages[cur_idx].items, {
                                    code = q.code,
                                    ex = q.ex,
                                    name = q.name,
                                })
                            end
                            self:commitPageDraft(cur_pages)
                            self.quotes[q.code] = q
                            self:rebuildAndRepaint("ui")

                            UIManager:show(InfoMessage:new{
                                text = string.format("已新增 %s（%s）至「%s」", (custom_name or q.name or q.code), q.code, cur_pages[cur_idx].name),
                                timeout = 2,
                            })
                        end

                        if NetworkMgr and NetworkMgr.runWhenOnline then
                            NetworkMgr:runWhenOnline(doLookup)
                        else
                            doLookup()
                        end
                    end,
                },
            },
        },
    }
    UIManager:nextTick(function()
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end)
end

function StockViewer:openRenamePageDialog()
    local idx = self:getActivePageIndex()
    local page = self:getActivePage()
    local dialog
    dialog = InputDialog:new{
        title = string.format("修改頁面%d名稱", idx),
        description = "輸入新的頁面名稱",
        input = page and page.name or "",
        buttons = {
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = "儲存",
                    is_enter_default = true,
                    callback = function()
                        local txt = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if txt == "" then
                            UIManager:show(InfoMessage:new{ text = "頁面名稱不可為空白。", timeout = 2 })
                            return
                        end
                        UIManager:close(dialog)
                        if self.edit_mode then
                            local pages = self:getPages()
                            if pages[idx] then
                                pages[idx].name = txt
                                self:commitPageDraft(pages)
                            end
                        else
                            self.plugin:renamePage(idx, txt)
                        end
                        self:rebuildAndRepaint("ui")
                    end,
                },
            },
        },
    }
    UIManager:nextTick(function()
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end)
end

function StockViewer:openAddStockDialog()
    local dialog
    dialog = InputDialog:new{
        title = "新增台股至本頁",
        description = "請輸入台股／ETF 代號或中文名稱（例如：2330、台積電、均華、0050、元大台灣50）：",
        input = "",
        input_hint = "例如 2330 或 台積電",
        buttons = {
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = "查詢並新增",
                    is_enter_default = true,
                    callback = function()
                        local raw = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if raw == "" then
                            UIManager:show(InfoMessage:new{
                                text = "請輸入台股代號或中文名稱",
                                timeout = 2.5,
                            })
                            return
                        end

                        local as_code = TwseApi.normalizeCode(raw)
                        if as_code then
                            local pages = self:getPages()
                            local p_idx = self:getActivePageIndex()
                            for _, item in ipairs(pages[p_idx].items or {}) do
                                if item.code == as_code then
                                    UIManager:close(dialog)
                                    UIManager:show(InfoMessage:new{
                                        text = string.format("%s（%s）已經在「%s」清單中。", item.name or as_code, as_code, pages[p_idx].name),
                                        timeout = 2,
                                    })
                                    return
                                end
                            end
                        end

                        UIManager:close(dialog)

                        local function doLookup()
                            local loading_msg = InfoMessage:new{ text = "正在查詢 " .. raw .. "（上市／上櫃）…" }
                            UIManager:show(loading_msg)
                            UIManager:forceRePaint()

                            local ok, q, err = pcall(TwseApi.lookupStockByCodeOrName, raw)
                            UIManager:close(loading_msg)
                            if not ok then
                                err = "輸入個股代號不存在"
                                q = nil
                            end

                            if not q then
                                UIManager:show(InfoMessage:new{
                                    text = (err and err ~= "" and not tostring(err):find("HTTP", 1, true))
                                        and err or "輸入個股代號不存在",
                                    timeout = 3,
                                })
                                return
                            end

                            local cur_pages = self:getPages()
                            local cur_idx = self:getActivePageIndex()
                            for _, item in ipairs(cur_pages[cur_idx].items or {}) do
                                if item.code == q.code then
                                    UIManager:show(InfoMessage:new{
                                        text = string.format("%s（%s）已經在「%s」清單中。", item.name or q.code, q.code, cur_pages[cur_idx].name),
                                        timeout = 2,
                                    })
                                    return
                                end
                            end

                            table.insert(cur_pages[cur_idx].items, {
                                code = q.code,
                                ex = q.ex,
                                name = q.name,
                            })
                            self:commitPageDraft(cur_pages)
                            self.quotes[q.code] = q
                            self:rebuildAndRepaint("ui")

                            local mkt = (q.ex == "otc") and "上櫃" or "上市"
                            UIManager:show(InfoMessage:new{
                                text = string.format("已新增 %s（%s · %s）至「%s」", q.name, q.code, mkt, cur_pages[cur_idx].name),
                                timeout = 2,
                            })
                        end

                        if NetworkMgr and NetworkMgr.runWhenOnline then
                            NetworkMgr:runWhenOnline(doLookup)
                        else
                            doLookup()
                        end
                    end,
                },
            },
        },
    }
    UIManager:nextTick(function()
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end)
end

function StockViewer:removeStockItem(code)
    if self._drag_code == code then
        self._drag_code = nil
        self._drag_last_pos = nil
    end
    if self._picked_code == code then
        self._picked_code = nil
    end
    local pages = self:getPages()
    local idx = self:getActivePageIndex()
    local items = pages[idx].items or {}
    local new_items = {}
    for _, it in ipairs(items) do
        if it.code ~= code then
            new_items[#new_items + 1] = it
        end
    end
    pages[idx].items = new_items
    self:commitPageDraft(pages)
    self:rebuildAndRepaint("ui")
end

--- Move a stock item up (-1) or down (+1) in the active page.
-- In "indent" mode, moves across the unified list so foreign peers can be placed directly under any TW stock.
-- In "grouped" mode, swaps with the nearest neighbor in the same group (TW with TW, Global with Global).
function StockViewer:moveStockItem(code, delta)
    local pages = self:getPages()
    local p_idx = self:getActivePageIndex()
    local items = pages[p_idx].items or {}
    local pos = nil
    for i, it in ipairs(items) do
        if it.code == code then
            pos = i
            break
        end
    end
    if not pos then return end

    local mode = self:getPeerDisplayMode()
    local target = nil
    if mode == "indent" then
        local cand = pos + delta
        if cand >= 1 and cand <= #items then
            target = cand
        end
    else
        local is_gl = (items[pos].ex == "global" or items[pos].is_global == true)
        local step = (delta < 0) and -1 or 1
        local j = pos + step
        while j >= 1 and j <= #items do
            local j_gl = (items[j].ex == "global" or items[j].is_global == true)
            if j_gl == is_gl then
                target = j
                break
            end
            j = j + step
        end
    end

    if target then
        items[pos], items[target] = items[target], items[pos]
        self:commitPageDraft(pages)
        self:rebuildAndRepaint("ui")
    end
end

function StockViewer:getScrollOffsetY()
    local sc = self.scroll_container
    if not sc then return 0 end
    if sc.getScrolledOffset then
        local ok, off = pcall(function() return sc:getScrolledOffset() end)
        if ok and type(off) == "table" and type(off.y) == "number" then
            return math.abs(off.y)
        end
    end
    if sc.cropped_widget and type(sc.cropped_widget.scroll_offset) == "table"
        and type(sc.cropped_widget.scroll_offset.y) == "number"
    then
        return math.abs(sc.cropped_widget.scroll_offset.y)
    end
    return 0
end

function StockViewer:findRenderedRowAtY(abs_y, clamp_ends)
    if not abs_y then
        return nil
    end
    local rows = self._rendered_rows
    if not rows or #rows == 0 then
        return nil
    end

    -- Prefer exact painted screen Y coordinates (recorded by RowMeasureWrapper:paintTo)
    local has_screen_coords = false
    for _, r in ipairs(rows) do
        if type(r.screen_y) == "number" and type(r.screen_h) == "number" and r.screen_h > 0 then
            has_screen_coords = true
            break
        end
    end

    if has_screen_coords then
        local first_painted, last_painted = nil, nil
        for _, r in ipairs(rows) do
            if type(r.screen_y) == "number" and type(r.screen_h) == "number" and r.screen_h > 0 then
                if not first_painted then first_painted = r end
                last_painted = r
                if abs_y >= r.screen_y and abs_y <= (r.screen_y + r.screen_h) then
                    return r
                end
            end
        end
        if clamp_ends and first_painted and last_painted then
            if abs_y < first_painted.screen_y then
                return first_painted
            end
            if abs_y > (last_painted.screen_y + last_painted.screen_h) then
                return last_painted
            end
            local best, best_d = nil, math.huge
            for _, r in ipairs(rows) do
                if type(r.screen_y) == "number" and type(r.screen_h) == "number" and r.screen_h > 0 then
                    local mid = r.screen_y + r.screen_h * 0.5
                    local d = math.abs(abs_y - mid)
                    if d < best_d then
                        best_d = d
                        best = r
                    end
                end
            end
            return best
        end
        return nil
    end

    -- Fallback for headless/unpainted layout geometry
    local sc_y = (self.scroll_container and self.scroll_container.dimen and (self.scroll_container.dimen.y or 0) > 0)
        and self.scroll_container.dimen.y
        or (self._scroll_top_y or 0)
    local local_y = abs_y - sc_y + self:getScrollOffsetY()
    for _, r in ipairs(rows) do
        if local_y >= r.y_offset and local_y <= (r.y_offset + r.h) then
            return r
        end
    end
    if clamp_ends then
        if local_y < rows[1].y_offset then
            return rows[1]
        end
        if local_y > (rows[#rows].y_offset + rows[#rows].h) then
            return rows[#rows]
        end
        local best, best_d = nil, math.huge
        for _, r in ipairs(rows) do
            local mid = r.y_offset + r.h * 0.5
            local d = math.abs(local_y - mid)
            if d < best_d then
                best_d = d
                best = r
            end
        end
        return best
    end
    return nil
end

--- Tap ≡ to pick a row (black highlight), then tap any target row (or target ≡) to drop it there.
function StockViewer:togglePickRow(code)
    if not self.edit_mode or not code then return end
    if self._picked_code == nil then
        self._picked_code = code
        self:rebuildAndRepaint("fast")
        UIManager:forceRePaint()
    elseif self._picked_code == code then
        self._picked_code = nil
        self:rebuildAndRepaint("ui")
    else
        local src = self._picked_code
        self._picked_code = nil
        self:reorderStockItemTo(src, code)
    end
end

--- Move stock `from_code` directly to the visual slot occupied by `to_code` (Fig7 drag-and-drop).
function StockViewer:reorderStockItemTo(from_code, to_code)
    if not from_code or not to_code or from_code == to_code then
        return false
    end
    local pages = self:getPages()
    local p_idx = self:getActivePageIndex()
    local items = pages[p_idx] and pages[p_idx].items or {}
    local from_idx, to_idx = nil, nil
    for i, it in ipairs(items) do
        if it.code == from_code then from_idx = i end
        if it.code == to_code then to_idx = i end
    end
    if not from_idx or not to_idx or from_idx == to_idx then
        return false
    end

    local mode = self:getPeerDisplayMode()
    if mode == "grouped" then
        local from_gl = (items[from_idx].ex == "global" or items[from_idx].is_global == true)
        local to_gl = (items[to_idx].ex == "global" or items[to_idx].is_global == true)
        if from_gl ~= to_gl then
            self:rebuildAndRepaint("ui")
            UIManager:show(InfoMessage:new{
                text = "分區模式下僅能在同區（台股區或國際同業區）內拖曳排序。",
                timeout = 2,
            })
            return false
        end
    end

    local moved = table.remove(items, from_idx)
    table.insert(items, to_idx, moved)
    self:commitPageDraft(pages)
    self:rebuildAndRepaint("ui")
    return true
end

function StockViewer:findRenderedIndexCardAt(abs_x, abs_y, allow_nearest)
    if not abs_x or not abs_y then
        return nil
    end
    local cards = self._rendered_index_cards
    if not cards or #cards == 0 then
        return nil
    end

    -- Prefer exact painted screen coordinates recorded by RowMeasureWrapper:paintTo
    local has_screen_coords = false
    for _, c in ipairs(cards) do
        if type(c.screen_x) == "number" and type(c.screen_y) == "number"
            and type(c.screen_w) == "number" and c.screen_w > 0
            and type(c.screen_h) == "number" and c.screen_h > 0
        then
            has_screen_coords = true
            break
        end
    end

    if has_screen_coords then
        for _, c in ipairs(cards) do
            if type(c.screen_x) == "number" and type(c.screen_y) == "number"
                and (c.screen_w or 0) > 0 and (c.screen_h or 0) > 0
            then
                if abs_x >= c.screen_x and abs_x <= (c.screen_x + c.screen_w)
                    and abs_y >= c.screen_y and abs_y <= (c.screen_y + c.screen_h)
                then
                    return c
                end
            end
        end
        if allow_nearest then
            local best, best_d2 = nil, math.huge
            for _, c in ipairs(cards) do
                if type(c.screen_x) == "number" and type(c.screen_y) == "number"
                    and (c.screen_w or 0) > 0 and (c.screen_h or 0) > 0
                then
                    local cx = c.screen_x + c.screen_w * 0.5
                    local cy = c.screen_y + c.screen_h * 0.5
                    local dx = abs_x - cx
                    local dy = abs_y - cy
                    local d2 = dx * dx + dy * dy
                    if d2 < best_d2 then
                        best_d2 = d2
                        best = c
                    end
                end
            end
            return best
        end
        return nil
    end

    -- Fallback for headless/unpainted layout geometry
    local sc_x = (self.scroll_container and self.scroll_container.dimen and self.scroll_container.dimen.x) or 0
    local sc_y = (self.scroll_container and self.scroll_container.dimen and (self.scroll_container.dimen.y or 0) > 0)
        and self.scroll_container.dimen.y
        or (self._scroll_top_y or 0)
    local local_x = abs_x - sc_x
    local local_y = abs_y - sc_y + self:getScrollOffsetY()
    for _, c in ipairs(cards) do
        if local_x >= c.x_offset and local_x <= (c.x_offset + c.w)
            and local_y >= c.y_offset and local_y <= (c.y_offset + c.h)
        then
            return c
        end
    end
    if allow_nearest then
        local best, best_d2 = nil, math.huge
        for _, c in ipairs(cards) do
            local cx = c.x_offset + c.w * 0.5
            local cy = c.y_offset + c.h * 0.5
            local dx = local_x - cx
            local dy = local_y - cy
            local d2 = dx * dx + dy * dy
            if d2 < best_d2 then
                best_d2 = d2
                best = c
            end
        end
        return best
    end
    return nil
end

--- Determine whether an X coordinate falls in the left half ("before") or right half ("after") of a rendered index card.
function StockViewer:getIndexCardInsertPosition(code, pos_x)
    if not code or type(pos_x) ~= "number" then
        return "before"
    end
    local cards = self._rendered_index_cards
    if cards then
        for _, c in ipairs(cards) do
            if c.code == code then
                if type(c.screen_x) == "number" and (c.screen_w or 0) > 0 then
                    local mid_x = c.screen_x + c.screen_w * 0.5
                    return (pos_x >= mid_x) and "after" or "before"
                elseif type(c.x_offset) == "number" and (c.w or 0) > 0 then
                    local sc_x = (self.scroll_container and self.scroll_container.dimen and self.scroll_container.dimen.x) or 0
                    local mid_x = sc_x + c.x_offset + c.w * 0.5
                    return (pos_x >= mid_x) and "after" or "before"
                end
                break
            end
        end
    end
    return "before"
end

--- Tap an index card in index edit mode to pick it, then choose insert before/after on any target card.
function StockViewer:togglePickIndexCard(code, insert_pos)
    if not self.index_edit_mode or not code then return end
    if self._idx_picked_code == nil then
        self._idx_picked_code = code
        UIManager:nextTick(function()
            if self._closed then return end
            -- Use crisp grayscale "ui" waveform (NOT 1-bit "fast" A2) so Kindle Scribe never blurs text/banners
            self:rebuildAndRepaint("ui")
            UIManager:forceRePaint()
        end)
    elseif self._idx_picked_code == code then
        self._idx_picked_code = nil
        UIManager:nextTick(function()
            if self._closed then return end
            self:rebuildAndRepaint("ui")
            UIManager:forceRePaint()
        end)
    else
        local src = self._idx_picked_code
        self._idx_picked_code = nil
        local moved = self:reorderIndexCardTo(src, code, insert_pos or "before")
        if not moved then
            -- No-op insertion (card is already in that exact slot): clear selection highlight cleanly
            UIManager:nextTick(function()
                if self._closed then return end
                self:rebuildAndRepaint("ui")
                UIManager:forceRePaint()
            end)
        end
    end
end

--- Fallback tap handler in index edit mode: runs only when no child widget consumed the tap.
--- Uses painted card bounds (with geometry fallback) so Android/Kindle single-tap selection never drops.
function StockViewer:onIndexEditTapFallback(_, ges)
    if self.view_mode ~= "indices" or not self.index_edit_mode then
        return false
    end
    if not ges or not ges.pos then
        return false
    end
    if self._scroll_top_y and ges.pos.y < self._scroll_top_y then
        return false
    end
    local card = self:findRenderedIndexCardAt(ges.pos.x, ges.pos.y, false)
    if card and card.code then
        local pos = nil
        if self._idx_picked_code and self._idx_picked_code ~= card.code then
            pos = self:getIndexCardInsertPosition(card.code, ges.pos.x)
        end
        self:togglePickIndexCard(card.code, pos)
        return true
    end
    return false
end

--- Insert market index `from_code` directly before or after `to_code` (shifting intervening cards) and persist.
--- @param position string|nil "before" (default) or "after"
function StockViewer:reorderIndexCardTo(from_code, to_code, position)
    if not from_code or not to_code or from_code == to_code then
        return false
    end
    local orig = self:getSelectedIndices()
    local codes = {}
    local from_idx, to_idx = nil, nil
    for i, c in ipairs(orig) do
        codes[i] = c
        if c == from_code then from_idx = i end
        if c == to_code then to_idx = i end
    end
    if not from_idx or not to_idx or from_idx == to_idx then
        return false
    end

    local moved = table.remove(codes, from_idx)
    local target_idx = nil
    for i, c in ipairs(codes) do
        if c == to_code then
            target_idx = i
            break
        end
    end
    if not target_idx then
        return false
    end

    local insert_idx = (position == "after") and (target_idx + 1) or target_idx
    if insert_idx == from_idx then
        return false
    end

    table.insert(codes, insert_idx, moved)
    self.plugin:saveSelectedIndices(codes)
    if self.plugin and self.plugin.markSettingsModified then
        self.plugin:markSettingsModified()
    end
    self._last_view_fp = nil
    -- Defer rebuild out of tap/hold event dispatch and flush immediately;
    -- full E-Ink waveform refresh eliminates ghosting from old sparklines/numbers on Kindle Scribe (fig34)
    UIManager:nextTick(function()
        if self._closed then return end
        self:rebuildAndRepaint("full")
        UIManager:forceRePaint()
    end)
    return true
end

function StockViewer:onHoldDragStart(_, ges)
    if not ges or not ges.pos then
        return false
    end

    -- View 1 (大盤總覽): long-press drag reorder in index edit mode
    if self.view_mode == "indices" and self.index_edit_mode then
        local card = self:findRenderedIndexCardAt(ges.pos.x, ges.pos.y, false)
        if not card or not card.code then
            return false
        end
        self._idx_drag_code = card.code
        self._idx_drag_start_pos = { x = ges.pos.x, y = ges.pos.y }
        self._idx_drag_last_pos = { x = ges.pos.x, y = ges.pos.y }
        self._idx_picked_code = nil
        self:rebuildAndRepaint("ui")
        UIManager:forceRePaint()
        return true
    end

    -- View 2 (自選個股): long-press drag reorder in stock edit mode
    if self.view_mode ~= "stocks" or not self.edit_mode then
        return false
    end
    local row = self:findRenderedRowAtY(ges.pos.y, false)
    if not row or not row.code then
        return false
    end
    self._drag_code = row.code
    self._drag_start_pos = { x = ges.pos.x, y = ges.pos.y }
    self._drag_last_pos = { x = ges.pos.x, y = ges.pos.y }
    self._picked_code = nil
    self:rebuildAndRepaint("ui")
    UIManager:forceRePaint()
    return true
end

function StockViewer:onHoldDragMove(_, ges)
    if self._idx_drag_code then
        if ges and ges.pos then
            self._idx_drag_last_pos = { x = ges.pos.x, y = ges.pos.y }
        elseif ges and ges.relative and self._idx_drag_last_pos then
            self._idx_drag_last_pos = {
                x = self._idx_drag_last_pos.x + (ges.relative.x or 0),
                y = self._idx_drag_last_pos.y + (ges.relative.y or 0),
            }
        end
        return true
    end
    if not self._drag_code then
        return false
    end
    if ges and ges.pos then
        self._drag_last_pos = { x = ges.pos.x, y = ges.pos.y }
    elseif ges and ges.relative and self._drag_last_pos then
        self._drag_last_pos = {
            x = self._drag_last_pos.x + (ges.relative.x or 0),
            y = self._drag_last_pos.y + (ges.relative.y or 0),
        }
    end
    return true
end

function StockViewer:onHoldDragEnd(_, ges)
    if self._idx_drag_code then
        local from_code = self._idx_drag_code
        local start_pos = self._idx_drag_start_pos
        local last_pos = self._idx_drag_last_pos
        local drop_pos = (ges and ges.pos) or last_pos
        -- On some Kindle drivers hold_release carries the initial hold coordinate while hold_pan tracked the real drop XY
        if drop_pos and start_pos and last_pos then
            local drop_moved = math.abs(drop_pos.x - start_pos.x) + math.abs(drop_pos.y - start_pos.y)
            local last_moved = math.abs(last_pos.x - start_pos.x) + math.abs(last_pos.y - start_pos.y)
            if drop_moved < 12 and last_moved >= 12 then
                drop_pos = last_pos
            end
        end
        self._idx_drag_code = nil
        self._idx_drag_start_pos = nil
        self._idx_drag_last_pos = nil

        local target_card = drop_pos and self:findRenderedIndexCardAt(drop_pos.x, drop_pos.y, true) or nil
        if target_card and target_card.code and target_card.code ~= from_code then
            self._idx_picked_code = nil
            local pos = self:getIndexCardInsertPosition(target_card.code, drop_pos.x)
            local moved = self:reorderIndexCardTo(from_code, target_card.code, pos)
            if not moved then
                UIManager:nextTick(function()
                    if self._closed then return end
                    self:rebuildAndRepaint("ui")
                    UIManager:forceRePaint()
                end)
            end
        else
            -- Released on the same card: enter cross-screen 2-tap pick-and-insert mode (Kindle friendly!)
            self._idx_picked_code = from_code
            UIManager:nextTick(function()
                if self._closed then return end
                self:rebuildAndRepaint("ui")
                UIManager:forceRePaint()
            end)
        end
        return true
    end

    if not self._drag_code then
        return false
    end
    local from_code = self._drag_code
    local start_pos = self._drag_start_pos
    local last_pos = self._drag_last_pos
    local drop_pos = (ges and ges.pos) or last_pos
    -- On some Kindle drivers hold_release carries the initial hold coordinate while hold_pan tracked the real drop Y
    if drop_pos and start_pos and last_pos then
        if math.abs(drop_pos.y - start_pos.y) < 8 and math.abs(last_pos.y - start_pos.y) >= 8 then
            drop_pos = last_pos
        end
    end
    self._drag_code = nil
    self._drag_start_pos = nil
    self._drag_last_pos = nil

    local target_row = drop_pos and self:findRenderedRowAtY(drop_pos.y, true) or nil
    if target_row and target_row.code and target_row.code ~= from_code then
        self._picked_code = nil
        self:reorderStockItemTo(from_code, target_row.code)
    else
        -- Released on the same row: enter cross-screen pick-and-drop mode
        self._picked_code = from_code
        self:rebuildAndRepaint("fast")
        UIManager:forceRePaint()
    end
    return true
end

function StockViewer:openStockDetail(entry)
    local is_idx = entry.is_index == true
    local quote = is_idx and self.indices[entry.code] or self.quotes[entry.code]
    local alerts = self:getAlerts()
    local existing_alert = alerts[entry.code]

    UIManager:nextTick(function()
        if self._closed then return end
        local detail = StockDetail:new{
            quote = quote,
            entry = entry,
            alert = existing_alert,
            on_save_alert = function(code, alert_cfg)
                local all_alerts = self:getAlerts()
                all_alerts[code] = alert_cfg
                self.plugin:saveAlerts(all_alerts)
                self:rebuildAndRepaint("ui")
            end,
            on_close_cb = function()
                self._active_detail = nil
                self:rebuildAndRepaint("ui")
            end,
        }
        self._active_detail = detail
        UIManager:show(detail)
        UIManager:setDirty(detail, "ui")
    end)
end

--------------------------------------------------------------------------------
-- View 1: Market Indices Overview Card (with Embedded Intraday Mini Sparkline)
--------------------------------------------------------------------------------

function StockViewer:buildIndexCard(info, quote, card_w, has_alert, order_idx)
    local is_editing = (self.index_edit_mode == true)
    local is_dragging = is_editing and (self._idx_drag_code == info.code)
    local is_picked = is_editing and (self._idx_picked_code == info.code)
    local is_moving = is_dragging or is_picked

    -- Keep outer card dimensions 100% pixel-identical when border thickens on selection (zero E-Ink shift!)
    local base_border = Size.border.default
    local border_sz = is_moving and math.max(Size.border.thick, Screen:scaleBySize(3)) or base_border
    local b_delta = math.max(0, border_sz - base_border)
    local pad_h = math.max(Screen:scaleBySize(2), Screen:scaleBySize(10) - b_delta)
    local pad_v = math.max(Screen:scaleBySize(2), Screen:scaleBySize(8) - b_delta)
    local inner_w = card_w - pad_h * 2 - border_sz * 2

    local r_short = GlobalCatalog.REGION_SHORT[info.region] or info.region or ""
    local bell = has_alert and " 🔔" or ""
    local prefix = is_editing and "≡ " or ""
    local title_str = string.format("%s[%s] %s%s", prefix, r_short, info.name, bell)

    local price_str = quote and TwseApi.formatQuotePrice(quote, quote.price) or "--"
    local change_str = quote and TwseApi.formatQuoteChange(quote, quote.change) or "--"
    local pct_str = quote and TwseApi.formatPercent(quote.change_pct) or "--"
    local trend_text = string.format("%s (%s)", change_str, pct_str)
    local trend_color = getTrendColor(quote and quote.change)

    local is_live = TwseApi.isEntryActivelyTrading(info, quote)
    local card_bg = is_moving and Blitbuffer.COLOR_GRAY_D
        or (is_live and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_GRAY_E)

    local time_hint = ""
    local time_fg = Blitbuffer.COLOR_DARK_GRAY
    local time_bold = false
    if is_editing and order_idx then
        time_hint = "#" .. tostring(order_idx)
        time_fg = is_moving and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY
        time_bold = true
    elseif quote and quote.data_time and quote.data_time ~= "--" then
        time_hint = quote.data_time
        if is_live then
            local d_min = tonumber(quote.delay_min) or 0
            if d_min <= 0 and type(quote.last_ts) == "number" and quote.last_ts > 0 then
                local lag = math.floor((os.time() - quote.last_ts) / 60)
                if lag >= 10 and lag <= 35 then
                    d_min = (lag >= 18) and 20 or 15
                end
            end
            if d_min > 0 then
                time_hint = string.format("%s 延%d分", time_hint, d_min)
            end
        end
    elseif info.code == TwseApi.INDEX_TXF_NIGHT then
        time_hint = "期交所夜盤"
    end

    local spark_h = Screen:scaleBySize(56)
    local mini_chart = MiniChartWidget:new{
        width = inner_w,
        height = spark_h,
        points = quote and quote.spark or nil,
        prev_close = quote and quote.prev_close or nil,
        change = quote and quote.change or nil,
        bg_color = card_bg,
    }
    local bottom_widget
    if is_editing and self._idx_picked_code ~= nil and not is_picked then
        local btn_w = math.min(Screen:scaleBySize(36), math.max(Screen:scaleBySize(26), math.floor(inner_w * 0.24)))
        local btn_h = Screen:scaleBySize(26)
        local mid_gap = math.max(Screen:scaleBySize(4), inner_w - btn_w * 2)
        local top_gap = math.max(0, spark_h - btn_h)
        local corners_overlay = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = top_gap },
            HorizontalGroup:new{
                align = "center",
                InsertSlotButton:new{
                    text = "←",
                    width = btn_w,
                    height = btn_h,
                    show_parent = self,
                    callback = function()
                        self:togglePickIndexCard(info.code, "before")
                    end,
                },
                HorizontalSpan:new{ width = mid_gap },
                InsertSlotButton:new{
                    text = "→",
                    width = btn_w,
                    height = btn_h,
                    show_parent = self,
                    callback = function()
                        self:togglePickIndexCard(info.code, "after")
                    end,
                },
            },
        }
        bottom_widget = OverlapGroup:new{
            dimen = Geom:new{ w = inner_w, h = spark_h },
            allow_mirroring = false,
            mini_chart,
            corners_overlay,
        }
    else
        bottom_widget = mini_chart
    end

    local title_w = math.floor(inner_w * 0.56)
    local time_w = inner_w - title_w
    local title_row = HorizontalGroup:new{
        align = "center",
        LeftContainer:new{
            dimen = Geom:new{ w = title_w, h = Screen:scaleBySize(22) },
            TextWidget:new{
                text = title_str,
                face = Font:getFace("cfont", 15),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
                max_width = title_w,
            },
        },
        RightContainer:new{
            dimen = Geom:new{ w = time_w, h = Screen:scaleBySize(22) },
            TextWidget:new{
                text = time_hint,
                face = Font:getFace("cfont", 10),
                bold = time_bold,
                fgcolor = time_fg,
                max_width = time_w,
            },
        },
    }

    local card_content = VerticalGroup:new{
        align = "left",
        title_row,
        VerticalSpan:new{ width = Screen:scaleBySize(2) },
        TextWidget:new{
            text = price_str,
            face = Font:getFace("tfont", 23),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = inner_w,
        },
        TextWidget:new{
            text = trend_text,
            face = Font:getFace("cfont", 14),
            bold = true,
            fgcolor = trend_color,
            max_width = inner_w,
        },
        VerticalSpan:new{ width = Screen:scaleBySize(5) },
        bottom_widget,
    }

    local card_frame = FrameContainer:new{
        width = card_w,
        bordersize = border_sz,
        radius = Size.radius.window,
        color = (is_moving or is_editing) and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
        background = card_bg,
        padding_left = pad_h,
        padding_right = pad_h,
        padding_top = pad_v,
        padding_bottom = pad_v,
        card_content,
    }

    return StockRow:new{
        content = card_frame,
        bg_color = card_bg,
        show_parent = self,
        tap_allow_micro_swipe = is_editing,
        on_tap = function(ges)
            if self.index_edit_mode then
                local pos = nil
                if self._idx_picked_code and self._idx_picked_code ~= info.code and ges and ges.pos then
                    pos = self:getIndexCardInsertPosition(info.code, ges.pos.x)
                end
                self:togglePickIndexCard(info.code, pos)
                return
            end
            self:openStockDetail({
                code = info.code,
                ex = info.ex,
                name = info.name,
                region = info.region,
                currency = info.currency,
                decimals = info.decimals,
                is_index = true,
                is_global = (info.ex == "global" or info.ex == "cnbc"),
            })
        end,
    }
end

function StockViewer:buildIndicesOverviewList(list_w, alerts)
    self._rendered_index_cards = {}
    local selected_codes = self:getSelectedIndices()
    local infos = {}
    for _, code in ipairs(selected_codes) do
        local info = GlobalCatalog.getIndexInfo(code)
        if info then
            infos[#infos + 1] = info
        end
    end
    if #infos == 0 then
        infos[1] = GlobalCatalog.getIndexInfo(TwseApi.INDEX_TSE)
        infos[2] = GlobalCatalog.getIndexInfo(TwseApi.INDEX_OTC)
    end

    local count = #infos
    local cols_per_row = (count == 1) and 1 or 2
    local gap = Screen:scaleBySize(10)
    local row_gap = Screen:scaleBySize(8)
    local grid = VerticalGroup:new{ align = "left" }
    local y_cursor = 0

    for start_i = 1, count, cols_per_row do
        local end_i = math.min(count, start_i + cols_per_row - 1)
        local row_cnt = end_i - start_i + 1
        local base_w = math.floor((list_w - gap * (cols_per_row - 1)) / cols_per_row)

        if start_i > 1 then
            grid[#grid + 1] = VerticalSpan:new{ width = row_gap }
            y_cursor = y_cursor + row_gap
        end

        local h_items = { align = "center" }
        local x_cursor = 0
        local row_max_h = 0
        for j = 0, row_cnt - 1 do
            if j > 0 then
                h_items[#h_items + 1] = HorizontalSpan:new{ width = gap }
                x_cursor = x_cursor + gap
            end
            local order_idx = start_i + j
            local info = infos[order_idx]
            local cw = (row_cnt == cols_per_row and j == row_cnt - 1)
                and (list_w - base_w * (cols_per_row - 1) - gap * (cols_per_row - 1))
                or base_w
            local a = alerts[info.code]
            local has_a = (a ~= nil and (a.pct_threshold ~= nil or a.target_price ~= nil))
            local card_w_widget = self:buildIndexCard(info, self.indices[info.code], cw, has_a, order_idx)
            local ch = card_w_widget:getSize().h
            if ch > row_max_h then row_max_h = ch end

            local card_meta = {
                code = info.code,
                order_idx = order_idx,
                x_offset = x_cursor,
                y_offset = y_cursor,
                w = cw,
                h = ch,
                screen_x = nil,
                screen_y = nil,
                screen_w = nil,
                screen_h = nil,
            }
            self._rendered_index_cards[#self._rendered_index_cards + 1] = card_meta
            h_items[#h_items + 1] = RowMeasureWrapper:new{
                content = card_w_widget,
                row_meta = card_meta,
            }
            x_cursor = x_cursor + cw
        end
        grid[#grid + 1] = HorizontalGroup:new(h_items)
        y_cursor = y_cursor + row_max_h
    end

    return grid
end

--------------------------------------------------------------------------------
-- View 2: 8-Page Watchlist Controls, Edit Panel & Unified Stock Rows
--------------------------------------------------------------------------------

function StockViewer:buildPageTabsBar(content_w)
    local pages = self:getPages()
    local active_idx = self:getActivePageIndex()
    local cols = 4
    local gap = Screen:scaleBySize(5)
    local btn_w = math.floor((content_w - gap * (cols - 1)) / cols)

    local rows = VerticalGroup:new{ align = "left" }
    for r = 0, 1 do
        if r > 0 then
            rows[#rows + 1] = VerticalSpan:new{ width = Screen:scaleBySize(4) }
        end
        local h_items = { align = "center" }
        for c = 1, cols do
            local idx = r * cols + c
            if c > 1 then
                h_items[#h_items + 1] = HorizontalSpan:new{ width = gap }
            end
            local p = pages[idx]
            local is_active = (idx == active_idx)
            local is_empty = (#(p and p.items or {}) == 0)
            local lbl = (p and p.name and p.name ~= "") and p.name or ("頁面 " .. tostring(idx))
            local w_cur = (c == cols) and (content_w - btn_w * (cols - 1) - gap * (cols - 1)) or btn_w
            h_items[#h_items + 1] = PageTabButton:new{
                text = lbl,
                width = w_cur,
                is_active = is_active,
                is_empty = is_empty,
                show_parent = self,
                callback = function()
                    self:switchStockPage(idx)
                end,
            }
        end
        rows[#rows + 1] = HorizontalGroup:new(h_items)
    end
    return rows
end

function StockViewer:buildEditPanel(content_w)
    local pad_h = Screen:scaleBySize(10)
    local pad_v = Screen:scaleBySize(7)
    local gap = Screen:scaleBySize(6)
    local inner_w = content_w - pad_h * 2 - Size.border.default * 2

    local function makeBtn(txt, bold, cb)
        return Button:new{
            text = txt,
            text_font_size = 14,
            text_font_bold = bold or false,
            bordersize = Size.border.default,
            radius = Size.radius.button,
            padding_h = Screen:scaleBySize(9),
            padding_v = Screen:scaleBySize(5),
            show_parent = self,
            callback = cb,
        }
    end

    local add_tw_btn = makeBtn("+ 新增台股", true, function() self:openAddStockDialog() end)
    local add_gl_btn = makeBtn("+ 國際同業", false, function() self:openPeerPicker() end)
    local rename_btn = makeBtn("頁面改名", false, function() self:openRenamePageDialog() end)
    local icon_sz = Screen:scaleBySize(20)
    local search_btn = IconButton:new{
        icon_name = "search",
        icon_size = icon_sz,
        bordersize = Size.border.default,
        radius = Size.radius.button,
        padding_h = Screen:scaleBySize(8),
        padding_v = Screen:scaleBySize(5),
        show_parent = self,
        callback = function() self:openQuickSymbolSearchDialog() end,
    }
    local undo_btn = IconButton:new{
        icon_name = "undo",
        icon_size = icon_sz,
        bordersize = Size.border.default,
        radius = Size.radius.button,
        padding_h = Screen:scaleBySize(8),
        padding_v = Screen:scaleBySize(5),
        show_parent = self,
        callback = function() self:undoActivePageEdits() end,
    }

    -- Pack onto 1 row (fig35), wrapping cleanly only on unusually narrow screens
    local all_btns = { add_tw_btn, add_gl_btn, rename_btn, search_btn, undo_btn }
    local rows_vg = VerticalGroup:new{ align = "left" }
    local cur_row = { align = "center" }
    local cur_w = 0
    local row_cnt = 0
    for _, b in ipairs(all_btns) do
        local bw = b:getSize().w
        if cur_w > 0 and (cur_w + gap + bw) > inner_w then
            if row_cnt > 0 then
                rows_vg[#rows_vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
            end
            rows_vg[#rows_vg + 1] = HorizontalGroup:new(cur_row)
            row_cnt = row_cnt + 1
            cur_row = { align = "center", b }
            cur_w = bw
        else
            if cur_w > 0 then
                cur_row[#cur_row + 1] = HorizontalSpan:new{ width = gap }
                cur_w = cur_w + gap
            end
            cur_row[#cur_row + 1] = b
            cur_w = cur_w + bw
        end
    end
    if #cur_row > 0 then
        if row_cnt > 0 then
            rows_vg[#rows_vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
        end
        rows_vg[#rows_vg + 1] = HorizontalGroup:new(cur_row)
    end

    return FrameContainer:new{
        width = content_w,
        bordersize = Size.border.default,
        radius = Size.radius.window,
        color = Blitbuffer.COLOR_DARK_GRAY,
        background = Blitbuffer.COLOR_WHITE,
        padding_left = pad_h,
        padding_right = pad_h,
        padding_top = pad_v,
        padding_bottom = pad_v,
        rows_vg,
    }
end

function StockViewer:getStockDisplayConfig()
    if self.plugin and self.plugin.getStockDisplayConfig then
        return self.plugin:getStockDisplayConfig()
    end
    return {
        font_name = 17,
        font_code = 12,
        font_price = 16,
        font_change = 14,
        font_pct = 14,
        font_vol = 13,
        w_name = 38,
        w_price = 17,
        w_change = 15,
        w_pct = 14,
        w_vol = 16,
        row_height = 48,
    }
end

function StockViewer:getColumnWidths(table_w)
    local cfg = self:getStockDisplayConfig()
    local wn = math.max(5, tonumber(cfg.w_name) or 38)
    local wp = math.max(5, tonumber(cfg.w_price) or 17)
    local wc = math.max(5, tonumber(cfg.w_change) or 15)
    local wpct = math.max(5, tonumber(cfg.w_pct) or 14)
    local wv = math.max(5, tonumber(cfg.w_vol) or 16)

    if self.edit_mode then
        -- Reserve space for ≡ drag handle + 2x gap + ✕ delete button
        local act_w = math.max(Screen:scaleBySize(82), math.floor(table_w * 0.16))
        local rem = table_w - act_w
        local tot4 = wn + wp + wc + wpct
        local w_name = math.floor(rem * wn / tot4)
        local w_price = math.floor(rem * wp / tot4)
        local w_chg = math.floor(rem * wc / tot4)
        local w_pct = rem - w_name - w_price - w_chg
        return { name = w_name, price = w_price, chg = w_chg, pct = w_pct, vol = 0, act = act_w }
    else
        local tot5 = wn + wp + wc + wpct + wv
        local w_name = math.floor(table_w * wn / tot5)
        local w_price = math.floor(table_w * wp / tot5)
        local w_chg = math.floor(table_w * wc / tot5)
        local w_pct = math.floor(table_w * wpct / tot5)
        local w_vol = table_w - w_name - w_price - w_chg - w_pct
        return { name = w_name, price = w_price, chg = w_chg, pct = w_pct, vol = w_vol, act = 0 }
    end
end

function StockViewer:buildTableHeader(table_w, cols)
    local hdr_h = Screen:scaleBySize(36)
    local hdr_size = 14
    local hdr_color = Blitbuffer.COLOR_DARK_GRAY

    local row_items = {
        align = "center",
        LeftContainer:new{
            dimen = Geom:new{ w = cols.name, h = hdr_h },
            TextWidget:new{ text = "股票", face = Font:getFace("cfont", hdr_size), bold = true, fgcolor = hdr_color, max_width = cols.name },
        },
        RightContainer:new{
            dimen = Geom:new{ w = cols.price, h = hdr_h },
            TextWidget:new{ text = "成交價", face = Font:getFace("cfont", hdr_size), bold = true, fgcolor = hdr_color, max_width = cols.price },
        },
        -- Fig1: Center-align "漲跌" header in both view mode and edit mode
        CenterContainer:new{
            dimen = Geom:new{ w = cols.chg, h = hdr_h },
            TextWidget:new{ text = "漲跌", face = Font:getFace("cfont", hdr_size), bold = true, fgcolor = hdr_color, max_width = math.max(10, cols.chg - Screen:scaleBySize(4)) },
        },
        RightContainer:new{
            dimen = Geom:new{ w = cols.pct, h = hdr_h },
            TextWidget:new{ text = "漲跌幅", face = Font:getFace("cfont", hdr_size), bold = true, fgcolor = hdr_color, max_width = cols.pct },
        },
    }

    if self.edit_mode then
        table.insert(row_items, RightContainer:new{
            dimen = Geom:new{ w = cols.act, h = hdr_h },
            TextWidget:new{ text = "拖曳 / 刪除", face = Font:getFace("cfont", hdr_size), bold = true, fgcolor = hdr_color, max_width = cols.act },
        })
    else
        table.insert(row_items, RightContainer:new{
            dimen = Geom:new{ w = cols.vol, h = hdr_h },
            TextWidget:new{ text = "量 / 幣別", face = Font:getFace("cfont", hdr_size), bold = true, fgcolor = hdr_color, max_width = cols.vol },
        })
    end

    return VerticalGroup:new{
        align = "left",
        HorizontalGroup:new(row_items),
        LineWidget:new{
            background = Blitbuffer.COLOR_BLACK,
            dimen = Geom:new{ w = table_w, h = Size.line.medium },
        },
    }
end

function StockViewer:buildStockRowWidget(entry, quote, table_w, cols, has_alert, indent_foreign)
    local cfg = self:getStockDisplayConfig()
    local row_h = Screen:scaleBySize(tonumber(cfg.row_height) or 48)
    local f_name = tonumber(cfg.font_name) or 17
    local f_code = tonumber(cfg.font_code) or 12
    local f_price = tonumber(cfg.font_price) or 16
    local f_chg = tonumber(cfg.font_change) or 14
    local f_pct = tonumber(cfg.font_pct) or 14
    local f_vol = tonumber(cfg.font_vol) or 13

    local is_gl = (entry.ex == "global" or entry.is_global == true)
    local cat = is_gl and GlobalCatalog.getStockInfo(entry.code) or nil

    local raw_name = (entry.name and entry.name ~= "" and entry.name ~= entry.code)
        and entry.name
        or (cat and cat.name)
        or (quote and quote.name)
        or entry.code
    local r_short = is_gl and (GlobalCatalog.REGION_SHORT[entry.region or (cat and cat.region)] or "外") or nil
    local bell_prefix = has_alert and "🔔 " or ""

    local is_dragging = self.edit_mode and (self._drag_code == entry.code)
    local is_picked = self.edit_mode and (self._picked_code == entry.code)
    local is_moving = is_dragging or is_picked

    local name_str
    local code_str = entry.code or ""
    local indent_px = 0
    if is_gl then
        if indent_foreign then
            -- Mode 1: Shift foreign stock name clearly to the right as related reference under TW stock
            indent_px = Screen:scaleBySize(22)
            name_str = string.format("↳ %s[%s] %s", bell_prefix, r_short, raw_name)
        else
            name_str = string.format("%s[%s] %s", bell_prefix, r_short, raw_name)
        end
    else
        name_str = bell_prefix .. raw_name
    end

    local price_str = quote and (is_gl and TwseApi.formatQuotePrice(quote, quote.price) or TwseApi.formatPrice(quote.price, false)) or "--"
    local chg_str = quote and (is_gl and TwseApi.formatQuoteChange(quote, quote.change) or TwseApi.formatChange(quote.change, quote.price, false)) or "--"
    local pct_str = quote and TwseApi.formatPercent(quote.change_pct) or "--"
    local vol_str = is_gl
        and ((quote and quote.currency) or entry.currency or (cat and cat.currency) or "USD")
        or (quote and TwseApi.formatInt(quote.volume) or "--")

    local is_live = TwseApi.isEntryActivelyTrading(entry, quote)
    local row_bg = is_moving and Blitbuffer.COLOR_BLACK
        or (is_live and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_GRAY_E)
    local primary_fg = is_moving and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
    local sub_fg = is_moving and Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_DARK_GRAY
    local trend_color = is_moving and Blitbuffer.COLOR_WHITE or getTrendColor(quote and quote.change)
    local name_avail_w = math.max(Screen:scaleBySize(40), cols.name - indent_px - Screen:scaleBySize(4))

    -- Fig1: Unified single-line display for BOTH TW stocks & international peers: Name + ticker code on right!
    local name_font_sz = (is_gl and indent_foreign) and math.max(10, f_name - 1) or f_name
    local name_bold = is_moving or (not (is_gl and indent_foreign))
    local show_code_after = (code_str ~= "" and raw_name ~= code_str)
    local line1
    if show_code_after then
        local code_gap = Screen:scaleBySize(5)
        local code_tw = TextWidget:new{
            text = code_str,
            face = Font:getFace("cfont", f_code),
            fgcolor = sub_fg,
        }
        local code_w = code_tw:getSize().w
        local name_max_w = math.max(Screen:scaleBySize(36), name_avail_w - code_w - code_gap)
        line1 = HorizontalGroup:new{
            align = "bottom",
            TextWidget:new{
                text = name_str,
                face = Font:getFace("cfont", name_font_sz),
                bold = name_bold,
                fgcolor = primary_fg,
                max_width = name_max_w,
            },
            HorizontalSpan:new{ width = code_gap },
            code_tw,
        }
    else
        line1 = TextWidget:new{
            text = name_str,
            face = Font:getFace("cfont", name_font_sz),
            bold = name_bold,
            fgcolor = primary_fg,
            max_width = name_avail_w,
        }
    end

    local name_inner
    if is_dragging or is_picked then
        name_inner = VerticalGroup:new{
            align = "left",
            line1,
            TextWidget:new{
                text = is_dragging and "[拖曳中]" or "[點目標列放置]",
                face = Font:getFace("cfont", 11),
                fgcolor = sub_fg,
                max_width = name_avail_w,
            },
        }
    else
        name_inner = line1
    end

    local name_cell_content = name_inner
    if indent_px > 0 then
        name_cell_content = HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = indent_px },
            name_inner,
        }
    end

    local row_items = {
        align = "center",
        LeftContainer:new{
            dimen = Geom:new{ w = cols.name, h = row_h },
            name_cell_content,
        },
        RightContainer:new{
            dimen = Geom:new{ w = cols.price, h = row_h },
            TextWidget:new{
                text = price_str,
                face = Font:getFace("cfont", f_price),
                bold = true,
                fgcolor = primary_fg,
                max_width = cols.price - Screen:scaleBySize(4),
            },
        },
        -- Fig1: Center-align "漲跌" symbol & value in both view mode and edit mode
        CenterContainer:new{
            dimen = Geom:new{ w = cols.chg, h = row_h },
            TextWidget:new{
                text = chg_str,
                face = Font:getFace("cfont", f_chg),
                fgcolor = trend_color,
                max_width = math.max(10, cols.chg - Screen:scaleBySize(4)),
            },
        },
        RightContainer:new{
            dimen = Geom:new{ w = cols.pct, h = row_h },
            TextWidget:new{
                text = pct_str,
                face = Font:getFace("cfont", f_pct),
                bold = true,
                fgcolor = trend_color,
                max_width = cols.pct - Screen:scaleBySize(4),
            },
        },
    }

    if not self.edit_mode then
        table.insert(row_items, RightContainer:new{
            dimen = Geom:new{ w = cols.vol, h = row_h },
            TextWidget:new{
                text = vol_str,
                face = Font:getFace("cfont", f_vol),
                fgcolor = sub_fg,
                max_width = cols.vol - Screen:scaleBySize(4),
            },
        })
    end

    local data_w = self.edit_mode and (table_w - cols.act) or table_w
    local data_group = HorizontalGroup:new(row_items)

    local final_row
    if self.edit_mode then
        local b_pad_h = Screen:scaleBySize(7)
        local b_pad_v = Screen:scaleBySize(5)
        local grip_widget = DragHandle:new{
            code = entry.code,
            viewer = self,
            width = Screen:scaleBySize(36),
            height = row_h,
            is_moving = is_moving,
            bg_color = row_bg,
            show_parent = self,
        }
        local del_btn = Button:new{
            text = "✕",
            text_font_size = 14,
            text_font_bold = true,
            bordersize = Size.border.thin,
            radius = Size.radius.button,
            padding_h = b_pad_h,
            padding_v = b_pad_v,
            show_parent = self,
            callback = function()
                self:removeStockItem(entry.code)
            end,
        }
        local act_group = HorizontalGroup:new{
            align = "center",
            grip_widget,
            HorizontalSpan:new{ width = Screen:scaleBySize(12) },
            del_btn,
        }
        local tappable_left = StockRow:new{
            content = LeftContainer:new{
                dimen = Geom:new{ w = data_w, h = row_h },
                data_group,
            },
            bg_color = row_bg,
            show_parent = self,
            on_tap = function()
                if self._picked_code then
                    local src = self._picked_code
                    self._picked_code = nil
                    if src == entry.code then
                        self:rebuildAndRepaint("ui")
                    else
                        self:reorderStockItemTo(src, entry.code)
                    end
                else
                    self:openStockDetail(entry)
                end
            end,
        }
        final_row = FrameContainer:new{
            width = table_w,
            bordersize = 0,
            margin = 0,
            padding = 0,
            background = row_bg,
            HorizontalGroup:new{
                align = "center",
                tappable_left,
                RightContainer:new{
                    dimen = Geom:new{ w = cols.act, h = row_h },
                    act_group,
                },
            },
        }
    else
        final_row = StockRow:new{
            content = data_group,
            bg_color = row_bg,
            show_parent = self,
            on_tap = function()
                self:openStockDetail(entry)
            end,
        }
    end

    return VerticalGroup:new{
        align = "left",
        final_row,
        LineWidget:new{
            background = Blitbuffer.COLOR_GRAY_B,
            dimen = Geom:new{ w = table_w, h = Size.line.thin },
        },
    }
end

function StockViewer:buildPeerDivider(table_w, count)
    local h = Screen:scaleBySize(32)
    return FrameContainer:new{
        width = table_w,
        bordersize = 0,
        margin = 0,
        padding_left = Screen:scaleBySize(6),
        padding_right = Screen:scaleBySize(6),
        padding_top = Screen:scaleBySize(4),
        padding_bottom = Screen:scaleBySize(4),
        background = Blitbuffer.COLOR_GRAY_E,
        LeftContainer:new{
            dimen = Geom:new{ w = table_w - Screen:scaleBySize(12), h = h - Screen:scaleBySize(8) },
            TextWidget:new{
                text = "國際同業",
                face = Font:getFace("cfont", 13),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
                max_width = table_w - Screen:scaleBySize(12),
            },
        },
    }
end

--------------------------------------------------------------------------------
-- Master Layout Builder
--------------------------------------------------------------------------------

function StockViewer:buildUI()
    if self.scroll_container and self.scroll_container.onCloseWidget then
        self.scroll_container:onCloseWidget()
    end
    if self[1] and self[1].free then
        pcall(self[1].free, self[1])
    end

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local pad_h = Screen:scaleBySize(2)
    local pad_v = Screen:scaleBySize(10)
    local content_w = screen_w - pad_h * 2
    local alerts = self:getAlerts()
    local any_open = self:hasAnyOpenMarketOnView()

    local sb_w = (ScrollableContainer.getScrollbarWidth and ScrollableContainer:getScrollbarWidth())
        or Screen:scaleBySize(18)
    local inner_scroll_w = content_w - sb_w - Screen:scaleBySize(4)

    -- 1. Top Navigation Row: [大盤總覽] [自選個股]                         [✕]
    local is_idx_view = (self.view_mode == "indices")
    local btn_gap = Screen:scaleBySize(6)
    local tab_idx_btn = Button:new{
        text = "大盤總覽",
        text_font_size = 16,
        text_font_bold = is_idx_view,
        preselect = is_idx_view,
        bordersize = Size.border.default,
        radius = Size.radius.window,
        padding_h = Screen:scaleBySize(12),
        padding_v = Screen:scaleBySize(6),
        show_parent = self,
        callback = function() self:switchViewMode("indices") end,
    }
    local tab_stk_btn = Button:new{
        text = "自選個股",
        text_font_size = 16,
        text_font_bold = not is_idx_view,
        preselect = not is_idx_view,
        bordersize = Size.border.default,
        radius = Size.radius.window,
        padding_h = Screen:scaleBySize(12),
        padding_v = Screen:scaleBySize(6),
        show_parent = self,
        callback = function() self:switchViewMode("stocks") end,
    }
    local close_btn = Button:new{
        text = "✕",
        text_font_size = 16,
        text_font_bold = true,
        bordersize = Size.border.default,
        radius = Size.radius.window,
        padding_h = Screen:scaleBySize(11),
        padding_v = Screen:scaleBySize(6),
        show_parent = self,
        callback = function() self:onClose() end,
    }

    local nav_left = HorizontalGroup:new{
        align = "center",
        tab_idx_btn,
        HorizontalSpan:new{ width = btn_gap },
        tab_stk_btn,
    }
    local nav_left_w = nav_left:getSize().w
    local close_w = close_btn:getSize().w
    local nav_gap = math.max(Screen:scaleBySize(8), content_w - nav_left_w - close_w)

    local nav_row = HorizontalGroup:new{
        align = "center",
        nav_left,
        HorizontalSpan:new{ width = nav_gap },
        close_btn,
    }

    -- 2. Secondary Context Action Toolbar
    local status_str
    if self.is_loading then
        status_str = "更新中…"
    elseif self.error_msg then
        status_str = "失敗：" .. self.error_msg
    elseif not any_open then
        status_str = "非盤中／休市 · 顯示最後收盤"
    else
        status_str = "更新於 " .. self.updated_clock
    end

    local pad_bh = Screen:scaleBySize(9)
    local pad_bv = Screen:scaleBySize(5)
    local icon_sz = Screen:scaleBySize(22)
    local refresh_btn = IconButton:new{
        icon_name = "refresh",
        icon_size = icon_sz,
        bordersize = Size.border.default,
        radius = Size.radius.window,
        padding_h = Screen:scaleBySize(9),
        padding_v = pad_bv,
        show_parent = self,
        callback = function() self:refreshQuotes(true) end,
    }

    local toolbar_row
    if is_idx_view then
        local idx_pick_btn = Button:new{
            text = "大盤挑選",
            text_font_size = 14,
            text_font_bold = true,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = pad_bh,
            padding_v = pad_bv,
            show_parent = self,
            callback = function() self:openIndexPicker() end,
        }
        local idx_edit_btn = IconButton:new{
            icon_name = "pencil",
            icon_size = icon_sz,
            preselect = self.index_edit_mode,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(9),
            padding_v = pad_bv,
            show_parent = self,
            callback = function() self:toggleIndexEditMode() end,
        }
        local rt = HorizontalGroup:new{
            align = "center",
            idx_pick_btn,
            HorizontalSpan:new{ width = btn_gap },
            idx_edit_btn,
            HorizontalSpan:new{ width = btn_gap },
            refresh_btn,
        }
        local rt_w = rt:getSize().w
        local rt_h = rt:getSize().h
        local st_w = math.max(Screen:scaleBySize(60), content_w - rt_w - Screen:scaleBySize(6))
        toolbar_row = HorizontalGroup:new{
            align = "center",
            LeftContainer:new{
                dimen = Geom:new{ w = st_w, h = rt_h },
                TextWidget:new{
                    text = status_str,
                    face = Font:getFace("cfont", 13),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    max_width = st_w,
                },
            },
            HorizontalSpan:new{ width = content_w - st_w - rt_w },
            rt,
        }
    else
        local peer_mode = self:getPeerDisplayMode()
        local mode_btn = Button:new{
            -- Show the target mode to switch into (Fig16: in grouped mode show "模式:縮排", in indent mode show "模式:分區")
            text = (peer_mode == "indent") and "模式:分區" or "模式:縮排",
            text_font_size = 14,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(8),
            padding_v = pad_bv,
            show_parent = self,
            callback = function() self:togglePeerDisplayMode() end,
        }
        local peer_pick_btn = Button:new{
            text = "國際同業",
            text_font_size = 14,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(8),
            padding_v = pad_bv,
            show_parent = self,
            callback = function() self:openCatalogBrowser() end,
        }
        local edit_btn = IconButton:new{
            icon_name = "pencil",
            icon_size = icon_sz,
            preselect = self.edit_mode,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(9),
            padding_v = pad_bv,
            show_parent = self,
            callback = function() self:tryToggleEditMode() end,
        }
        local lt = HorizontalGroup:new{
            align = "center",
            peer_pick_btn,
            HorizontalSpan:new{ width = btn_gap },
            mode_btn,
        }
        local rt = HorizontalGroup:new{
            align = "center",
            edit_btn,
            HorizontalSpan:new{ width = btn_gap },
            refresh_btn,
        }
        local mid_gap = math.max(Screen:scaleBySize(4), content_w - lt:getSize().w - rt:getSize().w)
        toolbar_row = HorizontalGroup:new{
            align = "center",
            lt,
            HorizontalSpan:new{ width = mid_gap },
            rt,
        }
    end

    -- 3. Bottom status/keep-awake footer removed across all screens (fig1, fig3) to maximize content area
    local footer_total_h = 0

    -- 4. Optional Page Tabs + Edit Panel + Table Header (for 自選個股 view)
    local top_blocks = {
        align = "left",
        nav_row,
        VerticalSpan:new{ width = Screen:scaleBySize(6) },
        toolbar_row,
        VerticalSpan:new{ width = Screen:scaleBySize(6) },
    }
    local fixed_top_h = nav_row:getSize().h + Screen:scaleBySize(6)
        + toolbar_row:getSize().h + Screen:scaleBySize(6)

    local scroll_body
    local scroll_h
    if is_idx_view then
        self._rendered_rows = {}
        local sep = LineWidget:new{
            background = Blitbuffer.COLOR_BLACK,
            dimen = Geom:new{ w = content_w, h = Size.line.medium },
        }
        top_blocks[#top_blocks + 1] = sep
        top_blocks[#top_blocks + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
        fixed_top_h = fixed_top_h + Size.line.medium + Screen:scaleBySize(6)

        if self.index_edit_mode then
            local hint_txt
            if self._idx_drag_code then
                local d_info = GlobalCatalog.getIndexInfo(self._idx_drag_code)
                hint_txt = string.format("拖曳「%s」中：放開於目標卡片左／右側插入", d_info and d_info.name or self._idx_drag_code)
            elseif self._idx_picked_code then
                local p_info = GlobalCatalog.getIndexInfo(self._idx_picked_code)
                hint_txt = string.format("已選「%s」：點目標左下「←」或右下「→」插入（再點自己取消）", p_info and p_info.name or self._idx_picked_code)
            else
                hint_txt = "大盤排序中：點選卡片，再點目標左下「←」或右下「→」插入；再點鉛筆完成"
            end
            local b_pad_h = Screen:scaleBySize(8)
            local b_pad_v = Screen:scaleBySize(5)
            local banner = FrameContainer:new{
                width = content_w,
                bordersize = Size.border.thin,
                radius = Size.radius.button,
                color = Blitbuffer.COLOR_BLACK,
                background = Blitbuffer.COLOR_GRAY_E,
                padding_left = b_pad_h,
                padding_right = b_pad_h,
                padding_top = b_pad_v,
                padding_bottom = b_pad_v,
                TextWidget:new{
                    text = hint_txt,
                    face = Font:getFace("cfont", 13),
                    bold = true,
                    fgcolor = Blitbuffer.COLOR_BLACK,
                    max_width = content_w - b_pad_h * 2 - Size.border.thin * 2,
                },
            }
            top_blocks[#top_blocks + 1] = banner
            top_blocks[#top_blocks + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
            fixed_top_h = fixed_top_h + banner:getSize().h + Screen:scaleBySize(6)
        end

        scroll_h = math.max(Screen:scaleBySize(140), screen_h - pad_v * 2 - fixed_top_h - footer_total_h)
        scroll_body = self:buildIndicesOverviewList(inner_scroll_w, alerts)
    else
        self._rendered_index_cards = {}
        local page_tabs = self:buildPageTabsBar(content_w)
        top_blocks[#top_blocks + 1] = page_tabs
        top_blocks[#top_blocks + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
        fixed_top_h = fixed_top_h + page_tabs:getSize().h + Screen:scaleBySize(6)

        if self.edit_mode then
            local ep = self:buildEditPanel(content_w)
            top_blocks[#top_blocks + 1] = ep
            top_blocks[#top_blocks + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
            fixed_top_h = fixed_top_h + ep:getSize().h + Screen:scaleBySize(6)
        end

        local cols = self:getColumnWidths(inner_scroll_w)
        local tbl_hdr = self:buildTableHeader(inner_scroll_w, cols)
        top_blocks[#top_blocks + 1] = tbl_hdr
        fixed_top_h = fixed_top_h + tbl_hdr:getSize().h
        scroll_h = math.max(Screen:scaleBySize(140), screen_h - pad_v * 2 - fixed_top_h - footer_total_h)

        -- Build Stock Rows according to Peer Display Mode (Mode 1: indent vs Mode 2: grouped)
        local page = self:getActivePage()
        local items = (page and page.items) or {}
        local peer_mode = self:getPeerDisplayMode()
        local rows_group = VerticalGroup:new{ align = "left" }
        local cur_y = 0

        local prev_screen_map = {}
        if self._drag_code or self._picked_code then
            for _, r in ipairs(self._rendered_rows or {}) do
                if r.code and r.screen_y and r.screen_h then
                    prev_screen_map[r.code] = { y = r.screen_y, h = r.screen_h }
                end
            end
        end
        self._rendered_rows = {}
        self._pan_drag_code = nil
        self._pan_drag_start_pos = nil
        self._pan_drag_last_pos = nil

        local function appendRow(it, indent_foreign)
            local a = alerts[it.code]
            local has_a = (a ~= nil and (a.pct_threshold ~= nil or a.target_price ~= nil))
            local row_w = self:buildStockRowWidget(it, self.quotes[it.code], inner_scroll_w, cols, has_a, indent_foreign)
            local rh = row_w:getSize().h
            local prev_sc = prev_screen_map[it.code]
            local meta = {
                code = it.code,
                is_global = (it.ex == "global" or it.is_global == true),
                y_offset = cur_y,
                h = rh,
                screen_y = prev_sc and prev_sc.y or nil,
                screen_h = prev_sc and prev_sc.h or nil,
            }
            self._rendered_rows[#self._rendered_rows + 1] = meta
            rows_group[#rows_group + 1] = RowMeasureWrapper:new{
                content = row_w,
                row_meta = meta,
            }
            cur_y = cur_y + rh
        end

        if #items == 0 then
            -- Fig11: Fill empty page content area with light gray background
            rows_group[#rows_group + 1] = FrameContainer:new{
                width = inner_scroll_w,
                height = scroll_h,
                bordersize = 0,
                margin = 0,
                padding = 0,
                background = Blitbuffer.COLOR_GRAY_E,
                CenterContainer:new{
                    dimen = Geom:new{ w = inner_scroll_w, h = scroll_h },
                    TextWidget:new{
                        text = string.format("「%s」尚無自選股，請點上方鉛筆圖示新增台股或點「國際同業」勾選。", page and page.name or ""),
                        face = Font:getFace("cfont", 15),
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                        max_width = inner_scroll_w - Screen:scaleBySize(24),
                    },
                },
            }
        elseif peer_mode == "indent" then
            -- Mode 1: Unified ordered list; foreign stocks shifted right, no divider banner
            for _, it in ipairs(items) do
                appendRow(it, true)
            end
        else
            -- Mode 2 (v1.3.0 style): All TW stocks on top, divider banner, then all Global peers below
            local tw_list, gl_list = {}, {}
            for _, it in ipairs(items) do
                if it.ex == "global" or it.is_global then
                    gl_list[#gl_list + 1] = it
                else
                    tw_list[#tw_list + 1] = it
                end
            end
            for _, it in ipairs(tw_list) do
                appendRow(it, false)
            end
            if #gl_list > 0 then
                local gap_span = VerticalSpan:new{ width = Screen:scaleBySize(6) }
                local div_w = self:buildPeerDivider(inner_scroll_w, #gl_list)
                rows_group[#rows_group + 1] = gap_span
                rows_group[#rows_group + 1] = div_w
                cur_y = cur_y + Screen:scaleBySize(6) + div_w:getSize().h
                for _, it in ipairs(gl_list) do
                    appendRow(it, false)
                end
            end
        end

        scroll_body = rows_group
    end

    -- 5. Scrollable Content Area
    self._scroll_top_y = pad_v + fixed_top_h
    self._scroll_h = scroll_h
    self.scroll_container = ScrollableContainer:new{
        dimen = Geom:new{ w = content_w, h = scroll_h },
        show_parent = self,
        scroll_body,
    }
    self.cropping_widget = self.scroll_container

    top_blocks[#top_blocks + 1] = self.scroll_container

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
        VerticalGroup:new(top_blocks),
    }
end

function StockViewer:rebuildAndRepaint(refresh_mode)
    local saved_offset = nil
    if self.scroll_container and self.scroll_container.getScrolledOffset then
        saved_offset = self.scroll_container:getScrolledOffset()
    end
    self:buildUI()
    if saved_offset and self.scroll_container and self.scroll_container.setScrolledOffset then
        self.scroll_container:setScrolledOffset(saved_offset)
    end
    UIManager:setDirty(self, refresh_mode or "ui")
end

function StockViewer:onScreenResize()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self:rebuildAndRepaint("ui")
    return false
end

function StockViewer:onClose()
    if self.edit_mode then
        self:commitAndExitStockEditMode(true)
    end
    if self.index_edit_mode then
        self.index_edit_mode = false
    end
    local function doClose()
        self._closed = true
        UIManager:unschedule(self._scheduled_refresh)
        self:cancelActiveFetch()
        self:syncStandbyState()
        UIManager:close(self)
    end
    if self.plugin and self.plugin.confirmLeaveIfUnexported then
        self.plugin:confirmLeaveIfUnexported(doClose)
        return true
    end
    doClose()
    return true
end

function StockViewer:onCloseWidget()
    self._closed = true
    UIManager:unschedule(self._scheduled_refresh)
    self:cancelActiveFetch()
    self:syncStandbyState()
    if self.plugin and self.plugin.saveQuoteCache and (next(self.indices) or next(self.quotes)) then
        pcall(self.plugin.saveQuoteCache, self.plugin, self.indices, self.quotes, self.data_time, true)
    end
    if self.scroll_container and self.scroll_container.onCloseWidget then
        self.scroll_container:onCloseWidget()
    end
    if self[1] and self[1].free then
        pcall(self[1].free, self[1])
    end
    if MiniChartWidget and MiniChartWidget.clearCache then
        MiniChartWidget.clearCache()
    end
    UIManager:setDirty(nil, "ui")
end

return StockViewer
