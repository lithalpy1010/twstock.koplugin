--[[--
Pure-LuaJIT Standard Excel (.xlsx OOXML) Codec for 股市看盤168 (v2.8.0).

Zero external CLI dependencies on Kindle & Android KOReader:
1. `ExcelCodec.encodeBackupToXlsx(payload)`:
   Generates a genuine, standards-compliant OOXML `.xlsx` ZIP archive directly in pure LuaJIT
   (4 styled worksheets: 自選頁面, 國際同業類別, 大盤挑選, 系統設定).
   Opens natively in Microsoft Excel, Google Sheets, WPS Office, Apple Numbers & LibreOffice Calc.
2. `ExcelCodec.importExcelFile(fs_path, base_payload)`:
   Reads `.xlsx` (OOXML ZIP — supports both STORE and DEFLATE via LuaJIT FFI libz with unzip fallback),
   performs strict schema/header/market/page validation, and converts to `stock168_backup.json` payload.
--]]

local GlobalCatalog = require("global_catalog")

local ExcelCodec = {}

local REGION_TO_ZH = {
    TW = "台股",
    US = "美股",
    CN = "陸股",
    JP = "日股",
    KR = "韓股",
    HK = "陸股",
    EU = "歐股",
}

local ZH_TO_REGION = {
    ["台股"] = "TW", ["台灣"] = "TW", ["台"] = "TW", ["TW"] = "TW",
    ["美股"] = "US", ["美國"] = "US", ["美"] = "US", ["US"] = "US",
    ["陸股"] = "CN", ["中國"] = "CN", ["中"] = "CN", ["陸"] = "CN", ["港股"] = "CN", ["CN"] = "CN", ["HK"] = "CN",
    ["日股"] = "JP", ["日本"] = "JP", ["日"] = "JP", ["JP"] = "JP",
    ["韓股"] = "KR", ["韓國"] = "KR", ["韓"] = "KR", ["KR"] = "KR",
    ["歐股"] = "EU", ["歐洲"] = "EU", ["歐"] = "EU", ["EU"] = "EU",
}

local function xmlEscape(s)
    local out = tostring(s or "")
        :gsub("&", "&amp;")
        :gsub("<", "&lt;")
        :gsub(">", "&gt;")
        :gsub('"', "&quot;")
        :gsub("'", "&apos;")
    return out
end

local function xmlUnescape(s)
    if not s then return "" end
    local out = s:gsub("&#x([0-9A-Fa-f]+);", function(h)
        local n = tonumber(h, 16)
        return (n and n < 128) and string.char(n) or ""
    end):gsub("&#(%d+);", function(d)
        local n = tonumber(d)
        return (n and n < 128) and string.char(n) or ""
    end):gsub("&lt;", "<")
        :gsub("&gt;", ">")
        :gsub("&quot;", '"')
        :gsub("&apos;", "'")
        :gsub("&amp;", "&")
    return out
end

local function trim(s)
    local out = tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")
    return out
end

--------------------------------------------------------------------------------
-- Pure-LuaJIT ZIP Writer (STORE method 0 + IEEE 802.3 CRC-32) & Reader (STORE + DEFLATE)
--------------------------------------------------------------------------------

local ok_bit, bit = pcall(require, "bit")

local CRC_TABLE = nil
local function crc32(data)
    if ok_bit and bit then
        if not CRC_TABLE then
            CRC_TABLE = {}
            for i = 0, 255 do
                local c = i
                for _ = 1, 8 do
                    if bit.band(c, 1) ~= 0 then
                        c = bit.bxor(0xEDB88320, bit.rshift(c, 1))
                    else
                        c = bit.rshift(c, 1)
                    end
                end
                CRC_TABLE[i] = c
            end
        end
        local c = 0xFFFFFFFF
        for i = 1, #data do
            local b = data:byte(i)
            c = bit.bxor(CRC_TABLE[bit.band(bit.bxor(c, b), 0xFF)], bit.rshift(c, 8))
        end
        local res = bit.bxor(c, 0xFFFFFFFF)
        if res < 0 then res = res + 4294967296 end
        return res
    end
    -- Pure-Lua fallback (if bit library unavailable)
    local function bxor(a, b)
        local r, p = 0, 1
        while a > 0 or b > 0 do
            local ra, rb = a % 2, b % 2
            if ra ~= rb then r = r + p end
            a = (a - ra) / 2
            b = (b - rb) / 2
            p = p * 2
        end
        return r
    end
    if not CRC_TABLE then
        CRC_TABLE = {}
        for i = 0, 255 do
            local c = i
            for _ = 1, 8 do
                if (c % 2) == 1 then
                    c = bxor(3988292384, (c - 1) / 2)
                else
                    c = c / 2
                end
            end
            CRC_TABLE[i] = c
        end
    end
    local c = 4294967295
    for i = 1, #data do
        local idx = bxor(c % 256, data:byte(i))
        c = bxor(CRC_TABLE[idx], math.floor(c / 256))
    end
    return bxor(c, 4294967295)
end

local function u16(n)
    n = math.floor(n or 0) % 65536
    return string.char(n % 256, math.floor(n / 256) % 256)
end

local function u32(n)
    n = math.floor(n or 0)
    if n < 0 then n = n + 4294967296 end
    return string.char(
        n % 256,
        math.floor(n / 256) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 16777216) % 256
    )
end

local function readU16(s, pos)
    local b1, b2 = s:byte(pos, pos + 1)
    if not b2 then return nil end
    return b1 + b2 * 256
end

local function readU32(s, pos)
    local b1, b2, b3, b4 = s:byte(pos, pos + 3)
    if not b4 then return nil end
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

