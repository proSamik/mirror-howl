#!/usr/bin/env node
// Device Mirroring MCP stdio proxy.
//
// The Mac app has a built-in MCP server (Streamable HTTP) on http://127.0.0.1:48300/mcp. Most agents can use it
// directly. This file is for MCP clients that only speak stdio: it reads JSON-RPC messages from stdin (one per line),
// POSTs each one to the Mac app, and writes the answers to stdout. Nothing is stored and nothing leaves this Mac.
//
//   DEVICE_MIRRORING_TOKEN=<token> node device-mirroring-mcp.mjs
//   claude mcp add device-mirroring -e DEVICE_MIRRORING_TOKEN=<token> -- node /path/to/mcp/device-mirroring-mcp.mjs
//
// Environment:
//   DEVICE_MIRRORING_URL    default http://127.0.0.1:48300/mcp
//   DEVICE_MIRRORING_TOKEN  the token shown in the Mac app (Agent panel)
//
// No dependencies. Needs Node 18 or newer (global fetch).
import { createInterface } from 'node:readline';

const URL_ = process.env.DEVICE_MIRRORING_URL ?? 'http://127.0.0.1:48300/mcp';
const TOKEN = process.env.DEVICE_MIRRORING_TOKEN ?? '';
const TIMEOUT_MS = Number(process.env.DEVICE_MIRRORING_TIMEOUT_MS ?? 120000);

let sessionId = null;
const send = (message) => process.stdout.write(JSON.stringify(message) + '\n');
const log = (...args) => process.stderr.write(`[device-mirroring] ${args.join(' ')}\n`);

function failureFor(msg, text) {
  if (msg.id === undefined || msg.id === null) return null; // notification: nothing to answer
  // Tool calls get a tool error so the agent sees the message; everything else a JSON-RPC error.
  if (msg.method === 'tools/call') return { jsonrpc: '2.0', id: msg.id, result: { content: [{ type: 'text', text }], isError: true } };
  return { jsonrpc: '2.0', id: msg.id, error: { code: -32000, message: text } };
}

async function forward(msg) {
  const headers = {
    'Content-Type': 'application/json',
    Accept: 'application/json, text/event-stream',
    Authorization: `Bearer ${TOKEN}`,
  };
  if (sessionId) headers['Mcp-Session-Id'] = sessionId;
  let res;
  try {
    res = await fetch(URL_, { method: 'POST', headers, body: JSON.stringify(msg), signal: AbortSignal.timeout(TIMEOUT_MS) });
  } catch (error) {
    return failureFor(msg, `Device Mirroring on the Mac is not reachable at ${URL_} (${error.cause?.code ?? error.message}). Open the Device Mirroring app on the Mac.`);
  }
  const sid = res.headers.get('mcp-session-id');
  if (sid) sessionId = sid;
  if (res.status === 202 || res.status === 204) return null;
  const body = await res.text();
  if (res.status === 401) return failureFor(msg, 'Wrong or missing token. Copy the token from the Device Mirroring app on the Mac (Agent panel) into DEVICE_MIRRORING_TOKEN.');
  if (!res.ok) return failureFor(msg, `Device Mirroring answered HTTP ${res.status}: ${body.slice(0, 300)}`);
  try {
    return JSON.parse(body);
  } catch {
    return failureFor(msg, `Device Mirroring sent an answer that is not JSON: ${body.slice(0, 300)}`);
  }
}

if (!TOKEN) log('DEVICE_MIRRORING_TOKEN is not set; the Mac app will refuse requests.');

const pending = new Set();
let closing = false;
createInterface({ input: process.stdin }).on('line', (line) => {
  if (!line.trim()) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return send({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Parse error' } });
  }
  const job = forward(msg)
    .then((reply) => {
      if (reply === null || reply === undefined) return;
      if (Array.isArray(reply)) reply.forEach(send);
      else send(reply);
    })
    .catch((error) => {
      const reply = failureFor(msg, `Proxy error: ${error.message}`);
      if (reply) send(reply);
    })
    .finally(() => {
      pending.delete(job);
      if (closing && pending.size === 0) process.exit(0);
    });
  pending.add(job);
}).on('close', () => {
  closing = true;
  if (pending.size === 0) process.exit(0);
});
