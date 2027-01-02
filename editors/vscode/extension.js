'use strict';
// Ache VS Code extension: a small hand-rolled LSP client for
// tools/ache-lsp. The server's surface is deliberately tiny
// (full-document sync, diagnostics, hover, document symbols,
// formatting, no server-to-client requests), so this file speaks
// JSON-RPC over stdio directly instead of depending on
// vscode-languageclient. Highlighting and snippets are declarative
// contributions and keep working when the server is off or missing.
const vscode = require('vscode');
const { spawn } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const SELECTOR = [
  { language: 'ache', scheme: 'file' },
  { language: 'ache', scheme: 'untitled' },
];
const isAche = (d) => d && d.languageId === 'ache';
const toRange = (r) =>
  new vscode.Range(r.start.line, r.start.character, r.end.line, r.end.character);

function config() {
  return vscode.workspace.getConfiguration('ache');
}

function expandPath(p) {
  const folders = vscode.workspace.workspaceFolders || [];
  let out = p;
  if (folders.length) {
    out = out.split('${workspaceFolder}').join(folders[0].uri.fsPath);
  }
  if (out === '~' || out.startsWith('~/')) {
    out = path.join(os.homedir(), out.slice(1));
  }
  return out;
}

// Resolve how to spawn the server: explicit setting first, then the
// in-repo tools/ache-lsp of any workspace folder, then PATH lookup.
// Returns { command, args } or null when nothing was found.
function resolveServer() {
  const cfg = config();
  const extra = cfg.get('lsp.args', []) || [];
  const setting = (cfg.get('lsp.path', '') || '').trim();
  if (setting) {
    const p = expandPath(setting);
    if (p.endsWith('.py') || path.basename(p) === 'ache-lsp') {
      return { command: 'python3', args: [p].concat(extra) };
    }
    return { command: p, args: extra.slice() };
  }
  for (const folder of vscode.workspace.workspaceFolders || []) {
    const candidate = path.join(folder.uri.fsPath, 'tools', 'ache-lsp');
    if (fs.existsSync(candidate)) {
      return { command: 'python3', args: [candidate].concat(extra) };
    }
  }
  return { command: 'ache-lsp', args: extra.slice() };
}

class LspClient {
  constructor(log, onDiagnostics) {
    this.log = log;
    this.onDiagnostics = onDiagnostics;
    this.proc = null;
    this.buf = Buffer.alloc(0);
    this.nextId = 1;
    this.pending = new Map();
    this.caps = {};
    this.ready = null;
    this.openUris = new Set();
    this.syncQueue = Promise.resolve();
    this.stopping = false;
  }

  trace() {
    return config().get('lsp.trace.server', 'off');
  }

  start() {
    if (this.proc) return this.ready;
    this.stopping = false;
    const { command, args } = resolveServer();
    const cwd =
      (vscode.workspace.workspaceFolders || [])[0]?.uri.fsPath || undefined;
    this.log.appendLine(`[ache] starting ${command} ${args.join(' ')}`);
    const proc = spawn(command, args, { cwd, windowsHide: true });
    this.proc = proc;
    this.buf = Buffer.alloc(0);
    this.caps = {};
    this.openUris.clear();

    proc.stdout.on('data', (d) => this._onData(d));
    proc.stderr.on('data', (d) => this.log.append(`[ache-lsp] ${d}`));
    proc.on('error', (e) => {
      if (this.proc === proc) this.proc = null;
      this._fail(new Error(`cannot start ${command}: ${e.message}`));
      if (!this.stopping) {
        vscode.window.showErrorMessage(
          `Ache language server failed to start: ${e.message}. ` +
            'Set "ache.lsp.path" or open the Ache repository so ' +
            'tools/ache-lsp is found.'
        );
      }
    });
    proc.on('exit', (code, signal) => {
      if (this.proc === proc) this.proc = null;
      this._fail(new Error(`ache-lsp exited (code=${code} signal=${signal})`));
      if (!this.stopping && code !== 0) {
        this.log.appendLine(
          `[ache] server exited (code=${code} signal=${signal}); ` +
            'use "Ache: Restart Language Server" to retry'
        );
      }
    });

    this.ready = (async () => {
      const folders = vscode.workspace.workspaceFolders || [];
      const res = await this.request(
        'initialize',
        {
          processId: process.pid,
          rootUri: folders[0] ? folders[0].uri.toString() : null,
          workspaceFolders: folders.map((f) => ({
            uri: f.uri.toString(),
            name: f.name,
          })),
          capabilities: {
            general: { positionEncodings: ['utf-16'] },
            textDocument: {
              synchronization: { dynamicRegistration: false, didSave: true },
              publishDiagnostics: { relatedInformation: true, versionSupport: true },
              hover: { contentFormat: ['markdown', 'plaintext'] },
              documentSymbol: { hierarchicalDocumentSymbolSupport: true },
              formatting: { dynamicRegistration: false },
            },
          },
        },
        120000
      );
      this.caps = (res && res.capabilities) || {};
      this.notify('initialized', {});
      this.log.appendLine(
        '[ache] initialized, capabilities: ' + JSON.stringify(this.caps)
      );
      for (const doc of vscode.workspace.textDocuments) {
        if (isAche(doc)) this.syncOpen(doc);
      }
      return this.caps;
    })();
    this.ready.catch((e) => {
      if (!this.stopping) {
        this.log.appendLine('[ache] initialize failed: ' + e.message);
      }
    });
    return this.ready;
  }

