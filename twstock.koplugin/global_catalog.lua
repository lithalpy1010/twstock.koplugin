--[[--
Curated Catalog of Global Market Indices & Industry-Grouped Peer Stocks
(Taiwan, US/ADR, China/HK, Japan, South Korea) — All displayed in Traditional Chinese.

Every symbol in this catalog is verified against Yahoo Finance v8 API
(Taiwan indices t00/o00 use official TWSE MIS / TPEx APIs).
--]]

local GlobalCatalog = {}

GlobalCatalog.DEFAULT_SELECTED_INDICES = { "t00", "o00", "TXF_NIGHT", "^SOX", "^IXIC", ".TOPX" }

GlobalCatalog.REGIONS = {
    { id = "ALL", label = "全部" },
    { id = "US",  label = "美股" },
    { id = "CN",  label = "陸股" },
    { id = "JP",  label = "日股" },
    { id = "KR",  label = "韓股" },
}

GlobalCatalog.REGION_SHORT = {
    TW = "台",
    US = "美",
    CN = "陸",
    JP = "日",
    KR = "韓",
    EU = "歐",
}

GlobalCatalog.REGION_LABEL = {
    TW = "台灣",
    US = "美股",
    CN = "陸股",
    JP = "日股",
    KR = "韓股",
    EU = "歐股",
}

-- Base selectable market indices across TW, US, JP, KR, CN/HK
GlobalCatalog.BASE_INDICES = {
    -- Taiwan (TWSE MIS + TAIFEX Night Futures)
    { code = "t00",       ex = "tse",    region = "TW", name = "加權指數",   currency = "TWD", decimals = 2 },
    { code = "o00",       ex = "otc",    region = "TW", name = "櫃買指數",   currency = "TWD", decimals = 2 },
    { code = "TXF_NIGHT", ex = "taifex", region = "TW", name = "台指期夜盤", currency = "TWD", decimals = 0 },
    -- United States
    { code = "^SOX",      ex = "global", region = "US", name = "費城半導體", currency = "USD", decimals = 2 },
    { code = "^IXIC",     ex = "global", region = "US", name = "那斯達克",   currency = "USD", decimals = 2 },
    { code = "^GSPC",     ex = "global", region = "US", name = "標普 500",   currency = "USD", decimals = 2 },
    { code = "^DJI",      ex = "global", region = "US", name = "道瓊工業",   currency = "USD", decimals = 2 },
    -- Japan
    { code = "^N225",     ex = "global", region = "JP", name = "日經 225",   currency = "JPY", decimals = 2 },
    { code = ".TOPX",     ex = "cnbc",   region = "JP", name = "日本東證指", currency = "JPY", decimals = 2 },
    -- South Korea
    { code = "^KS11",     ex = "global", region = "KR", name = "韓國 KOSPI", currency = "KRW", decimals = 2 },
    { code = "^KQ11",     ex = "global", region = "KR", name = "韓國 KOSDAQ", currency = "KRW", decimals = 2 },
    -- China / Hong Kong
    { code = "000001.SS", ex = "global", region = "CN", name = "上證指數",   currency = "CNY", decimals = 2 },
    { code = "399001.SZ", ex = "global", region = "CN", name = "深證成指",   currency = "CNY", decimals = 2 },
    { code = "000300.SS", ex = "global", region = "CN", name = "滬深 300",   currency = "CNY", decimals = 2 },
    { code = "^HSI",      ex = "global", region = "CN", name = "香港恆生",   currency = "HKD", decimals = 2 },
}

-- Extended indices (US extended/night futures, VIX, Russell 2000, Europe) added via 「更新大盤指數列表」
GlobalCatalog.EXTENDED_INDICES = {
    { code = "NQ=F",      ex = "global", region = "US", name = "那指期貨(夜盤)", currency = "USD", decimals = 2 },
    { code = "ES=F",      ex = "global", region = "US", name = "標普期貨(夜盤)", currency = "USD", decimals = 2 },
    { code = "YM=F",      ex = "global", region = "US", name = "道瓊期貨(夜盤)", currency = "USD", decimals = 0 },
    { code = "RTY=F",     ex = "global", region = "US", name = "羅素期貨(夜盤)", currency = "USD", decimals = 2 },
    { code = "^RUT",      ex = "global", region = "US", name = "羅素 2000",      currency = "USD", decimals = 2 },
    { code = "^VIX",      ex = "global", region = "US", name = "VIX 恐慌指數",   currency = "USD", decimals = 2 },
    { code = "^GDAXI",    ex = "global", region = "EU", name = "德國 DAX",       currency = "EUR", decimals = 2 },
    { code = "^FTSE",     ex = "global", region = "EU", name = "英國富時 100",   currency = "GBP", decimals = 2 },
}

