#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import { copyFile, mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, resolve, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const usage = `Usage:
  node scripts/publish.mjs inspect <exported.ipa>
  node scripts/publish.mjs publish <exported.ipa> --local [--api-url http://127.0.0.1:8788] [--notes-file file] [--already-uploaded] [--publish]
  node scripts/publish.mjs publish <exported.ipa> --remote --confirm-remote --api-url https://portal.example [--notes-file file] [--already-uploaded] [--publish]

Local publishing requires DEV_ADMIN_TOKEN. Remote publishing requires an explicitly
authorized Cloudflare Access service principal in CF_ACCESS_CLIENT_ID and
CF_ACCESS_CLIENT_SECRET. The --publish flag makes the release visible immediately;
without it the release is saved as a draft. Remote CLI credentials can only
create drafts. Use --already-uploaded after an S3
client has uploaded the same IPA to its content-addressed key. An object can
remain in R2 if the
subsequent API request fails. Never share inspect output: it contains device IDs.`;

function command(program, args, options = {}) {
  const result = spawnSync(program, args, { cwd: root, encoding: 'utf8', ...options });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`${program} failed: ${(result.stderr || result.stdout || '').trim()}`);
  return result.stdout;
}

function options(args) {
  const result = {};
  for (let i = 0; i < args.length; i++) {
    const key = args[i];
    if (!['--local', '--remote', '--confirm-remote', '--api-url', '--notes-file', '--already-uploaded', '--publish'].includes(key) || key in result)
      throw new Error(`Unknown or repeated option: ${key}`);
    if (key === '--api-url' || key === '--notes-file') {
      if (!args[i + 1] || args[i + 1].startsWith('--')) throw new Error(`Missing value for ${key}`);
      result[key] = args[++i];
    } else result[key] = true;
  }
  return result;
}

async function main() {
  const [action, input, ...args] = process.argv.slice(2);
  if (!action || action === '--help' || action === '-h') { console.log(usage); return; }
  if (!input || !['inspect', 'publish'].includes(action)) throw new Error(usage);
  const opts = options(args);
  if (action === 'inspect' && args.length) throw new Error('Inspect does not accept options');
  if (action === 'publish' && Boolean(opts['--local']) === Boolean(opts['--remote']))
    throw new Error('Choose exactly one of --local or --remote');
  let endpoint, headers;
  if (action === 'publish') {
    const remote = Boolean(opts['--remote']);
    if (remote && (!opts['--confirm-remote'] || !opts['--api-url']))
      throw new Error('Remote publishing requires --confirm-remote and an explicit --api-url');
    if (!remote && opts['--confirm-remote']) throw new Error('--confirm-remote requires --remote');
    const url = new URL(opts['--api-url'] || 'http://127.0.0.1:8788');
    if (url.username || url.password || url.pathname !== '/' || url.search || url.hash)
      throw new Error('API URL must be an origin without credentials, path, query, or fragment');
    if (remote ? url.protocol !== 'https:' : (url.protocol !== 'http:' || !['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname)))
      throw new Error(remote ? 'Remote API URL must use HTTPS' : 'Local API URL must use loopback HTTP');
    endpoint = new URL('/api/admin/releases', url);
    headers = { 'content-type': 'application/json', 'user-agent': 'FreeTube-Distribution-CLI/0.1' };
    if (remote) {
      if (opts['--publish']) throw new Error('Create a remote draft, then publish it in the admin console');
      if (!process.env.CF_ACCESS_CLIENT_ID || !process.env.CF_ACCESS_CLIENT_SECRET)
        throw new Error('Set CF_ACCESS_CLIENT_ID and CF_ACCESS_CLIENT_SECRET');
      headers['CF-Access-Client-Id'] = process.env.CF_ACCESS_CLIENT_ID;
      headers['CF-Access-Client-Secret'] = process.env.CF_ACCESS_CLIENT_SECRET;
    } else {
      if (!process.env.DEV_ADMIN_TOKEN) throw new Error('Set DEV_ADMIN_TOKEN');
      headers.authorization = `Bearer ${process.env.DEV_ADMIN_TOKEN}`;
    }
  }
  const temp = await mkdtemp(join(tmpdir(), 'freetube-publish-'));
  try {
    // Inspect and upload the same private snapshot, even if the input is replaced.
    const snapshot = join(temp, 'release.ipa');
    await copyFile(resolve(input), snapshot);
    const metadata = JSON.parse(command('python3', [join(root, 'scripts/inspect-ipa.py'), snapshot]));
    if (action === 'inspect') { console.log(JSON.stringify(metadata, null, 2)); return; }
    delete metadata.certificate;
    metadata.objectKey = `releases/${metadata.sha256}.ipa`;
    metadata.notes = opts['--notes-file'] ? await readFile(resolve(opts['--notes-file']), 'utf8') : '';
    metadata.publish = Boolean(opts['--publish']);
    if (!opts['--already-uploaded']) {
      command('npx', ['--no-install', 'wrangler', 'r2', 'object', 'put', `freetube-distribution-ipa/${metadata.objectKey}`,
        opts['--remote'] ? '--remote' : '--local', '--file', snapshot, '--content-type', 'application/octet-stream'], { stdio: ['ignore', 'pipe', 'pipe'] });
    }
    const response = await fetch(endpoint, { method: 'POST', headers, body: JSON.stringify(metadata), redirect: 'error' });
    if (!response.ok) {
      const result = await response.json().catch(() => null);
      const code = /^[a-z_]+$/.test(result?.error ?? '') ? ` (${result.error})` : '';
      throw new Error(`Release API returned HTTP ${response.status}${code}; the uploaded object may remain in R2`);
    }
    const { id } = await response.json();
    console.log(`Release ${metadata.version} (${metadata.build}) ${metadata.publish ? 'published' : 'saved as draft'}
ID ${id}
SHA-256 ${metadata.sha256}`);
  } finally {
    await rm(temp, { recursive: true, force: true });
  }
}

main().catch(error => { console.error(error.message); process.exitCode = 1; });
