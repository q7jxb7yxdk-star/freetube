(() => {
  "use strict";
  const en = {
    title: "Admin console",
    intro: "Manage invitations, devices, and uploaded releases.",
    tokenTitle: "Local development authentication",
    tokenHelp:
      "Enter the local development token. Reloading the page clears it.",
    apply: "Apply",
    inviteLabel: "INVITATIONS",
    inviteTitle: "Create an invitation",
    inviteBody: "Each invitation can be used once within 48 hours.",
    create: "Create invitation",
    inviteLink: "Invitation link",
    copy: "Copy",
    shareHelp:
      "The link contains an invitation code. Share it only with the intended user.",
    deviceLabel: "DEVICES",
    devices: "Devices",
    deviceHelp:
      "Mark Apple registration complete after registering the device in Apple Developer.",
    export: "Export devices for Apple registration",
    addDevice: "Add a device manually",
    addDeviceSubmit: "Add device",
    deviceName: "Device name",
    userName: "User name",
    optionalUserName: "User name (optional)",
    deviceAdded: "Device added.",
    duplicate_udid: "This UDID already exists. Search for it in the device list.",
    invalid_udid: "Enter a valid UDID.",
    releaseLabel: "RELEASES",
    releases: "Releases",
    releaseHelp:
      "Upload your signed IPA with the publishing CLI. Edit notes, publish, unpublish or delete builds here.",
    emptyDevices: "No devices yet.",
    emptyReleases: "No releases yet.",
    status: "Status",
    apple: "Apple registered",
    verified: "Profile verified",
    eligible: "Eligible",
    yes: "Yes",
    no: "No",
    created: "Created",
    save: "Save",
    remove: "Delete",
    notes: "Release notes",
    published: "Published",
    current: "Current release",
    confirmDevice: "Delete this device from the website?",
    confirmRelease: "Delete this release?",
    saved: "Changes saved.",
    saving: "Saving…",
    checkingSave: "Checking what was saved…",
    saveUnconfirmed: "Could not confirm the save. Reload the page to check the device before submitting again.",
    signInAgain: "Reload this page and sign in again to continue.",
    signInToCheckSave: "Could not confirm the save. Reload, sign in again, and check the device before submitting again.",
    deleted: "Deleted.",
    copied: "Link copied.",
    copyFailed: "Could not copy. Select and copy the link.",
    error: "Something went wrong. Please try again.",
    unauthorized: "Authentication required or access denied.",
    invalid_request: "Check the submitted information.",
    loading: "Loading…",
    reinvite: "Create replacement invitation",
    overview: "Overview",
    recent: "Recent registrations",
    search: "Search devices",
    noMatches: "No matching devices.",
    total: "Registered devices",
    Pending: "Pending",
    Approved: "Approved",
    Rejected: "Rejected",
    Revoked: "Revoked",
    version: "Current version",
    expiresAt: "Signing expires",
    remaining: "Time remaining",
    expired: "Expired",
    model: "Model",
    os: "OS",
    platform: "Platform",
    minimumOs: "Minimum OS",
    copyUdid: "Copy UDID",
    udidCopied: "UDID copied.",
    admin_required: "Administrator sign-in required.",
    forbidden: "Access denied.",
    invalid_fields: "Check the submitted information.",
    release_expired: "This build’s signing has expired.",
    unpublish_first: "Unpublish this release before deleting it.",
    prune: "Clean up expired records",
    confirmPrune: "Remove expired records and non-approved devices inactive for 90 days?",
    pruned: "Records removed",
  };
  const zh = {
    userName: "用戶名稱",
    deviceAdded: "已新增裝置。",
    duplicate_udid: "此 UDID 已存在，可在裝置清單搜尋。",
    invalid_udid: "請輸入有效的 UDID。",
    emptyDevices: "尚未有裝置。",
    emptyReleases: "尚未有版本。",
    status: "狀態",
    apple: "Apple 已登記",
    verified: "描述檔已驗證",
    eligible: "符合資格",
    yes: "是",
    no: "否",
    created: "建立日期",
    save: "儲存",
    remove: "刪除",
    notes: "版本備註",
    published: "已發佈",
    current: "目前版本",
    confirmDevice: "確定從網站刪除此裝置？",
    confirmRelease: "確定刪除此版本？",
    saved: "更改已儲存。",
    saving: "儲存中…",
    checkingSave: "正在核對儲存結果…",
    saveUnconfirmed: "未能確認儲存結果。請重新整理頁面，核對裝置資料後再提交。",
    signInAgain: "請重新整理此頁並重新登入。",
    signInToCheckSave: "未能確認儲存結果。請重新整理並重新登入，核對裝置資料後再提交。",
    deleted: "已刪除。",
    copied: "已複製連結。",
    copyFailed: "無法複製，請選取連結自行複製。",
    error: "操作未能完成，請重試。",
    unauthorized: "需要驗證或沒有存取權限。",
    invalid_request: "請檢查輸入資料。",
    loading: "載入中…",
    reinvite: "建立替代邀請碼",
    noMatches: "沒有符合搜尋的裝置。",
    total: "已登記裝置",
    Pending: "待批准",
    Approved: "已批准",
    Rejected: "已拒絕",
    Revoked: "已撤銷",
    version: "目前版本",
    expiresAt: "簽署到期",
    remaining: "剩餘有效期",
    expired: "已過期",
    model: "型號",
    os: "系統版本",
    platform: "平台",
    minimumOs: "最低系統版本",
    copyUdid: "複製 UDID",
    udidCopied: "已複製 UDID。",
    admin_required: "請以管理員身分登入。",
    forbidden: "沒有存取權限。",
    invalid_fields: "請檢查輸入資料。",
    release_expired: "這個版本的簽署已過期。",
    unpublish_first: "請先取消發佈，再刪除版本。",
    confirmPrune: "移除已過期資料，以及 90 日未更新而且未獲批准的裝置？",
    pruned: "已清理的記錄",
  };
  const originals = new Map(
    [...document.querySelectorAll("[data-i18n]")].map((el) => [
      el,
      el.textContent,
    ]),
  );
  const $ = (id) => document.getElementById(id);
  let lang = "zh",
    token = "",
    state = null;
  const savingDevices = new Map();
  const saveWaitMs = 15_000;
  const t = (key) => (lang === "en" ? en[key] : zh[key]) || key;
  function text(tag, value, className) {
    const el = document.createElement(tag);
    el.textContent = value;
    if (className) el.className = className;
    return el;
  }
  function notice(message, error = false) {
    const el = $("notice");
    el.textContent = message;
    el.hidden = !message;
    el.classList.toggle("error", error);
  }
  function errorMessage(error) {
    const translated = t(error.message);
    notice(translated === error.message ? t("error") : translated, true);
  }
  async function api(path, options = {}) {
    const { readJson = false, ...request } = options;
    const controller = readJson ? new AbortController() : null;
    const timer = controller && setTimeout(() => controller.abort(), saveWaitMs);
    const headers = {
      ...(request.body ? { "Content-Type": "application/json" } : {}),
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(readJson ? { "X-Requested-With": "XMLHttpRequest" } : {}),
      ...request.headers,
    };
    try {
      const response = await fetch(path, {
        credentials: "same-origin",
        redirect: readJson ? "manual" : "follow",
        ...request,
        headers,
        signal: controller?.signal,
      });
      if (readJson && (response.type === "opaqueredirect" || response.status === 401 ||
          (response.ok && response.headers.get("Content-Type")?.startsWith("text/html")))) {
        throw new Error("signInAgain");
      }
      if (!response.ok) {
        const data = await response.json().catch(() => null);
        const error = new Error(data?.error || "error");
        error.status = response.status;
        throw error;
      }
      return readJson ? await response.json() : response;
    } finally {
      clearTimeout(timer);
    }
  }
  const fetchState = () => api("/api/admin/state", { readJson: true });
  async function refresh() {
    try {
      state = await fetchState();
      render();
    } catch (error) {
      errorMessage(error);
    }
  }
  async function saveDevice(id, changes, updateControl) {
    if (savingDevices.has(id)) return;
    savingDevices.set(id, { ...changes, label: "saving" });
    updateControl("saving");
    notice(t("saving"));
    let saved = false;
    try {
      const result = await api(`/api/admin/devices/${encodeURIComponent(id)}`, {
        method: "PATCH",
        body: JSON.stringify(changes),
        readJson: true,
      });
      if (result.updated !== true) throw new Error("error");
      saved = true;
    } catch (error) {
      if (error.message === "signInAgain" || (error.status >= 400 && error.status < 500)) throw error;
      savingDevices.get(id).label = "checkingSave";
      updateControl("checkingSave");
      notice(t("checkingSave"));
      try {
        const latest = (await fetchState()).devices.find((device) => device.id === id);
        saved = Boolean(latest && Object.entries(changes).every(([key, value]) => latest[key] === value));
      } catch (checkError) {
        if (checkError.message === "signInAgain") throw new Error("signInToCheckSave");
      }
      if (!saved) throw new Error("saveUnconfirmed");
    } finally {
      savingDevices.delete(id);
      updateControl("save");
    }
    const device = state.devices.find((device) => device.id === id);
    if (device) Object.assign(device, changes);
    dashboard(state.devices);
    notice(t("saved"));
  }
  function button(label, className, action) {
    const el = text("button", label, className);
    el.type = "button";
    el.addEventListener("click", async () => {
      el.disabled = true;
      try {
        await action();
      } catch (error) {
        errorMessage(error);
      } finally {
        el.disabled = false;
      }
    });
    return el;
  }
  function field(label, value) {
    return text(
      "p",
      `${label}: ${value == null || value === "" ? "—" : value}`,
    );
  }
  function locale() {
    return lang === "zh" ? "zh-HK" : "en";
  }
  function date(value) {
    return value == null ? null : new Intl.DateTimeFormat(locale(), {
      dateStyle: "medium", timeStyle: "short",
    }).format(value);
  }
  function dashboard(devices) {
    const current = state.releases.find((release) => release.id === state.currentReleaseId);
    const remaining = current ? Math.ceil((current.expiresAt - Date.now()) / 3_600_000) : null;
    const time = remaining == null ? "—" : remaining <= 0 ? t("expired") :
      new Intl.NumberFormat(locale(), { style: "unit", unit: "hour" }).format(remaining);
    const items = [
      [t("total"), devices.length],
      [t("Pending"), devices.filter(({ status }) => status === "Pending").length],
      [t("Approved"), devices.filter(({ status }) => status === "Approved").length],
      [t("version"), current ? `${current.version} (${current.build})` : "—"],
      [t("expiresAt"), date(current?.expiresAt) ?? "—"],
      [t("remaining"), time],
    ];
    $("metrics").replaceChildren(...items.map(([label, value]) => {
      const item = document.createElement("div");
      item.append(text("dt", label), text("dd", String(value)));
      return item;
    }));
    const recent = devices.slice(0, 5).map((device) =>
      text("li", `${device.name} · ${t(device.status)} · ${date(device.createdAt)}`));
    $("recent").replaceChildren(...(recent.length ? recent : [text("li", t("emptyDevices"))]));
  }
  function render() {
    if (!state) return;
    $("dashboard").hidden = false;
    $("management").hidden = false;
    $("public-home").href = state.publicOrigin;
    dashboard(state.devices);
    const devices = $("devices");
    devices.replaceChildren();
    const query = $("device-search").value.trim().toLowerCase();
    const matches = state.devices.filter((device) => [
      device.name, device.userName, device.udid, device.model, device.os, device.platform, device.status, t(device.status),
    ].some((value) => value?.toLowerCase().includes(query)));
    if (!matches.length) devices.append(text("p", t(state.devices.length ? "noMatches" : "emptyDevices")));
    for (const device of matches) {
      const saving = savingDevices.get(device.id);
      const card = text("article", "", "record");
      card.append(
        text("h3", device.name || "—"),
        field("UDID", device.udid),
        field(t("model"), device.model),
        field(t("os"), device.os),
        field(t("platform"), device.platform === "ipados" ? "iPadOS" : "iOS"),
        field(t("created"), date(device.createdAt)),
        field(t("verified"), t(device.profileVerified ? "yes" : "no")),
        field(t("eligible"), t(device.eligible ? "yes" : "no")),
      );
      const statusLabel = text("label", t("status"));
      const status = document.createElement("select");
      status.setAttribute("aria-label", t("status"));
      for (const value of [
        ...new Set(
          [device.status, "Pending", "Approved", "Rejected", "Revoked"].filter(
            Boolean,
          ),
        ),
      ]) {
        const option = text("option", t(value));
        option.value = value;
        option.selected = value === (saving?.status ?? device.status);
        status.append(option);
      }
      statusLabel.append(status);
      card.append(statusLabel);
      const appleLabel = document.createElement("label");
      const apple = document.createElement("input");
      apple.type = "checkbox";
      apple.checked = saving?.appleRegistered ?? device.appleRegistered;
      appleLabel.append(apple, document.createTextNode(t("apple")));
      card.append(appleLabel);
      const userLabel = text("label", t("userName"));
      const user = document.createElement("input");
      user.maxLength = 80;
      user.autocomplete = "off";
      user.value = saving?.userName ?? device.userName ?? "";
      userLabel.append(user);
      card.append(userLabel);
      const actions = text("div", "", "record-actions");
      const save = button(t(saving?.label ?? "save"), "secondary", async () => {
        const userName = user.value.trim();
        const changes = { status: status.value, appleRegistered: apple.checked };
        if (userName !== (device.userName ?? "")) changes.userName = userName;
        await saveDevice(device.id, changes, updateSaveControl);
        user.value = userName;
      });
      const updateSaveControl = (label) => {
        const busy = label !== "save";
        const activeCard = document.getElementById(card.id);
        if (!activeCard) return;
        const saveControl = activeCard.querySelector("[data-save-device]");
        saveControl.textContent = t(label);
        for (const control of activeCard.querySelectorAll("select, input, [data-save-device], .danger")) {
          control.disabled = busy;
        }
      };
      card.id = `device-${device.id}`;
      save.dataset.saveDevice = "";
      actions.append(
        button(t("copyUdid"), "secondary", async () => {
          await navigator.clipboard.writeText(device.udid);
          notice(t("udidCopied"));
        }),
        button(t("reinvite"), "secondary", async () => {
          const data = await (
            await api(
              `/api/admin/devices/${encodeURIComponent(device.id)}/reinvite`,
              { method: "POST" },
            )
          ).json();
          showInvite(data.code);
        }),
        save,
        button(t("remove"), "danger", async () => {
          if (!confirm(t("confirmDevice"))) return;
          await api(`/api/admin/devices/${encodeURIComponent(device.id)}`, {
            method: "DELETE",
          });
          notice(t("deleted"));
          await refresh();
        }),
      );
      card.append(actions);
      devices.append(card);
      if (saving) updateSaveControl(saving.label);
    }
    const releases = $("releases");
    releases.replaceChildren();
    if (!state.releases?.length) releases.append(text("p", t("emptyReleases")));
    for (const release of state.releases || []) {
      const card = text("article", "", "record");
      card.append(
        text(
          "h3",
          `${release.name || "FreeTube"} · ${release.version || "—"} (${release.build || "—"})`,
        ),
        field(t("minimumOs"), release.minimumOs),
        field(t("published"), date(release.publishedAt)),
        field(t("expiresAt"), date(release.expiresAt)),
      );
      if (release.id === state.currentReleaseId)
        card.append(text("span", t("current"), "badge"));
      const label = text("label", t("notes"));
      const notes = document.createElement("textarea");
      notes.value = release.notes || "";
      label.append(notes);
      card.append(label);
      const publishLabel = document.createElement("label");
      const publish = document.createElement("input");
      publish.type = "checkbox";
      publish.checked = !!release.published;
      publishLabel.append(publish, document.createTextNode(t("published")));
      card.append(publishLabel);
      const actions = text("div", "", "record-actions");
      actions.append(
        button(t("save"), "secondary", async () => {
          await api(`/api/admin/releases/${encodeURIComponent(release.id)}`, {
            method: "PATCH",
            body: JSON.stringify({
              notes: notes.value,
              published: publish.checked,
            }),
          });
          notice(t("saved"));
          await refresh();
        }),
        button(t("remove"), "danger", async () => {
          if (!confirm(t("confirmRelease"))) return;
          await api(`/api/admin/releases/${encodeURIComponent(release.id)}`, {
            method: "DELETE",
          });
          notice(t("deleted"));
          await refresh();
        }),
      );
      card.append(actions);
      releases.append(card);
    }
  }
  $("device-search").addEventListener("input", render);
  $("add-device-form").addEventListener("submit", async (event) => {
    event.preventDefault();
    const form = event.currentTarget;
    if ($("submit-device").disabled) return;
    const device = {
      udid: $("add-device-udid").value.trim(),
      name: $("add-device-name").value.trim(),
      userName: $("add-device-user").value.trim(),
      platform: $("add-device-platform").value,
      appleRegistered: $("add-device-apple").checked,
    };
    for (const control of form.elements) control.disabled = true;
    try {
      await api("/api/admin/devices", {
        method: "POST",
        body: JSON.stringify(device),
        readJson: true,
      });
      form.reset();
      $("add-device").open = false;
      $("device-search").value = "";
      notice(t("deviceAdded"));
      await refresh();
    } catch (error) {
      errorMessage(error);
    } finally {
      for (const control of form.elements) control.disabled = false;
    }
  });
  $("prune").addEventListener("click", async () => {
    if (!confirm(t("confirmPrune"))) return;
    const control = $("prune");
    control.disabled = true;
    try {
      const result = await (await api("/api/admin/prune", { method: "POST" })).json();
      notice(`${t("pruned")}: ${result.removed}`);
      await refresh();
    } catch (error) {
      errorMessage(error);
    } finally {
      control.disabled = false;
    }
  });
  $("language").addEventListener("click", () => {
    lang = lang === "zh" ? "en" : "zh";
    document.documentElement.lang = lang === "zh" ? "zh-HK" : "en";
    $("language").textContent = lang === "zh" ? "EN" : "中";
    for (const [el, original] of originals)
      el.textContent =
        lang === "zh" ? original : en[el.dataset.i18n] || original;
    render();
  });
  $("token-form").addEventListener("submit", (event) => {
    event.preventDefault();
    token = $("token").value.trim();
    $("token").value = "";
    refresh();
  });
  function showInvite(code) {
    const url = new URL("/", state?.publicOrigin || location.origin);
    url.hash = new URLSearchParams({ invite: code }).toString();
    $("invite-link").value = url.href;
    $("invite-result").hidden = false;
    $("invite-result").scrollIntoView({ behavior: "smooth", block: "center" });
  }
  $("create-invite").addEventListener("click", async (event) => {
    const control = event.currentTarget;
    control.disabled = true;
    try {
      const data = await (
        await api("/api/admin/invites", { method: "POST" })
      ).json();
      showInvite(data.code);
    } catch (error) {
      errorMessage(error);
    } finally {
      control.disabled = false;
    }
  });
  $("copy-link").addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText($("invite-link").value);
      notice(t("copied"));
    } catch (_) {
      $("invite-link").select();
      notice(t("copyFailed"), true);
    }
  });
  $("export").addEventListener("click", async (event) => {
    const control = event.currentTarget;
    control.disabled = true;
    try {
      const response = await api("/api/admin/devices/export");
      const blob = await response.blob();
      const url = URL.createObjectURL(blob);
      const link = document.createElement("a");
      link.href = url;
      link.download = "FreeTube-Apple-devices.txt";
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
    } catch (error) {
      errorMessage(error);
    } finally {
      control.disabled = false;
    }
  });
  if (["127.0.0.1", "localhost", "[::1]"].includes(location.hostname)) {
    $("local-auth").hidden = false;
  } else {
    refresh();
  }
})();
