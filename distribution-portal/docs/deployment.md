# 部署指南

以下是獲批准部署後的操作。正式網址以 Cloudflare 實際分配的名稱為準。

| 資源 | 建議名稱 |
| --- | --- |
| Cloudflare Pages | `freetube-distribution` |
| D1 | `freetube-distribution-db` |
| 私人 R2 Standard | `freetube-distribution-ipa` |
| Cloudflare Access | 管理頁與 API 的自架應用程式 |
| 預定網站 | `https://freetube-distribution.pages.dev/` |
| 預定後台 | `https://freetube-distribution.pages.dev/admin` |

## 盤點及建立

在 `distribution-portal/` 執行。

```sh
node --version
npm --version
npx wrangler --version
git --version
npx wrangler whoami
npx wrangler pages project list
npx wrangler d1 list
npx wrangler r2 bucket list
```

登入或重新授權由帳戶管理員完成。若名稱已被使用，先確認資源的擁有者和用途，再決定沿用名稱或另行命名。R2 未啟用時，Cloudflare 會引導至訂閱結帳流程。提供付款資料或開通可計費服務之前須取得批准。

```sh
npx wrangler pages project create freetube-distribution --production-branch main
npx wrangler d1 create freetube-distribution-db
npx wrangler r2 bucket create freetube-distribution-ipa
```

確認 R2 使用 Standard，`r2.dev` 公開網址及自訂網域皆關閉。D1 建立後，把實際的 database ID 填入 `wrangler.jsonc`。核對 Pages 和 R2 名稱、`PUBLIC_ORIGIN`、`EXPECTED_TEAM_ID`、`EXPECTED_BUNDLE_ID`。正式環境留空 `DEV_ADMIN_TOKEN`。

## Access 與密鑰

1. 啟用 Pages 的 Access 設定，依官方文件設定正式 `pages.dev` 主機名。用同一個 Access Application 的 Audience 保護 `/admin`、`/admin/*` 與 `/api/admin/*`。測試根目錄、`/api/profile/callback` 和 `/ota/*` 可在沒有 Access 工作階段時到達各自的授權層。預覽網址應另行保護，並避免綁定正式資料。
2. Access policy 只允許指定管理員。將 team domain、應用程式 Audience 及管理員電郵清單填入 `ACCESS_ISSUER`、`ACCESS_AUDIENCE`、`ACCESS_ADMIN_EMAILS`。後端會驗證 JWT。若需要遠端 CLI，可另設 Access Service Auth，並將該服務 Token 的 Client ID 設為 `ACCESS_PUBLISHER_SUBJECT`。後端限制此身分只能新增發行資料。
3. 若 `pages.dev` 實測只能保護整個主機名，建立獨立後台 Pages 專案並用 Access 保護整站。兩個專案從同一份原始碼部署，分別設定專案名稱，使用相同的 `PUBLIC_ORIGIN`、`ADMIN_ORIGIN`、D1、R2 和資料密鑰。主站的 `/admin` 會轉到後台主機。正式後台通過驗證前，先用測試資料。
4. 在 Pages 將兩份各 32 bytes 的隨機資料以 64 個十六進制字元儲存為 secrets。密鑰改動會影響解密或權杖比對，應先備份並規劃遷移。

```sh
npx wrangler pages secret put TOKEN_HMAC_KEY --project-name freetube-distribution
npx wrangler pages secret put DEVICE_ENCRYPTION_KEY --project-name freetube-distribution
```

