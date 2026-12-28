# 操作紅線

## 固定主機一律指伺服器,不准指 tunnel(2026-12-27,工單 #98)

> 建立原因:2026-11 起 Apple 網頁登入的固定主機 `connect.pocketone.app` 一直指著
> 維護者個人 Mac 的 cloudflared tunnel。維護者的機器=單點故障+個人裝置綁 prod,
> 12-27 才在 #97 查案途中發現,#98 整輪根除(DNS 切東京 Caddy→pocket-id)。

- **任何「固定主機」「公網回呼」「webAuthURL」類的新功能,目標一律是
  id.pocketone.app(pocket-id,東京)或 relay 伺服器,絕不允許指向
  cloudflared tunnel 或任何個人裝置。**
- 個人裝置的 tunnel(如 bridge.tsai.cash)只准當**維護者自己的** bridge 入口,
  不准出現在出貨 app 的任何預設值、fallback、文件範例裡。
- 出貨前自查:`grep -ri "tsai.cash\|trycloudflare" Sources/ mac-app/` 應為 0
  (SharedFallbackHostTests 守 `sharedFallbackHost` 正本,別繞過它)。

## 本 repo 現況

- 桌面整併拍板(2026-12):Pocket macOS 吞 host 模組,pocket-connect 日落中;
  修 bug 可以,新功能先問機主。
