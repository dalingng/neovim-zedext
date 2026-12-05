#!/usr/bin/env node
// 端到端测试用的最小 LSP：只处理 initialize / initialized / shutdown / exit，
// 其它请求一律回 null。这样 Neovim 能完成握手并正常托管/停止这个进程，
// 用来验证「假 LSP 被真正拉起来」和「退出无残留」。
const fs = require("fs");

const log = process.env.FAKE_LSP_LOG || "/tmp/fake-lsp.log";
const record = (line) => fs.appendFileSync(log, `${line}\n`);

function send(message) {
  const body = JSON.stringify(message);
  process.stdout.write(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
}

function handle(message) {
  const { id, method } = message;
  if (method === "initialize") {
    send({
      jsonrpc: "2.0",
      id,
      result: { capabilities: {}, serverInfo: { name: "zedext-fake-lsp" } },
    });
  } else if (method === "initialized") {
    record("initialized");
  } else if (method === "shutdown") {
    send({ jsonrpc: "2.0", id, result: null });
  } else if (method === "exit") {
    process.exit(0);
  } else if (id !== undefined && id !== null) {
    send({ jsonrpc: "2.0", id, result: null });
  }
}

record(`started pid=${process.pid}`);

let buffer = Buffer.alloc(0);
process.stdin.on("data", (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  for (;;) {
    const headEnd = buffer.indexOf("\r\n\r\n");
    if (headEnd < 0) return;
    const header = buffer.slice(0, headEnd).toString();
    const match = /Content-Length:\s*(\d+)/i.exec(header);
    if (!match) {
      buffer = buffer.slice(headEnd + 4);
      continue;
    }
    const length = Number(match[1]);
    if (buffer.length < headEnd + 4 + length) return;
    const body = buffer.slice(headEnd + 4, headEnd + 4 + length).toString();
    buffer = buffer.slice(headEnd + 4 + length);
    try {
      handle(JSON.parse(body));
    } catch (err) {
      record(`bad json: ${err}`);
    }
  }
});
