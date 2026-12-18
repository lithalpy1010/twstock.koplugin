--[[--
股市看盤168 — Multi-Market Stock & Index Viewer Plugin for KOReader (v2.8.0).

Menu entry: Tools -> More tools -> 股市看盤168
Dispatcher action: "twstock_open" (can be bound to any KOReader gesture)
Settings file: <KOReader settings dir>/twstock.lua
Unified backup file (default): /.settings/stock168_backup.json
--]]

local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local ExcelCodec = require("excel_codec")
local GlobalCatalog = require("global_catalog")
local TwseApi = require("twse_api")
local StockViewer = require("stock_viewer")

local TwStock = WidgetContainer:extend{
    name = "twstock",
    is_doc_only = false,
}

TwStock.NUM_PAGES = 8
TwStock.DEFAULT_BACKUP_PATH = "/.settings/stock168_backup.json"
TwStock.DEFAULT_EXCEL_PATH = "/.settings/stock168_backup.xlsx"
TwStock.DEFAULT_NEWS_SOURCES_PATH = "/.settings/stock168_news_sources.json"
TwStock.DEFAULT_NEWS_EXCEL_PATH = "/.settings/stock168_news_sources.xlsx"

local function copyItem(item)
    if type(item) ~= "table" or not item.code then return nil end
    local is_gl = (item.ex == "global" or item.is_global == true)
    return {
        code = item.code,
        ex = is_gl and "global" or (item.ex or ""),
        name = item.name or item.code,
        region = item.region,
        currency = item.currency,
        decimals = item.decimals,
        is_global = is_gl or nil,
    }
end

