import { acmeEnabled, handleAcme, sendAcmeProfile } from "../src/acme.ts";
import {
  acceptProfile, adminDevices, changeDevice, createAdminDevice, exportDevices, getDevice, newInvite,
  profileResult, prune, publicDevice, redeemInvite, registerDevice, sendProfile, session,
} from "../src/devices.ts";
import {
  HttpError, adminIdentity, checkOrigin, idPattern, json, loopback, rateLimit, reply, requestOrigin,
} from "../src/http.ts";
import type { PortalEnv } from "../src/http.ts";
import {
  adminReleases, changeRelease, createRelease, currentRelease, grantInstall, releaseIcon, releaseView, serveOta,
} from "../src/releases.ts";

function method(request: Request, ...values: string[]) {
  if (!values.includes(request.method)) throw new HttpError(405, "method_not_allowed");
}

async function handle({ request, env }: Pick<EventContext<PortalEnv, string, Record<string, unknown>>, "request" | "env">) {
  const url = new URL(request.url);
  const path = url.pathname;
  if (path === "/_admin-document.txt") throw new HttpError(404, "not_found");
  const admin = path === "/admin" || path.startsWith("/admin/") || path.startsWith("/api/admin/");
  if (path === "/admin" && request.method === "GET" && env.ADMIN_ORIGIN && env.PUBLIC_ORIGIN !== env.ADMIN_ORIGIN &&
      url.origin === env.PUBLIC_ORIGIN) {
    requestOrigin(env, new URL(env.ADMIN_ORIGIN), true);
    return reply(null, { status: 302, headers: { Location: env.ADMIN_ORIGIN + "/admin" } });
  }
  const origin = requestOrigin(env, url, admin);

  if (admin) {
    const shell = path === "/admin" || path === "/admin/";
    if (shell) {
      // Access can redirect here from another site after signing in.
      method(request, "GET", "HEAD");
      if (!loopback(url) && await adminIdentity(request, env, url) !== "admin") throw new HttpError(403, "forbidden");
      const source = await env.ASSETS.fetch(new Request(origin + "/_admin-document.txt", { method: request.method }));
      if (!source.ok) throw new HttpError(503, "service_unavailable");
      return reply(source.body, { headers: { "Content-Type": "text/html; charset=utf-8" } });
    }

    checkOrigin(request, origin);
    const identity = await adminIdentity(request, env, url);
    if (!identity) throw new HttpError(401, "admin_required");
    if (path === "/api/admin/releases" && request.method === "POST") return createRelease(request, env, identity === "admin");
    if (identity !== "admin") throw new HttpError(403, "forbidden");
    if (path === "/api/admin/state") {
      method(request, "GET");
      const release = await currentRelease(env);
      const [devices, releases] = await Promise.all([adminDevices(env, release?.id), adminReleases(env, release?.id)]);
      return json({ devices, releases, currentReleaseId: release?.id ?? null, publicOrigin: env.PUBLIC_ORIGIN });
    }
    if (path === "/api/admin/invites") {
      method(request, "POST");
      return newInvite(env);
    }
    if (path === "/api/admin/prune") {
      method(request, "POST");
      return prune(env);
    }
    if (path === "/api/admin/devices/export") {
      method(request, "GET");
      return exportDevices(env);
    }
    if (path === "/api/admin/devices") {
      method(request, "POST");
      return createAdminDevice(request, env);
    }
    const parts = path.split("/");
    const [, , , kind, id, action] = parts;
    if (id && idPattern.test(id)) {
      if (kind === "devices" && action === "reinvite" && parts.length === 6) {
        method(request, "POST");
        return newInvite(env, id);
      }
      if (parts.length === 5 && (kind === "devices" || kind === "releases")) {
        method(request, "PATCH", "DELETE");
        return kind === "devices" ? changeDevice(request, env, id) : changeRelease(request, env, id);
      }
    }
    throw new HttpError(404, "not_found");
  }

  if (path.startsWith("/ota/")) {
    method(request, "GET", "HEAD");
    const match = /^\/ota\/([a-f0-9]{64})\/(manifest\.plist|FreeTube\.ipa)$/.exec(path);
    if (!match) throw new HttpError(404, "not_found");
    return serveOta(request, env, origin, match[1], match[2]);
  }
  if (path === "/api/profile/callback") {
    method(request, "POST");
    return acceptProfile(request, env, origin);
  }
  if (path.startsWith("/api/acme/")) return handleAcme(request, env, origin);

  checkOrigin(request, origin);
  if (path === "/api/invite") {
    method(request, "POST");
    return redeemInvite(request, env, url);
  }
  const owner = await session(request, env, url);
  if (path === "/api/status") {
    method(request, "GET");
    const profileMode = acmeEnabled(env, origin) ? "acme"
      : env.PROFILE_DEVICE_CA_PEM && origin.startsWith("https://") ? "legacy" : null;
    const release = owner ? await currentRelease(env) : null;
    const [device, result] = await Promise.all([getDevice(env, owner, release?.id), profileResult(env, owner)]);
    return json({
      invited: Boolean(owner),
      device: device ? publicDevice(device) : null,
      udidAvailable: Boolean(result),
      profileUdid: result?.udid,
      profileEnabled: profileMode !== null,
      profileMode,
      release: release ? releaseView(release) : null,
      installAvailable: Boolean(release && release.expires_at > Date.now() && device &&
        device.status === "Approved" && device.apple_registered && device.eligible),
    });
  }
  if (!owner) throw new HttpError(403, "invite_required");
  if (path === "/api/profile") {
    method(request, "GET");
    if (acmeEnabled(env, origin)) return sendAcmeProfile(request, env, origin, owner);
    return sendProfile(request, env, origin, owner);
  }
  if (path === "/api/devices") {
    method(request, "POST");
    await rateLimit(env, request, "register", 20);
    return registerDevice(request, env, owner);
  }
  if (path === "/api/install") {
    method(request, "POST");
    await rateLimit(env, request, "install", 30);
    return grantInstall(env, origin, owner);
  }
  const icon = /^\/api\/release-icon\/([a-f0-9-]{36})$/.exec(path);
  if (icon) {
    method(request, "GET");
    return releaseIcon(env, icon[1]);
  }
  throw new HttpError(404, "not_found");
}

export const onRequest: PagesFunction<PortalEnv> = async (context) => {
  try {
    return await handle(context);
  } catch (error) {
    if (error instanceof HttpError) return json({ error: error.message }, error.status);
    // Avoid including exception text, paths, headers or identifying data in platform logs.
    console.error("FreeTube portal request failed");
    return json({ error: "internal_error" }, 500);
  }
};
