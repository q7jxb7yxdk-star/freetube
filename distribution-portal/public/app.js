(() => {
  "use strict";
  const translations = {
    en: {
      heroTitle: "Private FreeTube distribution",
      heroBody:
        "Register your iPhone or iPad, then install or update an authorized build.",
      accessLabel: "ACCESS",
      inviteTitle: "Enter your invitation code",
      inviteBody: "Enter the code provided by your administrator to continue.",
      inviteCode: "Invitation code",
      continue: "Continue",
      deviceLabel: "DEVICE",
      deviceTitle: "Your device",
      deviceIntro:
        "Register this device, then wait for your administrator and Apple authorization.",
      profileStep:
        "Download and install the configuration profile in Settings to verify your device identifier.",
      returnStep:
        "Return to Safari, enter a device name and submit. You can also enter your UDID manually.",
      profileButton: "Download verification profile",
      profileHelp:
        "After downloading, open Settings → Profile Downloaded and install it. Return to Safari. If the profile remains, remove it in Settings → General → VPN & Device Management.",
      acmeProfileStep:
        "Download and install the verification profile in Settings. Apple provides signed proof of the device’s UDID.",
      acmeProfileHelp:
        "After installation, return to this page to see the verified UDID. The profile installs a short-lived verification certificate. You can remove the profile in Settings → General → VPN & Device Management.",
      deviceName: "Device name",
      platform: "Platform",
      model: "Device model (optional)",
      os: "OS version (optional)",
      udidLabel: "UDID (manual entry)",
      submitDevice: "Submit device",
      releaseLabel: "RELEASE",
      howTitle: "Before you install",
      authTitle: "Device authorization",
      authBody:
        "Your administrator must register your device with Apple Developer and provide a signed build that includes it. The website registration status does not itself change Apple authorization.",
      updatesTitle: "Updates and expiry",
      updatesBody:
        "Install the new build over your existing app and back up important data first. Check your installed version in FreeTube. A signed build must still be valid for your device.",
      removeTitle: "Removal and privacy",
      removeBody:
        "The verification profile obtains the device identifier; you can remove it in Settings afterwards. Revoking website access does not automatically remove the installed app or change iOS settings.",
      footer: "Private distribution",
      verified:
        "Leave the manual field blank to use the verified UDID.",
      manual: "Enter a UDID manually, or download the profile to verify it.",
      notRegistered: "Not registered",
      Pending: "Pending",
      Approved: "Approved",
      Rejected: "Rejected",
      Revoked: "Revoked",
      deviceStatus: "Status",
      apple: "Apple registered",
      profileVerified: "Profile verified",
      eligible: "Eligible",
      yes: "Yes",
      no: "No",
      noRelease: "No release is available yet.",
      version: "Version",
      build: "Build",
      minimumOs: "Minimum OS",
      publishedAt: "Published",
      size: "Size",
      expiresAt: "Expires",
      install: "Install or update FreeTube",
      openInstall: "Open iOS installation",
      verifiedUdid: "Verified UDID",
      copy: "Copy",
      copied: "UDID copied.",
      copyFailed: "Select and copy the UDID.",
      invite_required: "Enter your invitation code first.",
      registration_conflict: "This device is already registered or the registration has expired.",
      already_registered: "A device is already registered with this invitation.",
      rate_limited: "Too many requests. Try again in a few minutes.",
      install_unavailable: "Installation is no longer available. Refresh the page.",
      unavailable: "Installation is not available for this device yet.",
      registered: "Device submitted.",
      invited: "Invitation accepted.",
      profileStarted:
        "Profile download started. Install it in Settings, then return to Safari.",
      installStarted: "Opening the installation link.",
      genericError: "Something went wrong. Please try again.",
      invalid_invite: "This invitation code is invalid or has expired.",
      unauthorized: "Please enter a valid invitation code.",
      invalid_udid: "Enter 40 hexadecimal characters, or 8 hexadecimal characters, a hyphen, and 16 hexadecimal characters (0–9, A–F).",
      device_not_eligible: "This device is not eligible to install yet.",
      release_not_available: "No release is available yet.",
      profile_unavailable:
        "Profile verification is unavailable. Enter your UDID manually.",
      profile_udid_mismatch: "The manual UDID differs from the verified UDID. Clear the manual field to use the verified UDID.",
    },
    zh: {
      acmeProfileStep: "下載驗證描述檔，並到「設定」安裝。Apple 會提供包含裝置 UDID 嘅簽署證明。",
      acmeProfileHelp: "安裝後返回此頁查看已驗證嘅 UDID。描述檔會安裝短期驗證憑證，可喺「設定」＞「一般」＞「VPN 與裝置管理」移除描述檔。",
      verified: "手動欄位留空即可使用已驗證的 UDID。",
      manual: "請手動輸入 UDID，或下載描述檔以驗證。",
      notRegistered: "尚未登記",
      Pending: "等待審核",
      Approved: "已核准",
      Rejected: "已拒絕",
      Revoked: "已撤銷",
      deviceStatus: "狀態",
      apple: "Apple 已登記",
      profileVerified: "描述檔已驗證",
      eligible: "符合安裝資格",
      yes: "是",
      no: "否",
      noRelease: "目前未有可用版本。",
      version: "版本",
      build: "組建",
      minimumOs: "最低系統",
      publishedAt: "發佈日期",
      size: "大小",
      expiresAt: "到期",
      install: "安裝或更新 FreeTube",
      openInstall: "開啟 iOS 安裝",
      copy: "複製",
      copied: "已複製 UDID。",
      copyFailed: "請選取並複製 UDID。",
      invite_required: "請先輸入邀請碼。",
      registration_conflict: "裝置已登記，或登記工作階段已過期。",
      already_registered: "此邀請碼已有登記裝置。",
      rate_limited: "請求太頻繁，請幾分鐘後再試。",
      install_unavailable: "安裝授權已變更，請重新整理。",
      unavailable: "此裝置暫時未能安裝。",
      registered: "裝置已送出。",
      invited: "邀請碼已接受。",
      profileStarted: "已開始下載描述檔。請在「設定」安裝，然後返回 Safari。",
      installStarted: "正在開啟安裝連結。",
      genericError: "操作未能完成，請重試。",
      invalid_invite: "邀請碼無效或已過期。",
      unauthorized: "請輸入有效的邀請碼。",
      invalid_udid: "請輸入 40 個十六進位字元，或 8 個字元、連字號，再加 16 個字元（0–9、A–F）。",
      device_not_eligible: "此裝置暫時未符合安裝資格。",
      release_not_available: "目前未有可用版本。",
      profile_unavailable: "描述檔驗證暫時不可用，請手動輸入 UDID。",
      profile_udid_mismatch: "手動輸入嘅 UDID 同已驗證嘅 UDID 唔吻合。清除手動欄位即可使用已驗證嘅 UDID。",
    },
  };
  const originals = new Map(
    [...document.querySelectorAll("[data-i18n]")].map((el) => [
      el,
      el.innerHTML,
    ]),
  );
  const $ = (id) => document.getElementById(id);
  let lang = "zh",
    current = null,
    submittedStatus = null,
    statusRequest = 0,
    polling = null;
  const t = (key) => translations[lang][key] || translations.zh[key] || key;
  function setLanguage() {
    document.documentElement.lang = lang === "zh" ? "zh-HK" : "en";
    $("language").textContent = lang === "zh" ? "EN" : "中";
    for (const [el, original] of originals)
      el.innerHTML =
        lang === "zh" ? original : translations.en[el.dataset.i18n] || original;
    if (current) render(current);
  }
  function notice(message, error = false) {
    const el = $("notice");
    el.textContent = message;
    el.classList.toggle("error", error);
    el.hidden = !message;
  }
  async function api(path, options = {}) {
    const response = await fetch(path, {
      credentials: "same-origin",
      ...options,
      headers: {
        ...(options.body ? { "Content-Type": "application/json" } : {}),
        ...options.headers,
      },
    });
    let data = {};
    try {
      data = await response.json();
    } catch (_) {}
    if (!response.ok) throw new Error(data.error || "genericError");
    return data;
  }
  function showError(error) {
    notice(
      t(error.message) === error.message ? t("genericError") : t(error.message),
      true,
    );
  }
  function element(tag, text, className) {
    const el = document.createElement(tag);
    if (text != null) el.textContent = text;
    if (className) el.className = className;
    return el;
  }
  function formatReleaseValue(key, value) {
    if (value == null) return value;
    const locale = lang === "zh" ? "zh-HK" : "en";
    if (key === "publishedAt" || key === "expiresAt") {
      return new Intl.DateTimeFormat(locale, { dateStyle: "medium", timeStyle: "short" }).format(value);
    }
    if (key === "size") {
      const mibibytes = value / (1024 * 1024);
      const unit = mibibytes >= 1 ? "MiB" : "KiB";
      const amount = unit === "MiB" ? mibibytes : value / 1024;
      return new Intl.NumberFormat(locale, { maximumFractionDigits: 1 }).format(amount) + " " + unit;
    }
    return value;
  }
  function render(state) {
    current = state;
    $("invite-panel").hidden = !!state.invited;
    $("portal").hidden = !state.invited;
    if (!state.invited) return;
    const device = state.device;
    $("device-badge").textContent = t(device?.status || submittedStatus || "notRegistered");
    $("device-details").replaceChildren();
    $("registration").hidden = Boolean(device || submittedStatus);
    if (device) {
      const list = element("div", null, "release-meta");
      for (const value of [
        device.name,
        `${t("apple")}: ${t(device.appleRegistered ? "yes" : "no")}`,
        `${t("profileVerified")}: ${t(device.profileVerified ? "yes" : "no")}`,
        `${t("eligible")}: ${t(device.eligible ? "yes" : "no")}`,
      ])
        list.append(element("span", value));
      $("device-details").append(list);
    }
    for (const id of ["profile", "profile-steps", "profile-help"])
      $(id).hidden = state.profileEnabled === false;
    if (state.profileMode === "acme") {
      $("profile").hidden = Boolean(state.udidAvailable);
      document.querySelector('[data-i18n="profileStep"]').textContent = t("acmeProfileStep");
      $("profile-help").textContent = t("acmeProfileHelp");
    }
    const udidMethod = state.udidAvailable
      ? "verified"
      : state.profileEnabled === false
        ? "profile_unavailable"
        : "manual";
    $("udid-hint").textContent = `${t(udidMethod)} ${t("invalid_udid")}`;
    $("device-udid").required = !state.udidAvailable;
    $("verified-result").hidden = !state.profileUdid;
    $("verified-udid").textContent = state.profileUdid || "";
    if (state.profileUdid && polling !== null) {
      clearInterval(polling);
      polling = null;
    }
    const release = $("release");
    release.replaceChildren();
    if (!state.release) {
      release.append(element("h2", t("noRelease")));
      return;
    }
    const item = state.release;
    const layout = element("div", null, "release-layout");
    const icon = document.createElement("img");
    icon.className = "release-icon";
    icon.alt = "";
    icon.src = item.iconUrl || "/icon.svg";
    icon.onerror = () => {
      icon.onerror = null;
      icon.src = "/icon.svg";
    };
    const body = element("div");
    body.append(element("h2", item.name || "FreeTube"));
    const meta = element("div", null, "release-meta");
    for (const [key, value] of [
      ["version", item.version],
      ["build", item.build],
      ["minimumOs", item.minimumOs],
      ["publishedAt", item.publishedAt],
      ["size", item.size],
      ["expiresAt", item.expiresAt],
    ])
      if (value != null && value !== "")
        meta.append(element("span", `${t(key)}: ${formatReleaseValue(key, value)}`));
    body.append(meta);
    if (item.notes) body.append(element("p", item.notes, "notes"));
    layout.append(icon, body);
    release.append(layout);
    if (state.installAvailable) {
      const button = element("button", t("install"), "primary");
      button.type = "button";
      button.addEventListener("click", async () => {
        button.disabled = true;
        try {
          const data = await api("/api/install", { method: "POST" });
          const url = new URL(data.url, location.href);
          if (url.protocol !== "itms-services:")
            throw new Error("genericError");
          const install = element("a", t("openInstall"), "primary install-link");
          install.href = url.href;
          button.replaceWith(install);
          install.focus();
        } catch (error) {
          showError(error);
        } finally {
          button.disabled = false;
        }
      });
      release.append(button);
    } else release.append(element("p", t("unavailable"), "caption"));
  }
  async function refresh(reportError = true) {
    const request = ++statusRequest;
    try {
      const status = await api("/api/status");
      if (request !== statusRequest) return;
      if (status.device) submittedStatus = null;
      render(status);
    } catch (error) {
      if (request === statusRequest && reportError) showError(error);
    }
  }
  async function invite(code) {
    await api("/api/invite", {
      method: "POST",
      body: JSON.stringify({ code }),
    });
    notice(t("invited"));
    await refresh();
  }
  $("copy-udid").addEventListener("click", async () => {
    const udid = $("verified-udid");
    if (!udid.textContent) return;
    try {
      await navigator.clipboard.writeText(udid.textContent);
      notice(t("copied"));
    } catch {
      const selection = window.getSelection();
      selection?.selectAllChildren(udid);
      notice(t("copyFailed"));
    }
  });
  $("language").addEventListener("click", () => {
    lang = lang === "zh" ? "en" : "zh";
    setLanguage();
  });
  $("invite-form").addEventListener("submit", async (event) => {
    event.preventDefault();
    const button = event.submitter;
    button.disabled = true;
    try {
      await invite($("invite-code").value.trim());
      $("invite-code").value = "";
    } catch (error) {
      showError(error);
    } finally {
      button.disabled = false;
    }
  });
  $("device-form").addEventListener("submit", async (event) => {
    event.preventDefault();
    const button = event.submitter;
    const payload = {
      name: $("device-name").value.trim(),
      platform: $("platform").value,
    };
    for (const key of ["model", "os"]) {
      const value = $(key).value.trim();
      if (value) payload[key] = value;
    }
    const udidInput = $("device-udid");
    const udid = udidInput.value.trim();
    if (udid || !current.udidAvailable) {
      if (!/^(?:[0-9a-f]{40}|[0-9a-f]{8}-[0-9a-f]{16})$/i.test(udid)) {
        showError(new Error("invalid_udid"));
        udidInput.focus();
        return;
      }
      payload.udid = udid.toUpperCase();
    }
    button.disabled = true;
    try {
      const result = await api("/api/devices", {
        method: "POST",
        body: JSON.stringify(payload),
      });
      if (result.status !== "Pending") throw new Error("genericError");
      submittedStatus = result.status;
      render(current);
      notice(t("registered"));
      await refresh(false);
    } catch (error) {
      showError(error);
      if (error.message === "already_registered") await refresh(false);
    } finally {
      button.disabled = false;
    }
  });
  $("profile").addEventListener("click", () => {
    location.href = "/api/profile";
    notice(t("profileStarted"));
    clearInterval(polling);
    const interval = setInterval(refresh, 5000);
    polling = interval;
    setTimeout(() => {
      clearInterval(interval);
      if (polling === interval) polling = null;
    }, 300000);
  });
  document.addEventListener("visibilitychange", () => {
    if (!document.hidden && current?.invited) refresh();
  });
  window.addEventListener("pageshow", () => {
    if (current?.invited) refresh();
  });
  const params = new URLSearchParams(location.hash.slice(1));
  const code = params.get("invite");
  if (code) {
    history.replaceState(null, "", location.pathname + location.search);
    invite(code).catch((error) => {
      showError(error);
      refresh();
    });
  } else refresh();
})();
