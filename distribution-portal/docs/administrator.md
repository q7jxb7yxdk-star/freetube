# 管理員指南

## 登記裝置

1. 在後台建立邀請，私下發給指定測試者。
2. 查核對方是預期收件者及其申請。確認後將網站狀態改為 **Approved**。
3. 用後台匯出待登記的 Apple 純文字檔，或複製 UDID 到 Apple Developer。完成 Apple 登記後，在後台勾選 **Apple 已登記**。
4. 在要發行的 Ad Hoc provisioning profile 加入裝置，再以 Xcode 手動匯出新 IPA。現有 IPA 仍依它內嵌的裝置清單運作。 [Apple 批量登記指引](https://developer.apple.com/help/account/devices/register-multiple-devices/) · [Apple Ad Hoc 描述檔](https://developer.apple.com/help/account/provisioning-profiles/create-an-ad-hoc-provisioning-profile)

瀏覽器清除資料或工作階段過期時，可為原裝置發出替代邀請。原有瀏覽器工作階段與下載權杖會失效。拒絕、撤銷或刪除網站登記會阻止後續下載。已完成的下載、安裝和 Apple 端的裝置登記受 Apple 的機制控制。

## 發佈 IPA

由 Xcode 手動匯出 Ad Hoc IPA 後，在 `distribution-portal/` 執行。檢查命令只讀取 IPA，輸出含裝置名單，應保留在本機。密鑰及 Distribution 憑證的私鑰留在 Mac。

```sh
node scripts/publish.mjs inspect /path/to/FreeTube.ipa
node --env-file=.dev.vars scripts/publish.mjs publish /path/to/FreeTube.ipa --local
```

遠端發佈需要在已批准的 Cloudflare 環境執行。將 `CF_ACCESS_CLIENT_ID` 與 `CF_ACCESS_CLIENT_SECRET` 安全地提供給 CLI，並以有該 R2 bucket 寫入權的 Wrangler 身分操作。

```sh
node scripts/publish.mjs publish /path/to/FreeTube.ipa --remote --confirm-remote --api-url https://freetube-distribution.pages.dev --notes-file /path/to/release-notes.txt
```

遠端 CLI 只可建立草稿。確認裝置資格、版本、最低系統及最早簽署到期日後，由管理員在後台發佈。`--publish` 可用於本機開發。後台亦可編輯版本備註、切換目前版本、取消發佈及刪除舊版本。目前版本須先取消發佈。

本機 CLI 換算最早的 Apple Distribution 簽署憑證及 provisioning profile 到期時間。若 IPA 提供可讀取的獨立 App Icon PNG，CLI 會嘗試擷取，否則網站使用倉庫現有圖示。工具使用 Apple 公開 PKI 根憑證檢查 CMS 和 Apple 簽章角色。部署前以已匯出的 IPA 驗證工具接受目前 Apple 簽署鏈，以及實機是否可安裝。若 IPA 超出 Wrangler 單檔上限，先用獲授權的 R2 S3 相容工具將同一個 IPA 上傳到 `releases/<SHA-256>.ipa`，再用 CLI 的 `--already-uploaded` 提交 metadata。 [Apple PKI](https://www.apple.com/certificateauthority/) · [Apple 簽署技術說明](https://developer.apple.com/documentation/Technotes/tn3125-inside-code-signing-provisioning-profiles) · [R2 上載大小](https://developers.cloudflare.com/r2/objects/upload-objects/#wrangler)

## 清理及故障處理

- 每月以後台的「清理過期資料」清除過期邀請、挑戰、權杖及速率計數，也會清除最近 90 日未更新的未獲批准裝置。已批准裝置保留至管理員刪除。D1 備份有獨立保留期。
- IPA 留在私人 R2，直至刪除版本。刪除後保留最小的發行記錄以阻止重用該版本及物件鍵。若 R2 上載成功但 API 回應失敗，先查後台有否建立版本，再針對未綁定的物件處理。若刪除時 R2 暫時故障，可重試相同刪除 API。
- 若用戶的裝置不在目前的 profile，須在 Apple Developer 更新 Ad Hoc profile，再以相同 App ID 和相容簽署匯出新版本。
- 快將到期或已撤銷的 Apple 簽署，需先在 Apple Developer 處理，再發佈新的 IPA。