-- Active runtime index catalog (initialized from BASE_INDICES; updated via setCustomIndices / mergeExtendedIndices)
GlobalCatalog.INDICES = {}
for _, it in ipairs(GlobalCatalog.BASE_INDICES) do
    GlobalCatalog.INDICES[#GlobalCatalog.INDICES + 1] = {
        code = it.code, ex = it.ex, region = it.region,
        name = it.name, currency = it.currency, decimals = it.decimals,
    }
end

-- Industry-grouped global peer stocks (all Japanese & Korean names localized to Traditional Chinese)
GlobalCatalog.SECTORS = {
    {
        id = "semi",
        label = "半導體",
        full_label = "半導體與晶圓代工",
        stocks = {
            -- US (incl. ADRs)
            { code = "TSM",       region = "US", name = "台積電 ADR",  currency = "USD", decimals = 2 },
            { code = "NVDA",      region = "US", name = "輝達",        currency = "USD", decimals = 2 },
            { code = "AMD",       region = "US", name = "超微",        currency = "USD", decimals = 2 },
            { code = "INTC",      region = "US", name = "英特爾",      currency = "USD", decimals = 2 },
            { code = "AVGO",      region = "US", name = "博通",        currency = "USD", decimals = 2 },
            { code = "QCOM",      region = "US", name = "高通",        currency = "USD", decimals = 2 },
            { code = "MU",        region = "US", name = "美光",        currency = "USD", decimals = 2 },
            { code = "ASML",      region = "US", name = "艾司摩爾 ADR", currency = "USD", decimals = 2 },
            { code = "AMAT",      region = "US", name = "應用材料",    currency = "USD", decimals = 2 },
            { code = "LRCX",      region = "US", name = "科林研發",    currency = "USD", decimals = 2 },
            { code = "ARM",       region = "US", name = "安謀 ADR",    currency = "USD", decimals = 2 },
            { code = "UMC",       region = "US", name = "聯電 ADR",    currency = "USD", decimals = 2 },
            { code = "ASX",       region = "US", name = "日月光 ADR",  currency = "USD", decimals = 2 },
            -- Japan
            { code = "8035.T",    region = "JP", name = "東京威力科創", currency = "JPY", decimals = 0 },
            { code = "6857.T",    region = "JP", name = "愛德萬測試",  currency = "JPY", decimals = 0 },
            { code = "6146.T",    region = "JP", name = "迪思科",      currency = "JPY", decimals = 0 },
            { code = "6723.T",    region = "JP", name = "瑞薩電子",    currency = "JPY", decimals = 0 },
            { code = "6920.T",    region = "JP", name = "雷泰光電",    currency = "JPY", decimals = 0 },
            { code = "4063.T",    region = "JP", name = "信越化學",    currency = "JPY", decimals = 0 },
            { code = "7735.T",    region = "JP", name = "思可林",      currency = "JPY", decimals = 0 },
            -- Korea
            { code = "005930.KS", region = "KR", name = "三星電子",    currency = "KRW", decimals = 0 },
            { code = "000660.KS", region = "KR", name = "SK海力士",    currency = "KRW", decimals = 0 },
            { code = "042700.KS", region = "KR", name = "韓美半導體",  currency = "KRW", decimals = 0 },
            -- China / HK
            { code = "0981.HK",   region = "CN", name = "中芯國際-港", currency = "HKD", decimals = 2 },
            { code = "688981.SS", region = "CN", name = "中芯國際-A",  currency = "CNY", decimals = 2 },
            { code = "688012.SS", region = "CN", name = "中微公司",    currency = "CNY", decimals = 2 },
            { code = "002371.SZ", region = "CN", name = "北方華創",    currency = "CNY", decimals = 2 },
            { code = "1347.HK",   region = "CN", name = "華虹半導體",  currency = "HKD", decimals = 2 },
        },
    },
    {
        id = "ai_tech",
        label = "AI/電子",
        full_label = "AI 伺服器與消費電子",
        stocks = {
            -- US
            { code = "AAPL",      region = "US", name = "蘋果",        currency = "USD", decimals = 2 },
            { code = "MSFT",      region = "US", name = "微軟",        currency = "USD", decimals = 2 },
            { code = "GOOGL",     region = "US", name = "Google",      currency = "USD", decimals = 2 },
            { code = "AMZN",      region = "US", name = "亞馬遜",      currency = "USD", decimals = 2 },
            { code = "META",      region = "US", name = "Meta",        currency = "USD", decimals = 2 },
            { code = "SMCI",      region = "US", name = "美超微",      currency = "USD", decimals = 2 },
            { code = "DELL",      region = "US", name = "戴爾",        currency = "USD", decimals = 2 },
            { code = "HPE",       region = "US", name = "慧與科技",    currency = "USD", decimals = 2 },
            { code = "ORCL",      region = "US", name = "甲骨文",      currency = "USD", decimals = 2 },
            -- Japan
            { code = "6758.T",    region = "JP", name = "索尼",        currency = "JPY", decimals = 0 },
            { code = "6981.T",    region = "JP", name = "村田製作所",  currency = "JPY", decimals = 0 },
            { code = "6594.T",    region = "JP", name = "日本電產",    currency = "JPY", decimals = 0 },
            { code = "6861.T",    region = "JP", name = "基恩斯",      currency = "JPY", decimals = 0 },
            { code = "6762.T",    region = "JP", name = "TDK",         currency = "JPY", decimals = 0 },
            { code = "6954.T",    region = "JP", name = "發那科",      currency = "JPY", decimals = 0 },
            -- Korea
            { code = "066570.KS", region = "KR", name = "LG電子",      currency = "KRW", decimals = 0 },
            { code = "009150.KS", region = "KR", name = "三星電機",    currency = "KRW", decimals = 0 },
            { code = "035420.KS", region = "KR", name = "NAVER",       currency = "KRW", decimals = 0 },
            -- China / HK
            { code = "0700.HK",   region = "CN", name = "騰訊控股",    currency = "HKD", decimals = 2 },
            { code = "9988.HK",   region = "CN", name = "阿里巴巴",    currency = "HKD", decimals = 2 },
            { code = "1810.HK",   region = "CN", name = "小米集團",    currency = "HKD", decimals = 2 },
            { code = "0992.HK",   region = "CN", name = "聯想集團",    currency = "HKD", decimals = 2 },
            { code = "601138.SS", region = "CN", name = "工業富聯",    currency = "CNY", decimals = 2 },
            { code = "002475.SZ", region = "CN", name = "立訊精密",    currency = "CNY", decimals = 2 },
        },
    },
    {
        id = "pcb_mat",
        label = "PCB/材料",
        full_label = "PCB、載板與電子材料",
        stocks = {
            -- US
            { code = "TTMI",      region = "US", name = "TTM科技",     currency = "USD", decimals = 2 },
            { code = "GLW",       region = "US", name = "康寧",        currency = "USD", decimals = 2 },
            { code = "APH",       region = "US", name = "安費諾",      currency = "USD", decimals = 2 },
            -- Japan
            { code = "4062.T",    region = "JP", name = "揖斐電",      currency = "JPY", decimals = 0 },
            { code = "3436.T",    region = "JP", name = "勝高",        currency = "JPY", decimals = 0 },
            { code = "4004.T",    region = "JP", name = "力森諾科",    currency = "JPY", decimals = 0 },
            -- Korea
            { code = "009150.KS", region = "KR", name = "三星電機",    currency = "KRW", decimals = 0 },
            { code = "007660.KS", region = "KR", name = "梨樹佩塔西斯", currency = "KRW", decimals = 0 },
            -- China
            { code = "002938.SZ", region = "CN", name = "鵬鼎控股",    currency = "CNY", decimals = 2 },
            { code = "002916.SZ", region = "CN", name = "深南電路",    currency = "CNY", decimals = 2 },
            { code = "600183.SS", region = "CN", name = "生益科技",    currency = "CNY", decimals = 2 },
        },
    },
    {
        id = "ev_auto",
        label = "電動車",
        full_label = "電動車、電池與車用電子",
        stocks = {
            -- US
            { code = "TSLA",      region = "US", name = "特斯拉",      currency = "USD", decimals = 2 },
            { code = "ON",        region = "US", name = "安森美",      currency = "USD", decimals = 2 },
            { code = "NXPI",      region = "US", name = "恩智浦",      currency = "USD", decimals = 2 },
            { code = "RIVN",      region = "US", name = "Rivian",      currency = "USD", decimals = 2 },
            -- Japan
            { code = "7203.T",    region = "JP", name = "豐田汽車",    currency = "JPY", decimals = 0 },
            { code = "7267.T",    region = "JP", name = "本田汽車",    currency = "JPY", decimals = 0 },
            { code = "6902.T",    region = "JP", name = "電裝",        currency = "JPY", decimals = 0 },
            -- Korea
            { code = "005380.KS", region = "KR", name = "現代汽車",    currency = "KRW", decimals = 0 },
            { code = "000270.KS", region = "KR", name = "起亞汽車",    currency = "KRW", decimals = 0 },
            { code = "373220.KS", region = "KR", name = "LG新能源",    currency = "KRW", decimals = 0 },
            { code = "006400.KS", region = "KR", name = "三星SDI",     currency = "KRW", decimals = 0 },
            -- China / HK
            { code = "300750.SZ", region = "CN", name = "寧德時代",    currency = "CNY", decimals = 2 },
            { code = "1211.HK",   region = "CN", name = "比亞迪",      currency = "HKD", decimals = 2 },
            { code = "9868.HK",   region = "CN", name = "小鵬汽車",    currency = "HKD", decimals = 2 },
            { code = "2015.HK",   region = "CN", name = "理想汽車",    currency = "HKD", decimals = 2 },
        },
    },
    {
        id = "ship_fin",
        label = "航運/金融",
        full_label = "航運、能源與金融權值",
        stocks = {
            -- US
            { code = "JPM",       region = "US", name = "摩根大通",    currency = "USD", decimals = 2 },
            { code = "BRK-B",     region = "US", name = "波克夏 B",    currency = "USD", decimals = 2 },
            { code = "XOM",       region = "US", name = "艾克森美孚",  currency = "USD", decimals = 2 },
            { code = "ZIM",       region = "US", name = "以星航運",    currency = "USD", decimals = 2 },
            -- Japan
            { code = "9101.T",    region = "JP", name = "日本郵船",    currency = "JPY", decimals = 0 },
            { code = "9104.T",    region = "JP", name = "商船三井",    currency = "JPY", decimals = 0 },
            { code = "8306.T",    region = "JP", name = "三菱UFJ金融", currency = "JPY", decimals = 0 },
            { code = "8058.T",    region = "JP", name = "三菱商事",    currency = "JPY", decimals = 0 },
            -- Korea
            { code = "011200.KS", region = "KR", name = "韓新遠洋",    currency = "KRW", decimals = 0 },
            { code = "105560.KS", region = "KR", name = "KB金融",      currency = "KRW", decimals = 0 },
            -- China / HK
            { code = "1919.HK",   region = "CN", name = "中遠海控-港", currency = "HKD", decimals = 2 },
            { code = "601919.SS", region = "CN", name = "中遠海控-A",  currency = "CNY", decimals = 2 },
            { code = "2318.HK",   region = "CN", name = "中國平安",    currency = "HKD", decimals = 2 },
            { code = "600519.SS", region = "CN", name = "貴州茅台",    currency = "CNY", decimals = 2 },
        },
    },
}