  async stop() {
    const proc = this.proc;
    if (!proc) return;
    this.stopping = true;
    try {
      // _write no-ops without this.proc, so keep it set
      // until shutdown/exit are actually on the wire.
      await this.request('shutdown', null, 1500);
      this.notify('exit');
    } catch (e) {
      // Server already gone; the kill below is the backstop.
    }
    if (this.proc === proc) this.proc = null;
    const killer = setTimeout(() => {
      try {
        proc.kill();
      } catch (e) {
        // Already exited.
      }
    }, 1000);
    if (killer.unref) killer.unref();
    this._fail(new Error('client stopped'));
  }

  _fail(err) {
    for (const entry of this.pending.values()) entry.reject(err);
    this.pending.clear();
    this.openUris.clear();
  }

  _write(obj) {
    if (!this.proc || !this.proc.stdin.writable) return;
    const body = JSON.stringify(obj);
    if (this.trace() !== 'off') this.log.appendLine('[ache] --> ' + body);
    this.proc.stdin.write(
      `Content-Length: ${Buffer.byteLength(body, 'utf8')}\r\n\r\n${body}`,
      'utf8'
    );
  }

  notify(method, params) {
    this._write({ jsonrpc: '2.0', method, params });
  }

  request(method, params, timeoutMs) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      let timer = null;
      const done = (fn) => (v) => {
        if (timer) clearTimeout(timer);
        this.pending.delete(id);
        fn(v);
      };
      this.pending.set(id, { resolve: done(resolve), reject: done(reject) });
      if (timeoutMs) {
        timer = setTimeout(
          () => done(reject)(new Error(`${method} timed out`)),
          timeoutMs
        );
      }
      this._write({ jsonrpc: '2.0', id, method, params });
    });
  }

  _onData(chunk) {
    this.buf = Buffer.concat([this.buf, chunk]);
    for (;;) {
      const headEnd = this.buf.indexOf('\r\n\r\n');
      if (headEnd < 0) return;
      const header = this.buf.subarray(0, headEnd).toString('ascii');
      const m = /Content-Length:\s*(\d+)/i.exec(header);
      if (!m) {
        this.log.appendLine('[ache] bad header, dropping connection');
        if (this.proc) this.proc.kill();
        return;
      }
      const len = Number(m[1]);
      const start = headEnd + 4;
      if (this.buf.length < start + len) return;
      const body = this.buf.subarray(start, start + len).toString('utf8');
      this.buf = this.buf.subarray(start + len);
      if (this.trace() !== 'off') this.log.appendLine('[ache] <-- ' + body);
      let msg;
      try {
        msg = JSON.parse(body);
      } catch (e) {
        this.log.appendLine('[ache] unparseable message: ' + body.slice(0, 200));
        continue;
      }
      this._onMessage(msg);
    }
  }

  _onMessage(msg) {
    if (msg.id != null && ('result' in msg || 'error' in msg)) {
      const entry = this.pending.get(msg.id);
      if (!entry) return;
      if (msg.error) {
        entry.reject(new Error(`${msg.error.code}: ${msg.error.message}`));
      } else {
        entry.resolve(msg.result);
      }
    } else if (msg.method && msg.id != null) {
      // The current server never sends requests; answer politely so a
      // future server change degrades instead of hanging.
      this._write({
        jsonrpc: '2.0',
        id: msg.id,
        error: { code: -32601, message: `method not supported by client: ${msg.method}` },
      });
    } else if (msg.method === 'textDocument/publishDiagnostics') {
      this.onDiagnostics(msg.params);
    } else if (msg.method === 'window/logMessage') {
      this.log.appendLine('[ache-lsp] ' + msg.params.message);
    }
  }

  // Document sync. The server declares full-document sync
  // (change: 1, save with text); sends are serialized so events
  // reach it in editor order.
  _enqueue(send) {
    this.syncQueue = this.syncQueue
      .then(async () => {
        await this.ready;
        send();
      })
      .catch((e) => this.log.appendLine('[ache] sync error: ' + e.message));
    return this.syncQueue;
  }

  syncOpen(doc) {
    const uri = doc.uri.toString();
    if (this.openUris.has(uri)) return;
    this.openUris.add(uri);
    const params = {
      textDocument: {
        uri,
        languageId: 'ache',
        version: doc.version,
        text: doc.getText(),
      },
    };
    this._enqueue(() => this.notify('textDocument/didOpen', params));
  }

  syncChange(event) {
    const doc = event.document;
    if (!this.openUris.has(doc.uri.toString())) {
      this.syncOpen(doc);
      return;
    }
    const params = {
      textDocument: { uri: doc.uri.toString(), version: doc.version },
      contentChanges: [{ text: doc.getText() }],
    };
    this._enqueue(() => this.notify('textDocument/didChange', params));
  }

  syncSave(doc) {
    if (!this.openUris.has(doc.uri.toString())) return;
    const params = {
      textDocument: { uri: doc.uri.toString() },
      text: doc.getText(),
    };
    this._enqueue(() => this.notify('textDocument/didSave', params));
  }

  syncClose(doc) {
    const uri = doc.uri.toString();
    if (!this.openUris.delete(uri)) return;
    this._enqueue(() =>
      this.notify('textDocument/didClose', { textDocument: { uri } })
    );
  }

  async requestDoc(method, params, timeoutMs) {
    await this.ready;
    await this.syncQueue;
    return this.request(method, params, timeoutMs || 10000);
  }
}

