#!/usr/bin/env node
// 启动即报错退出的假语言服务器：验证 MCP 把 LSP 的 stderr 原样带回工具错误。
'use strict';

const fs = require('node:fs');

fs.writeSync(2, 'failing_lsp.js: Could not find a valid TypeScript installation. Exiting.\n');
process.exit(1);
