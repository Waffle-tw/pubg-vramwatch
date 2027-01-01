# PUBG VRAMWatch｜顯存監控重啟助手

為了解決我自己遇到的 PUBG 顯存逐場累積和卡頓而做。適用於 64 位元 Windows 的 Steam 版 PUBG。助手在對局中取樣，達到設定門檻後會等離場再重啟遊戲。自動重啟預設停用。

## 下載與使用

**[下載 v1.0.0｜Windows x64 ZIP](https://github.com/Waffle-tw/pubg-vramwatch/releases/download/v1.0.0/PUBG-VRAMWatch-1.0.0-windows-x64.zip)**

解壓發行 ZIP 後：

| 你想做什麼 | 開啟 |
| --- | --- |
| 直接開始遊玩 | `PUBG-VRAMWatch.exe` |
| 查看 Steam 啟動和進出場等診斷資訊 | `Observe.cmd` |

兩種模式都能啟動 PUBG。直接解壓即可使用。想從桌面開啟時，將 EXE 移到桌面即可。要用觀察版時，將 `Observe.cmd` 和 EXE 放在同一個資料夾。日常版可在系統匣設定重啟門檻、查看顯存趨勢，也可自行選擇 PNG 的儲存位置。觀察版會即時顯示診斷，警告或錯誤會存到程式旁的 `Log`。EXE 目前未簽章。

## 原始碼與更新

日常修改集中到 `main`。發行時，先讓 EXE 版本和 `.github/release-version.txt` 一致，再由 GitHub Actions 建置並發佈固定版本。更新時先從系統匣退出助手，再替換 EXE。要清掉早期安裝版留在 AppData 的檔案或舊捷徑，可用 [舊版移除工具](tools/Uninstall-Legacy.cmd)。

要修改或建置，請用 **Code → Download ZIP** 取得原始碼，在 Windows PowerShell 5.1 執行 `.\Build-Exe.ps1`。`PUBG-VRAMWatch.ps1` 是日常版與觀察版共用的來源。

VRAMWatch 是獨立開發的非官方工具，與 KRAFTON 無隸屬或合作關係。