只有在取得目前且專用的 Apple 裝置簽發 CA 後，才設定選用的 `PROFILE_DEVICE_CA_PEM`。用可信來源核對憑證用途及指紋。Apple 封存範例的憑證已過期，通用 Apple 根 CA 不適用此驗證。設定後先以測試裝置核對簽章、回傳格式、挑戰一次性與 Safari 返回流程。 [Pages Access](https://developers.cloudflare.com/pages/platform/known-issues/#enable-access-on-your-pagesdev-domain) · [Access JWT](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/validating-json/) · [服務 Token](https://developers.cloudflare.com/cloudflare-one/access-controls/service-credentials/service-tokens/)

ACME 登記使用 Apple Enterprise Attestation Root CA 驗證裝置證明。啟用前需套用 `0002_acme.sql`，以 HTTPS 提供 ACME 端點，並透過 Pages Secrets 設定專用 P-256 簽發憑證 `ACME_ISSUER_CERT_PEM` 及其 PKCS#8 私鑰 `ACME_ISSUER_KEY_PEM`。先用隔離環境驗證 iPhone 能完成描述檔安裝並在 Safari 取得已驗證 UDID。 [Apple ACME 證明驗證](https://developer.apple.com/documentation/devicemanagement/validating-a-managed-device-attestation-attestation)

如需在下載的 ACME 描述檔加上 CMS 簽章，設定 `ACME_PROFILE_SIGNING_CERT_PEM`（簽署憑證在前，中繼憑證隨後）及 `ACME_PROFILE_SIGNING_KEY_PEM`（PKCS#8）。用專用簽署身分，並在隔離環境核對 iPhone 顯示的簽署者、信任狀態及登記結果。更換簽署身分前要驗證已安裝描述檔的替換流程。 [Apple 描述檔簽署規格](https://developer.apple.com/documentation/devicemanagement/configuring-multiple-devices-using-profiles)

## 部署及驗收

```sh
npm ci
npm run check
npm test
npx wrangler d1 migrations apply freetube-distribution-db --remote
npx wrangler pages deploy public --project-name freetube-distribution --branch main
```

### 已設定 Access 後的正式重新部署

這部 Mac 的正式設定位於 `distribution-portal/.wrangler/freetube-production/wrangler.jsonc`。設定檔不納入 Git，包含實際的 Access 應用程式設定。由倉庫根目錄執行以下指令，以正式設定和目前的網站原始碼建立部署。Wrangler 從暫存目錄編譯，完成後會清理副本。

```sh
(
  set -eu
  umask 077
  cd distribution-portal
  portal_stage=$(mktemp -d /tmp/freetube-pages.XXXXXX)
  trap 'rm -rf "$portal_stage"' EXIT
  cp -R public functions src "$portal_stage/"
  cp package.json "$portal_stage/package.json"
  cp .wrangler/freetube-production/wrangler.jsonc "$portal_stage/wrangler.jsonc"
  ln -s "$PWD/node_modules" "$portal_stage/node_modules"
  cd "$portal_stage"
  ./node_modules/.bin/wrangler pages deploy public --project-name freetube-distribution --branch main
)
```

在 Pages Runtime 設定選擇 **Fail closed**。確認 Cloudflare 或外部日誌不記錄 POST body、Cookie、Authorization、Access JWT 或含下載權杖的完整 URL。視實際流量為邀請、回傳、登記和 OTA 路徑加上邊緣防濫用規則。OTA 客戶端需直接取得 HTTPS manifest 和 IPA。測試未登入的安裝客戶端不會被 Access、瀏覽器挑戰或登入重導阻擋。 [Pages fail-closed](https://developers.cloudflare.com/pages/functions/routing/#fail-open--closed)

驗收涵蓋未登入與管理員存取、未列在名單的裝置無法取得權杖、R2 保持私人、權杖到期和撤銷、iPhone／iPad 首次安裝，以及兩個相容版本的覆蓋更新。出現問題時可取消發佈，停止新下載，再修復或重新發佈仍然簽署有效的版本。

## 成本

小規模私人測試預計每月 US$0，前提是用量落在各項免費額度。R2 Standard 每月含 10 GB-month 儲存、100 萬次 Class A 操作及 1,000 萬次 Class B 操作，網絡輸出免費。Pages Functions 免費額度與 Workers 合計每日 100,000 次請求。D1 和 Access 有各自的額度。實際使用後按帳戶用量及 R2 保留的 IPA 大小核算。 [R2](https://developers.cloudflare.com/r2/pricing/) · [Pages](https://developers.cloudflare.com/pages/functions/pricing/) · [D1](https://developers.cloudflare.com/d1/platform/pricing/) · [Access](https://www.cloudflare.com/sase/products/access/)
