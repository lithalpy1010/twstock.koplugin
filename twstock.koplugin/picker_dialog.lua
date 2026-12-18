--[[--
Interactive Multi-Select & Catalog Manager Modals for KOReader E-Ink (v2.13.0):
1. IndexPicker (`mode = "indices"`): Select market indices across TW, US, JP, KR, CN/HK.
2. CatalogBrowser (`mode = "catalog"`):
   - Opened from 「自選個股」 -> 「國際同業」 toolbar button.
   - Header right: [🔍 Search (Chinese name or ticker)] [✎ Edit] [↩ Return] in BOTH view & edit modes.
   - Edit mode toolbar: [+ 新增類別] [類別改名] [刪除類別] [+ 加入個股] [↶ Per-category Undo];
     exiting edit mode or pressing Return auto-stages all category changes (no bottom footer).
3. PeerPicker (`mode = "peers"`, opened from 「自選個股」 edit panel 「+ 國際同業」):
   - Select international peer stocks to add/remove on the active watchlist page.
   - Header right: [🔍 Search] [↩ Return]; Footer: count + [套用].
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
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
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local GlobalCatalog = require("global_catalog")
local IconButton = require("icon_button")
local TwseApi = require("twse_api")

local Input = Device.input
local Screen = Device.screen

local CheckRow = InputContainer:extend{
    content = nil,
    on_tap = nil,
    show_parent = nil,
}

function CheckRow:init()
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
            TapCheckRow = {
                GestureRange:new{
                    ges = "tap",
                    range = self.dimen,
                },
            },
        }
    end
end

function CheckRow:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    if bb.getHeight and (y + (self.dimen.h or 0) <= 0 or y >= bb:getHeight()) then
        return
    end
    if self.frame then
        self.frame:paintTo(bb, x, y)
    end
end

function CheckRow:onTapCheckRow()
    if self.on_tap then
        self.on_tap()
        return true
    end
    return false
end

local PickerDialog = InputContainer:extend{
    mode = "catalog",         -- "indices", "catalog" (Fig21/Fig22), or "peers" (page selection)
    plugin = nil,             -- TwStock plugin instance (for backup/restore & unexported reminder)
    selected_codes = nil,     -- array of currently selected codes (for "indices")
    selected_peers = nil,     -- array of currently tracked peer entry tables (for "peers")
    sectors = nil,            -- user-editable sectors array (defaults to clone of GlobalCatalog.SECTORS)
    on_sectors_changed = nil, -- callback(updated_sectors)
    on_confirm = nil,         -- callback(result_list)
    on_import_restored = nil, -- callback() after import restore
    covers_fullscreen = true,
}

function PickerDialog:init()
    self.dimen = Geom:new{
        x = 0, y = 0,
        w = Screen:getWidth(),
        h = Screen:getHeight(),
    }

    if Device:hasKeys() then
        self.key_events.Close = { { Input.group.Back } }
    end

    self.sectors = GlobalCatalog.cloneSectors(self.sectors or GlobalCatalog.SECTORS)
    self._saved_sectors = GlobalCatalog.cloneSectors(self.sectors)
    self.active_region = "ALL"
    self.active_sector = self.sectors[1] and self.sectors[1].id or "semi"
    self.manage_mode = false
    self._draft_dirty = false

    self.checked = {}
    self.custom_peers = {}
    if self.mode == "indices" then
        for _, code in ipairs(self.selected_codes or {}) do
            self.checked[code] = true
        end
    elseif self.mode == "peers" then
        for _, entry in ipairs(self.selected_peers or {}) do
            if entry.code then
                self.checked[entry.code] = true
            end
        end
    end

    self:buildUI()
end

function PickerDialog:getActiveSectorObj()
    for _, sec in ipairs(self.sectors) do
        if sec.id == self.active_sector then
            return sec
        end
    end
    if self.sectors[1] then
        self.active_sector = self.sectors[1].id
        return self.sectors[1]
    end
    return nil
end

function PickerDialog:persistSectors()
    local cloned = GlobalCatalog.cloneSectors(self.sectors)
    self._saved_sectors = GlobalCatalog.cloneSectors(cloned)
    if self.on_sectors_changed then
        self.on_sectors_changed(cloned)
    elseif self.plugin and self.plugin.saveCustomCatalogSectors then
        self.plugin:saveCustomCatalogSectors(cloned)
    end
end

local function cloneSingleSector(sec)
    local stocks = {}
    for _, st in ipairs((sec and sec.stocks) or {}) do
        stocks[#stocks + 1] = {
            code = st.code,
            name = st.name,
            region = st.region,
            currency = st.currency,
            decimals = st.decimals,
        }
    end
    return {
        id = sec and sec.id or "",
        label = sec and sec.label or "",
        full_label = sec and (sec.full_label or sec.label) or "",
        stocks = stocks,
    }
end

local function singleSectorEqual(a, b)
    if (a and a.id or "") ~= (b and b.id or "")
        or (a and a.label or "") ~= (b and b.label or "")
        or (a and a.full_label or "") ~= (b and b.full_label or "")
    then
        return false
    end
    local sa = (a and a.stocks) or {}
    local sb = (b and b.stocks) or {}
    if #sa ~= #sb then
        return false
    end
    for i = 1, #sa do
        if sa[i].code ~= sb[i].code or sa[i].name ~= sb[i].name or sa[i].region ~= sb[i].region then
            return false
        end
    end
    return true
end

local function sectorsEqual(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then
        return false
    end
    for i = 1, #a do
        if not singleSectorEqual(a[i], b[i]) then
            return false
        end
    end
    return true
end

function PickerDialog:toggleEditMode()
    if self.manage_mode then
        self:commitAndExitEditMode(false)
        return
    end
    self._saved_sectors = GlobalCatalog.cloneSectors(self.sectors)
    self._sector_snapshots = {}
    for _, sec in ipairs(self.sectors) do
        self._sector_snapshots[sec.id] = cloneSingleSector(sec)
    end
    self._draft_dirty = false
    self.manage_mode = true
    self:rebuildPreservingScroll()
end

--- Auto-exit catalog edit mode and stage ALL categories' changes into settings (fig38, no export popup here).
function PickerDialog:commitAndExitEditMode(silent_no_repaint)
    if not self.manage_mode then return end
    local had_changes = self._draft_dirty
    if (not had_changes) and self._saved_sectors then
        had_changes = not sectorsEqual(self.sectors, self._saved_sectors)
    end
    if had_changes then
        self:persistSectors()
        if self.plugin and self.plugin.markSettingsModified then
            self.plugin:markSettingsModified()
        end
    end
    self._draft_dirty = false
    self._sector_snapshots = nil
    self.manage_mode = false
    if not silent_no_repaint then
        self:rebuildPreservingScroll()
    end
end

--- Undo (復原) ONLY the active category's changes while remaining in edit mode (fig38).
function PickerDialog:undoActiveCategoryEdits()
    if not self.manage_mode then return end
    local active_idx, active_sec = nil, nil
    for i, sec in ipairs(self.sectors) do
        if sec.id == self.active_sector then
            active_idx = i
            active_sec = sec
            break
        end
    end
    if not active_sec then return end

    local snap = self._sector_snapshots and self._sector_snapshots[active_sec.id] or nil
    if snap then
        if singleSectorEqual(active_sec, snap) then
            UIManager:show(InfoMessage:new{
                text = "本類別目前無變動可復原",
                timeout = 1.5,
            })
            return
        end
        self.sectors[active_idx] = cloneSingleSector(snap)
        self._draft_dirty = not sectorsEqual(self.sectors, self._saved_sectors)
        self:rebuildPreservingScroll()
        UIManager:show(InfoMessage:new{
            text = string.format("已復原「%s」的變動", snap.label or ""),
            timeout = 1.5,
        })
    else
        -- Active category was newly added during this edit session
        local removed_lbl = active_sec.label or ""
        if #self.sectors > 1 then
            table.remove(self.sectors, active_idx)
            self.active_sector = self.sectors[1].id
        else
            active_sec.stocks = {}
        end
        self._draft_dirty = not sectorsEqual(self.sectors, self._saved_sectors)
        self:rebuildPreservingScroll()
        UIManager:show(InfoMessage:new{
            text = string.format("已復原「%s」的變動", removed_lbl),
            timeout = 1.5,
        })
    end
end

function PickerDialog:countChecked()
    local c = 0
    for _, v in pairs(self.checked) do
        if v then c = c + 1 end
    end
    return c
end

function PickerDialog:toggleCode(code)
    if self.mode == "catalog" then return end
    self.checked[code] = not self.checked[code]
    self:rebuildPreservingScroll()
end

function PickerDialog:rebuildPreservingScroll()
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

--------------------------------------------------------------------------------
-- Category & Stock Management Actions (Draft edits committed on 套用 / reverted on 取消)
--------------------------------------------------------------------------------

function PickerDialog:openAddCategoryDialog()
    local dialog
    dialog = InputDialog:new{
        title = "新增類別",
        description = "輸入新類別名稱（例如：記憶體、生技、軍工、雲端）：",
        input = "",
        buttons = {
            {
                { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = "新增",
                    is_enter_default = true,
                    callback = function()
                        local lbl = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if lbl == "" then
                            UIManager:show(InfoMessage:new{ text = "類別名稱不可為空。", timeout = 2 })
                            return
                        end
                        UIManager:close(dialog)
                        local new_id = "cat_" .. tostring(os.time()) .. "_" .. tostring(#self.sectors + 1)
                        self.sectors[#self.sectors + 1] = {
                            id = new_id,
                            label = lbl,
                            full_label = lbl,
                            stocks = {},
                        }
                        self.active_sector = new_id
                        self._draft_dirty = true
                        self:rebuildPreservingScroll()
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

function PickerDialog:openRenameCategoryDialog()
    local sec = self:getActiveSectorObj()
    if not sec then return end
    local dialog
    dialog = InputDialog:new{
        title = "修改類別名稱",
        description = "輸入新的類別名稱：",
        input = sec.label or "",
        buttons = {
            {
                { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = "儲存",
                    is_enter_default = true,
                    callback = function()
                        local lbl = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if lbl == "" then
                            UIManager:show(InfoMessage:new{ text = "類別名稱不可為空。", timeout = 2 })
                            return
                        end
                        UIManager:close(dialog)
                        sec.label = lbl
                        sec.full_label = lbl
                        self._draft_dirty = true
                        self:rebuildPreservingScroll()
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

function PickerDialog:deleteActiveCategory()
    if #self.sectors <= 1 then
        UIManager:show(InfoMessage:new{ text = "至少需保留 1 個類別，無法刪除最後一個類別。", timeout = 2.5 })
        return
    end
    for i, sec in ipairs(self.sectors) do
        if sec.id == self.active_sector then
            table.remove(self.sectors, i)
            break
        end
    end
    self.active_sector = self.sectors[1].id
    self._draft_dirty = true
    self:rebuildPreservingScroll()
end

function PickerDialog:openEditStockNameDialog(sec, st)
    local dialog
    dialog = InputDialog:new{
        title = "編輯個股顯示名稱（" .. tostring(st.code) .. "）",
        description = "輸入繁體中文顯示名稱：",
        input = st.name or st.code,
        buttons = {
            {
                { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = "儲存",
                    is_enter_default = true,
                    callback = function()
                        local nm = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if nm == "" then return end
                        UIManager:close(dialog)
                        st.name = nm
                        self._draft_dirty = true
                        self:rebuildPreservingScroll()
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

function PickerDialog:removeStockFromActiveCategory(code)
    local sec = self:getActiveSectorObj()
    if not sec then return end
    for i, st in ipairs(sec.stocks) do
        if st.code == code then
            table.remove(sec.stocks, i)
            self._draft_dirty = true
            break
        end
    end
    self:rebuildPreservingScroll()
end

--- Search all categories locally by Chinese name substring or ticker code (case-insensitive).
function PickerDialog:findLocalMatches(query)
    local q_raw = tostring(query or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if q_raw == "" then return {} end
    local q_up = q_raw:upper()
    local exact, partial = {}, {}
    for _, sec in ipairs(self.sectors or {}) do
        for _, st in ipairs(sec.stocks or {}) do
            local code_up = tostring(st.code or ""):upper()
            local name_str = tostring(st.name or "")
            local name_up = name_str:upper()
            if code_up == q_up or name_str == q_raw then
                exact[#exact + 1] = { sec = sec, st = st }
            elseif code_up:find(q_up, 1, true) or name_str:find(q_raw, 1, true) or name_up:find(q_up, 1, true) then
                partial[#partial + 1] = { sec = sec, st = st }
            end
        end
    end
    for _, m in ipairs(partial) do
        exact[#exact + 1] = m
    end
    return exact
end

--- Unified magnifying-glass search supporting BOTH Chinese stock names & ticker codes
-- in view mode, edit mode (fig2 / fig2-1), and peer-selection mode.
function PickerDialog:openCatalogSearchDialog()
    local is_edit = (self.mode == "catalog" and self.manage_mode == true)
    local is_peers = (self.mode == "peers")
    local sec_cur = self:getActiveSectorObj()

    local dialog
    dialog = InputDialog:new{
        title = "搜尋個股",
        description = "輸入個股中文名稱或代號（如 輝達、豐田、三星、NVDA、7203.T、005930.KS）：",
        input = "",
        input_hint = "中文名稱或代號",
        buttons = {
            {
                { text = "關閉", id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = "搜尋",
                    is_enter_default = true,
                    callback = function()
                        local raw = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if raw == "" then return end
                        UIManager:close(dialog)

                        local matches = self:findLocalMatches(raw)
                        if #matches > 0 then
                            local first = matches[1]
                            self.active_sector = first.sec.id
                            if self.active_region ~= "ALL" and self.active_region ~= first.st.region then
                                self.active_region = "ALL"
                            end
                            if is_peers and #matches == 1 then
                                self.checked[first.st.code] = true
                            end
                            self:rebuildPreservingScroll()

                            local lines = { string.format("找到 %d 筆符合「%s」：", #matches, raw) }
                            local lim = math.min(#matches, 10)
                            for i = 1, lim do
                                local m = matches[i]
                                local r_s = GlobalCatalog.REGION_SHORT[m.st.region] or m.st.region or ""
                                lines[#lines + 1] = string.format("• [%s] %s（%s）— %s", r_s, m.st.name or m.st.code, m.st.code, m.sec.label or "")
                            end
                            if #matches > lim then
                                lines[#lines + 1] = string.format("…另有 %d 筆", #matches - lim)
                            end
                            if is_peers and #matches == 1 then
                                lines[#lines + 1] = "已自動勾選該檔個股。"
                            end
                            UIManager:show(InfoMessage:new{
                                text = table.concat(lines, "\n"),
                                timeout = 4,
                            })
                            return
                        end

                        -- Not found locally: if pure Chinese / non-ASCII, report not found in catalog
                        local has_non_ascii = (raw:match("[\128-\255]") ~= nil)
                        if has_non_ascii then
                            UIManager:show(InfoMessage:new{
                                text = string.format("在國際同業清單中找不到「%s」。\n如需新增國外個股，請改輸入英文／數字代號（如 NVDA、7203.T）。", raw),
                                timeout = 3.5,
                            })
                            return
                        end

                        -- ASCII ticker not in local catalog: query Yahoo Finance online
                        local raw_code, custom_name = raw:match("^(%S+)%s+(.+)$")
                        if not raw_code then
                            raw_code = raw
                            custom_name = nil
                        end
                        local norm_code = raw_code:upper()

                        local function doLookup()
                            local loading = InfoMessage:new{ text = "正在搜尋 " .. norm_code .. "…" }
                            UIManager:show(loading)
                            UIManager:forceRePaint()

                            local ok, q, err = pcall(TwseApi.lookupGlobalStock, norm_code, custom_name)
                            UIManager:close(loading)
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

                            local entry = {
                                code = q.code,
                                ex = "global",
                                name = (custom_name and custom_name ~= "") and custom_name or q.name or q.code,
                                region = q.region,
                                currency = q.currency,
                                decimals = q.decimals,
                            }

                            if is_edit or is_peers then
                                if self.active_region ~= "ALL" and q.region ~= self.active_region then
                                    local want_lbl = GlobalCatalog.REGION_LABEL[self.active_region] or self.active_region
                                    local got_lbl = GlobalCatalog.REGION_LABEL[q.region] or q.region
                                    UIManager:show(InfoMessage:new{
                                        text = string.format("代號「%s」屬於%s，不屬於目前選擇的「%s」，無法加入。", q.code, got_lbl, want_lbl),
                                        timeout = 3,
                                    })
                                    return
                                end
                                if sec_cur then
                                    local dup = false
                                    for _, st in ipairs(sec_cur.stocks or {}) do
                                        if st.code == entry.code then dup = true; break end
                                    end
                                    if not dup then
                                        table.insert(sec_cur.stocks, {
                                            code = entry.code,
                                            name = entry.name,
                                            region = entry.region,
                                            currency = entry.currency,
                                            decimals = entry.decimals,
                                        })
                                        if is_edit then
                                            self._draft_dirty = true
                                        else
                                            self:persistSectors()
                                        end
                                    end
                                end
                                if is_peers then
                                    self.checked[entry.code] = true
                                    self.custom_entries[entry.code] = entry
                                end
                                self:rebuildPreservingScroll()
                                UIManager:show(InfoMessage:new{
                                    text = string.format("已加入 %s（%s）至「%s」", entry.name, entry.code, sec_cur and sec_cur.label or ""),
                                    timeout = 2.5,
                                })
                            else
                                local r_lbl = GlobalCatalog.REGION_LABEL[q.region] or q.region or ""
                                UIManager:show(InfoMessage:new{
                                    text = string.format(
                                        "%s（%s）\n市場：%s · 現價：%s %s\n尚未收錄於國際同業清單（可點右上角鉛筆進入編輯後新增）。",
                                        entry.name, entry.code, r_lbl,
                                        TwseApi.formatQuotePrice(q, q.price), q.currency or ""
                                    ),
                                    timeout = 4,
                                })
                            end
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

--- Search (or add) a global ticker.
-- Enforces:
--   1. Invalid/non-existent ticker -> "輸入個股代號不存在" (Fig19)
--   2. Region match when a specific region tab (美股/陸股/日股/韓股) is selected (Fig24)
--   3. In catalog view mode (add_to_category == false), performs read-only lookup & jump/info.
function PickerDialog:openSymbolSearchDialog(add_to_category)
    local sec = self:getActiveSectorObj()
    local is_adding = (add_to_category == true)
    local title_str = is_adding
        and ("加入個股至「" .. (sec and sec.label or "") .. "」")
        or "代號搜尋"
    local reg_hint = ""
    if self.active_region == "US" then
        reg_hint = "（目前限定：美股，例：PLTR、NVDA）"
    elseif self.active_region == "CN" then
        reg_hint = "（目前限定：陸股，例：688981.SS、300750.SZ、0981.HK）"
    elseif self.active_region == "JP" then
        reg_hint = "（目前限定：日股，例：9984.T、8035.T）"
    elseif self.active_region == "KR" then
        reg_hint = "（目前限定：韓股，例：005930.KS、035720.KS）"
    else
        reg_hint = "（可加空格與中文名，例：PLTR 帕蘭泰爾、9984.T 軟銀、035720.KS、0941.HK）"
    end

    local dialog
    dialog = InputDialog:new{
        title = title_str,
        description = "輸入代號" .. reg_hint .. "：",
        input = "",
        input_hint = "例如 PLTR 或 9984.T 軟銀",
        buttons = {
            {
                { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = is_adding and "搜尋並加入" or "搜尋",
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

                        -- Pre-check region immediately when adding under a specific region tab (Fig24)
                        local norm_code = raw_code:upper()
                        if is_adding and self.active_region ~= "ALL" then
                            local inf_reg = GlobalCatalog.inferRegionAndCurrency(norm_code)
                            if inf_reg ~= self.active_region then
                                local want_lbl = GlobalCatalog.REGION_LABEL[self.active_region] or self.active_region
                                local got_lbl = GlobalCatalog.REGION_LABEL[inf_reg] or (inf_reg == "TW" and "台股" or inf_reg)
                                UIManager:show(InfoMessage:new{
                                    text = string.format("代號「%s」屬於%s，不屬於目前選擇的「%s」，無法加入。", norm_code, got_lbl, want_lbl),
                                    timeout = 3,
                                })
                                return
                            end
                        end

                        local function doLookup()
                            local loading = InfoMessage:new{ text = "正在搜尋 " .. norm_code .. "…" }
                            UIManager:show(loading)
                            UIManager:forceRePaint()

                            local ok, q, err = pcall(TwseApi.lookupGlobalStock, norm_code, custom_name)
                            UIManager:close(loading)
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

                            -- Double-check resolved region against selected region tab (Fig24)
                            if is_adding and self.active_region ~= "ALL" and q.region ~= self.active_region then
                                local want_lbl = GlobalCatalog.REGION_LABEL[self.active_region] or self.active_region
                                local got_lbl = GlobalCatalog.REGION_LABEL[q.region] or q.region
                                UIManager:show(InfoMessage:new{
                                    text = string.format("代號「%s」屬於%s，不屬於目前選擇的「%s」，無法加入。", q.code, got_lbl, want_lbl),
                                    timeout = 3,
                                })
                                return
                            end

                            local entry = {
                                code = q.code,
                                ex = "global",
                                name = (custom_name and custom_name ~= "") and custom_name or q.name or q.code,
                                region = q.region,
                                currency = q.currency,
                                decimals = q.decimals,
                            }

                            if not is_adding then
                                -- Read-only view-mode search: locate in catalog if present and show quote info
                                local found_sec = nil
                                for _, s in ipairs(self.sectors) do
                                    for _, st in ipairs(s.stocks or {}) do
                                        if st.code == q.code then
                                            found_sec = s
                                            entry.name = st.name or entry.name
                                            break
                                        end
                                    end
                                    if found_sec then break end
                                end
                                if found_sec then
                                    self.active_sector = found_sec.id
                                    if self.active_region ~= "ALL" and self.active_region ~= q.region then
                                        self.active_region = q.region
                                    end
                                    self:rebuildPreservingScroll()
                                end
                                local r_lbl = GlobalCatalog.REGION_LABEL[q.region] or q.region
                                local cat_note = found_sec and ("類別：" .. found_sec.label) or "尚未收錄於自訂類別（可點右上角鉛筆編輯加入）"
                                UIManager:show(InfoMessage:new{
                                    text = string.format(
                                        "%s（%s · %s）\n現價 %s（%s）\n%s",
                                        entry.name, q.code, r_lbl,
                                        TwseApi.formatQuotePrice(q, q.price),
                                        TwseApi.formatPercent(q.change_pct),
                                        cat_note
                                    ),
                                    timeout = 3.5,
                                })
                                return
                            end

                            -- Adding to active category (edit mode or peer picker)
                            local target_sec = self:getActiveSectorObj()
                            if target_sec then
                                local exists = false
                                for _, st in ipairs(target_sec.stocks) do
                                    if st.code == entry.code then exists = true; break end
                                end
                                if not exists then
                                    target_sec.stocks[#target_sec.stocks + 1] = {
                                        code = entry.code,
                                        region = entry.region,
                                        name = entry.name,
                                        currency = entry.currency,
                                        decimals = entry.decimals,
                                    }
                                    self._draft_dirty = true
                                    if self.mode == "peers" then
                                        self:persistSectors()
                                    end
                                end
                            end

                            if self.mode == "peers" then
                                self.checked[q.code] = true
                            end
                            self:rebuildPreservingScroll()

                            local r_lbl = GlobalCatalog.REGION_LABEL[q.region] or q.region
                            UIManager:show(InfoMessage:new{
                                text = string.format(
                                    "已加入 %s（%s · %s）現價 %s",
                                    entry.name, q.code, r_lbl, TwseApi.formatQuotePrice(q, q.price)
                                ),
                                timeout = 2.5,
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

function PickerDialog:openCustomGlobalInput()
    self:openSymbolSearchDialog(true)
end

function PickerDialog:confirmSelection()
    if self.mode == "indices" then
        local result = {}
        for _, idx in ipairs(GlobalCatalog.INDICES) do
            if self.checked[idx.code] then
                result[#result + 1] = idx.code
            end
        end
        if #result == 0 then
            UIManager:show(InfoMessage:new{
                text = "請至少勾選 1 個大盤指數。",
                timeout = 2,
            })
            return
        end
        UIManager:close(self)
        if self.on_confirm then
            self.on_confirm(result)
        end
    elseif self.mode == "peers" then
        local result = {}
        local added = {}
        local sector_map = {}
        for _, sec in ipairs(self.sectors) do
            for _, st in ipairs(sec.stocks or {}) do
                if not sector_map[st.code] then
                    sector_map[st.code] = st
                end
            end
        end
        for _, entry in ipairs(self.selected_peers or {}) do
            if entry.code and self.checked[entry.code] and not added[entry.code] then
                added[entry.code] = true
                local latest = sector_map[entry.code]
                result[#result + 1] = {
                    code = entry.code,
                    ex = "global",
                    name = (latest and latest.name) or entry.name or entry.code,
                    region = (latest and latest.region) or entry.region,
                    currency = (latest and latest.currency) or entry.currency,
                    decimals = (latest and latest.decimals ~= nil) and latest.decimals or entry.decimals,
                    is_global = true,
                }
            end
        end
        for _, sec in ipairs(self.sectors) do
            for _, st in ipairs(sec.stocks or {}) do
                if self.checked[st.code] and not added[st.code] then
                    added[st.code] = true
                    result[#result + 1] = {
                        code = st.code,
                        ex = "global",
                        name = st.name,
                        region = st.region,
                        currency = st.currency,
                        decimals = st.decimals,
                        is_global = true,
                    }
                end
            end
        end
        UIManager:close(self)
        if self.on_confirm then
            self.on_confirm(result)
        end
    else
        -- catalog mode edit commit
        self:commitAndExitEditMode(false)
    end
end

function PickerDialog:getStockDisplayConfig()
    if self.plugin and self.plugin.getStockDisplayConfig then
        return self.plugin:getStockDisplayConfig()
    end
    return {
        font_name = 17,
        font_code = 12,
        row_height = 48,
    }
end

local function buildInlineNameAndSub(title_zh, subtitle, avail_w, f_name, f_code, bold_name)
    local sub_txt = tostring(subtitle or "")
    if sub_txt == "" then
        return TextWidget:new{
            text = title_zh,
            face = Font:getFace("cfont", f_name),
            bold = bold_name,
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = avail_w,
        }
    end
    local gap = Screen:scaleBySize(6)
    local sub_tw = TextWidget:new{
        text = sub_txt,
        face = Font:getFace("cfont", f_code),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }
    local sub_w = sub_tw:getSize().w
    local name_max_w = math.max(Screen:scaleBySize(40), avail_w - sub_w - gap)
    return HorizontalGroup:new{
        align = "bottom",
        TextWidget:new{
            text = title_zh,
            face = Font:getFace("cfont", f_name),
            bold = bold_name,
            fgcolor = Blitbuffer.COLOR_BLACK,
            max_width = name_max_w,
        },
        HorizontalSpan:new{ width = gap },
        sub_tw,
    }
end

function PickerDialog:buildCheckItemRow(code, title_zh, subtitle, row_w, is_checked, manage_sec, manage_st)
    local cfg = self:getStockDisplayConfig()
    local is_peer_or_catalog = (self.mode == "catalog" or self.mode == "peers")
    local row_h = Screen:scaleBySize(is_peer_or_catalog and (tonumber(cfg.row_height) or 48) or 52)
    local f_name = is_peer_or_catalog and (tonumber(cfg.font_name) or 17) or 18
    local f_code = is_peer_or_catalog and (tonumber(cfg.font_code) or 12) or 14
    local box_w = Screen:scaleBySize(42)

    local row_widget
    if self.manage_mode and manage_sec and manage_st then
        -- Edit mode: inline name + ticker/currency on left; doubled (2x) spacing between pencil & ✕ on right
        local edit_btn = IconButton:new{
            icon_name = "pencil",
            icon_size = Screen:scaleBySize(18),
            bordersize = Size.border.thin,
            radius = Size.radius.button,
            padding_h = Screen:scaleBySize(7),
            padding_v = Screen:scaleBySize(5),
            show_parent = self,
            callback = function() self:openEditStockNameDialog(manage_sec, manage_st) end,
        }
        local del_btn = Button:new{
            text = "✕",
            text_font_size = 13,
            text_font_bold = true,
            bordersize = Size.border.thin,
            radius = Size.radius.button,
            padding_h = Screen:scaleBySize(8),
            padding_v = Screen:scaleBySize(5),
            show_parent = self,
            callback = function() self:removeStockFromActiveCategory(code) end,
        }
        local act_grp = HorizontalGroup:new{
            align = "center",
            edit_btn,
            HorizontalSpan:new{ width = Screen:scaleBySize(10) },
            del_btn,
        }
        local act_w = act_grp:getSize().w + Screen:scaleBySize(6)
        local left_w = math.max(Screen:scaleBySize(100), row_w - act_w)
        row_widget = HorizontalGroup:new{
            align = "center",
            LeftContainer:new{
                dimen = Geom:new{ w = left_w, h = row_h },
                buildInlineNameAndSub(title_zh, subtitle, left_w - Screen:scaleBySize(6), f_name, f_code, true),
            },
            RightContainer:new{
                dimen = Geom:new{ w = act_w, h = row_h },
                act_grp,
            },
        }
    elseif self.mode == "catalog" then
        -- Normal view mode: single-line Chinese name + ticker/currency immediately after, honoring 個股顯示調整
        row_widget = FrameContainer:new{
            width = row_w,
            bordersize = 0,
            margin = 0,
            padding = 0,
            background = Blitbuffer.COLOR_WHITE,
            LeftContainer:new{
                dimen = Geom:new{ w = row_w, h = row_h },
                buildInlineNameAndSub(title_zh, subtitle, row_w - Screen:scaleBySize(6), f_name, f_code, false),
            },
        }
    elseif self.mode == "peers" then
        -- Peer selection mode: checkbox + inline Chinese name + ticker/currency honoring 個股顯示調整
        local content_w_inner = math.max(Screen:scaleBySize(80), row_w - box_w)
        local box_text = is_checked and "☑" or "☐"
        local row_group = HorizontalGroup:new{
            align = "center",
            LeftContainer:new{
                dimen = Geom:new{ w = box_w, h = row_h },
                TextWidget:new{
                    text = box_text,
                    face = Font:getFace("tfont", 22),
                    bold = is_checked,
                    fgcolor = is_checked and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
                },
            },
            LeftContainer:new{
                dimen = Geom:new{ w = content_w_inner, h = row_h },
                buildInlineNameAndSub(title_zh, subtitle, content_w_inner - Screen:scaleBySize(6), f_name, f_code, is_checked),
            },
        }
        row_widget = CheckRow:new{
            content = row_group,
            show_parent = self,
            on_tap = function()
                self:toggleCode(code)
            end,
        }
    else
        -- Indices picker mode
        local right_w = math.floor(row_w * 0.36)
        local left_w = math.max(Screen:scaleBySize(80), row_w - box_w - right_w)
        local box_text = is_checked and "☑" or "☐"
        local row_group = HorizontalGroup:new{
            align = "center",
            LeftContainer:new{
                dimen = Geom:new{ w = box_w, h = row_h },
                TextWidget:new{
                    text = box_text,
                    face = Font:getFace("tfont", 22),
                    bold = is_checked,
                    fgcolor = is_checked and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
                },
            },
            LeftContainer:new{
                dimen = Geom:new{ w = left_w, h = row_h },
                TextWidget:new{
                    text = title_zh,
                    face = Font:getFace("cfont", 18),
                    bold = is_checked,
                    fgcolor = Blitbuffer.COLOR_BLACK,
                    max_width = left_w - Screen:scaleBySize(6),
                },
            },
            RightContainer:new{
                dimen = Geom:new{ w = right_w, h = row_h },
                TextWidget:new{
                    text = subtitle,
                    face = Font:getFace("cfont", 14),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    max_width = right_w - Screen:scaleBySize(4),
                },
            },
        }
        row_widget = CheckRow:new{
            content = row_group,
            show_parent = self,
            on_tap = function()
                self:toggleCode(code)
            end,
        }
    end

    return VerticalGroup:new{
        align = "left",
        row_widget,
        LineWidget:new{
            background = Blitbuffer.COLOR_GRAY_B,
            dimen = Geom:new{ w = row_w, h = Size.line.thin },
        },
    }
end

function PickerDialog:buildSectionHeader(text, row_w)
    local h = Screen:scaleBySize(34)
    return FrameContainer:new{
        width = row_w,
        bordersize = 0,
        margin = 0,
        padding_left = Screen:scaleBySize(6),
        padding_right = Screen:scaleBySize(6),
        padding_top = Screen:scaleBySize(4),
        padding_bottom = Screen:scaleBySize(4),
        background = Blitbuffer.COLOR_GRAY_E,
        LeftContainer:new{
            dimen = Geom:new{ w = row_w - Screen:scaleBySize(12), h = h - Screen:scaleBySize(8) },
            TextWidget:new{
                text = text,
                face = Font:getFace("cfont", 14),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
                max_width = row_w - Screen:scaleBySize(12),
            },
        },
    }
end

--- Build a wrapped tab bar (supports >5 user-added categories cleanly across multiple rows).
function PickerDialog:buildWrappedTabBar(items, active_id, on_select, font_size, max_w)
    local gap = Screen:scaleBySize(5)
    local rows_vg = VerticalGroup:new{ align = "left" }
    local cur_row = { align = "center" }
    local cur_w = 0
    local row_cnt = 0

    for _, it in ipairs(items) do
        local is_act = (it.id == active_id)
        local btn = Button:new{
            text = it.label,
            text_font_size = font_size or 14,
            text_font_bold = is_act,
            preselect = is_act,
            bordersize = Size.border.thin,
            radius = Size.radius.button,
            padding_h = Screen:scaleBySize(9),
            padding_v = Screen:scaleBySize(5),
            show_parent = self,
            callback = function() on_select(it.id) end,
        }
        local bw = btn:getSize().w
        if cur_w > 0 and (cur_w + gap + bw) > max_w then
            if row_cnt > 0 then
                rows_vg[#rows_vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(5) }
            end
            rows_vg[#rows_vg + 1] = HorizontalGroup:new(cur_row)
            row_cnt = row_cnt + 1
            cur_row = { align = "center", btn }
            cur_w = bw
        else
            if cur_w > 0 then
                cur_row[#cur_row + 1] = HorizontalSpan:new{ width = gap }
                cur_w = cur_w + gap
            end
            cur_row[#cur_row + 1] = btn
            cur_w = cur_w + bw
        end
    end
    if #cur_row > 0 then
        if row_cnt > 0 then
            rows_vg[#rows_vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(5) }
        end
        rows_vg[#rows_vg + 1] = HorizontalGroup:new(cur_row)
    end
    return rows_vg
end

function PickerDialog:buildUI()
    if self.scroll_container and self.scroll_container.onCloseWidget then
        self.scroll_container:onCloseWidget()
    end

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local pad_h = Screen:scaleBySize(18)
    local pad_v = Screen:scaleBySize(16)
    local content_w = screen_w - pad_h * 2
    local sb_w = (ScrollableContainer.getScrollbarWidth and ScrollableContainer:getScrollbarWidth())
        or Screen:scaleBySize(18)
    local list_w = content_w - sb_w - Screen:scaleBySize(6)

    -- Header (Fig21/Fig22: title is "國際同業")
    local title_str
    if self.mode == "indices" then
        title_str = "挑選各國大盤指數"
    else
        title_str = "國際同業"
    end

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

    local right_hdr
    if self.mode == "catalog" then
        -- Fig2 & Fig2-1: Magnifying glass search icon sits to the left of the pencil edit icon in BOTH view & edit mode
        local hdr_search_btn = IconButton:new{
            icon_name = "search",
            icon_size = Screen:scaleBySize(22),
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(10),
            padding_v = Screen:scaleBySize(6),
            show_parent = self,
            callback = function() self:openCatalogSearchDialog() end,
        }
        local manage_btn = IconButton:new{
            icon_name = "pencil",
            icon_size = Screen:scaleBySize(22),
            preselect = self.manage_mode,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(10),
            padding_v = Screen:scaleBySize(6),
            show_parent = self,
            callback = function() self:toggleEditMode() end,
        }
        right_hdr = HorizontalGroup:new{
            align = "center",
            hdr_search_btn,
            HorizontalSpan:new{ width = Screen:scaleBySize(8) },
            manage_btn,
            HorizontalSpan:new{ width = Screen:scaleBySize(8) },
            close_btn,
        }
    elseif self.mode == "peers" then
        local hdr_search_btn = IconButton:new{
            icon_name = "search",
            icon_size = Screen:scaleBySize(22),
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(10),
            padding_v = Screen:scaleBySize(6),
            show_parent = self,
            callback = function() self:openCatalogSearchDialog() end,
        }
        right_hdr = HorizontalGroup:new{
            align = "center",
            hdr_search_btn,
            HorizontalSpan:new{ width = Screen:scaleBySize(8) },
            close_btn,
        }
    else
        right_hdr = close_btn
    end

    local right_w = right_hdr:getSize().w
    local header_h = math.max(right_hdr:getSize().h, Screen:scaleBySize(38))
    local header_row = HorizontalGroup:new{
        align = "center",
        LeftContainer:new{
            dimen = Geom:new{ w = content_w - right_w, h = header_h },
            TextWidget:new{
                text = title_str,
                face = Font:getFace("tfont", 22),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
                max_width = content_w - right_w - Screen:scaleBySize(8),
            },
        },
        RightContainer:new{
            dimen = Geom:new{ w = right_w, h = header_h },
            right_hdr,
        },
    }

    -- Filter bars & edit toolbar (for "catalog" and "peers" modes)
    local filter_group = nil
    local filter_h = 0
    if self.mode == "catalog" or self.mode == "peers" then
        local reg_bar = self:buildWrappedTabBar(GlobalCatalog.REGIONS, self.active_region, function(rid)
            self.active_region = rid
            self:rebuildPreservingScroll()
        end, 14, content_w)

        local sec_items = {}
        for _, s in ipairs(self.sectors) do
            sec_items[#sec_items + 1] = { id = s.id, label = s.label }
        end
        local sec_bar = self:buildWrappedTabBar(sec_items, self.active_sector, function(sid)
            self.active_sector = sid
            self:rebuildPreservingScroll()
        end, 14, content_w)

        local fg_items = {
            align = "left",
            reg_bar,
            VerticalSpan:new{ width = Screen:scaleBySize(6) },
            sec_bar,
        }

        if self.mode == "catalog" and self.manage_mode then
            local mg_gap = Screen:scaleBySize(5)
            local function mgBtn(txt, bold, cb)
                return Button:new{
                    text = txt,
                    text_font_size = 13,
                    text_font_bold = bold or false,
                    bordersize = Size.border.default,
                    radius = Size.radius.button,
                    padding_h = Screen:scaleBySize(7),
                    padding_v = Screen:scaleBySize(5),
                    show_parent = self,
                    callback = cb,
                }
            end
            local mg_icon_sz = Screen:scaleBySize(19)
            local undo_icon_btn = IconButton:new{
                icon_name = "undo",
                icon_size = mg_icon_sz,
                bordersize = Size.border.default,
                radius = Size.radius.button,
                padding_h = Screen:scaleBySize(7),
                padding_v = Screen:scaleBySize(5),
                show_parent = self,
                callback = function() self:undoActiveCategoryEdits() end,
            }
            -- Fig2-1: Search icon moved to top-right left of pencil; edit row has [+ 新增類別] [類別改名] [刪除類別] [+ 加入個股] [↶]
            local mg_btns = {
                mgBtn("+ 新增類別", true, function() self:openAddCategoryDialog() end),
                mgBtn("類別改名", false, function() self:openRenameCategoryDialog() end),
                mgBtn("刪除類別", false, function() self:deleteActiveCategory() end),
                mgBtn("+ 加入個股", true, function() self:openSymbolSearchDialog(true) end),
                undo_icon_btn,
            }
            local mg_vg = VerticalGroup:new{ align = "left" }
            local cur_row = { align = "center" }
            local cur_w = 0
            local r_cnt = 0
            for _, b in ipairs(mg_btns) do
                local bw = b:getSize().w
                if cur_w > 0 and (cur_w + mg_gap + bw) > content_w then
                    if r_cnt > 0 then
                        mg_vg[#mg_vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(5) }
                    end
                    mg_vg[#mg_vg + 1] = HorizontalGroup:new(cur_row)
                    r_cnt = r_cnt + 1
                    cur_row = { align = "center", b }
                    cur_w = bw
                else
                    if cur_w > 0 then
                        cur_row[#cur_row + 1] = HorizontalSpan:new{ width = mg_gap }
                        cur_w = cur_w + mg_gap
                    end
                    cur_row[#cur_row + 1] = b
                    cur_w = cur_w + bw
                end
            end
            if #cur_row > 0 then
                if r_cnt > 0 then
                    mg_vg[#mg_vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(5) }
                end
                mg_vg[#mg_vg + 1] = HorizontalGroup:new(cur_row)
            end
            fg_items[#fg_items + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
            fg_items[#fg_items + 1] = mg_vg
        end

        filter_group = VerticalGroup:new(fg_items)
        filter_h = filter_group:getSize().h + Screen:scaleBySize(10)
    end

    -- Build list rows (ONLY active category stocks; never append 8-page selected stocks at bottom!)
    local list_col = VerticalGroup:new{ align = "left" }
    if self.mode == "indices" then
        local order = { "TW", "US", "JP", "KR", "CN", "EU" }
        for _, reg in ipairs(order) do
            local items = {}
            for _, idx in ipairs(GlobalCatalog.INDICES) do
                if idx.region == reg then items[#items + 1] = idx end
            end
            if #items > 0 then
                local r_lbl = GlobalCatalog.REGION_LABEL[reg] or reg
                list_col[#list_col + 1] = self:buildSectionHeader(r_lbl .. "市場指數", list_w)
                for _, idx in ipairs(items) do
                    local sub = string.format("%s · %s", idx.code, idx.currency or "")
                    list_col[#list_col + 1] = self:buildCheckItemRow(
                        idx.code, idx.name, sub, list_w, self.checked[idx.code] == true
                    )
                end
            end
        end
    else
        local sec = self:getActiveSectorObj()
        if sec then
            list_col[#list_col + 1] = self:buildSectionHeader(sec.full_label or sec.label, list_w)
            local shown = 0
            for _, st in ipairs(sec.stocks or {}) do
                if self.active_region == "ALL" or st.region == self.active_region then
                    local r_short = GlobalCatalog.REGION_SHORT[st.region] or st.region
                    local sub = string.format("[%s] %s · %s", r_short, st.code, st.currency or "")
                    list_col[#list_col + 1] = self:buildCheckItemRow(
                        st.code, st.name, sub, list_w, self.checked[st.code] == true, sec, st
                    )
                    shown = shown + 1
                end
            end
            if shown == 0 then
                list_col[#list_col + 1] = FrameContainer:new{
                    width = list_w,
                    bordersize = 0,
                    padding = Screen:scaleBySize(16),
                    background = Blitbuffer.COLOR_WHITE,
                    TextWidget:new{
                        text = self.manage_mode
                            and "此類別於本市場尚無個股，請點上方「+ 加入個股」新增。"
                            or "此市場於本類別暫無個股，請切換市場或點右上角放大鏡搜尋。",
                        face = Font:getFace("cfont", 14),
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                        max_width = list_w - Screen:scaleBySize(32),
                    },
                }
            end
        end
    end

    -- Footer action bar (fig2 & fig2-1: removed completely in catalog mode; peers mode keeps only 套用)
    local footer_btns = { align = "center" }
    local status_str = ""
    local has_footer = true

    if self.mode == "indices" then
        status_str = string.format("已選 %d 個大盤", self:countChecked())
        footer_btns[#footer_btns + 1] = Button:new{
            text = "套用",
            text_font_size = 16,
            text_font_bold = true,
            preselect = true,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(16),
            padding_v = Screen:scaleBySize(7),
            show_parent = self,
            callback = function() self:confirmSelection() end,
        }
    elseif self.mode == "catalog" then
        -- Fig2 & Fig2-1: Search icon moved to top-right left of pencil -> NO bottom footer in view or edit mode!
        status_str = ""
        has_footer = false
    else
        -- mode == "peers": search icon in top-right, Return icon closes without saving -> ONLY 套用 in footer!
        status_str = string.format("已勾選 %d 檔", self:countChecked())
        footer_btns[#footer_btns + 1] = Button:new{
            text = "套用",
            text_font_size = 16,
            text_font_bold = true,
            preselect = true,
            bordersize = Size.border.default,
            radius = Size.radius.window,
            padding_h = Screen:scaleBySize(16),
            padding_v = Screen:scaleBySize(7),
            show_parent = self,
            callback = function() self:confirmSelection() end,
        }
    end

    local footer_row = nil
    local footer_total_h = 0
    if has_footer then
        local btns_group = HorizontalGroup:new(footer_btns)
        local btns_size = btns_group:getSize()
        if status_str ~= "" then
            local foot_l_w = math.max(Screen:scaleBySize(70), content_w - btns_size.w - Screen:scaleBySize(8))
            footer_row = HorizontalGroup:new{
                align = "center",
                LeftContainer:new{
                    dimen = Geom:new{ w = foot_l_w, h = btns_size.h },
                    TextWidget:new{
                        text = status_str,
                        face = Font:getFace("cfont", 15),
                        bold = true,
                        fgcolor = Blitbuffer.COLOR_BLACK,
                        max_width = foot_l_w,
                    },
                },
                HorizontalSpan:new{ width = math.max(0, content_w - foot_l_w - btns_size.w) },
                btns_group,
            }
        else
            footer_row = RightContainer:new{
                dimen = Geom:new{ w = content_w, h = btns_size.h },
                btns_group,
            }
        end
        footer_total_h = Screen:scaleBySize(10) + btns_size.h
    end

    local fixed_h = pad_v * 2
        + header_h + Screen:scaleBySize(10)
        + filter_h
        + Size.line.medium
        + footer_total_h

    local scroll_h = math.max(Screen:scaleBySize(160), screen_h - fixed_h)
    self.scroll_container = ScrollableContainer:new{
        dimen = Geom:new{ w = content_w, h = scroll_h },
        show_parent = self,
        list_col,
    }
    self.cropping_widget = self.scroll_container

    local col = VerticalGroup:new{
        align = "left",
        header_row,
        VerticalSpan:new{ width = Screen:scaleBySize(10) },
    }
    if filter_group then
        col[#col + 1] = filter_group
        col[#col + 1] = VerticalSpan:new{ width = Screen:scaleBySize(10) }
    end
    col[#col + 1] = LineWidget:new{
        background = Blitbuffer.COLOR_BLACK,
        dimen = Geom:new{ w = content_w, h = Size.line.medium },
    }
    col[#col + 1] = self.scroll_container
    if footer_row then
        col[#col + 1] = VerticalSpan:new{ width = Screen:scaleBySize(10) }
        col[#col + 1] = footer_row
    end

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
        col,
    }
end

function PickerDialog:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
    return true
end

function PickerDialog:onScreenResize()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self:rebuildPreservingScroll()
    return false
end

function PickerDialog:onClose()
    -- Fig38: Auto-exit edit mode and stage all categories' changes before returning (no export popup here!)
    if self.mode == "catalog" and self.manage_mode then
        self:commitAndExitEditMode(true)
    end
    UIManager:close(self)
    return true
end

function PickerDialog:onCloseWidget()
    if self.scroll_container and self.scroll_container.onCloseWidget then
        self.scroll_container:onCloseWidget()
    end
    UIManager:setDirty(nil, "ui")
end

return PickerDialog
