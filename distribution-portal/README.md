# FreeTube Distribution Portal

透過 Safari 登記 iPhone／iPad，並分發以 Apple Ad Hoc 簽署的 FreeTube。網站使用 Cloudflare Pages 和 Pages Functions。D1 儲存邀請、裝置及版本資料，私人 R2 儲存 IPA，Cloudflare Access 驗證管理員。

- [部署指南](docs/deployment.md)
- [管理員指南](docs/administrator.md)
- [安裝和更新指南](docs/install.md)

## 本機開發

需要 Node.js 22.16 或以上、npm，以及 Mac 上的 Python 3 和系統工具。如只開發網站，無需 Xcode 或 Apple 帳戶。

```sh
cd distribution-portal
npm ci
cp .env.example .dev.vars
openssl rand -hex 32
openssl rand -hex 32
openssl rand -hex 32
```

將三個隨機值各自填入 `.dev.vars` 的 `DEV_ADMIN_TOKEN`、`TOKEN_HMAC_KEY` 和 `DEVICE_ENCRYPTION_KEY`。使用已匯出的 IPA 時，填入你自己的 `EXPECTED_TEAM_ID`。

```sh
npm run db:local
npm run dev
```

本機首頁是 `http://127.0.0.1:8788/`，管理頁是 `http://127.0.0.1:8788/admin`。管理頁的本機驗證欄接受 `DEV_ADMIN_TOKEN`。資料儲存在此子專案的 `.wrangler/state/`。

```sh
npm run check
npm test
npm run test:integration
```

`npm test` 執行 CMS、ACME 憑證驗證、設定描述檔和 plist 單元測試。整合測試在本機暫存目錄啟動隔離的 D1、R2 和 Pages，使用合成裝置資料測試邀請登記、ACME 簽發及 OTA 流程。測試不需要登入 Cloudflare。若另有 Playwright Core 和 Chrome，可將 `FREETUBE_BROWSER_MODULE` 設為 Playwright 的 `index.mjs`，並在 `FREETUBE_CHROME` 指定 Chrome 執行檔，以執行瀏覽器測試。

## 檔案結構

```text
distribution-portal/
├── docs/                      部署、管理、安裝和更新
├── functions/                 Pages 路由與授權入口
├── migrations/                D1 schema
├── public/                    雙語、淺色／深色網站
├── scripts/                   Mac 本機 IPA 檢查與發行 CLI
├── src/                       CMS、登記、版本、下載及安全功能
├── tests/                     合成 CMS 和 Wrangler 整合測試
├── .env.example
└── wrangler.jsonc
```

## 私隱及驗證範圍

- 已登記 UDID 使用 AES-GCM 加密。重複登記及 IPA 名單比對使用具用途區隔的 HMAC。管理員匯出 Apple 裝置登記檔，以及用戶在提交前查看這次描述檔驗證結果時，才會顯示相應的完整 UDID。
- 邀請在 48 小時內使用一次。瀏覽器工作階段有效 180 日。挑戰有效 15 分鐘，下載權杖最多有效 90 分鐘。管理員可依[管理指南](docs/administrator.md)撤銷網站下載權限及清理過期資料。
- OTA manifest 和 IPA 使用同一個可重試的短效權杖。任何取得連結的人都可能在有效期內重用它。每次下載都重新查核授權、版本、裝置名單及有效期，iOS 再檢查安裝裝置和 Apple 簽署。
- API 和網站不列出 IPA 裝置清單。共用的 IPA 內嵌 Apple provisioning profile，獲准下載的人仍可解包讀取該版本的整份裝置名單。若收件者之間也須隱藏 UDID，需另行設計逐裝置 IPA 發行。
- 自動 UDID 預設停用。啟用需取得目前的 Apple 裝置身分簽發 CA、配置 HTTPS，並在實機驗證。Apple 封存範例的 CA 已到期。實測前可手動輸入 UDID，首次取得 UDID 可能要用 Mac。驗證器檢查 CMS 簽章、指定 CA、憑證有效期及挑戰，沒有線上撤銷查詢。 [Apple 封存的 Profile Service 文件](https://developer.apple.com/library/archive/documentation/NetworkingInternet/Conceptual/iPhoneOTAConfiguration/profile-service/profile-service.html)
- 圖示取自這個 FreeTube 倉庫。分發自己的 IPA 前，核對 Apple Developer Program 第 7.3 節的資格，以及 FreeTube、內附依賴及素材的授權和散佈要求。 [Apple Developer Program 條款](https://developer.apple.com/support/downloads/terms/apple-developer-program/Apple-Developer-Program-License-Agreement-English.pdf#page=52) · [FreeTube 授權說明](../README.md#license)