-- Build fast lookup maps by symbol code
GlobalCatalog._index_map = {}
for _, idx in ipairs(GlobalCatalog.INDICES) do
    GlobalCatalog._index_map[idx.code] = idx
end

GlobalCatalog._stock_map = {}
for _, sec in ipairs(GlobalCatalog.SECTORS) do
    for _, st in ipairs(sec.stocks) do
        if not GlobalCatalog._stock_map[st.code] then
            GlobalCatalog._stock_map[st.code] = {
                code = st.code,
                ex = "global",
                region = st.region,
                name = st.name,
                currency = st.currency,
                decimals = st.decimals,
                sector = sec.id,
            }
        end
    end
end

function GlobalCatalog.getIndexInfo(code)
    return GlobalCatalog._index_map[code]
end

function GlobalCatalog.getStockInfo(code)
    return GlobalCatalog._stock_map[code]
end

function GlobalCatalog.inferRegionAndCurrency(code)
    local info = GlobalCatalog._stock_map[code] or GlobalCatalog._index_map[code]
    if info then
        return info.region, info.currency, info.decimals
    end
    if code:match("%.TW$") or code:match("%.TWO$") then
        return "TW", "TWD", 2
    elseif code:match("%.T$") then
        return "JP", "JPY", 0
    elseif code:match("%.KS$") or code:match("%.KQ$") then
        return "KR", "KRW", 0
    elseif code:match("%.HK$") then
        return "CN", "HKD", 2
    elseif code:match("%.SS$") or code:match("%.SZ$") then
        return "CN", "CNY", 2
    end
    return "US", "USD", 2
