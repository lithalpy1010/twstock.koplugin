# 股市看盤168 (`twstock.koplugin` v2.10.1)

專為經 **Véra 越獄的 Kindle**（Paperwhite 11/12 代、Basic 2022、Colorsoft、Scribe）與 **Android KOReader**（如 Pixel 7 Pro）設計的全方位電子紙即時看盤插件。

## 主要功能 (`v2.10.1`)

- **Kindle Scribe（1860×2480）深度流暢度最佳化**：非阻塞背景子程序抓取（`async_task.lua`）、圖示／走勢圖／K 線 Blitbuffer 離屏快取、視口裁切（Viewport Culling）、連段批次繪製、無變動免重繪與 eMMC 寫入節流，全系列 Kindle 皆適用。
- **極速載入的大盤總覽**：
  - 磁碟快取秒開＋兩階段漸進更新（先呈現台／美／日／韓／陸港大盤，再補齊台指期夜盤與日本東證指），各指數附當日迷你走勢圖，點擊即可進入明細。
  - 日期統一 `MM/DD HH:MM`，陸股統一標記 `[陸]`；休市／非盤中以淡灰階底色區分，且依各國開收盤時間於休市與週末自動停止背景抓取。
- **8 頁自選個股 ＋ 國際同業追蹤**：
  - 提供 8 個可自訂名稱的自選分頁（空白頁淡灰階區分），支援 **`模式：縮排`** 與 **`模式：分區`** 顯示。
  - 新增台股支援輸入 **代號或中文名稱**（可搭配獨立插件 `zhuyin.koplugin` 繁簡注音輸入法）；編輯模式支援拖曳手把（`≡`）與上下排序。
  - **國際同業** 瀏覽／編輯分離，內建美股（含 ADR）／陸股／日股／韓股產業清單（全面中文化），可自訂增刪類別與個股並自動檢核市場歸屬。
- **走勢預測 ＋ 電子紙 K 線圖 ＋ 即時新聞 ＋ 到價提醒**：
  - **走勢預測**：支援 `當日`（預設，橫軸固定完整開盤時段、強化 `前收` 粗虛線）、`5天`、`1月`、`3月`、`6月`，採四模型集成引擎與精簡 1/5 預測信賴區間。
  - **K 線圖**：支援 `5分／10分／30分／60分` 與 `日線／週線／月線／還原日`，空心黑框＝紅 K（漲）、實心黑盒＝綠 K（跌），附成交量與 `KD(9,3)`。
  - **即時新聞 & 到價提醒**：個股新聞優先串接 MoneyDJ 理財網完整全文（支援可捲動閱讀器），大盤串接鉅亨網／MoneyDJ 即時報導，並支援漲跌幅／目標高低價提醒。
- **標準 Excel `.xlsx` 範本匯出與內建檔案管理員選擇**：
  - 「設定備份與還原」內建標準 OOXML **`.xlsx`** 範本匯出（支援 Microsoft Excel／Google Sheets／WPS／Numbers／LibreOffice 開啟）與 **`.xlsx`／`.json`** 格式驗證匯入還原，並整合 KOReader 內建檔案管理員選擇路徑／檔案（未輸入檔名時預設同 `.json` 主檔名）。
- **可自由擴充新聞來源清單（`.xlsx` 編輯 → 自動轉存 `.json`）**：主選單新增「更新新聞來源清單」，可匯出標準 `.xlsx` 範本到手機／電腦修改網址、排序、開關或新增任意 RSS 來源，匯入後自動檢核並背景轉存 `/.settings/stock168_news_sources.json` 立即套用（亦同步納入 `stock168_backup.xlsx` 備份）。
- **動態擴充大盤清單與各國交易時間**：
  - 支援自動更新擴充大盤指數清單（美股期貨夜盤 `NQ=F`/`ES=F`/`YM=F`、VIX、歐股）與自動同步／手動編輯各國股市開收盤時間。

## 安裝方式（Kindle / Android KOReader）

1. 下載本專案（或至 **Releases** 下載 `twstock.koplugin.zip`）並解壓。
2. 將整個 **`twstock.koplugin`** 資料夾複製至 KOReader 插件目錄：
   - **Kindle**：`koreader/plugins/twstock.koplugin/`
   - **Android**：`/sdcard/koreader/plugins/twstock.koplugin/`
3. 重新啟動 KOReader，從 **工具 → 更多工具 → 股市看盤168 → 開啟** 即可開始使用。

> **小提示**：若要在 KOReader 內建檔案管理員看到 `.settings` 隱藏資料夾，請於檔案瀏覽器頂部選單 → 最左側檔案櫃圖示 → **設定** → 勾選 **顯示隱藏檔案（Show hidden files）**。

> *※ 本插件之量化趨勢預測、技術指標與新聞摘要僅供資訊參考，不構成任何投資建議。*

## 自動打包與網頁建立 Release

本專案內含 `.github/workflows/release.yml`，已針對 GitHub 網頁版操作最佳化：直接在 GitHub 網頁建立並發布 Release 時，會自動打包 `twstock.koplugin.zip` 並以 `--clobber` 附加至該 Release，不會與網頁建立 Release 衝突（亦支援 `git push` tag 與手動觸發 Actions）。
