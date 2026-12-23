#!/usr/bin/env node
// 握手成功、收到诊断请求时写 stderr 并退出的假服务端：验证运行中退出也把 stderr 带回来。
'use strict';

const fs = require('node:fs');

function send(message) {
  const body = Buffer.from(JSON.stringify(message), 'utf8');
  process.stdout.write(`Content-Length: ${body.length}\r\n\r\n`);
  process.stdout.write(body);
}

let pending = Buffer.alloc(0);

process.stdin.on('data', (chunk) => {
  pending = Buffer.concat([pending, chunk]);
  for (;;) {
    const headerEnd = pending.indexOf('\r\n\r\n');
    if (headerEnd < 0) return;
    const header = pending.subarray(0, headerEnd).toString('ascii');
    const match = /Content-Length:\s*(\d+)/i.exec(header);
    const length = Number(match[1]);
    if (pending.length < headerEnd + 4 + length) return;
    const body = pending.subarray(headerEnd + 4, headerEnd + 4 + length).toString('utf8');
    pending = pending.subarray(headerEnd + 4 + length);
    const message = JSON.parse(body);

    if (message.method === 'initialize') {
      send({
        jsonrpc: '2.0',
        id: message.id,
        result: { capabilities: { textDocumentSync: 1, diagnosticProvider: {} } },
      });
    } else if (message.method === 'textDocument/diagnostic') {
      fs.writeSync(2, 'crash_lsp.js: diagnostic worker failed\n');
      process.exit(1);
    } else if (message.method === 'shutdown') {
      send({ jsonrpc: '2.0', id: message.id, result: null });
    } else if (message.method === 'exit') {
      process.exit(0);
    } else if (message.id !== undefined && message.id !== null) {
      send({ jsonrpc: '2.0', id: message.id, result: null });
    }
  }
});

process.stdin.on('end', () => process.exit(0));