--- Pack an array of `{ name = "xl/workbook.xml", data = "..." }` entries into a standard ZIP binary string.
local function packZipStore(entries)
    local body = {}
    local cdir = {}
    local offset = 0
    -- Fixed valid DOS timestamp (2026-12-15 12:00:00)
    local dos_time = u16(0x6000)
    local dos_date = u16(0x5D8F)

    for _, ent in ipairs(entries) do
        local name = ent.name
        local data = ent.data or ""
        local crc = crc32(data)
        local sz = #data

        -- Local File Header (30 bytes + name + data)
        local lfh = "PK\3\4"
            .. u16(20)          -- version needed (2.0)
            .. u16(0x0800)      -- general purpose flag (UTF-8 filenames)
            .. u16(0)           -- compression method: 0 = STORE
            .. dos_time .. dos_date
            .. u32(crc)
            .. u32(sz)
            .. u32(sz)
            .. u16(#name)
            .. u16(0)           -- extra length
            .. name
        body[#body + 1] = lfh
        body[#body + 1] = data

        -- Central Directory Header (46 bytes + name)
        local cdh = "PK\1\2"
            .. u16(20)          -- version made by
            .. u16(20)          -- version needed
            .. u16(0x0800)      -- UTF-8 flag
            .. u16(0)           -- compression method: STORE
            .. dos_time .. dos_date
            .. u32(crc)
            .. u32(sz)
            .. u32(sz)
            .. u16(#name)
            .. u16(0)           -- extra length
            .. u16(0)           -- comment length
            .. u16(0)           -- disk start
            .. u16(0)           -- internal attr
            .. u32(0)           -- external attr
            .. u32(offset)      -- relative offset of local header
            .. name
        cdir[#cdir + 1] = cdh

        offset = offset + #lfh + sz
    end

    local cdir_str = table.concat(cdir)
    local eocd = "PK\5\6"
        .. u16(0)               -- disk number
        .. u16(0)               -- start disk
        .. u16(#entries)        -- entries on this disk
        .. u16(#entries)        -- total entries
        .. u32(#cdir_str)       -- central dir size
        .. u32(offset)          -- central dir offset
        .. u16(0)               -- comment length

    return table.concat(body) .. cdir_str .. eocd
end

-- Raw DEFLATE decompressor using LuaJIT FFI + system/KOReader libz (works on Kindle & Android!)
local _zlib_ready = nil
local _zlib_lib = nil
local _ffi = nil

local function initZlib()
    if _zlib_ready ~= nil then return _zlib_ready end
    local ok_f, ffi = pcall(require, "ffi")
    if not ok_f or not ffi then
        _zlib_ready = false
        return false
    end
    local ok_def = pcall(function()
        ffi.cdef[[
            typedef struct z_stream_s {
                const unsigned char *next_in;
                unsigned int avail_in;
                unsigned long total_in;
                unsigned char *next_out;
                unsigned int avail_out;
                unsigned long total_out;
                const char *msg;
                void *state;
                void *zalloc;
                void *zfree;
                void *opaque;
                int data_type;
                unsigned long adler;
                unsigned long reserved;
            } z_stream;
            const char *zlibVersion(void);
            int inflateInit2_(z_stream *strm, int windowBits, const char *version, int stream_size);
            int inflate(z_stream *strm, int flush);
            int inflateEnd(z_stream *strm);
        ]]
    end)
    local ok_z, z = pcall(ffi.load, "z")
    if not ok_z or not z then
        ok_z, z = pcall(ffi.load, "libz.so.1")
    end
    if not ok_z or not z then
        ok_z, z = pcall(ffi.load, "libz.so")
    end
    if ok_z and z then
        _ffi = ffi
        _zlib_lib = z
        _zlib_ready = true
        return true
    end
    _zlib_ready = false
    return false
end

local function inflateRawDeflate(comp_data, expected_size)
    if not initZlib() then return nil end
    local ffi = _ffi
    local z = _zlib_lib
    local strm = ffi.new("z_stream")
    local ver = z.zlibVersion()
    -- -15 = raw deflate (no zlib/gzip header, exact ZIP method 8 format)
    if z.inflateInit2_(strm, -15, ver, ffi.sizeof("z_stream")) ~= 0 then
        return nil
    end

    local in_buf = ffi.cast("const unsigned char *", comp_data)
    strm.next_in = in_buf
    strm.avail_in = #comp_data

    local chunk_sz = math.max(16384, (expected_size and expected_size > 0 and expected_size < 4194304) and (expected_size + 64) or 65536)
    local out_buf = ffi.new("unsigned char[?]", chunk_sz)
    local chunks = {}
    local ret = 0

    while true do
        strm.next_out = out_buf
        strm.avail_out = chunk_sz
        ret = z.inflate(strm, 0) -- Z_NO_FLUSH
        local produced = chunk_sz - tonumber(strm.avail_out)
        if produced > 0 then
            chunks[#chunks + 1] = ffi.string(out_buf, produced)
        end
        if ret == 1 then -- Z_STREAM_END
            break
        elseif ret ~= 0 then -- error (Z_DATA_ERROR, etc.)
            z.inflateEnd(strm)
            return nil
        elseif strm.avail_in == 0 and produced == 0 then
            break
        end
    end

    z.inflateEnd(strm)
    return table.concat(chunks)
end

--- Read all entries from a ZIP binary string (supports STORE natively + DEFLATE via libz FFI).
-- Falls back to `unzip -p` if DEFLATE cannot be decompressed via FFI.
local function readZipMap(raw, fs_path)
    -- Locate End of Central Directory record (PK\5\6) near end of file
    local search_start = math.max(1, #raw - 65557)
    local eocd_pos = nil
    for p = #raw - 21, search_start, -1 do
        if raw:sub(p, p + 3) == "PK\5\6" then
            eocd_pos = p
            break
        end
    end
    if not eocd_pos then
        return nil, "無效的 .xlsx 壓縮格式（找不到 ZIP 目錄結尾）"
    end

    local total_entries = readU16(raw, eocd_pos + 10)
    local cdir_offset = readU32(raw, eocd_pos + 16)
    if not total_entries or not cdir_offset then
        return nil, "無效的 .xlsx ZIP 標頭"
    end

    local files = {}
    local pos = cdir_offset + 1
    for _ = 1, total_entries do
        if raw:sub(pos, pos + 3) ~= "PK\1\2" then break end
        local method = readU16(raw, pos + 10)
        local comp_sz = readU32(raw, pos + 20)
        local uncomp_sz = readU32(raw, pos + 24)
        local name_len = readU16(raw, pos + 28)
        local extra_len = readU16(raw, pos + 30)
        local comm_len = readU16(raw, pos + 32)
        local lfh_off = readU32(raw, pos + 42)
        local name = raw:sub(pos + 46, pos + 45 + name_len)
        pos = pos + 46 + name_len + extra_len + comm_len

        -- Jump to Local File Header to extract entry bytes
        local lp = lfh_off + 1
        if raw:sub(lp, lp + 3) == "PK\3\4" then
            local l_name_len = readU16(raw, lp + 26) or 0
            local l_extra_len = readU16(raw, lp + 28) or 0
            local data_start = lp + 30 + l_name_len + l_extra_len
            local comp_bytes = raw:sub(data_start, data_start + comp_sz - 1)

            if method == 0 then
                files[name] = comp_bytes
            elseif method == 8 then
                local plain = inflateRawDeflate(comp_bytes, uncomp_sz)
                if plain then
                    files[name] = plain
                elseif fs_path then
                    -- Secondary fallback via unzip -p
                    local safe_zip = fs_path:gsub("'", "'\\''")
                    local safe_ent = name:gsub("'", "'\\''")
                    local p_cmd = io.popen(string.format("unzip -p '%s' '%s' 2>/dev/null", safe_zip, safe_ent), "r")
                    if p_cmd then
                        files[name] = p_cmd:read("*a")
                        p_cmd:close()
                    end
                end
            end
        end
    end

    return files, nil
end

--------------------------------------------------------------------------------
-- Export: Backup Payload -> Standard Multi-Sheet OOXML Excel (.xlsx)
--------------------------------------------------------------------------------

local function colIndexToLetters(idx)
    local out = ""
    local n = idx
    while n > 0 do
        local rem = (n - 1) % 26
        out = string.char(65 + rem) .. out
        n = math.floor((n - 1) / 26)
    end
    return out
end

local function buildXlsxWorksheetXml(rows, col_widths)
    local out = {
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n',
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\n',
    }
    if col_widths and #col_widths > 0 then
        out[#out + 1] = ' <cols>\n'
        for i, w in ipairs(col_widths) do
            out[#out + 1] = string.format('  <col min="%d" max="%d" width="%.1f" customWidth="1"/>\n', i, i, w)
        end
        out[#out + 1] = ' </cols>\n'
    end
    out[#out + 1] = ' <sheetData>\n'
    for r_idx, row in ipairs(rows) do
        local style_attr = (r_idx == 1) and ' s="1"' or ' s="0"'
        out[#out + 1] = string.format('  <row r="%d">', r_idx)
        for c_idx, val in ipairs(row) do
            local ref = colIndexToLetters(c_idx) .. tostring(r_idx)
            if type(val) == "number" then
                out[#out + 1] = string.format('<c r="%s"%s><v>%s</v></c>', ref, style_attr, tostring(val))
            elseif val ~= nil and tostring(val) ~= "" then
                out[#out + 1] = string.format('<c r="%s" t="inlineStr"%s><is><t>%s</t></is></c>', ref, style_attr, xmlEscape(val))
            else
                out[#out + 1] = string.format('<c r="%s" t="inlineStr"%s><is><t></t></is></c>', ref, style_attr)
            end
        end
        out[#out + 1] = '</row>\n'
    end
    out[#out + 1] = ' </sheetData>\n</worksheet>\n'
    return table.concat(out)
end

local function buildBackupSheetsData(payload)
    -- Sheet 1: 自選頁面
    local s1_rows = {
        { "頁碼", "頁面名稱", "順序", "市場", "代號", "股票名稱", "幣別", "小數位" },
    }
    local pages = payload.pages or {}
    for p_idx = 1, 8 do
        local p = pages[p_idx] or { name = "頁面 " .. tostring(p_idx), items = {} }
        local p_name = (type(p.name) == "string" and p.name ~= "") and p.name or ("頁面 " .. tostring(p_idx))
        local items = p.items or {}
        if #items == 0 then
            s1_rows[#s1_rows + 1] = { p_idx, p_name, "", "", "", "", "", "" }
        else
            for seq, it in ipairs(items) do
                local is_gl = (it.ex == "global" or it.is_global == true)
                local mkt = is_gl and (REGION_TO_ZH[it.region] or "美股") or "台股"
                local cur = is_gl and (it.currency or "USD") or "TWD"
                local dec = (it.decimals ~= nil) and tonumber(it.decimals) or ""
                s1_rows[#s1_rows + 1] = { p_idx, p_name, seq, mkt, it.code or "", it.name or "", cur, dec }
            end
        end
    end

    -- Sheet 2: 國際同業類別
    local s2_rows = {
        { "類別ID", "類別名稱", "完整說明", "市場", "代號", "股票名稱", "幣別", "小數位" },
    }
    local sectors = payload.custom_sectors or GlobalCatalog.cloneSectors()
    for _, sec in ipairs(sectors) do
        local stocks = sec.stocks or {}
        if #stocks == 0 then
            s2_rows[#s2_rows + 1] = { sec.id or "", sec.label or "", sec.full_label or "", "", "", "", "", "" }
        else
            for _, st in ipairs(stocks) do
                local mkt = REGION_TO_ZH[st.region] or "美股"
                local dec = (st.decimals ~= nil) and tonumber(st.decimals) or ""
                s2_rows[#s2_rows + 1] = {
                    sec.id or "",
                    sec.label or "",
                    sec.full_label or sec.label or "",
                    mkt,
                    st.code or "",
                    st.name or "",
                    st.currency or "USD",
                    dec,
                }
            end
        end
    end

    -- Sheet 3: 大盤挑選
    local s3_rows = {
        { "順序", "指數代號", "指數名稱", "地區" },
    }
    for seq, code in ipairs(payload.selected_indices or GlobalCatalog.DEFAULT_SELECTED_INDICES) do
        local info = GlobalCatalog.getIndexInfo(code)
        local nm = info and info.name or code
        local reg = info and (REGION_TO_ZH[info.region] or info.region) or ""
        s3_rows[#s3_rows + 1] = { seq, code, nm, reg }
    end

    -- Sheet 4: 系統設定
    local s4_rows = {
        { "設定項目", "設定值", "說明" },
        { "peer_display_mode", tostring(payload.peer_display_mode or "indent"), "indent=縮排 / grouped=分區" },
        { "refresh_mode", tonumber(payload.refresh_mode) or 10, "更新頻率（秒）：10 / 30 / 60 / 0=手動" },
        { "keep_awake", (payload.keep_awake == false) and "false" or "true", "禁止自動休眠：true / false" },
        { "full_refresh_every", tonumber(payload.full_refresh_every) or 20, "定期全刷次數：10 / 20 / 50 / 0=停用" },
        { "active_page", tonumber(payload.active_page) or 1, "預設頁碼（1-8）" },
    }

    return {
        { name = "自選頁面", rows = s1_rows, widths = { 8, 16, 8, 10, 14, 24, 10, 10 } },
        { name = "國際同業類別", rows = s2_rows, widths = { 14, 16, 26, 10, 14, 22, 10, 10 } },
        { name = "大盤挑選", rows = s3_rows, widths = { 8, 16, 22, 10 } },
        { name = "系統設定", rows = s4_rows, widths = { 22, 16, 36 } },
    }
end

local NEWS_SCOPE_TO_ZH = {
    index_TW = "台股大盤",
    index_US = "美股大盤",
    index_CN = "陸港大盤",
    index_JP = "日股大盤",
    index_KR = "韓股大盤",
    index_OTHER = "其他大盤",
    stock_TW = "台股個股",
    stock_GLOBAL = "國際個股",
}

local NEWS_ZH_TO_SCOPE = {
    ["台股大盤"] = "index_TW", ["台灣大盤"] = "index_TW", ["index_TW"] = "index_TW",
    ["美股大盤"] = "index_US", ["美國大盤"] = "index_US", ["index_US"] = "index_US",
    ["陸港大盤"] = "index_CN", ["陸股大盤"] = "index_CN", ["中港大盤"] = "index_CN", ["index_CN"] = "index_CN",
    ["日股大盤"] = "index_JP", ["日本大盤"] = "index_JP", ["index_JP"] = "index_JP",
    ["韓股大盤"] = "index_KR", ["韓國大盤"] = "index_KR", ["index_KR"] = "index_KR",
    ["其他大盤"] = "index_OTHER", ["歐股大盤"] = "index_OTHER", ["全球大盤"] = "index_OTHER", ["index_OTHER"] = "index_OTHER",
    ["台股個股"] = "stock_TW", ["台灣個股"] = "stock_TW", ["stock_TW"] = "stock_TW",
    ["國際個股"] = "stock_GLOBAL", ["海外個股"] = "stock_GLOBAL", ["外國個股"] = "stock_GLOBAL", ["stock_GLOBAL"] = "stock_GLOBAL",
}

local NEWS_DRIVER_VALID = {
    moneydj_search = true,
    cnyes_category = true,
    cnyes_search = true,
    rss = true,
}

local function buildNewsSourcesSheetRows(sources)
    local rows = {
        { "啟用", "適用範圍", "優先順序", "來源名稱", "解析類型", "清單網址範本", "內文區塊標籤", "備註說明" },
    }
    for idx, s in ipairs(sources or {}) do
        rows[#rows + 1] = {
            (s.enabled == false) and "否" or "是",
            NEWS_SCOPE_TO_ZH[s.scope] or tostring(s.scope or "台股個股"),
            tonumber(s.priority) or idx,
            tostring(s.name or ""),
            tostring(s.driver or "rss"),
            tostring(s.url_template or ""),
            tostring(s.article_tag or ""),
            tostring(s.note or ""),
        }
    end
    return rows
end

local function buildNewsGuideSheetRows()
    return {
        { "欄位名稱", "填寫說明與範例" },
        { "啟用", "填「是」啟用、「否」停用（也接受 Y / N / true / false / 1 / 0）" },
        { "適用範圍", "可填：台股大盤、美股大盤、陸港大盤、日股大盤、韓股大盤、其他大盤、台股個股、國際個股" },
        { "優先順序", "數字越小越優先（1, 2, 3…）；個股來源若第 1 順位不足 3 則，會自動由下一順位補齊" },
        { "來源名稱", "顯示在新聞清單上的媒體名稱（例如：MoneyDJ理財網、鉅亨網、Yahoo奇摩股市、經濟日報）" },
        { "解析類型", "可填：moneydj_search（MoneyDJ搜尋）、cnyes_category（鉅亨網分類）、cnyes_search（鉅亨網搜尋）、rss（通用RSS，任何財經站RSS皆適用）" },
        { "清單網址範本", "必須為 http:// 或 https:// 開頭，可使用變數：{query}=搜尋關鍵字、{code}=股票代號、{name}=股票中文名、{limit}=抓幾則" },
        { "內文區塊標籤", "選填。點標題抓全文時擷取的 HTML 標籤（例如 article）；鉅亨網自帶全文可留空" },
        { "操作流程", "1. 在手機或電腦修改「新聞來源」分頁後存檔 (.xlsx)  2. 傳回 Kindle  3. 於 KOReader 選單按「更新新聞來源清單 → 匯入還原」即自動轉成 .json 並立即生效" },
    }
end

local function packWorkbookXlsx(sheet_defs)
    local ct_overrides = {
        ' <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\n',
        ' <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>\n',
    }
    local wb_sheets = {}
    local wb_rels = {}
    for i, sd in ipairs(sheet_defs) do
        ct_overrides[#ct_overrides + 1] = string.format(
            ' <Override PartName="/xl/worksheets/sheet%d.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\n',
            i
        )
        wb_sheets[#wb_sheets + 1] = string.format('  <sheet name="%s" sheetId="%d" r:id="rId%d"/>\n', xmlEscape(sd.name), i, i)
        wb_rels[#wb_rels + 1] = string.format(
            ' <Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet%d.xml"/>\n',
            i, i
        )
    end
    wb_rels[#wb_rels + 1] = string.format(
        ' <Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>\n',
        #sheet_defs + 1
    )

    local content_types = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        .. '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\n'
        .. ' <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\n'
        .. ' <Default Extension="xml" ContentType="application/xml"/>\n'
        .. table.concat(ct_overrides)
        .. '</Types>\n'

    local root_rels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        .. '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\n'
        .. ' <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>\n'
        .. '</Relationships>\n'

    local workbook_xml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        .. '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"'
        .. ' xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\n'
        .. ' <sheets>\n' .. table.concat(wb_sheets) .. ' </sheets>\n'
        .. '</workbook>\n'

    local workbook_rels_xml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        .. '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\n'
        .. table.concat(wb_rels)
        .. '</Relationships>\n'

    -- Excel-compliant styles.xml (fills[0]=none, fills[1]=gray125 REQUIRED by Excel, fills[2]=header fill)
    local styles_xml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        .. '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\n'
        .. ' <fonts count="2">\n'
        .. '  <font><sz val="11"/><name val="Calibri"/></font>\n'
        .. '  <font><b/><sz val="11"/><name val="Calibri"/></font>\n'
        .. ' </fonts>\n'
        .. ' <fills count="3">\n'
        .. '  <fill><patternFill patternType="none"/></fill>\n'
        .. '  <fill><patternFill patternType="gray125"/></fill>\n'
        .. '  <fill><patternFill patternType="solid"><fgColor rgb="FFE8ECEF"/><bgColor indexed="64"/></patternFill></fill>\n'
        .. ' </fills>\n'
        .. ' <borders count="2">\n'
        .. '  <border><left/><right/><top/><bottom/><diagonal/></border>\n'
        .. '  <border><left style="thin"/><right style="thin"/><top style="thin"/><bottom style="thin"/><diagonal/></border>\n'
        .. ' </borders>\n'
        .. ' <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>\n'
        .. ' <cellXfs count="2">\n'
        .. '  <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>\n'
        .. '  <xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1"/>\n'
        .. ' </cellXfs>\n'
        .. '</styleSheet>\n'

    local zip_entries = {
        { name = "[Content_Types].xml", data = content_types },
        { name = "_rels/.rels", data = root_rels },
        { name = "xl/workbook.xml", data = workbook_xml },
        { name = "xl/_rels/workbook.xml.rels", data = workbook_rels_xml },
        { name = "xl/styles.xml", data = styles_xml },
    }
    for i, sd in ipairs(sheet_defs) do
        zip_entries[#zip_entries + 1] = {
            name = string.format("xl/worksheets/sheet%d.xml", i),
            data = buildXlsxWorksheetXml(sd.rows, sd.widths),
        }
    end

    return packZipStore(zip_entries), nil
end

--- Encode backup payload table into a genuine standard OOXML `.xlsx` ZIP binary string.
function ExcelCodec.encodeBackupToXlsx(payload)
    if type(payload) ~= "table" then
        return nil, "無效的設定資料"
    end

    local sheet_defs = buildBackupSheetsData(payload)
    if type(payload.custom_news_sources) == "table" and #payload.custom_news_sources > 0 then
        sheet_defs[#sheet_defs + 1] = {
            name = "新聞來源",
            rows = buildNewsSourcesSheetRows(payload.custom_news_sources),
            widths = { 8, 12, 10, 16, 16, 62, 14, 34 },
        }
    end
    return packWorkbookXlsx(sheet_defs)
end

--- Encode news sources table into a dedicated human-friendly OOXML `.xlsx` workbook (新聞來源 + 填寫說明).
function ExcelCodec.encodeNewsSourcesToXlsx(sources)
    if type(sources) ~= "table" or #sources == 0 then
        return nil, "無新聞來源資料可匯出"
    end
    local sheet_defs = {
        {
            name = "新聞來源",
            rows = buildNewsSourcesSheetRows(sources),
            widths = { 8, 12, 10, 16, 16, 62, 14, 34 },
        },
        {
            name = "填寫說明",
            rows = buildNewsGuideSheetRows(),
            widths = { 16, 76 },
        },
    }
    return packWorkbookXlsx(sheet_defs)
end

-- Keep backward-compatible alias
ExcelCodec.encodeBackupToXls = ExcelCodec.encodeBackupToXlsx

--------------------------------------------------------------------------------
-- Import: Parse .xlsx (OOXML ZIP) Worksheets
--------------------------------------------------------------------------------

local function colLettersToIndex(letters)
    local idx = 0
    for i = 1, #letters do
        idx = idx * 26 + (letters:byte(i) - 64)
    end
    return idx
end

local function parseSharedStrings(ss_xml)
    local shared = {}
    if not ss_xml or ss_xml == "" then return shared end
    for si in ss_xml:gmatch("<si[^>]*>(.-)</si>") do
        local parts = {}
        for t in si:gmatch("<t[^>]*>(.-)</t>") do
            parts[#parts + 1] = xmlUnescape(t)
        end
        shared[#shared + 1] = table.concat(parts)
    end
    return shared
end

local function parseXlsxWorksheetXml(ws_xml, shared)
    local rows = {}
    for row_body in ws_xml:gmatch("<row[^>]*>(.-)</row>") do
        local row = {}
        local col_idx = 0
        local pos = 1
        while true do
            local cs, ce, c_attrs, self_close = row_body:find("<c([^>]*)(/?)>", pos)
            if not cs then break end
            local c_inner = ""
            if self_close == "/" then
                pos = ce + 1
            else
                local close_s, close_e = row_body:find("</c>", ce + 1, true)
                if not close_s then break end
                c_inner = row_body:sub(ce + 1, close_s - 1)
                pos = close_e + 1
            end

            local ref = c_attrs:match('r="([A-Z]+)%d+"')
            if ref then
                col_idx = colLettersToIndex(ref)
            else
                col_idx = col_idx + 1
            end

            local cell_type = c_attrs:match('t="([^"]+)"')
            local val = ""
            if cell_type == "s" then
                local si_idx = tonumber(c_inner:match("<v>(%d+)</v>"))
                val = (si_idx and shared[si_idx + 1]) or ""
            elseif cell_type == "inlineStr" then
                local parts = {}
                for t in c_inner:gmatch("<t[^>]*>(.-)</t>") do
                    parts[#parts + 1] = xmlUnescape(t)
                end
                val = table.concat(parts)
            else
                local v = c_inner:match("<v>(.-)</v>")
                if v then val = xmlUnescape(v) end
            end
            row[col_idx] = val
        end
        rows[#rows + 1] = row
    end
    return rows
end

local function parseXlsxBinary(raw, fs_path)
    local files, zerr = readZipMap(raw, fs_path)
    if not files then
        return nil, zerr
    end

    local wb_xml = files["xl/workbook.xml"]
    if not wb_xml or wb_xml == "" then
        return nil, "無法解析 .xlsx 檔案（缺少 xl/workbook.xml）"
    end
    local rels_xml = files["xl/_rels/workbook.xml.rels"] or ""
    local shared = parseSharedStrings(files["xl/sharedStrings.xml"])

    local rel_target = {}
    for rel_tag in rels_xml:gmatch("<Relationship[^>]+>") do
        local rid = rel_tag:match('Id="([^"]+)"')
        local target = rel_tag:match('Target="([^"]+)"')
        if rid and target then
            target = target:gsub("^/", "")
            if not target:match("^xl/") then target = "xl/" .. target end
            rel_target[rid] = target
        end
    end

    local sheets = {}
    local idx = 0
    for sheet_tag in wb_xml:gmatch("<sheet[^>]+>") do
        idx = idx + 1
        local sname = xmlUnescape(sheet_tag:match('name="([^"]+)"') or ("Sheet" .. idx))
        local rid = sheet_tag:match('r:id="([^"]+)"') or sheet_tag:match('id="([^"]+)"')
        local target = (rid and rel_target[rid]) or string.format("xl/worksheets/sheet%d.xml", idx)
        local ws_xml = files[target]
        if ws_xml and ws_xml ~= "" then
            sheets[sname] = parseXlsxWorksheetXml(ws_xml, shared)
        end
    end

    if next(sheets) == nil then
        return nil, "無法讀取 .xlsx 內的工作表資料（請確認檔案未損毀或加密）"
    end
    return sheets, nil
end

--------------------------------------------------------------------------------
-- Strict Validation & Conversion: Parsed Worksheets -> stock168_backup.json payload
--------------------------------------------------------------------------------

local function parseEnabledFlag(raw)
    local v = trim(raw):lower()
    if v == "" or v == "是" or v == "y" or v == "yes" or v == "true" or v == "1" or v == "開" or v == "啟用" then
        return true, true
    elseif v == "否" or v == "n" or v == "no" or v == "false" or v == "0" or v == "關" or v == "停用" then
        return false, true
    end
    return nil, false
end

--- Validate and convert a parsed `新聞來源` worksheet into normalized news source entries.
local function parseNewsSourcesSheet(rows)
    if type(rows) ~= "table" or #rows < 2 then
        return nil, "格式檢查失敗：「新聞來源」工作表至少需包含表頭與 1 筆新聞來源"
    end
    if trim(rows[1][1]) ~= "啟用" or trim(rows[1][2]) ~= "適用範圍" or trim(rows[1][6]) ~= "清單網址範本" then
        return nil, "格式檢查失敗：「新聞來源」表頭不符（第 1 列需為：啟用｜適用範圍｜優先順序｜來源名稱｜解析類型｜清單網址範本｜內文區塊標籤｜備註說明）"
    end

    local out = {}
    local enabled_cnt = 0
    for r = 2, #rows do
        local row = rows[r]
        local en_raw = trim(row[1])
        local scope_raw = trim(row[2])
        local prio_raw = trim(row[3])
        local name = trim(row[4])
        local driver = trim(row[5]):lower()
        local url_tpl = trim(row[6])
        local art_tag = trim(row[7])
        local note = trim(row[8])

        if en_raw ~= "" or scope_raw ~= "" or name ~= "" or url_tpl ~= "" then
            local en_val, en_ok = parseEnabledFlag(en_raw)
            if not en_ok then
                return nil, string.format("格式檢查失敗：「新聞來源」第 %d 列「啟用」欄位「%s」無效（請填 是／否）", r, en_raw)
            end
            local scope = NEWS_ZH_TO_SCOPE[scope_raw]
            if not scope then
                return nil, string.format("格式檢查失敗：「新聞來源」第 %d 列「適用範圍」無效：「%s」（請填 台股大盤／美股大盤／陸港大盤／日股大盤／韓股大盤／其他大盤／台股個股／國際個股）", r, scope_raw)
            end
            local prio = tonumber(prio_raw)
            if prio_raw ~= "" and (not prio or prio < 1) then
                return nil, string.format("格式檢查失敗：「新聞來源」第 %d 列「優先順序」需為正整數（目前為「%s」）", r, prio_raw)
            end
            prio = prio and math.floor(prio) or (#out + 1)
            if driver == "" then
                driver = "rss"
            end
            if not NEWS_DRIVER_VALID[driver] then
                return nil, string.format("格式檢查失敗：「新聞來源」第 %d 列「解析類型」無效：「%s」（可填 moneydj_search／cnyes_category／cnyes_search／rss）", r, driver)
            end
            if not url_tpl:match("^https?://.+") then
                return nil, string.format("格式檢查失敗：「新聞來源」第 %d 列「清單網址範本」需以 http:// 或 https:// 開頭", r)
            end
            if art_tag ~= "" and not art_tag:match("^[%w_%-]+$") then
                return nil, string.format("格式檢查失敗：「新聞來源」第 %d 列「內文區塊標籤」格式無效：「%s」（例如填 article 或留空）", r, art_tag)
            end
            if en_val then enabled_cnt = enabled_cnt + 1 end
            out[#out + 1] = {
                enabled = en_val,
                scope = scope,
                priority = prio,
                name = (name ~= "") and name or "自訂新聞",
                driver = driver,
                url_template = url_tpl,
                article_tag = art_tag,
                note = note,
            }
        end
    end

    if #out == 0 then
        return nil, "格式檢查失敗：「新聞來源」工作表內沒有任何有效資料列"
    end
    if enabled_cnt == 0 then
        return nil, "格式檢查失敗：「新聞來源」至少需啟用 1 筆來源"
    end
    local summary = string.format("共 %d 筆新聞來源（啟用 %d 筆）", #out, enabled_cnt)
    return out, summary
end

function ExcelCodec.validateAndConvertSheets(sheets, base_payload)
    if type(sheets) ~= "table" then
        return nil, "Excel 檔案內容無效，無法解析工作表"
    end

    local s1 = sheets["自選頁面"]
    local s2 = sheets["國際同業類別"]
    if not s1 and not s2 then
        return nil, "格式檢查失敗：缺少必要工作表「自選頁面」或「國際同業類別」"
    end

    local out = {
        app = "股市看盤168",
        schema_version = 4,
        pages = {},
        active_page = (base_payload and base_payload.active_page) or 1,
        selected_indices = (base_payload and base_payload.selected_indices) or GlobalCatalog.DEFAULT_SELECTED_INDICES,
        custom_sectors = (base_payload and base_payload.custom_sectors) or GlobalCatalog.cloneSectors(),
        custom_indices = base_payload and base_payload.custom_indices or nil,
        custom_market_hours = base_payload and base_payload.custom_market_hours or nil,
        alerts = (base_payload and base_payload.alerts) or {},
        peer_display_mode = (base_payload and base_payload.peer_display_mode) or "indent",
        refresh_mode = (base_payload and base_payload.refresh_mode) or 10,
        keep_awake = (base_payload and base_payload.keep_awake ~= false),
        full_refresh_every = (base_payload and base_payload.full_refresh_every) or 20,
    }

    local total_stocks = 0

    -- 1. Validate & parse 自選頁面
    if s1 then
        if #s1 < 1 or trim(s1[1][1]) ~= "頁碼" or trim(s1[1][5]) ~= "代號" then
            return nil, "格式檢查失敗：「自選頁面」表頭不符（第 1 列需為：頁碼｜頁面名稱｜順序｜市場｜代號｜股票名稱｜幣別｜小數位）"
        end
        local pages = {}
        for i = 1, 8 do
            pages[i] = { name = "頁面 " .. tostring(i), items = {} }
        end
        for r = 2, #s1 do
            local row = s1[r]
            local p_num = tonumber(trim(row[1]))
            local p_name = trim(row[2])
            local mkt_raw = trim(row[4])
            local code = trim(row[5]):upper()
            local name = trim(row[6])
            local cur = trim(row[7]):upper()
            local dec_raw = trim(row[8])

            if p_num or p_name ~= "" or code ~= "" then
                if not p_num or p_num < 1 or p_num > 8 or math.floor(p_num) ~= p_num then
                    return nil, string.format("格式檢查失敗：「自選頁面」第 %d 列頁碼無效（必須為 1～8 的整數）", r)
                end
                if p_name ~= "" then
                    pages[p_num].name = p_name
                end
                if code ~= "" then
                    local reg = ZH_TO_REGION[mkt_raw]
                    if mkt_raw ~= "" and not reg then
                        return nil, string.format("格式檢查失敗：「自選頁面」第 %d 列市場「%s」無效（請填 台股／美股／陸股／日股／韓股）", r, mkt_raw)
                    end
                    if not reg then
                        if code:match("^%d%d%d%d+[A-Z]?$") then
                            reg = "TW"
                        else
                            reg = GlobalCatalog.inferRegionAndCurrency(code)
                        end
                    end
                    local is_gl = (reg ~= "TW")
                    if is_gl then
                        local inf_reg, inf_cur, inf_dec = GlobalCatalog.inferRegionAndCurrency(code)
                        local dec = (dec_raw ~= "") and tonumber(dec_raw) or inf_dec
                        pages[p_num].items[#pages[p_num].items + 1] = {
                            code = code,
                            ex = "global",
                            name = (name ~= "") and name or code,
                            region = reg or inf_reg,
                            currency = (cur ~= "") and cur or inf_cur,
                            decimals = dec,
                            is_global = true,
                        }
                    else
                        pages[p_num].items[#pages[p_num].items + 1] = {
                            code = code,
                            ex = "",
                            name = (name ~= "") and name or code,
                        }
                    end
                    total_stocks = total_stocks + 1
                end
            end
        end
        out.pages = pages
    elseif base_payload and base_payload.pages then
        out.pages = base_payload.pages
    end

    -- 2. Validate & parse 國際同業類別
    if s2 then
        if #s2 < 1 or trim(s2[1][1]) ~= "類別ID" or trim(s2[1][5]) ~= "代號" then
            return nil, "格式檢查失敗：「國際同業類別」表頭不符（第 1 列需為：類別ID｜類別名稱｜完整說明｜市場｜代號｜股票名稱｜幣別｜小數位）"
        end
        local sectors = {}
        local sec_map = {}
        for r = 2, #s2 do
            local row = s2[r]
            local sid = trim(row[1])
            local slbl = trim(row[2])
            local sfull = trim(row[3])
            local mkt_raw = trim(row[4])
            local code = trim(row[5]):upper()
            local name = trim(row[6])
            local cur = trim(row[7]):upper()
            local dec_raw = trim(row[8])

            if sid ~= "" or slbl ~= "" or code ~= "" then
                if slbl == "" then
                    return nil, string.format("格式檢查失敗：「國際同業類別」第 %d 列缺少類別名稱", r)
                end
                if sid == "" then
                    sid = "cat_" .. tostring(#sectors + 1)
                end
                local sec = sec_map[sid]
                if not sec then
                    sec = {
                        id = sid,
                        label = slbl,
                        full_label = (sfull ~= "") and sfull or slbl,
                        stocks = {},
                    }
                    sec_map[sid] = sec
                    sectors[#sectors + 1] = sec
                end
                if code ~= "" then
                    local reg = ZH_TO_REGION[mkt_raw]
                    if mkt_raw ~= "" and not reg then
                        return nil, string.format("格式檢查失敗：「國際同業類別」第 %d 列市場「%s」無效（請填 美股／陸股／日股／韓股）", r, mkt_raw)
                    end
                    local inf_reg, inf_cur, inf_dec = GlobalCatalog.inferRegionAndCurrency(code)
                    reg = reg or inf_reg
                    if reg == "TW" then
                        return nil, string.format("格式檢查失敗：「國際同業類別」第 %d 列不可填入台股代號「%s」", r, code)
                    end
                    local dec = (dec_raw ~= "") and tonumber(dec_raw) or inf_dec
                    sec.stocks[#sec.stocks + 1] = {
                        code = code,
                        region = reg,
                        name = (name ~= "") and name or code,
                        currency = (cur ~= "") and cur or inf_cur,
                        decimals = dec,
                    }
                end
            end
        end
        if #sectors == 0 then
            return nil, "格式檢查失敗：「國際同業類別」至少需包含 1 個類別"
        end
        out.custom_sectors = sectors
    end

    -- 3. Optional: 大盤挑選
    local s3 = sheets["大盤挑選"]
    if s3 and #s3 >= 2 then
        local indices = {}
        local seen = {}
        for r = 2, #s3 do
            local code = trim(s3[r][2])
            if code ~= "" and not seen[code] then
                seen[code] = true
                indices[#indices + 1] = code
            end
        end
        if #indices > 0 then
            out.selected_indices = indices
        end
    end

    -- 4. Optional: 系統設定
    local s4 = sheets["系統設定"]
    if s4 and #s4 >= 2 then
        for r = 2, #s4 do
            local k = trim(s4[r][1])
            local v = trim(s4[r][2])
            if k == "peer_display_mode" and (v == "indent" or v == "grouped") then
                out.peer_display_mode = v
            elseif k == "refresh_mode" then
                local rm = tonumber(v)
                if rm == 0 or rm == 10 or rm == 30 or rm == 60 then
                    out.refresh_mode = rm
                end
            elseif k == "keep_awake" then
                out.keep_awake = (v:lower() ~= "false" and v ~= "0")
            elseif k == "full_refresh_every" then
                local fe = tonumber(v)
                if fe and fe >= 0 then out.full_refresh_every = math.floor(fe) end
            elseif k == "active_page" then
                local ap = tonumber(v)
                if ap and ap >= 1 and ap <= 8 then out.active_page = math.floor(ap) end
            end
        end
    end

    -- 5. Optional: 新聞來源 (also supported inside full stock168_backup.xlsx)
    local s5 = sheets["新聞來源"]
    if s5 and #s5 >= 2 then
        local ns_list, ns_err = parseNewsSourcesSheet(s5)
        if not ns_list then
            return nil, ns_err
        end
        out.custom_news_sources = ns_list
    end

    local summary = string.format("8 頁共 %d 檔個股、%d 個國際類別", total_stocks, #(out.custom_sectors or {}))
    if out.custom_news_sources then
        summary = summary .. string.format("、%d 筆新聞來源", #out.custom_news_sources)
    end
    return out, summary
end

--- Parse and validate a standard `.xlsx` (OOXML ZIP) file on disk for full backup restore.
function ExcelCodec.importExcelFile(fs_path, base_payload)
    local f, ferr = io.open(fs_path, "rb")
    if not f then
        return nil, "找不到檔案：" .. tostring(fs_path) .. "\n(" .. tostring(ferr or "") .. ")"
    end
    local head = f:read(4) or ""
    f:seek("set", 0)
    local raw = f:read("*a")
    f:close()

    if not raw or raw == "" then
        return nil, "Excel 檔案內容為空"
    end

    if head:sub(1, 2) ~= "PK" then
        return nil, "不支援此檔案格式，請使用標準「Excel 活頁簿 (*.xlsx)」格式儲存後再匯入。"
    end

    local sheets, err = parseXlsxBinary(raw, fs_path)
    if not sheets then
        return nil, err or "無法解析 .xlsx 檔案"
    end

    return ExcelCodec.validateAndConvertSheets(sheets, base_payload)
end

--- Parse and validate a standalone news sources `.xlsx` file (must contain「新聞來源」sheet).
function ExcelCodec.importNewsSourcesExcel(fs_path)
    local f, ferr = io.open(fs_path, "rb")
    if not f then
        return nil, "找不到檔案：" .. tostring(fs_path) .. "\n(" .. tostring(ferr or "") .. ")"
    end
    local head = f:read(4) or ""
    f:seek("set", 0)
    local raw = f:read("*a")
    f:close()

    if not raw or raw == "" then
        return nil, "Excel 檔案內容為空"
    end
    if head:sub(1, 2) ~= "PK" then
        return nil, "不支援此檔案格式，請使用標準「Excel 活頁簿 (*.xlsx)」格式儲存後再匯入。"
    end

    local sheets, err = parseXlsxBinary(raw, fs_path)
    if not sheets then
        return nil, err or "無法解析 .xlsx 檔案"
    end

    local ns_sheet = sheets["新聞來源"]
    if not ns_sheet then
        return nil, "格式檢查失敗：找不到「新聞來源」工作表，請先透過「下載.xlsx範本」產生範本後再修改匯入。"
    end

    return parseNewsSourcesSheet(ns_sheet)
end

return ExcelCodec
