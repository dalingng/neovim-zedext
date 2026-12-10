#!/usr/bin/env node
// 假语言服务器，供 `crates/cli/tests/mcp_stdio.rs` 通过 `zedext mcp --lsp` 拉起。
//
// 只做两件事：
//   1. 把收到的每一条文档同步通知按行追加到日志文件（`method version=<n> length=<字节数>`），
//      测试断言帧序列与文本长度，而不是「工具没报错」；
//   2. 对 initialize 与九个语义请求（definition / references / hover / diagnostic /
//      documentSymbol / typeDefinition / implementation / rename / codeAction）回非空结果，
//      让每个工具都能走完整链路（冷启动重试只在结果为空时触发，非空就不拖时间）。
//
// 用法：node fake_lsp.js <日志文件>
// 只用 Node 内置模块，不引依赖；ubuntu / macos runner 都预装 node。

'use strict';

const fs = require('node:fs');

const logPath = process.argv[2];
if (!logPath) {
  process.stderr.write('fake_lsp.js: 缺少日志文件参数\n');
  process.exit(2);
}

function log(line) {
  // 同步追加：客户端发完通知立刻发请求，日志必须在那一刻已经落盘。
  fs.appendFileSync(logPath, line + '\n');
}

function send(message) {
  const body = Buffer.from(JSON.stringify(message), 'utf8');
  process.stdout.write(`Content-Length: ${body.length}\r\n\r\n`);
  process.stdout.write(body);
}

function result(id, value) {
  send({ jsonrpc: '2.0', id, result: value });
}

const LINE_RANGE = {
  start: { line: 0, character: 0 },
  end: { line: 0, character: 4 },
};

const ONE_LOCATION = (uri) => [{ uri, range: LINE_RANGE }];

const SYNC = new Set(['textDocument/didOpen', 'textDocument/didChange', 'textDocument/didClose']);

function handle(message) {
  const method = message.method;
  const params = message.params || {};
  const id = message.id;

  // 查询类请求也记一行：删除文件后要能断言「没拿旧文本去查」。
  if (!SYNC.has(method) && method !== 'initialized') log(`request ${method}`);

  switch (method) {
    case 'initialize':
      result(id, {
        capabilities: {
          // 1 = Full：本假服务端只认整份文本的 didChange。
          textDocumentSync: 1,
          definitionProvider: true,
          referencesProvider: true,
          typeDefinitionProvider: true,
          implementationProvider: true,
          documentSymbolProvider: true,
          renameProvider: true,
          codeActionProvider: { codeActionKinds: ['quickfix', 'refactor'] },
          hoverProvider: true,
          diagnosticProvider: { interFileDependencies: false, workspaceDiagnostics: false },
        },
        serverInfo: { name: 'fake-lsp', version: '0.0.0' },
      });
      return;

    case 'initialized':
      return;

    case 'textDocument/didOpen':
    case 'textDocument/didChange': {
      const doc = params.textDocument || {};
      const text = (params.textDocument && params.textDocument.text) ||
        ((params.contentChanges || [{}])[0].text) || '';
      const name = method === 'textDocument/didOpen' ? 'didOpen' : 'didChange';
      log(`${name} version=${doc.version} length=${Buffer.byteLength(text, 'utf8')}`);
      return;
    }

    case 'textDocument/didClose':
      log('didClose');
      return;

    case 'textDocument/definition':
    case 'textDocument/references':
    case 'textDocument/typeDefinition':
    case 'textDocument/implementation':
      result(id, ONE_LOCATION((params.textDocument || {}).uri));
      return;

    case 'textDocument/documentSymbol':
      result(id, [
        {
          name: 'Top',
          kind: 5,
          range: LINE_RANGE,
          selectionRange: LINE_RANGE,
          children: [{ name: 'Inner', kind: 6, range: LINE_RANGE, selectionRange: LINE_RANGE }],
        },
        { name: 'Other', kind: 12, range: LINE_RANGE, selectionRange: LINE_RANGE },
      ]);
      return;

    case 'textDocument/rename':
      result(id, {
        changes: {
          [(params.textDocument || {}).uri]: [{ range: LINE_RANGE, newText: params.newName || 'renamed' }],
        },
        documentChanges: [
          {
            textDocument: { uri: (params.textDocument || {}).uri, version: 1 },
            edits: [{ range: LINE_RANGE, newText: 'second' }],
          },
        ],
      });
      return;

    case 'textDocument/codeAction':
      result(id, [
        {
          title: 'Fake quickfix',
          kind: 'quickfix',
          isPreferred: true,
          edit: {
            changes: {
              [(params.textDocument || {}).uri]: [{ range: LINE_RANGE, newText: 'fixed' }],
            },
          },
        },
        { title: 'Fake command', command: { title: 'Fake command', command: 'fake.run' } },
      ]);
      return;

    case 'textDocument/hover':
      result(id, { contents: { kind: 'plaintext', value: 'fake-hover' } });
      return;

    case 'textDocument/diagnostic':
      result(id, {
        kind: 'full',
        items: [
          {
            range: { start: { line: 0, character: 0 }, end: { line: 0, character: 1 } },
            severity: 1,
            source: 'fake-lsp',
            message: 'fake diagnostic',
          },
        ],
      });
      return;

    case 'shutdown':
      result(id, null);
      return;

    case 'exit':
      process.exit(0);
      return;

    default:
      // 未知请求必须回，否则客户端会一直等它；未知通知直接忽略。
      if (id !== undefined && id !== null) result(id, null);
  }
}

let pending = Buffer.alloc(0);

process.stdin.on('data', (chunk) => {
  pending = Buffer.concat([pending, chunk]);
  for (;;) {
    const headerEnd = pending.indexOf('\r\n\r\n');
    if (headerEnd < 0) return;
    const header = pending.subarray(0, headerEnd).toString('ascii');
    const match = /Content-Length:\s*(\d+)/i.exec(header);
    if (!match) {
      process.stderr.write(`fake_lsp.js: 帧头里没有 Content-Length: ${header}\n`);
      process.exit(2);
    }
    const length = Number(match[1]);
    if (pending.length < headerEnd + 4 + length) return;
    const body = pending.subarray(headerEnd + 4, headerEnd + 4 + length).toString('utf8');
    pending = pending.subarray(headerEnd + 4 + length);
    handle(JSON.parse(body));
  }
});

process.stdin.on('end', () => process.exit(0));