function makeDiagnosticsHandler(collection) {
  const severity = {
    1: vscode.DiagnosticSeverity.Error,
    2: vscode.DiagnosticSeverity.Warning,
    3: vscode.DiagnosticSeverity.Information,
    4: vscode.DiagnosticSeverity.Hint,
  };
  return (params) => {
    const open = vscode.workspace.textDocuments.find(
      (d) => d.uri.toString() === params.uri
    );
    if (open && params.version != null && params.version < open.version) {
      return; // Stale publish for an older buffer version.
    }
    const diagnostics = (params.diagnostics || []).map((d) => {
      const diag = new vscode.Diagnostic(
        toRange(d.range),
        d.message,
        severity[d.severity] || severity[1]
      );
      diag.source = d.source || 'ache';
      return diag;
    });
    collection.set(vscode.Uri.parse(params.uri), diagnostics);
  };
}

function toDocumentSymbol(sym) {
  // Hierarchical DocumentSymbol from the server.
  const kind =
    sym.kind >= 1 && sym.kind <= 26 ? sym.kind - 1 : vscode.SymbolKind.Variable;
  const out = new vscode.DocumentSymbol(
    sym.name,
    sym.detail || '',
    kind,
    toRange(sym.range),
    toRange(sym.selectionRange || sym.range)
  );
  out.children = (sym.children || []).map(toDocumentSymbol);
  return out;
}

let client = null;
let restartInFlight = null;

async function startServer(log, diagnostics) {
  if (!config().get('lsp.enabled', true)) {
    log.appendLine('[ache] language server disabled by ache.lsp.enabled');
    return;
  }
  if (!vscode.workspace.isTrusted) {
    log.appendLine('[ache] workspace is not trusted; server not started');
    return;
  }
  if (!client) {
    client = new LspClient(log, makeDiagnosticsHandler(diagnostics));
  }
  await client.start().catch(() => {});
}