local function deepCopyItems(list)
    local out = {}
    for _, it in ipairs(list or {}) do
        local c = copyItem(it)
        if c then out[#out + 1] = c end
    end
    return out
end

local function copyStringList(list)
    local copy = {}
    for _, v in ipairs(list or {}) do
        copy[#copy + 1] = v
    end
    return copy
end

local function defaultPageName(i)
    return "頁面 " .. tostring(i)
end

--- Ensure parent directory exists for a file path (handles both absolute & relative paths on Kindle/Android).
local function ensureParentDir(full_path)
    local dir = full_path:match("^(.+)/[^/]+$")
    if not dir or dir == "" or dir == "." then return end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and lfs.mkdir then
        local is_abs = (dir:sub(1, 1) == "/")
        local cur = is_abs and "" or nil
        for part in dir:gmatch("[^/]+") do
            if cur == nil then
                cur = part
            else
                cur = cur .. "/" .. part
            end
            if cur ~= "" and cur ~= "." and cur ~= ".." then
                pcall(lfs.mkdir, cur)
            end
        end
        if lfs.attributes and lfs.attributes(dir, "mode") == "directory" then
            return
        end
    end
    local safe_dir = dir:gsub("'", "'\\''")
    pcall(os.execute, "mkdir -p '" .. safe_dir .. "'")
end

function TwStock:init()
    self.settings_path = DataStorage:getSettingsDir() .. "/twstock.lua"
    self.settings = LuaSettings:open(self.settings_path)
    self:ensurePagesMigrated()
    -- Apply persisted custom index catalog & trading hours overrides
    local saved_indices = self.settings:readSetting("custom_indices")
    if type(saved_indices) == "table" and #saved_indices > 0 then
        GlobalCatalog.setCustomIndices(saved_indices)
    end
    local saved_hours = self.settings:readSetting("custom_market_hours")
    if type(saved_hours) == "table" then
        TwseApi.setCustomMarketHours(saved_hours)
    end
    self:loadPersistedNewsSources()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function TwStock:onDispatcherRegisterActions()
    Dispatcher:registerAction("twstock_open", {
        category = "none",
        event = "OpenTwStock",
        title = _("股市看盤168"),
        general = true,
    })
end

--- Ensure 8 customizable stock pages exist, migrating legacy watchlist + global_peers into Page 1.
function TwStock:ensurePagesMigrated()
    local pages = self.settings:readSetting("pages")
    local dirty = false

    if type(pages) ~= "table" or #pages == 0 then
        pages = {}
        local legacy_tw = self.settings:readSetting("watchlist")
        local legacy_gl = self.settings:readSetting("global_peers")
        local p1_items = {}
        if type(legacy_tw) == "table" then
            for _, it in ipairs(legacy_tw) do
                local c = copyItem(it)
                if c then p1_items[#p1_items + 1] = c end
            end
        else
            p1_items = deepCopyItems(TwseApi.DEFAULT_WATCHLIST)
        end
        if type(legacy_gl) == "table" then
            for _, it in ipairs(legacy_gl) do
                local c = copyItem(it)
                if c then
                    c.ex = "global"
                    c.is_global = true
                    p1_items[#p1_items + 1] = c
                end
            end
        end
        pages[1] = { name = defaultPageName(1), items = p1_items }
        for i = 2, self.NUM_PAGES do
            pages[i] = { name = defaultPageName(i), items = {} }
        end
        dirty = true
    else
        for i = 1, self.NUM_PAGES do
            if type(pages[i]) ~= "table" then
                pages[i] = { name = defaultPageName(i), items = {} }
                dirty = true
            else
                if type(pages[i].name) ~= "string" or pages[i].name == "" then
                    pages[i].name = defaultPageName(i)
                    dirty = true
                end
                if type(pages[i].items) ~= "table" then
                    pages[i].items = {}
                    dirty = true
                end
            end
        end
    end

    if dirty then
        self.settings:saveSetting("pages", pages)
        self.settings:flush()
    end
    return pages
end

function TwStock:getPages()
    return self:ensurePagesMigrated()
end

function TwStock:savePages(pages)
    self.settings:saveSetting("pages", pages)
    self.settings:flush()
end

function TwStock:getActivePageIndex()
    local idx = tonumber(self.settings:readSetting("active_page")) or 1
    if idx < 1 or idx > self.NUM_PAGES then idx = 1 end
    return idx
end

function TwStock:setActivePageIndex(idx)
    idx = tonumber(idx) or 1
    if idx < 1 then idx = 1 elseif idx > self.NUM_PAGES then idx = self.NUM_PAGES end
    self.settings:saveSetting("active_page", idx)
    self.settings:flush()
end

function TwStock:getActivePage()
    local pages = self:getPages()
    return pages[self:getActivePageIndex()]
end

function TwStock:renamePage(idx, new_name)
    local pages = self:getPages()
    if idx >= 1 and idx <= self.NUM_PAGES and type(new_name) == "string" then
        local trimmed = new_name:gsub("^%s+", ""):gsub("%s+$", "")
        if trimmed ~= "" then
            pages[idx].name = trimmed
            self:savePages(pages)
            return true
        end
    end
    return false
end

function TwStock:getWatchlist()
    local page = self:getActivePage()
    local out = {}
    for _, it in ipairs(page and page.items or {}) do
        if it.ex ~= "global" and not it.is_global then
            out[#out + 1] = it
        end
    end
    return out
end

function TwStock:getGlobalPeers()
    local page = self:getActivePage()
    local out = {}
    for _, it in ipairs(page and page.items or {}) do
        if it.ex == "global" or it.is_global then
            out[#out + 1] = it
        end
    end
    return out
end

function TwStock:updateActivePageGlobalPeers(new_peers)
    local pages = self:getPages()
    local idx = self:getActivePageIndex()
    local items = pages[idx].items or {}

    local want_map = {}
    for _, p in ipairs(new_peers or {}) do
        if p.code then want_map[p.code] = p end
    end

    local next_items = {}
    local seen_gl = {}
    for _, it in ipairs(items) do
        if it.ex == "global" or it.is_global then
            if want_map[it.code] and not seen_gl[it.code] then
                seen_gl[it.code] = true
                next_items[#next_items + 1] = copyItem(want_map[it.code])
            end
        else
            next_items[#next_items + 1] = it
        end
    end
    for _, p in ipairs(new_peers or {}) do
        if p.code and not seen_gl[p.code] then
            seen_gl[p.code] = true
            local c = copyItem(p)
            if c then
                c.ex = "global"
                c.is_global = true
                next_items[#next_items + 1] = c
            end
        end
    end

    pages[idx].items = next_items
    self:savePages(pages)
end

function TwStock:getPeerDisplayMode()
    local m = self.settings:readSetting("peer_display_mode")
    if m ~= "indent" and m ~= "grouped" then
        return "indent"
    end
    return m
end

function TwStock:setPeerDisplayMode(mode)
    if mode ~= "indent" and mode ~= "grouped" then return end
    self.settings:saveSetting("peer_display_mode", mode)
    self.settings:flush()
    if self._viewer and not self._viewer._closed then
        self._viewer:rebuildAndRepaint("ui")
    end
end

function TwStock:getViewMode()
    local m = self.settings:readSetting("view_mode")
    if m ~= "indices" and m ~= "stocks" then
        return "indices"
    end
    return m
end

function TwStock:setViewMode(mode)
    if mode ~= "indices" and mode ~= "stocks" then return end
    self.settings:saveSetting("view_mode", mode)
    self.settings:flush()
end

function TwStock:getSelectedIndices()
    local saved = self.settings:readSetting("selected_indices")
    if type(saved) ~= "table" or #saved == 0 then
        saved = copyStringList(GlobalCatalog.DEFAULT_SELECTED_INDICES)
        self.settings:saveSetting("selected_indices", saved)
        self.settings:flush()
    end
    return saved
end

function TwStock:saveSelectedIndices(codes)
    self.settings:saveSetting("selected_indices", codes)
    self.settings:flush()
end

function TwStock:getAlerts()
    local alerts = self.settings:readSetting("alerts")
    if type(alerts) ~= "table" then
        alerts = {}
        self.settings:saveSetting("alerts", alerts)
    end
    return alerts
end

function TwStock:saveAlerts(alerts)
    self.settings:saveSetting("alerts", alerts)
    self.settings:flush()
end

function TwStock:isKeepAwake()
    return self.settings:nilOrTrue("keep_awake")
end

function TwStock:setKeepAwake(enabled)
    self.settings:saveSetting("keep_awake", enabled == true)
    self.settings:flush()
end

--- Configured refresh interval in seconds: 10 (default), 30, 60, or 0 (manual only).
-- Migrates legacy "auto" setting seamlessly to 10.
function TwStock:getRefreshMode()
    local m = self.settings:readSetting("refresh_mode")
    if m == nil or m == "auto" then
        return 10
    end
    local sec = tonumber(m)
    if sec == 0 or sec == 10 or sec == 30 or sec == 60 then
        return sec
    end
    return 10
end

function TwStock:setRefreshMode(sec)
    self.settings:saveSetting("refresh_mode", tonumber(sec) or 0)
    self.settings:flush()
    if self._viewer and not self._viewer._closed then
        self._viewer:scheduleNextRefresh()
        self._viewer:rebuildAndRepaint("ui")
    end
end

--- Return configured refresh interval in seconds (0 = manual only).
-- Note: StockViewer applies this interval ONLY for entries whose home country market is open.
function TwStock:getEffectiveRefreshInterval()
    return self:getRefreshMode()
end

function TwStock:getFullRefreshEvery()
    local n = tonumber(self.settings:readSetting("full_refresh_every"))
    if not n or n < 0 then
        return 20
    end
    return n
end

function TwStock:setFullRefreshEvery(n)
    self.settings:saveSetting("full_refresh_every", n)
    self.settings:flush()
end

--- Return user-editable global peer categories & stocks (initialized from GlobalCatalog.SECTORS).
function TwStock:getCustomCatalogSectors()
    local saved = self.settings:readSetting("custom_sectors")
    if type(saved) ~= "table" or #saved == 0 then
        saved = GlobalCatalog.cloneSectors()
        self.settings:saveSetting("custom_sectors", saved)
        self.settings:flush()
    end
    return saved
end

function TwStock:saveCustomCatalogSectors(sectors)
    if type(sectors) ~= "table" or #sectors == 0 then return end
    self.settings:saveSetting("custom_sectors", GlobalCatalog.cloneSectors(sectors))
    self.settings:flush()
end

--------------------------------------------------------------------------------
-- Customizable Stock Table Display Settings (Font Sizes, Column Widths, Row Height)
--------------------------------------------------------------------------------

TwStock.DEFAULT_STOCK_DISPLAY = {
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

local STOCK_DISPLAY_BOUNDS = {
    font_name = { 10, 26 },
    font_code = { 8, 22 },
    font_price = { 10, 26 },
    font_change = { 10, 24 },
    font_pct = { 10, 24 },
    font_vol = { 9, 22 },
    w_name = { 15, 65 },
    w_price = { 8, 40 },
    w_change = { 8, 35 },
    w_pct = { 8, 35 },
    w_vol = { 8, 40 },
    row_height = { 34, 90 },
}

local function clampDisplayValue(key, val)
    local def = TwStock.DEFAULT_STOCK_DISPLAY[key]
    local n = tonumber(val)
    if not n then return def end
    n = math.floor(n + 0.5)
    local b = STOCK_DISPLAY_BOUNDS[key]
    if b then
        if n < b[1] then n = b[1] end
        if n > b[2] then n = b[2] end
    end
    return n
end

function TwStock:getStockDisplayConfig()
    local saved = self.settings:readSetting("stock_display")
    local cfg = {}
    for k, def_v in pairs(TwStock.DEFAULT_STOCK_DISPLAY) do
        cfg[k] = clampDisplayValue(k, (type(saved) == "table") and saved[k] or def_v)
    end
    return cfg
end

function TwStock:saveStockDisplayConfig(cfg)
    if type(cfg) ~= "table" then return end
    local clean = {}
    for k, def_v in pairs(TwStock.DEFAULT_STOCK_DISPLAY) do
        clean[k] = clampDisplayValue(k, cfg[k] ~= nil and cfg[k] or def_v)
    end
    self.settings:saveSetting("stock_display", clean)
    self.settings:flush()
    -- Pre-"開啟" menu display settings save immediately on the spot without triggering exit export prompt
    if not self:hasUnexportedChanges() then
        pcall(self.exportSettingsToFile, self, self:getBackupPath())
    end
    if self._viewer and not self._viewer._closed then
        self._viewer._last_view_fp = nil
        self._viewer:rebuildAndRepaint("ui")
    end
end

function TwStock:setStockDisplayField(key, val)
    if TwStock.DEFAULT_STOCK_DISPLAY[key] == nil then return end
    local cfg = self:getStockDisplayConfig()
    cfg[key] = clampDisplayValue(key, val)
    self:saveStockDisplayConfig(cfg)
end

function TwStock:resetStockDisplayConfig()
    local clean = {}
    for k, v in pairs(TwStock.DEFAULT_STOCK_DISPLAY) do
        clean[k] = v
    end
    self.settings:saveSetting("stock_display", clean)
    self.settings:flush()
    if not self:hasUnexportedChanges() then
        pcall(self.exportSettingsToFile, self, self:getBackupPath())
    end
    if self._viewer and not self._viewer._closed then
        self._viewer._last_view_fp = nil
        self._viewer:rebuildAndRepaint("ui")
    end
end

function TwStock:getNormalizedColumnPercents()
    local cfg = self:getStockDisplayConfig()
    local tot = cfg.w_name + cfg.w_price + cfg.w_change + cfg.w_pct + cfg.w_vol
    if tot <= 0 then tot = 100 end
    local pn = math.floor(cfg.w_name * 100 / tot + 0.5)
    local pp = math.floor(cfg.w_price * 100 / tot + 0.5)
    local pc = math.floor(cfg.w_change * 100 / tot + 0.5)
    local ppct = math.floor(cfg.w_pct * 100 / tot + 0.5)
    local pv = math.max(1, 100 - pn - pp - pc - ppct)
    return {
        w_name = pn,
        w_price = pp,
        w_change = pc,
        w_pct = ppct,
        w_vol = pv,
    }
end

function TwStock:openDisplaySpinDialog(key, title_txt, info_txt, step_v, unit_str, touchmenu_instance)
    local cfg = self:getStockDisplayConfig()
    local cur_val = cfg[key] or TwStock.DEFAULT_STOCK_DISPLAY[key]
    local def_val = TwStock.DEFAULT_STOCK_DISPLAY[key]
    local b = STOCK_DISPLAY_BOUNDS[key] or { 8, 90 }
    local min_v, max_v = b[1], b[2]
    local step = step_v or 1

    local ok_sw, SpinWidget = pcall(require, "ui/widget/spinwidget")
    if ok_sw and SpinWidget then
        local spin = SpinWidget:new{
            value = cur_val,
            value_min = min_v,
            value_max = max_v,
            value_step = step,
            value_hold_step = step * 5,
            default_value = def_val,
            unit = unit_str or "",
            title_text = title_txt,
            info_text = info_txt,
            callback = function(s)
                self:setStockDisplayField(key, s.value)
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
        }
        UIManager:show(spin)
        return
    end

    -- Fallback when SpinWidget is unavailable
    local dialog
    dialog = InputDialog:new{
        title = title_txt,
        description = string.format("%s（範圍 %d～%d，預設 %d）", info_txt or "", min_v, max_v, def_val),
        input = tostring(cur_val),
        input_type = "number",
        buttons = {
            {
                { text = "關閉", id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = "儲存",
                    is_enter_default = true,
                    callback = function()
                        local nv = tonumber(dialog:getInputText())
                        if not nv then return end
                        UIManager:close(dialog)
                        self:setStockDisplayField(key, nv)
                        if touchmenu_instance and touchmenu_instance.updateItems then
                            touchmenu_instance:updateItems()
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--------------------------------------------------------------------------------
-- Unexported-Change Tracking & Confirmation Prompt (Fig22 / Fig23)
--------------------------------------------------------------------------------

function TwStock:markSettingsModified()
    self._unexported_changes = true
end

function TwStock:clearUnexportedChanges()
    self._unexported_changes = false
end

function TwStock:hasUnexportedChanges()
    return self._unexported_changes == true
end

--- If pages or custom categories were modified without running 匯出設定, prompt user before leaving.
function TwStock:confirmLeaveIfUnexported(on_proceed_leave)
    if not self:hasUnexportedChanges() then
        if on_proceed_leave then on_proceed_leave() end
        return
    end
    local ok_bd, ButtonDialog = pcall(require, "ui/widget/buttondialog")
    if ok_bd and ButtonDialog then
        local dlg
        dlg = ButtonDialog:new{
            title = "設定內容已有變動，尚未執行「匯出設定」，請確認：",
            buttons = {
                {
                    {
                        text = "立即匯出設定",
                        callback = function()
                            UIManager:close(dlg)
                            local target_path = self:getBackupPath()
                            local ok, res = self:exportSettingsToFile(target_path)
                            if ok then
                                if on_proceed_leave then
                                    on_proceed_leave()
                                end
                                UIManager:show(InfoMessage:new{
                                    text = "已匯出設定至：" .. tostring(res or target_path),
                                    timeout = 1.8,
                                })
                            else
                                UIManager:show(InfoMessage:new{
                                    text = "匯出設定失敗：" .. tostring(res or "請確認路徑權限"),
                                    timeout = 3,
                                })
                            end
                        end,
                    },
                },
                {
                    {
                        text = "不匯出並離開",
                        callback = function()
                            UIManager:close(dlg)
                            self:clearUnexportedChanges()
                            if on_proceed_leave then on_proceed_leave() end
                        end,
                    },
                    {
                        text = "取消",
                        callback = function()
                            UIManager:close(dlg)
                        end,
                    },
                },
            },
        }
        UIManager:show(dlg)
        UIManager:setDirty(dlg, "ui")
    else
        -- Fallback when ButtonDialog is unavailable
        self:clearUnexportedChanges()
        if on_proceed_leave then on_proceed_leave() end
    end
end

--------------------------------------------------------------------------------
-- Unified Single-Path Settings Backup & Restore (default: /.settings/stock168_backup.json)
--------------------------------------------------------------------------------

local function getLfsModule()
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and type(lfs) == "table" then return lfs end
    local ok_std, std_lfs = pcall(require, "lfs")
    if ok_std and type(std_lfs) == "table" then return std_lfs end
    return nil
end

local function isExistingDirectory(fs_path)
    if type(fs_path) ~= "string" or fs_path == "" then return false end
    local lfs = getLfsModule()
    if lfs and lfs.attributes then
        local ok_a, mode = pcall(lfs.attributes, fs_path, "mode")
        return ok_a and mode == "directory"
    end
    return false
end

function TwStock:getBackupPath()
    local p = self.settings:readSetting("backup_path")
    if type(p) ~= "string" or p == "" then
        return self.DEFAULT_BACKUP_PATH
    end
    return p
end

function TwStock:setBackupPath(new_path)
    if type(new_path) ~= "string" then return false end
    local trimmed = new_path:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" then
        trimmed = self.DEFAULT_BACKUP_PATH
    end
    local prev = self:getBackupPath()
    self.settings:saveSetting("backup_path", trimmed)
    if trimmed ~= prev then
        -- Keep default .xlsx filename stem synced with the updated .json backup path
        self.settings:delSetting("excel_template_path")
    end
    self.settings:flush()
    return true
end

function TwStock:getDataDir()
    local data_dir
    if DataStorage.getFullDataDir then
        data_dir = DataStorage:getFullDataDir()
    elseif DataStorage.getDataDir then
        data_dir = DataStorage:getDataDir()
    else
        local sdir = DataStorage:getSettingsDir()
        data_dir = sdir:match("^(.+)/settings$") or sdir
    end
    if data_dir == "." or data_dir == "./" then
        local lfs = getLfsModule()
        if lfs and lfs.currentdir then
            local ok_c, cwd = pcall(lfs.currentdir)
            if ok_c and type(cwd) == "string" and cwd ~= "" then
                data_dir = cwd
            end
        end
    end
    return (data_dir or "."):gsub("/+$", "")
end

--- Resolve user-configured backup path to an actual writable filesystem path on Kindle/Android.
-- Shorthand "/.settings/..." or ".settings/..." maps under KOReader's data dir (e.g. /mnt/us/koreader/.settings/...).
function TwStock:resolveBackupPath(raw_path)
    local p = (type(raw_path) == "string" and raw_path ~= "") and raw_path or self:getBackupPath()
    if p == "/.settings" or p == "/.settings/" or p == ".settings" or p == ".settings/" then
        return self:getDataDir() .. "/.settings"
    end
    local rel = p:match("^/%.settings/(.+)$") or p:match("^%.settings/(.+)$")
    if rel then
        return self:getDataDir() .. "/.settings/" .. rel
    end
    return p
end

--- Convert a real path under <KOReader data dir>/.settings back to shorthand "/.settings/..." for cleaner UI display.
function TwStock:shortenDisplayPath(fs_path)
    if type(fs_path) ~= "string" or fs_path == "" then return fs_path end
    local settings_root = self:getDataDir() .. "/.settings"
    if fs_path == settings_root or fs_path == (settings_root .. "/") then
        return "/.settings"
    end
    local prefix = settings_root .. "/"
    if fs_path:sub(1, #prefix) == prefix then
        return "/.settings/" .. fs_path:sub(#prefix + 1)
    end
    return fs_path
end

--- Derive default `.xlsx` filename matching the `.json` backup file's stem (e.g. stock168_backup.json -> stock168_backup.xlsx).
function TwStock:getDefaultXlsxFilename()
    local bp = self:getBackupPath()
    local base = bp:match("([^/]+)$") or "stock168_backup.json"
    local stem = base:gsub("%.[Jj][Ss][Oo][Nn]$", "")
    if stem == "" then stem = "stock168_backup" end
    return stem .. ".xlsx"
end

function TwStock:getDefaultXlsxDir()
    local bp = self:getBackupPath()
    local dir = bp:match("^(.+)/[^/]+$")
    if type(dir) == "string" and dir ~= "" then
        return dir
    end
    return "/.settings"
end

function TwStock:getExcelTemplatePath()
    local p = self.settings:readSetting("excel_template_path")
    if type(p) == "string" and p ~= "" then
        -- Migrate legacy .xls saved paths cleanly to .xlsx
        if p:lower():match("%.xls$") then
            local migrated = p:sub(1, -5) .. ".xlsx"
            self.settings:saveSetting("excel_template_path", migrated)
            self.settings:flush()
            return migrated
        end
        return p
    end
    return self:getDefaultXlsxDir() .. "/" .. self:getDefaultXlsxFilename()
end

function TwStock:setExcelTemplatePath(new_path)
    if type(new_path) ~= "string" then return false end
    local trimmed = new_path:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" then
        self.settings:delSetting("excel_template_path")
    else
        self.settings:saveSetting("excel_template_path", trimmed)
    end
    self.settings:flush()
    return true
end

--- Normalize user-entered or file-manager-picked save path for `.xlsx` export.
-- If blank or a directory (no filename entered), defaults filename to match `.json` stem (e.g. stock168_backup.xlsx).
function TwStock:normalizeExcelSavePath(raw_input)
    local trimmed = (type(raw_input) == "string") and raw_input:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local default_name = self:getDefaultXlsxFilename()
    local default_dir = self:getDefaultXlsxDir()
    if trimmed == "" then
        return default_dir .. "/" .. default_name
    end

    trimmed = self:shortenDisplayPath(trimmed)

    -- Trailing slash explicitly indicates a directory without a filename
    if trimmed:sub(-1) == "/" then
        local dir = trimmed:gsub("/+$", "")
        if dir == "" then dir = "/" end
        return (dir == "/" and "" or dir) .. "/" .. default_name
    end

    -- Check if the path points to an existing directory (e.g. chosen via KOReader file manager)
    local resolved = self:resolveBackupPath(trimmed)
    if isExistingDirectory(resolved) then
        local dir = trimmed:gsub("/+$", "")
        if dir == "" then dir = "/" end
        return (dir == "/" and "" or dir) .. "/" .. default_name
    end

    -- Bare filename without directory separator -> place alongside .json backup directory
    if not trimmed:find("/", 1, true) then
        trimmed = default_dir .. "/" .. trimmed
    end

    -- Guarantee `.xlsx` extension
    local low = trimmed:lower()
    if low:match("%.xls$") then
        trimmed = trimmed:sub(1, -5) .. ".xlsx"
    elseif not low:match("%.xlsx$") then
        trimmed = trimmed .. ".xlsx"
    end
    return trimmed
end

--- Determine an existing starting directory for KOReader's built-in PathChooser file manager.
function TwStock:getBrowserStartDir(current_path)
    local candidates = {}
    if type(current_path) == "string" and current_path ~= "" then
        local res = self:resolveBackupPath(current_path)
        candidates[#candidates + 1] = res
        local parent = res:match("^(.+)/[^/]+$")
        if parent and parent ~= "" then
            candidates[#candidates + 1] = parent
        end
    end
    local bp_fs = self:resolveBackupPath(self:getBackupPath())
    ensureParentDir(bp_fs)
    local bp_dir = bp_fs:match("^(.+)/[^/]+$")
    if bp_dir and bp_dir ~= "" then
        candidates[#candidates + 1] = bp_dir
    end
    candidates[#candidates + 1] = self:getDataDir()
    candidates[#candidates + 1] = "/mnt/us"
    candidates[#candidates + 1] = "/sdcard"
    candidates[#candidates + 1] = "/"

    for _, dir in ipairs(candidates) do
        if isExistingDirectory(dir) then
            return dir
        end
    end
    return "/"
end

--- Open KOReader's built-in file manager (PathChooser) to pick a folder or `.xlsx`/`.json` file.
-- Supports both single-tap and long-press on selectable files and current folder (".").
function TwStock:openFileManagerChooser(opts, on_picked, on_cancelled)
    opts = opts or {}
    local ok_pc, PathChooser = pcall(require, "ui/widget/pathchooser")
    if not ok_pc or not PathChooser then
        UIManager:show(InfoMessage:new{
            text = "無法開啟 KOReader 內建檔案管理員（缺少 PathChooser 模組）。",
            timeout = 3,
        })
        if on_cancelled then on_cancelled() end
        return
    end

    local start_dir = self:getBrowserStartDir(opts.start_path)
    local confirmed = false
    local chooser
    chooser = PathChooser:new{
        title = opts.title or "選擇路徑或檔案",
        path = start_dir,
        select_directory = opts.select_directory == true,
        select_file = opts.select_file == true,
        show_files = (opts.show_files ~= false),
        show_hidden = true,
        file_filter = opts.file_filter,
        onConfirm = function(picked_path)
            confirmed = true
            if on_picked then
                UIManager:nextTick(function()
                    on_picked(picked_path)
                end)
            end
        end,
    }

    -- Enhance touch usability: tapping a selectable file or "." opens the confirm dialog directly (long-press also works)
    local orig_select = chooser.onMenuSelect
    chooser.onMenuSelect = function(pc, item)
        if item and type(item.path) == "string" then
            if item.path:sub(-2, -1) == "/." and pc.select_directory then
                return pc:onMenuHold(item)
            end
            if pc.select_file and not isExistingDirectory(item.path) then
                local lfs = getLfsModule()
                if lfs and lfs.attributes then
                    local ok_a, mode = pcall(lfs.attributes, item.path, "mode")
                    if ok_a and mode == "file" then
                        return pc:onMenuHold(item)
                    end
                end
            end
        end
        return orig_select(pc, item)
    end

    local orig_close = chooser.onClose
    chooser.onClose = function(pc, ...)
        local res = orig_close and orig_close(pc, ...)
        if not confirmed and on_cancelled then
            UIManager:nextTick(function()
                on_cancelled()
            end)
        end
        return res
    end

    UIManager:show(chooser)
end

function TwStock:buildBackupPayload()
    return {
        app = "股市看盤168",
        schema_version = 4,
        exported_at = TwseApi.formatTaiwanClockSec(),
        pages = self:getPages(),
        active_page = self:getActivePageIndex(),
        selected_indices = self:getSelectedIndices(),
        custom_sectors = self:getCustomCatalogSectors(),
        custom_indices = GlobalCatalog.cloneIndices(GlobalCatalog.INDICES),
        custom_market_hours = TwseApi.getCustomMarketHoursMap(),
        custom_news_sources = TwseApi.getNewsSources(),
        alerts = self:getAlerts(),
        peer_display_mode = self:getPeerDisplayMode(),
        stock_display = self:getStockDisplayConfig(),
        refresh_mode = self:getRefreshMode(),
        keep_awake = self:isKeepAwake(),
        full_refresh_every = self:getFullRefreshEvery(),
    }
end

function TwStock:exportSettingsToFile(target_path)
    local display_path = (type(target_path) == "string" and target_path ~= "") and target_path or self:getBackupPath()
    local fs_path = self:resolveBackupPath(display_path)
    ensureParentDir(fs_path)

    local payload = self:buildBackupPayload()
    local encoded, err = TwseApi._encodeJson(payload)
    if not encoded then
        return false, err or "設定序列化失敗"
    end
    local f, ferr = io.open(fs_path, "wb")
    if not f then
        return false, "無法寫入檔案：" .. tostring(ferr)
    end
    f:write(encoded)
    f:close()
    self:clearUnexportedChanges()
    return true, display_path
end

--- Apply a decoded backup payload table to plugin settings and live viewer.
function TwStock:applyBackupPayload(data)
    if type(data) ~= "table" then
        return false, "設定資料無效"
    end

    if type(data.custom_indices) == "table" and #data.custom_indices > 0 then
        GlobalCatalog.setCustomIndices(data.custom_indices)
        self.settings:saveSetting("custom_indices", GlobalCatalog.cloneIndices(GlobalCatalog.INDICES))
    end
    if type(data.custom_market_hours) == "table" then
        TwseApi.setCustomMarketHours(data.custom_market_hours)
        self.settings:saveSetting("custom_market_hours", TwseApi.getCustomMarketHoursMap())
    end
    if type(data.custom_news_sources) == "table" and #data.custom_news_sources > 0 then
        self:saveNewsSourcesToJson(data.custom_news_sources)
    end

    if type(data.pages) == "table" and #data.pages > 0 then
        local restored_pages = {}
        for i = 1, self.NUM_PAGES do
            local src = data.pages[i]
            if type(src) == "table" then
                restored_pages[i] = {
                    name = (type(src.name) == "string" and src.name ~= "") and src.name or defaultPageName(i),
                    items = deepCopyItems(src.items),
                }
            else
                restored_pages[i] = { name = defaultPageName(i), items = {} }
            end
        end
        self:savePages(restored_pages)
    end

    if tonumber(data.active_page) then
        self:setActivePageIndex(tonumber(data.active_page))
    end
    if type(data.selected_indices) == "table" and #data.selected_indices > 0 then
        self:saveSelectedIndices(copyStringList(data.selected_indices))
    end
    if type(data.custom_sectors) == "table" and #data.custom_sectors > 0 then
        self:saveCustomCatalogSectors(data.custom_sectors)
    end
    if type(data.alerts) == "table" then
        self:saveAlerts(data.alerts)
    end
    if data.peer_display_mode == "indent" or data.peer_display_mode == "grouped" then
        self.settings:saveSetting("peer_display_mode", data.peer_display_mode)
    end
    if type(data.stock_display) == "table" then
        local clean_disp = {}
        for k, def_v in pairs(TwStock.DEFAULT_STOCK_DISPLAY) do
            clean_disp[k] = clampDisplayValue(k, data.stock_display[k] ~= nil and data.stock_display[k] or def_v)
        end
        self.settings:saveSetting("stock_display", clean_disp)
    end
    if data.refresh_mode ~= nil then
        local rm = tonumber(data.refresh_mode)
        if rm == 0 or rm == 10 or rm == 30 or rm == 60 then
            self.settings:saveSetting("refresh_mode", rm)
        end
    end
    if data.keep_awake ~= nil then
        self.settings:saveSetting("keep_awake", data.keep_awake == true)
    end
    if tonumber(data.full_refresh_every) then
        self.settings:saveSetting("full_refresh_every", tonumber(data.full_refresh_every))
    end
    self.settings:flush()
    self:clearUnexportedChanges()

    if self._viewer and not self._viewer._closed then
        if self._viewer.syncDraftFromPlugin then
            self._viewer:syncDraftFromPlugin()
        end
        self._viewer:scheduleNextRefresh()
        self._viewer:rebuildAndRepaint("ui")
        self._viewer:refreshQuotes(true)
    end
    return true, nil
end

function TwStock:importSettingsFromFile(source_path)
    local display_path = (type(source_path) == "string" and source_path ~= "") and source_path or self:getBackupPath()
    local fs_path = self:resolveBackupPath(display_path)
    local f, ferr = io.open(fs_path, "rb")
    if not f then
        return false, "找不到設定檔：" .. tostring(display_path) .. "\n(" .. tostring(ferr or "") .. ")"
    end
    local raw = f:read("*a")
    f:close()
    if not raw or raw == "" then
        return false, "設定檔內容為空"
    end
    local data, derr = TwseApi._decodeJson(raw)
    if type(data) ~= "table" then
        return false, derr or "設定檔 JSON 格式無效"
    end

    local ok, aerr = self:applyBackupPayload(data)
    if not ok then
        return false, aerr
    end
    return true, display_path
end

--- Export the system backup JSON (`/.settings/stock168_backup.json`) into a standard OOXML Excel (.xlsx) template.
function TwStock:exportExcelTemplate(target_xlsx_path)
    local backup_display = self:getBackupPath()
    local backup_fs = self:resolveBackupPath(backup_display)
    local payload = nil

    -- Read from existing stock168_backup.json if present; otherwise create it from current settings first.
    local bf = io.open(backup_fs, "rb")
    if bf then
        local raw = bf:read("*a")
        bf:close()
        if raw and raw ~= "" then
            local decoded = TwseApi._decodeJson(raw)
            if type(decoded) == "table" and type(decoded.pages) == "table" then
                payload = decoded
            end
        end
    end
    if not payload then
        local ok_exp, exp_err = self:exportSettingsToFile(backup_display)
        if not ok_exp then
            return false, "建立系統備份檔失敗：" .. tostring(exp_err)
        end
        payload = self:buildBackupPayload()
    end

    local xlsx_display = self:normalizeExcelSavePath(target_xlsx_path)
    local xlsx_fs = self:resolveBackupPath(xlsx_display)
    ensureParentDir(xlsx_fs)

    local xlsx_bytes, enc_err = ExcelCodec.encodeBackupToXlsx(payload)
    if not xlsx_bytes then
        return false, enc_err or "Excel (.xlsx) 範本產生失敗"
    end

    local wf, werr = io.open(xlsx_fs, "wb")
    if not wf then
        return false, "無法寫入 .xlsx 範本：" .. tostring(werr)
    end
    wf:write(xlsx_bytes)
    wf:close()
    return true, xlsx_display
end

--- Validate a user-edited Excel (.xlsx) or JSON (.json) file, convert to stock168_backup.json,
--- automatically overwrite `/.settings/stock168_backup.json`, and restore settings immediately.
function TwStock:importExcelAndReplaceBackup(source_path)
    local display_path = (type(source_path) == "string" and source_path ~= "")
        and source_path or self:getExcelTemplatePath()
    local fs_path = self:resolveBackupPath(display_path)
    local backup_display = self:getBackupPath()
    local backup_fs = self:resolveBackupPath(backup_display)

    -- Allow JSON direct import too if user specifies a .json file
    if display_path:lower():match("%.json$") then
        local ok, res = self:importSettingsFromFile(display_path)
        if not ok then return false, res end
        if fs_path ~= backup_fs then
            self:exportSettingsToFile(backup_display)
        end
        return true, "已匯入並更新：" .. backup_display
    end

    local base_payload = self:buildBackupPayload()
    local payload, err_or_summary = ExcelCodec.importExcelFile(fs_path, base_payload)
    if not payload then
        return false, err_or_summary or "Excel (.xlsx) 格式檢查失敗"
    end

    -- Encode validated payload to JSON and atomically replace /.settings/stock168_backup.json
    local encoded, jerr = TwseApi._encodeJson(payload)
    if not encoded then
        return false, jerr or "JSON 轉換失敗"
    end
    ensureParentDir(backup_fs)
    local wf, werr = io.open(backup_fs, "wb")
    if not wf then
        return false, "無法覆寫系統備份檔 " .. backup_display .. "：" .. tostring(werr)
    end
    wf:write(encoded)
    wf:close()

    local ok_apply, aerr = self:applyBackupPayload(payload)
    if not ok_apply then
        return false, aerr
    end
    return true, string.format("格式檢查通過！已轉換並取代 %s\n（%s）", backup_display, tostring(err_or_summary or ""))
end

--- Open dialog for downloading `.xlsx` Excel template from system backup JSON (Fig32).
function TwStock:openDownloadXlsxTemplateDialog(on_done, initial_path)
    local dialog
    local start_val = (type(initial_path) == "string") and initial_path or self:getExcelTemplatePath()
    dialog = InputDialog:new{
        title = "下載 .xlsx 範本",
        description = "將 " .. self:getBackupPath() .. " 匯出為 .xlsx 範本（未輸入檔名則預設同 .json 主檔名）：",
        input = start_val,
        buttons = {
            {
                {
                    text = "透過檔案管理員選擇路徑／資料夾",
                    callback = function()
                        local cur = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:openFileManagerChooser({
                            title = "選擇儲存資料夾或 .xlsx 檔案",
                            start_path = cur ~= "" and cur or start_val,
                            select_directory = true,
                            select_file = true,
                            show_files = true,
                            file_filter = function(filename)
                                return (filename or ""):lower():match("%.xlsx$") ~= nil
                            end,
                        }, function(picked_path)
                            local chosen = self:normalizeExcelSavePath(picked_path)
                            self:openDownloadXlsxTemplateDialog(on_done, chosen)
                        end, function()
                            self:openDownloadXlsxTemplateDialog(on_done, cur)
                        end)
                    end,
                },
            },
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_done then on_done(false) end
                    end,
                },
                {
                    text = "下載.xlsx範本",
                    is_enter_default = true,
                    callback = function()
                        local p = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        local target = self:normalizeExcelSavePath(p)
                        if p == "" then
                            self:setExcelTemplatePath("")
                        else
                            self:setExcelTemplatePath(target)
                        end
                        local ok, res = self:exportExcelTemplate(target)
                        UIManager:show(InfoMessage:new{
                            text = ok and ("已匯出 .xlsx 範本至：\n" .. res) or ("匯出範本失敗：" .. tostring(res)),
                            timeout = 3.5,
                        })
                        if on_done then on_done(ok) end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Backward-compatible alias
TwStock.openDownloadXlsTemplateDialog = TwStock.openDownloadXlsxTemplateDialog

--- Open dialog for importing modified `.xlsx` or `.json` file -> validate -> overwrite stock168_backup.json (Fig33).
function TwStock:openImportExcelRestoreDialog(on_done, initial_path)
    local dialog
    local start_val = (type(initial_path) == "string") and initial_path or self:getExcelTemplatePath()
    dialog = InputDialog:new{
        title = "匯入還原（Excel／JSON）",
        description = "輸入修改後的 .xlsx 或 .json 檔案路徑，格式檢查通過後將自動轉成並取代 " .. self:getBackupPath() .. "：",
        input = start_val,
        buttons = {
            {
                {
                    text = "透過檔案管理員選擇 .xlsx／.json",
                    callback = function()
                        local cur = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:openFileManagerChooser({
                            title = "選擇 .xlsx 或 .json 檔案",
                            start_path = cur ~= "" and cur or start_val,
                            select_directory = false,
                            select_file = true,
                            show_files = true,
                            file_filter = function(filename)
                                local low = (filename or ""):lower()
                                return low:match("%.xlsx$") ~= nil or low:match("%.json$") ~= nil
                            end,
                        }, function(picked_path)
                            local chosen = self:shortenDisplayPath(picked_path)
                            self:openImportExcelRestoreDialog(on_done, chosen)
                        end, function()
                            self:openImportExcelRestoreDialog(on_done, cur)
                        end)
                    end,
                },
            },
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_done then on_done(false) end
                    end,
                },
                {
                    text = "檢查並匯入還原",
                    is_enter_default = true,
                    callback = function()
                        local p = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        if p ~= "" and p:lower():match("%.xlsx$") then
                            self:setExcelTemplatePath(self:shortenDisplayPath(p))
                        end
                        local ok, res = self:importExcelAndReplaceBackup(p ~= "" and p or self:getExcelTemplatePath())
                        UIManager:show(InfoMessage:new{
                            text = ok and tostring(res) or ("匯入失敗：\n" .. tostring(res)),
                            timeout = 4.5,
                        })
                        if on_done then on_done(ok) end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Open unified backup path dialog: user can keep or edit the single path, and export or import directly.
function TwStock:openBackupPathDialog(initial_action, on_done, initial_path)
    local dialog
    local start_val = (type(initial_path) == "string") and initial_path or self:getBackupPath()
    local button_rows = {}
    if initial_action == "export" then
        button_rows = {
            {
                {
                    text = "透過檔案管理員選擇路徑",
                    callback = function()
                        local cur = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:openFileManagerChooser({
                            title = "選擇備份資料夾或 .json 檔案",
                            start_path = cur ~= "" and cur or start_val,
                            select_directory = true,
                            select_file = true,
                            show_files = true,
                            file_filter = function(filename)
                                return (filename or ""):lower():match("%.json$") ~= nil
                            end,
                        }, function(picked_path)
                            local chosen = self:shortenDisplayPath(picked_path)
                            if isExistingDirectory(self:resolveBackupPath(chosen)) then
                                chosen = chosen:gsub("/+$", "") .. "/stock168_backup.json"
                            end
                            self:openBackupPathDialog(initial_action, on_done, chosen)
                        end, function()
                            self:openBackupPathDialog(initial_action, on_done, cur)
                        end)
                    end,
                },
            },
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_done then on_done(false) end
                    end,
                },
                {
                    text = "匯出備份",
                    is_enter_default = true,
                    callback = function()
                        local p = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if p ~= "" then self:setBackupPath(p) end
                        UIManager:close(dialog)
                        local ok, res = self:exportSettingsToFile(self:getBackupPath())
                        UIManager:show(InfoMessage:new{
                            text = ok and ("已匯出備份至：\n" .. res) or ("匯出失敗：" .. tostring(res)),
                            timeout = 3,
                        })
                        if on_done then on_done(ok) end
                    end,
                },
            },
        }
    elseif initial_action == "import" then
        button_rows = {
            {
                {
                    text = "透過檔案管理員選擇 .xlsx／.json",
                    callback = function()
                        local cur = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:openFileManagerChooser({
                            title = "選擇 .xlsx 或 .json 檔案",
                            start_path = cur ~= "" and cur or start_val,
                            select_directory = false,
                            select_file = true,
                            show_files = true,
                            file_filter = function(filename)
                                local low = (filename or ""):lower()
                                return low:match("%.xlsx$") ~= nil or low:match("%.json$") ~= nil
                            end,
                        }, function(picked_path)
                            local chosen = self:shortenDisplayPath(picked_path)
                            self:openBackupPathDialog(initial_action, on_done, chosen)
                        end, function()
                            self:openBackupPathDialog(initial_action, on_done, cur)
                        end)
                    end,
                },
            },
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_done then on_done(false) end
                    end,
                },
                {
                    text = "匯入還原",
                    is_enter_default = true,
                    callback = function()
                        local p = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        local target = (p ~= "") and p or self:getBackupPath()
                        local ok, res
                        if target:lower():match("%.xlsx$") then
                            ok, res = self:importExcelAndReplaceBackup(target)
                        else
                            if p ~= "" then self:setBackupPath(p) end
                            ok, res = self:importSettingsFromFile(self:getBackupPath())
                            if ok then res = "已從設定檔還原：\n" .. tostring(res) end
                        end
                        UIManager:show(InfoMessage:new{
                            text = ok and tostring(res) or ("匯入失敗：" .. tostring(res)),
                            timeout = 3.5,
                        })
                        if on_done then on_done(ok) end
                    end,
                },
            },
        }
    else
        button_rows = {
            {
                {
                    text = "透過檔案管理員選擇路徑",
                    callback = function()
                        local cur = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:openFileManagerChooser({
                            title = "選擇系統備份資料夾或 .json 檔案",
                            start_path = cur ~= "" and cur or start_val,
                            select_directory = true,
                            select_file = true,
                            show_files = true,
                            file_filter = function(filename)
                                return (filename or ""):lower():match("%.json$") ~= nil
                            end,
                        }, function(picked_path)
                            local chosen = self:shortenDisplayPath(picked_path)
                            if isExistingDirectory(self:resolveBackupPath(chosen)) then
                                chosen = chosen:gsub("/+$", "") .. "/stock168_backup.json"
                            end
                            self:openBackupPathDialog(initial_action, on_done, chosen)
                        end, function()
                            self:openBackupPathDialog(initial_action, on_done, cur)
                        end)
                    end,
                },
            },
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_done then on_done(false) end
                    end,
                },
                {
                    text = "儲存",
                    is_enter_default = true,
                    callback = function()
                        local p = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        self:setBackupPath(p)
                        UIManager:close(dialog)
                        UIManager:show(InfoMessage:new{
                            text = "備份路徑檔名已設定為：\n" .. self:getBackupPath(),
                            timeout = 2.5,
                        })
                        if on_done then on_done(true) end
                    end,
                },
            },
        }
    end

    dialog = InputDialog:new{
        title = "設定備份與還原",
        description = "系統備份檔路徑檔名（預設 /.settings/stock168_backup.json）：",
        input = start_val,
        buttons = button_rows,
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function TwStock:openExportDialog(on_done)
    self:openBackupPathDialog("export", on_done)
end

function TwStock:openImportDialog(on_done)
    self:openBackupPathDialog("import", on_done)
end

--------------------------------------------------------------------------------
-- Dynamic Index Catalog & Global Market Trading Hours Updates (Fig27)
--------------------------------------------------------------------------------

function TwStock:syncExtendedIndices()
    local added = GlobalCatalog.mergeExtendedIndices()
    self.settings:saveSetting("custom_indices", GlobalCatalog.cloneIndices(GlobalCatalog.INDICES))
    self.settings:flush()
    if self._viewer and not self._viewer._closed then
        self._viewer:rebuildAndRepaint("ui")
    end
    return added, #GlobalCatalog.INDICES
end

function TwStock:resetIndicesToDefault()
    GlobalCatalog.setCustomIndices(GlobalCatalog.BASE_INDICES)
    self.settings:delSetting("custom_indices")
    self.settings:flush()
    if self._viewer and not self._viewer._closed then
        self._viewer:rebuildAndRepaint("ui")
    end
end

function TwStock:openAddCustomIndexDialog()
    local dialog
    dialog = InputDialog:new{
        title = "新增自訂大盤指數",
        description = "請輸入 Yahoo 指數／期貨代號與中文名稱（空白分隔）\n範例：NQ=F 那斯達克期貨(夜盤)、ES=F 標普500期貨、^VIX 恐慌指數",
        input = "",
        buttons = {
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = "驗證並加入",
                    is_enter_default = true,
                    callback = function()
                        local raw = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        if raw == "" then return end
                        local code, custom_name = raw:match("^(%S+)%s+(.+)$")
                        if not code then
                            code = raw
                            custom_name = nil
                        end
                        code = code:upper()
                        local q, err = TwseApi.lookupGlobalStock(code, custom_name)
                        if not q then
                            UIManager:show(InfoMessage:new{
                                text = "新增大盤失敗：" .. tostring(err or "查無此代號"),
                                timeout = 3.5,
                            })
                            return
                        end
                        local region, currency, decimals = GlobalCatalog.inferRegionAndCurrency(code)
                        GlobalCatalog.addCustomIndex({
                            code = code,
                            ex = "global",
                            name = (custom_name and custom_name ~= "") and custom_name or q.name or code,
                            region = region,
                            currency = currency,
                            decimals = decimals or 2,
                        })
                        self.settings:saveSetting("custom_indices", GlobalCatalog.cloneIndices(GlobalCatalog.INDICES))
                        -- Also auto-select into 大盤總覽 if not already selected
                        local sel = copyStringList(self:getSelectedIndices())
                        local exists = false
                        for _, c in ipairs(sel) do
                            if c == code then exists = true break end
                        end
                        if not exists then
                            sel[#sel + 1] = code
                            self:saveSelectedIndices(sel)
                        end
                        self.settings:flush()
                        if self._viewer and not self._viewer._closed then
                            self._viewer:rebuildAndRepaint("ui")
                            self._viewer:refreshQuotes(true)
                        end
                        UIManager:show(InfoMessage:new{
                            text = string.format("已加入大盤指數：%s（%s）", custom_name or q.name or code, code),
                            timeout = 3,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function TwStock:openRemoveCustomIndexDialog()
    local dialog
    dialog = InputDialog:new{
        title = "移除自訂大盤指數",
        description = "請輸入要移除的大盤代號（例如 NQ=F、^VIX、^GDAXI）：",
        input = "",
        buttons = {
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = "確認移除",
                    is_enter_default = true,
                    callback = function()
                        local code = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", ""):upper()
                        UIManager:close(dialog)
                        if code == "" then return end
                        local ok = GlobalCatalog.removeCustomIndex(code)
                        if not ok then
                            UIManager:show(InfoMessage:new{
                                text = "找不到大盤代號：" .. code,
                                timeout = 2.5,
                            })
                            return
                        end
                        self.settings:saveSetting("custom_indices", GlobalCatalog.cloneIndices(GlobalCatalog.INDICES))
                        local sel = {}
                        for _, c in ipairs(self:getSelectedIndices()) do
                            if c ~= code then sel[#sel + 1] = c end
                        end
                        if #sel > 0 then self:saveSelectedIndices(sel) end
                        self.settings:flush()
                        if self._viewer and not self._viewer._closed then
                            self._viewer:rebuildAndRepaint("ui")
                        end
                        UIManager:show(InfoMessage:new{
                            text = "已移除大盤指數：" .. code,
                            timeout = 2.5,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function TwStock:updateMarketHoursOverride(market_key, range_str)
    local o_min, c_min = TwseApi.parseHourRange(range_str)
    if not o_min or not c_min then
        return false, "時間格式不正確，請使用 HH:MM-HH:MM（例如 04:00-20:00）"
    end
    local overrides = TwseApi.getCustomMarketHoursMap()
    local crosses = (o_min > c_min)
    overrides[market_key] = {
        open_min = o_min,
        close_min = crosses and ((c_min + 5) % (24 * 60)) or math.min(23 * 60 + 59, c_min + 5),
        session_open = o_min,
        session_close = c_min,
        crosses_midnight = crosses,
    }
    TwseApi.setCustomMarketHours(overrides)
    self.settings:saveSetting("custom_market_hours", TwseApi.getCustomMarketHoursMap())
    self.settings:flush()
    if self._viewer and not self._viewer._closed then
        self._viewer:scheduleNextRefresh()
        self._viewer:rebuildAndRepaint("ui")
    end
    return true, TwseApi.formatHourRange(market_key)
end

function TwStock:syncMarketHoursOnline()
    local res, err = TwseApi.syncMarketHoursFromExchange()
    if not res then
        return false, err
    end
    self.settings:saveSetting("custom_market_hours", res.overrides)
    self.settings:flush()
    if self._viewer and not self._viewer._closed then
        self._viewer:scheduleNextRefresh()
        self._viewer:rebuildAndRepaint("ui")
    end
    return true, res
end

function TwStock:resetMarketHoursToDefault()
    TwseApi.setCustomMarketHours(nil)
    self.settings:delSetting("custom_market_hours")
    self.settings:flush()
    if self._viewer and not self._viewer._closed then
        self._viewer:scheduleNextRefresh()
        self._viewer:rebuildAndRepaint("ui")
    end
end

function TwStock:openEditMarketHoursDialog(market_key, on_updated)
    local cfg = TwseApi.MARKET_HOURS[market_key] or TwseApi.DEFAULT_MARKET_HOURS[market_key]
    if not cfg then return end
    local cur_range = TwseApi.formatHourRange(market_key)
    local dialog
    dialog = InputDialog:new{
        title = "修改交易時間：" .. (cfg.label or market_key),
        description = string.format(
            "請輸入該市場當地時間（%s）之開盤-收盤時間，格式 HH:MM-HH:MM\n（支援跨夜例如 18:00-17:00，或美股延長盤 04:00-20:00）",
            cfg.tz_label or "當地"
        ),
        input = cur_range,
        buttons = {
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = "套用",
                    is_enter_default = true,
                    callback = function()
                        local raw = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        local ok, res = self:updateMarketHoursOverride(market_key, raw)
                        if ok and on_updated then on_updated() end
                        UIManager:show(InfoMessage:new{
                            text = ok and string.format("%s 交易時間已更新為 %s", cfg.label or market_key, res)
                                or ("更新失敗：" .. tostring(res)),
                            timeout = 3,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function TwStock:buildMarketHoursSubMenu()
    local items = {
        {
            text = _("線上同步各國交易時間（交易所即時）"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local ok, res = self:syncMarketHoursOnline()
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
                if ok then
                    UIManager:show(InfoMessage:new{
                        text = string.format("已同步 %d 個市場交易時間：\n%s", res.updated, table.concat(res.lines, "\n")),
                        timeout = 4.5,
                    })
                else
                    UIManager:show(InfoMessage:new{
                        text = "同步失敗：" .. tostring(res),
                        timeout = 3.5,
                    })
                end
            end,
        },
        {
            text = _("美股套用延長盤（04:00-20:00 ET）"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local ok, rng = self:updateMarketHoursOverride("US", "04:00-20:00")
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
                UIManager:show(InfoMessage:new{
                    text = ok and ("美股交易時間已設為延長盤：" .. rng .. " ET") or tostring(rng),
                    timeout = 3,
                })
            end,
        },
        {
            text = _("美股套用夜盤24小時（00:00-23:59 ET）"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local ok, rng = self:updateMarketHoursOverride("US", "00:00-23:59")
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
                UIManager:show(InfoMessage:new{
                    text = ok and ("美股交易時間已設為全時段：" .. rng .. " ET") or tostring(rng),
                    timeout = 3,
                })
            end,
        },
    }
    for _, key in ipairs(TwseApi.MARKET_ORDER) do
        local m_key = key
        items[#items + 1] = {
            text_func = function()
                local cfg = TwseApi.MARKET_HOURS[m_key] or TwseApi.DEFAULT_MARKET_HOURS[m_key]
                return string.format("%s：%s", cfg and cfg.label or m_key, TwseApi.formatHourRange(m_key))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:openEditMarketHoursDialog(m_key, function()
                    if touchmenu_instance and touchmenu_instance.updateItems then
                        touchmenu_instance:updateItems()
                    end
                end)
            end,
        }
    end
    items[#items + 1] = {
        text = _("還原預設交易時間"),
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            self:resetMarketHoursToDefault()
            if touchmenu_instance and touchmenu_instance.updateItems then
                touchmenu_instance:updateItems()
            end
            UIManager:show(InfoMessage:new{
                text = "已還原所有市場為預設交易時間",
                timeout = 2.5,
            })
        end,
    }
    return items
end

--------------------------------------------------------------------------------
-- Configurable News Sources Manager (.xlsx Excel <-> /.settings/stock168_news_sources.json)
--------------------------------------------------------------------------------

function TwStock:getNewsSourcesJsonPath()
    local p = self.settings:readSetting("news_sources_path")
    if type(p) == "string" and p ~= "" then
        return p
    end
    return self.DEFAULT_NEWS_SOURCES_PATH
end

function TwStock:setNewsSourcesJsonPath(path_str)
    if type(path_str) ~= "string" then return end
    local trimmed = path_str:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" then trimmed = self.DEFAULT_NEWS_SOURCES_PATH end
    self.settings:saveSetting("news_sources_path", trimmed)
    self.settings:flush()
end

function TwStock:getNewsSourcesXlsxPath()
    local p = self.settings:readSetting("news_excel_path")
    if type(p) == "string" and p ~= "" then
        return p
    end
    local json_p = self:getNewsSourcesJsonPath()
    local stem = json_p:gsub("%.json$", ""):gsub("%.JSON$", "")
    if stem ~= "" then
        return stem .. ".xlsx"
    end
    return self.DEFAULT_NEWS_EXCEL_PATH
end

function TwStock:setNewsSourcesXlsxPath(path_str)
    if type(path_str) ~= "string" then return end
    local trimmed = path_str:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" then
        self.settings:delSetting("news_excel_path")
    else
        self.settings:saveSetting("news_excel_path", trimmed)
    end
    self.settings:flush()
end

function TwStock:normalizeNewsXlsxSavePath(raw_path)
    local json_p = self:getNewsSourcesJsonPath()
    local base_name = (json_p:match("([^/]+)$") or "stock168_news_sources.json"):gsub("%.json$", ""):gsub("%.JSON$", "")
    if base_name == "" then base_name = "stock168_news_sources" end

    local p = (type(raw_path) == "string") and raw_path:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if p == "" then
        local dir = json_p:match("^(.+)/[^/]+$") or "/.settings"
        return dir .. "/" .. base_name .. ".xlsx"
    end
    if p:sub(-1, -1) == "/" then
        return p .. base_name .. ".xlsx"
    end
    local fs_check = self:resolveBackupPath(p)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and lfs.attributes and lfs.attributes(fs_check, "mode") == "directory" then
        return p .. "/" .. base_name .. ".xlsx"
    end
    if not p:lower():match("%.xlsx$") then
        p = p:gsub("%.xls$", ""):gsub("%.XLS$", ""):gsub("%.json$", ""):gsub("%.JSON$", "") .. ".xlsx"
    end
    return p
end

--- Load persisted news sources from /.settings/stock168_news_sources.json (or settings fallback).
function TwStock:loadPersistedNewsSources()
    local fs_path = self:resolveBackupPath(self:getNewsSourcesJsonPath())
    local f = io.open(fs_path, "rb")
    if f then
        local raw = f:read("*a")
        f:close()
        if raw and raw ~= "" then
            local decoded = TwseApi._decodeJson(raw)
            local list = type(decoded) == "table" and (decoded.news_sources or decoded.sources or (#decoded > 0 and decoded or nil)) or nil
            if type(list) == "table" and #list > 0 then
                TwseApi.setCustomNewsSources(list)
                return true
            end
        end
    end
    local saved = self.settings:readSetting("custom_news_sources")
    if type(saved) == "table" and #saved > 0 then
        TwseApi.setCustomNewsSources(saved)
        return true
    end
    return false
end

--- Save normalized news sources list to /.settings/stock168_news_sources.json and activate immediately.
function TwStock:saveNewsSourcesToJson(list)
    local normalized = TwseApi.setCustomNewsSources(list)
    self.settings:saveSetting("custom_news_sources", normalized)
    self.settings:flush()

    local display_path = self:getNewsSourcesJsonPath()
    local fs_path = self:resolveBackupPath(display_path)
    ensureParentDir(fs_path)
    local payload = {
        app = "股市看盤168",
        schema_version = 1,
        updated_at = TwseApi.formatTaiwanClockSec(),
        news_sources = normalized,
    }
    local encoded, err = TwseApi._encodeJson(payload)
    if not encoded then
        return false, err or "新聞來源 JSON 編碼失敗"
    end
    local wf, werr = io.open(fs_path, "wb")
    if not wf then
        return false, "無法寫入 " .. tostring(display_path) .. "：" .. tostring(werr)
    end
    wf:write(encoded)
    wf:close()
    return true, display_path
end

--- Export current news sources to a human-friendly standard Excel (.xlsx) workbook for phone/PC editing.
function TwStock:exportNewsSourcesXlsxTemplate(target_xlsx_path)
    local sources = TwseApi.getNewsSources()
    local xlsx_display = self:normalizeNewsXlsxSavePath(target_xlsx_path)
    local xlsx_fs = self:resolveBackupPath(xlsx_display)
    ensureParentDir(xlsx_fs)

    local xlsx_bytes, enc_err = ExcelCodec.encodeNewsSourcesToXlsx(sources)
    if not xlsx_bytes then
        return false, enc_err or "新聞來源 .xlsx 範本產生失敗"
    end
    local wf, werr = io.open(xlsx_fs, "wb")
    if not wf then
        return false, "無法寫入 .xlsx 範本：" .. tostring(werr)
    end
    wf:write(xlsx_bytes)
    wf:close()
    self:setNewsSourcesXlsxPath(xlsx_display)
    return true, xlsx_display
end

--- Import user-edited .xlsx (or .json), validate strictly, convert in background to /.settings/stock168_news_sources.json, and apply immediately.
function TwStock:importNewsSourcesAndSaveJson(source_path)
    local display_path = (type(source_path) == "string" and source_path ~= "")
        and source_path or self:getNewsSourcesXlsxPath()
    local fs_path = self:resolveBackupPath(display_path)

    local list, summary_or_err
    if display_path:lower():match("%.json$") then
        local f, ferr = io.open(fs_path, "rb")
        if not f then
            return false, "找不到檔案：" .. tostring(display_path) .. "\n(" .. tostring(ferr or "") .. ")"
        end
        local raw = f:read("*a")
        f:close()
        local decoded, derr = TwseApi._decodeJson(raw or "")
        local arr = type(decoded) == "table" and (decoded.news_sources or decoded.sources or (#decoded > 0 and decoded or nil)) or nil
        if type(arr) ~= "table" or #arr == 0 then
            return false, derr or "JSON 檔內無有效新聞來源資料"
        end
        list = arr
        summary_or_err = string.format("共 %d 筆新聞來源", #arr)
    else
        list, summary_or_err = ExcelCodec.importNewsSourcesExcel(fs_path)
        if not list then
            return false, summary_or_err
        end
    end

    local ok_save, saved_path = self:saveNewsSourcesToJson(list)
    if not ok_save then
        return false, saved_path
    end
    return true, string.format("新聞來源匯入成功（%s）！\n已自動轉存並套用至：\n%s", tostring(summary_or_err), tostring(saved_path))
end

function TwStock:resetNewsSourcesToDefault()
    self.settings:delSetting("custom_news_sources")
    self.settings:flush()
    return self:saveNewsSourcesToJson(TwseApi.DEFAULT_NEWS_SOURCES)
end

function TwStock:openNewsSourcesJsonPathDialog(on_done, initial_path)
    local dialog
    local start_val = (type(initial_path) == "string") and initial_path or self:getNewsSourcesJsonPath()
    dialog = InputDialog:new{
        title = "新聞來源 JSON 儲存檔名",
        description = "系統會將匯入的 .xlsx 自動轉存於此 .json 路徑：",
        input = start_val,
        buttons = {
            {
                {
                    text = "透過檔案管理員選擇",
                    callback = function()
                        local cur = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:openFileManagerChooser({
                            title = "選擇資料夾或 .json 檔案",
                            start_path = cur ~= "" and cur or start_val,
                            select_directory = true,
                            select_file = true,
                            show_files = true,
                            file_filter = function(filename)
                                return (filename or ""):lower():match("%.json$") ~= nil
                            end,
                        }, function(picked_path)
                            local chosen = self:shortenDisplayPath(picked_path)
                            local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
                            if ok_lfs and lfs and lfs.attributes and lfs.attributes(self:resolveBackupPath(chosen), "mode") == "directory" then
                                chosen = chosen:gsub("/+$", "") .. "/stock168_news_sources.json"
                            end
                            self:openNewsSourcesJsonPathDialog(on_done, chosen)
                        end, function()
                            self:openNewsSourcesJsonPathDialog(on_done, cur)
                        end)
                    end,
                },
            },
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
                        local p = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:setNewsSourcesJsonPath(p ~= "" and p or self.DEFAULT_NEWS_SOURCES_PATH)
                        if on_done then on_done() end
                        UIManager:show(InfoMessage:new{
                            text = "新聞來源儲存路徑已設為：\n" .. self:getNewsSourcesJsonPath(),
                            timeout = 2.5,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function TwStock:openDownloadNewsXlsxDialog(on_done, initial_path)
    local dialog
    local start_val = (type(initial_path) == "string") and initial_path or self:getNewsSourcesXlsxPath()
    dialog = InputDialog:new{
        title = "下載新聞來源 .xlsx 範本",
        description = "匯出為標準 Excel (.xlsx) 以便在手機／電腦修改網址、順序或新增 RSS 來源（僅指定資料夾將自動沿用 .json 主檔名）：",
        input = start_val,
        buttons = {
            {
                {
                    text = "透過檔案管理員選擇儲存位置",
                    callback = function()
                        local cur = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:openFileManagerChooser({
                            title = "選擇 .xlsx 儲存資料夾或檔案",
                            start_path = cur ~= "" and cur or start_val,
                            select_directory = true,
                            select_file = true,
                            show_files = true,
                            file_filter = function(filename)
                                return (filename or ""):lower():match("%.xlsx$") ~= nil
                            end,
                        }, function(picked_path)
                            local chosen = self:normalizeNewsXlsxSavePath(self:shortenDisplayPath(picked_path))
                            self:openDownloadNewsXlsxDialog(on_done, chosen)
                        end, function()
                            self:openDownloadNewsXlsxDialog(on_done, cur)
                        end)
                    end,
                },
            },
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_done then on_done(false) end
                    end,
                },
                {
                    text = "匯出 .xlsx 範本",
                    is_enter_default = true,
                    callback = function()
                        local p = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        local ok, res = self:exportNewsSourcesXlsxTemplate(p)
                        UIManager:show(InfoMessage:new{
                            text = ok and ("已匯出新聞來源 .xlsx 範本至：\n" .. tostring(res) .. "\n\n於手機或電腦用 Excel／Google 試算表修改後，再點「匯入還原」即自動轉存為 .json 並套用。")
                                or ("匯出失敗：" .. tostring(res)),
                            timeout = 5,
                        })
                        if on_done then on_done(ok) end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function TwStock:openImportNewsSourcesDialog(on_done, initial_path)
    local dialog
    local start_val = (type(initial_path) == "string") and initial_path or self:getNewsSourcesXlsxPath()
    dialog = InputDialog:new{
        title = "匯入新聞來源（.xlsx／.json）",
        description = "選擇修改後的 .xlsx（或 .json），格式檢查通過後自動轉成並覆寫 " .. self:getNewsSourcesJsonPath() .. "：",
        input = start_val,
        buttons = {
            {
                {
                    text = "透過檔案管理員選擇 .xlsx／.json",
                    callback = function()
                        local cur = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        self:openFileManagerChooser({
                            title = "選擇新聞來源 .xlsx 或 .json 檔案",
                            start_path = cur ~= "" and cur or start_val,
                            select_directory = false,
                            select_file = true,
                            show_files = true,
                            file_filter = function(filename)
                                local low = (filename or ""):lower()
                                return low:match("%.xlsx$") ~= nil or low:match("%.json$") ~= nil
                            end,
                        }, function(picked_path)
                            local chosen = self:shortenDisplayPath(picked_path)
                            self:openImportNewsSourcesDialog(on_done, chosen)
                        end, function()
                            self:openImportNewsSourcesDialog(on_done, cur)
                        end)
                    end,
                },
            },
            {
                {
                    text = "取消",
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_done then on_done(false) end
                    end,
                },
                {
                    text = "檢查並匯入套用",
                    is_enter_default = true,
                    callback = function()
                        local p = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        if p ~= "" and p:lower():match("%.xlsx$") then
                            self:setNewsSourcesXlsxPath(self:shortenDisplayPath(p))
                        end
                        local ok, res = self:importNewsSourcesAndSaveJson(p ~= "" and p or self:getNewsSourcesXlsxPath())
                        UIManager:show(InfoMessage:new{
                            text = ok and tostring(res) or ("匯入失敗：\n" .. tostring(res)),
                            timeout = 4.5,
                        })
                        if on_done then on_done(ok) end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--------------------------------------------------------------------------------
-- Fast Persistent Quote Cache (instant 大盤總覽 / 自選個股 first paint)
--------------------------------------------------------------------------------

TwStock.QUOTE_CACHE_PATH = "/.settings/stock168_quote_cache.json"

function TwStock:loadQuoteCache()
    if type(self._mem_quote_cache) == "table" then
        return self._mem_quote_cache
    end
    local fs_path = self:resolveBackupPath(self.QUOTE_CACHE_PATH)
    local f = io.open(fs_path, "rb")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    if not raw or raw == "" then return nil end
    local decoded = TwseApi._decodeJson(raw)
    if type(decoded) == "table" then
        self._mem_quote_cache = decoded
        return decoded
    end
    return nil
end

function TwStock:saveQuoteCache(indices, quotes, data_time, force_disk)
    local now_ts = os.time()
    local payload = {
        saved_at = now_ts,
        data_time = data_time or "--",
        indices = indices or {},
        quotes = quotes or {},
    }
    self._mem_quote_cache = payload

    -- Throttle eMMC flash writes on Kindle (at most once per 60s unless closing / forced)
    if (not force_disk) and self._last_quote_disk_save and (now_ts - self._last_quote_disk_save) < 60 then
        return
    end
    self._last_quote_disk_save = now_ts

    local encoded = TwseApi._encodeJson(payload)
    if not encoded then return end
    local fs_path = self:resolveBackupPath(self.QUOTE_CACHE_PATH)
    ensureParentDir(fs_path)
    local f = io.open(fs_path, "wb")
    if f then
        f:write(encoded)
        f:close()
    end
end

function TwStock:openViewer(initial_view)
    local target_view = (initial_view == "indices" or initial_view == "stocks") and initial_view or "indices"
    self:setViewMode(target_view)
    if self._viewer and not self._viewer._closed then
        self._viewer:switchViewMode(target_view)
        return
    end
    self._viewer = StockViewer:new{
        plugin = self,
    }
    UIManager:show(self._viewer)
end

function TwStock:onOpenTwStock()
    self:openViewer("indices")
    return true
end

function TwStock:addToMainMenu(menu_items)
    menu_items.twstock = {
        text = _("股市看盤168"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("開啟"),
                callback = function()
                    self:openViewer("indices")
                end,
            },
            {
                text = _("個股顯示調整"),
                sub_item_table = {
                    {
                        text = _("字體大小"),
                        sub_item_table = {
                            {
                                text_func = function()
                                    return string.format("股票名稱字體：%d", self:getStockDisplayConfig().font_name)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("font_name", "股票名稱字體", "調整股票名稱字體大小", 1, " pt", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    return string.format("股票代號字體：%d", self:getStockDisplayConfig().font_code)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("font_code", "股票代號字體", "調整名稱右側代號字體大小", 1, " pt", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    return string.format("成交價字體：%d", self:getStockDisplayConfig().font_price)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("font_price", "成交價字體", "調整成交價欄位字體大小", 1, " pt", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    return string.format("漲跌字體：%d", self:getStockDisplayConfig().font_change)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("font_change", "漲跌字體", "調整漲跌欄位字體大小", 1, " pt", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    return string.format("漲跌幅字體：%d", self:getStockDisplayConfig().font_pct)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("font_pct", "漲跌幅字體", "調整漲跌幅欄位字體大小", 1, " pt", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    return string.format("量／幣別字體：%d", self:getStockDisplayConfig().font_vol)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("font_vol", "量／幣別字體", "調整量／幣別欄位字體大小", 1, " pt", tm)
                                end,
                            },
                        },
                    },
                    {
                        text = _("欄寬分配"),
                        sub_item_table = {
                            {
                                text_func = function()
                                    local p = self:getNormalizedColumnPercents()
                                    return string.format("股票欄寬：%d%%", p.w_name)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("w_name", "股票欄寬比重", "調整股票欄位寬度比例（系統會自動按總寬 100% 分配）", 1, " %", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    local p = self:getNormalizedColumnPercents()
                                    return string.format("成交價欄寬：%d%%", p.w_price)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("w_price", "成交價欄寬比重", "調整成交價欄位寬度比例（系統會自動按總寬 100% 分配）", 1, " %", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    local p = self:getNormalizedColumnPercents()
                                    return string.format("漲跌欄寬：%d%%", p.w_change)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("w_change", "漲跌欄寬比重", "調整漲跌欄位寬度比例（系統會自動按總寬 100% 分配）", 1, " %", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    local p = self:getNormalizedColumnPercents()
                                    return string.format("漲跌幅欄寬：%d%%", p.w_pct)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("w_pct", "漲跌幅欄寬比重", "調整漲跌幅欄位寬度比例（系統會自動按總寬 100% 分配）", 1, " %", tm)
                                end,
                            },
                            {
                                text_func = function()
                                    local p = self:getNormalizedColumnPercents()
                                    return string.format("量／幣別欄寬：%d%%", p.w_vol)
                                end,
                                keep_menu_open = true,
                                callback = function(tm)
                                    self:openDisplaySpinDialog("w_vol", "量／幣別欄寬比重", "調整量／幣別欄位寬度比例（系統會自動按總寬 100% 分配）", 1, " %", tm)
                                end,
                            },
                        },
                    },
                    {
                        text_func = function()
                            return string.format("列高設定：%d", self:getStockDisplayConfig().row_height)
                        end,
                        keep_menu_open = true,
                        callback = function(tm)
                            self:openDisplaySpinDialog("row_height", "個股列高", "調整每一列個股的高度（範圍 34～90，預設 48）", 2, "", tm)
                        end,
                    },
                    {
                        text = _("還原預設"),
                        keep_menu_open = true,
                        callback = function(tm)
                            self:resetStockDisplayConfig()
                            if tm and tm.updateItems then
                                tm:updateItems()
                            end
                            UIManager:show(InfoMessage:new{
                                text = "已還原個股顯示預設值。",
                                timeout = 1.8,
                            })
                        end,
                    },
                },
            },
            {
                text = _("設定備份與還原"),
                sub_item_table = {
                    {
                        text_func = function()
                            return "路徑檔名：" .. self:getBackupPath()
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:openBackupPathDialog(nil, function()
                                if touchmenu_instance and touchmenu_instance.updateItems then
                                    touchmenu_instance:updateItems()
                                end
                            end)
                        end,
                    },
                    {
                        text = _("下載.xlsx範本"),
                        keep_menu_open = true,
                        callback = function()
                            self:openDownloadXlsxTemplateDialog()
                        end,
                    },
                    {
                        text = _("匯入還原"),
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:openImportExcelRestoreDialog(function()
                                if touchmenu_instance and touchmenu_instance.updateItems then
                                    touchmenu_instance:updateItems()
                                end
                            end)
                        end,
                    },
                },
            },
            {
                text = _("更新頻率"),
                sub_item_table = {
                    {
                        text = _("每 10 秒更新"),
                        checked_func = function() return self:getRefreshMode() == 10 end,
                        callback = function() self:setRefreshMode(10) end,
                    },
                    {
                        text = _("每 30 秒更新"),
                        checked_func = function() return self:getRefreshMode() == 30 end,
                        callback = function() self:setRefreshMode(30) end,
                    },
                    {
                        text = _("每 60 秒更新"),
                        checked_func = function() return self:getRefreshMode() == 60 end,
                        callback = function() self:setRefreshMode(60) end,
                    },
                    {
                        text = _("僅手動更新"),
                        checked_func = function() return self:getRefreshMode() == 0 end,
                        callback = function() self:setRefreshMode(0) end,
                    },
                },
            },
            {
                text = _("禁止自動休眠"),
                checked_func = function()
                    return self:isKeepAwake()
                end,
                callback = function()
                    self:setKeepAwake(not self:isKeepAwake())
                end,
            },
            {
                text = _("定期刷新螢幕"),
                sub_item_table = {
                    {
                        text = _("每 10 次"),
                        checked_func = function() return self:getFullRefreshEvery() == 10 end,
                        callback = function() self:setFullRefreshEvery(10) end,
                    },
                    {
                        text = _("每 20 次"),
                        checked_func = function() return self:getFullRefreshEvery() == 20 end,
                        callback = function() self:setFullRefreshEvery(20) end,
                    },
                    {
                        text = _("每 50 次"),
                        checked_func = function() return self:getFullRefreshEvery() == 50 end,
                        callback = function() self:setFullRefreshEvery(50) end,
                    },
                    {
                        text = _("停用自動刷新"),
                        checked_func = function() return self:getFullRefreshEvery() == 0 end,
                        callback = function() self:setFullRefreshEvery(0) end,
                    },
                },
            },
            {
                text = _("更新大盤指數清單"),
                sub_item_table = {
                    {
                        text = _("自動更新清單"),
                        keep_menu_open = true,
                        callback = function()
                            local added, total = self:syncExtendedIndices()
                            UIManager:show(InfoMessage:new{
                                text = string.format(
                                    "大盤清單已更新（新增 %d 項，共 %d 項，含美股夜盤期貨 NQ=F / ES=F / YM=F 等）。\n請至「大盤總覽 → 大盤挑選」勾選顯示。",
                                    added, total
                                ),
                                timeout = 4,
                            })
                        end,
                    },
                    {
                        text = _("新增自訂"),
                        keep_menu_open = true,
                        callback = function()
                            self:openAddCustomIndexDialog()
                        end,
                    },
                    {
                        text = _("移除自訂"),
                        keep_menu_open = true,
                        callback = function()
                            self:openRemoveCustomIndexDialog()
                        end,
                    },
                    {
                        text = _("還原預設清單"),
                        keep_menu_open = true,
                        callback = function()
                            self:resetIndicesToDefault()
                            UIManager:show(InfoMessage:new{
                                text = "已還原為預設大盤清單",
                                timeout = 2.5,
                            })
                        end,
                    },
                },
            },
            {
                text = _("更新各國股市交易時間"),
                sub_item_table_func = function()
                    return self:buildMarketHoursSubMenu()
                end,
            },
            {
                text = _("更新新聞來源清單"),
                sub_item_table = {
                    {
                        text_func = function()
                            return "檔名：" .. self:getNewsSourcesJsonPath()
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:openNewsSourcesJsonPathDialog(function()
                                if touchmenu_instance and touchmenu_instance.updateItems then
                                    touchmenu_instance:updateItems()
                                end
                            end)
                        end,
                    },
                    {
                        text = _("下載.xlsx範本"),
                        keep_menu_open = true,
                        callback = function()
                            self:openDownloadNewsXlsxDialog()
                        end,
                    },
                    {
                        text = _("匯入還原"),
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:openImportNewsSourcesDialog(function()
                                if touchmenu_instance and touchmenu_instance.updateItems then
                                    touchmenu_instance:updateItems()
                                end
                            end)
                        end,
                    },
                    {
                        text = _("還原預設清單"),
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            local ok, res = self:resetNewsSourcesToDefault()
                            if touchmenu_instance and touchmenu_instance.updateItems then
                                touchmenu_instance:updateItems()
                            end
                            UIManager:show(InfoMessage:new{
                                text = ok and ("已還原為預設新聞來源清單，並同步更新至：\n" .. tostring(res))
                                    or ("還原失敗：" .. tostring(res)),
                                timeout = 3,
                            })
                        end,
                    },
                },
            },
        },
    }
end

return TwStock