end

--- Return a deep copy of the built-in sector catalog so users can freely edit/add categories & stocks.
function GlobalCatalog.cloneSectors(src)
    local list = src or GlobalCatalog.SECTORS
    local out = {}
    for _, sec in ipairs(list) do
        local stocks_copy = {}
        for _, st in ipairs(sec.stocks or {}) do
            stocks_copy[#stocks_copy + 1] = {
                code = st.code,
                region = st.region,
                name = st.name,
                currency = st.currency,
                decimals = st.decimals,
            }
        end
        out[#out + 1] = {
            id = sec.id,
            label = sec.label,
            full_label = sec.full_label or sec.label,
            stocks = stocks_copy,
        }
    end
    return out
end

function GlobalCatalog.cloneIndices(src)
    local list = src or GlobalCatalog.INDICES
    local out = {}
    for _, it in ipairs(list) do
        if type(it) == "table" and it.code then
            out[#out + 1] = {
                code = it.code,
                ex = it.ex or "global",
                region = it.region or "US",
                name = it.name or it.code,
                currency = it.currency or "USD",
                decimals = it.decimals ~= nil and it.decimals or 2,
                is_custom = it.is_custom or nil,
            }
        end
    end
    return out
end

function GlobalCatalog.rebuildIndexMap()
    GlobalCatalog._index_map = {}
    for _, idx in ipairs(GlobalCatalog.INDICES) do
        GlobalCatalog._index_map[idx.code] = idx
    end