async function restartServer(log, diagnostics) {
  if (restartInFlight) return restartInFlight;
  restartInFlight = (async () => {
    diagnostics.clear();
    if (client) await client.stop();
    await startServer(log, diagnostics);
  })();
  try {
    await restartInFlight;
  } finally {
    restartInFlight = null;
  }
}

function activate(context) {
  const log = vscode.window.createOutputChannel('Ache Language Server');
  const diagnostics = vscode.languages.createDiagnosticCollection('ache');
  context.subscriptions.push(log, diagnostics);

  context.subscriptions.push(
    vscode.workspace.onDidOpenTextDocument((doc) => {
      if (isAche(doc) && client && client.proc) client.syncOpen(doc);
    }),
    vscode.workspace.onDidChangeTextDocument((event) => {
      if (isAche(event.document) && client && client.proc) {
        client.syncChange(event);
      }
    }),
    vscode.workspace.onDidSaveTextDocument((doc) => {
      if (isAche(doc) && client && client.proc) client.syncSave(doc);
    }),
    vscode.workspace.onDidCloseTextDocument((doc) => {
      if (isAche(doc)) {
        if (client && client.proc) client.syncClose(doc);
        diagnostics.delete(doc.uri);
      }
    }),
    vscode.commands.registerCommand('ache.lsp.restart', () =>
      restartServer(log, diagnostics)
    ),
    vscode.workspace.onDidChangeConfiguration((event) => {
      if (event.affectsConfiguration('ache.lsp')) {
        restartServer(log, diagnostics);
      }
    }),
    vscode.workspace.onDidGrantWorkspaceTrust(() =>
      startServer(log, diagnostics)
    )
  );

  context.subscriptions.push(
    vscode.languages.registerHoverProvider(SELECTOR, {
      async provideHover(doc, position) {
        if (!client || !client.proc || !client.caps.hoverProvider) return null;
        const res = await client
          .requestDoc('textDocument/hover', {
            textDocument: { uri: doc.uri.toString() },
            position: { line: position.line, character: position.character },
          })
          .catch(() => null);
        if (!res || !res.contents) return null;
        const value =
          typeof res.contents === 'string' ? res.contents : res.contents.value;
        const md = new vscode.MarkdownString(value || '');
        md.isTrusted = false;
        return new vscode.Hover(md, res.range ? toRange(res.range) : undefined);
      },
    }),
    vscode.languages.registerDocumentSymbolProvider(SELECTOR, {
      async provideDocumentSymbols(doc) {
        if (!client || !client.proc || !client.caps.documentSymbolProvider) {
          return [];
        }
        const res = await client
          .requestDoc('textDocument/documentSymbol', {
            textDocument: { uri: doc.uri.toString() },
          })
          .catch(() => null);
        if (!Array.isArray(res)) return [];
        return res.map((sym) => {
          if (sym.location) {
            // Flat SymbolInformation fallback.
            const kind =
              sym.kind >= 1 && sym.kind <= 26
                ? sym.kind - 1
                : vscode.SymbolKind.Variable;
            return new vscode.SymbolInformation(
              sym.name,
              kind,
              sym.containerName || '',
              new vscode.Location(
                vscode.Uri.parse(sym.location.uri),
                toRange(sym.location.range)
              )
            );
          }
          return toDocumentSymbol(sym);
        });
      },
    }),
    vscode.languages.registerDocumentFormattingEditProvider(SELECTOR, {
      async provideDocumentFormattingEdits(doc, options) {
        if (!client || !client.proc || !client.caps.documentFormattingProvider) {
          return [];
        }
        const res = await client
          .requestDoc(
            'textDocument/formatting',
            {
              textDocument: { uri: doc.uri.toString() },
              options: {
                tabSize: options.tabSize,
                insertSpaces: options.insertSpaces,
              },
            },
            // first format may build the formatter on the server
            150000
          )
          .catch(() => null);
        if (!Array.isArray(res)) return [];
        return res.map((edit) =>
          vscode.TextEdit.replace(toRange(edit.range), edit.newText)
        );
      },
    })
  );

  startServer(log, diagnostics);
}

async function deactivate() {
  if (client) await client.stop();
  client = null;
}

module.exports = { activate, deactivate };
