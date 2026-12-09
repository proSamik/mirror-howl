// Tests the stdio proxy against a stub of the Mac app's MCP endpoint. No dependencies.
//   node mcp/test/proxy.test.mjs
import { createServer } from 'node:http';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';

const proxyPath = fileURLToPath(new URL('../device-mirroring-mcp.mjs', import.meta.url));
const TOKEN = 'stub-token';
const seen = [];

// A stub that behaves like the Mac app: bearer auth, JSON-RPC by hand, 202 for notifications.
const stub = createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    seen.push({ method: req.method, url: req.url, auth: req.headers.authorization, body });
    if (req.headers.authorization !== `Bearer ${TOKEN}`) {
      res.writeHead(401, { 'Content-Type': 'application/json' });
      return res.end('{"error":"Missing or wrong token"}');
    }
    const msg = JSON.parse(body);
    if (msg.id === undefined) { res.writeHead(202); return res.end(); }
    let result;
    if (msg.method === 'initialize') {
      result = { protocolVersion: msg.params.protocolVersion, capabilities: { tools: { listChanged: false } }, serverInfo: { name: 'device-mirroring', version: 'stub' }, instructions: 'stub' };
    } else if (msg.method === 'tools/list') {
      result = { tools: [{ name: 'screenshot', description: 'x', inputSchema: { type: 'object', properties: {} } }] };
    } else if (msg.method === 'tools/call') {
      result = { content: [{ type: 'text', text: 'No iPad is connected.' }], isError: true };
    } else {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      return res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, error: { code: -32601, message: `Method not found: ${msg.method}` } }));
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result }));
  });
});

await new Promise((r) => stub.listen(0, '127.0.0.1', r));
const url = `http://127.0.0.1:${stub.address().port}/mcp`;

/** Runs the proxy, writes the lines, collects stdout lines until `expected` replies arrived. */
function runProxy(env, lines, expected) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [proxyPath], { env: { ...process.env, ...env }, stdio: ['pipe', 'pipe', 'pipe'] });
    const out = [];
    let buf = '';
    const timer = setTimeout(() => { child.kill(); reject(new Error(`timeout, got ${JSON.stringify(out)}`)); }, 10000);
    child.stdout.on('data', (d) => {
      buf += d;
      let i;
      while ((i = buf.indexOf('\n')) >= 0) {
        out.push(JSON.parse(buf.slice(0, i)));
        buf = buf.slice(i + 1);
      }
      if (out.length >= expected) { clearTimeout(timer); child.stdin.end(); }
    });
    child.on('exit', () => { clearTimeout(timer); resolve(out); });
    for (const l of lines) child.stdin.write(l + '\n');
    if (expected === 0) setTimeout(() => child.stdin.end(), 500);
  });
}

let passed = 0;
async function test(name, fn) {
  await fn();
  passed++;
  console.log(`ok - ${name}`);
}

await test('forwards initialize, notification, tools/list and tools/call', async () => {
  const out = await runProxy({ DEVICE_MIRRORING_URL: url, DEVICE_MIRRORING_TOKEN: TOKEN }, [
    JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 't', version: '1' } } }),
    JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }),
    JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' }),
    JSON.stringify({ jsonrpc: '2.0', id: 3, method: 'tools/call', params: { name: 'screenshot', arguments: {} } }),
  ], 3);
  const byId = Object.fromEntries(out.map((m) => [m.id, m]));
  assert.equal(byId[1].result.protocolVersion, '2025-11-25');
  assert.equal(byId[2].result.tools[0].name, 'screenshot');
  assert.equal(byId[3].result.isError, true);
  assert.match(byId[3].result.content[0].text, /No iPad is connected/);
  assert.equal(out.length, 3, 'the notification must not produce output');
  assert.ok(seen.every((s) => s.auth === `Bearer ${TOKEN}` && s.method === 'POST' && s.url === '/mcp'));
  assert.equal(seen.length, 4);
});

await test('wrong token becomes a readable error', async () => {
  const out = await runProxy({ DEVICE_MIRRORING_URL: url, DEVICE_MIRRORING_TOKEN: 'nope' }, [
    JSON.stringify({ jsonrpc: '2.0', id: 9, method: 'tools/call', params: { name: 'screenshot', arguments: {} } }),
    JSON.stringify({ jsonrpc: '2.0', id: 10, method: 'tools/list' }),
  ], 2);
  const byId = Object.fromEntries(out.map((m) => [m.id, m]));
  assert.equal(byId[9].result.isError, true);
  assert.match(byId[9].result.content[0].text, /Wrong or missing token/);
  assert.equal(byId[10].error.code, -32000);
});

await test('Mac app not running becomes a readable error', async () => {
  const out = await runProxy({ DEVICE_MIRRORING_URL: 'http://127.0.0.1:1/mcp', DEVICE_MIRRORING_TOKEN: TOKEN }, [
    JSON.stringify({ jsonrpc: '2.0', id: 'a', method: 'initialize', params: {} }),
  ], 1);
  assert.equal(out[0].id, 'a');
  assert.match(out[0].error.message, /not reachable/);
});

await test('bad JSON on stdin gives a parse error', async () => {
  const out = await runProxy({ DEVICE_MIRRORING_URL: url, DEVICE_MIRRORING_TOKEN: TOKEN }, ['{nope'], 1);
  assert.equal(out[0].error.code, -32700);
});

stub.close();
console.log(`${passed} passed`);