end

function GlobalCatalog.setCustomIndices(list)
    if type(list) == "table" and #list > 0 then
        GlobalCatalog.INDICES = GlobalCatalog.cloneIndices(list)
    else
        GlobalCatalog.INDICES = GlobalCatalog.cloneIndices(GlobalCatalog.BASE_INDICES)
    end
    GlobalCatalog.rebuildIndexMap()
end

--- Merge all built-in extended indices (e.g. US night futures NQ=F/ES=F/YM=F, VIX, Europe) into GlobalCatalog.INDICES.
-- Returns count of newly added indices.
function GlobalCatalog.mergeExtendedIndices()
    local existing = {}
    for _, it in ipairs(GlobalCatalog.INDICES) do
        existing[it.code] = true
    end
    local added = 0
    for _, ext in ipairs(GlobalCatalog.EXTENDED_INDICES) do
        if not existing[ext.code] then
            GlobalCatalog.INDICES[#GlobalCatalog.INDICES + 1] = {
                code = ext.code,
                ex = ext.ex,
                region = ext.region,
                name = ext.name,
                currency = ext.currency,
                decimals = ext.decimals,
            }
            existing[ext.code] = true
            added = added + 1
        end
    end
    GlobalCatalog.rebuildIndexMap()
    return added
end

function GlobalCatalog.addCustomIndex(entry)
    if type(entry) ~= "table" or not entry.code or entry.code == "" then
        return false
    end
    for _, it in ipairs(GlobalCatalog.INDICES) do
        if it.code == entry.code then
            it.name = entry.name or it.name
            GlobalCatalog.rebuildIndexMap()
            return true
        end
    end
    GlobalCatalog.INDICES[#GlobalCatalog.INDICES + 1] = {
        code = entry.code,
        ex = entry.ex or "global",
        region = entry.region or "US",
        name = entry.name or entry.code,
        currency = entry.currency or "USD",
        decimals = entry.decimals ~= nil and entry.decimals or 2,
        is_custom = true,
    }
    GlobalCatalog.rebuildIndexMap()
    return true
end

function GlobalCatalog.removeCustomIndex(code)
    for i, it in ipairs(GlobalCatalog.INDICES) do
        if it.code == code then
            table.remove(GlobalCatalog.INDICES, i)
            GlobalCatalog.rebuildIndexMap()
            return true
        end
    end
    return false
end

return GlobalCatalog
