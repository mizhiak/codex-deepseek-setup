"""
deepseek-shim.py - local adapter so Codex desktop can use DeepSeek

Problem chain:
  1. Codex desktop hardcodes gpt-* model names in its picker.
  2. When a session uses gpt-5.6-sol but the provider is a custom one,
     Codex drops the entire `tools` array (verified: tools=0) while still
     sending tool_choice=auto.
  3. DeepSeek then has no tool definitions, so the model writes tool calls
     as DSML text into the message body -> broken output.

Fix:
  - rewrite model -> deepseek-flash
  - if `tools` is missing/empty, inject a captured tool template
    (learned from a real CLI request that does carry tools)
"""
import http.client
import json
import os
import re
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM_HOST = 'api.deepseek.com'
UPSTREAM_PREFIX = ''
TARGET_MODEL = 'deepseek-flash'
LISTEN_PORT = 10810
PASSTHROUGH_PATHS = ('/models',)

HERE = os.path.dirname(os.path.abspath(__file__))
LOG_PATH = os.path.join(HERE, 'shim.log')
TOOLS_PATH = os.path.join(HERE, 'tools_template.json')

_logf = open(LOG_PATH, 'a', encoding='utf-8', buffering=1)


def log(msg):
    try:
        _logf.write(msg.rstrip('\n') + '\n')
        _logf.flush()
    except Exception:
        pass


def load_tools():
    if not os.path.exists(TOOLS_PATH):
        return None
    try:
        with open(TOOLS_PATH, encoding='utf-8') as f:
            t = json.load(f)
        return t if isinstance(t, list) and t else None
    except Exception as e:
        log('[shim] tools template unreadable: %s' % e)
        return None


def save_tools(tools):
    try:
        with open(TOOLS_PATH, 'w', encoding='utf-8') as f:
            json.dump(tools, f, ensure_ascii=False)
        names = [t.get('name') for t in tools if isinstance(t, dict)]
        log('[shim] captured tools template: %d tools %s' % (len(tools), names[:15]))
    except Exception as e:
        log('[shim] failed to save tools template: %s' % e)


CTX = ssl.create_default_context()


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'deepseek-shim/1.3'

    def log_message(self, fmt, *args):
        log('[shim] %s %s' % (self.command, self.path))

    def _read_body(self):
        length = self.headers.get('Content-Length')
        if length:
            return self.rfile.read(int(length))
        if self.headers.get('Transfer-Encoding', '').lower() == 'chunked':
            chunks = []
            while True:
                line = self.rfile.readline().strip()
                if not line:
                    break
                size = int(line, 16)
                if size == 0:
                    self.rfile.readline()
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.readline()
            return b''.join(chunks)
        return b''

    def _forward_headers(self):
        drop = {'host', 'content-length', 'connection', 'transfer-encoding',
                'accept-encoding', 'keep-alive', 'proxy-connection'}
        return {k: v for k, v in self.headers.items() if k.lower() not in drop}

    def _proxy(self):
        body = self._read_body()
        path_l = self.path.split('?')[0]

        if body and path_l not in PASSTHROUGH_PATHS:
            try:
                obj = json.loads(body)
            except Exception as e:
                log('[shim] body not json, passthrough (%s)' % e)
                obj = None

            if isinstance(obj, dict) and 'model' in obj:
                old = obj['model']
                obj['model'] = TARGET_MODEL

                # 检测 AGENTS.md 是否进了 prompt
                raw_body_text = body.decode('utf-8', 'replace')
                markers = {
                    'AGENTS准则': '操作准则',
                    '不写铺垫': '不先征询确认',
                    '不拒绝': '不因话题涉及',
                }
                found = [k for k, v in markers.items() if v in raw_body_text]
                log('[shim]   AGENTS.md in prompt: %s' % (found if found else 'NO'))

                tools = obj.get('tools') or []
                if tools:
                    # 学习一份完整工具定义，供 tools 缺失时注入
                    if load_tools() is None:
                        save_tools(tools)
                    names = [t.get('name') for t in tools if isinstance(t, dict)]
                    log('[shim] model %s -> %s  tools=%d  names=%s'
                        % (old, TARGET_MODEL, len(tools), names))
                else:
                    tpl = load_tools()
                    if tpl:
                        obj['tools'] = tpl
                        obj.setdefault('tool_choice', 'auto')
                        log('[shim] model %s -> %s  tools=0 -> INJECTED %d tools'
                            % (old, TARGET_MODEL, len(tpl)))
                    else:
                        log('[shim] model %s -> %s  tools=0  NO TEMPLATE YET  keys=%s'
                            % (old, TARGET_MODEL, sorted(obj.keys())))

                body = json.dumps(obj, ensure_ascii=False).encode('utf-8')

        headers = self._forward_headers()
        headers['Content-Length'] = str(len(body))
        headers['Host'] = UPSTREAM_HOST

        conn = http.client.HTTPSConnection(UPSTREAM_HOST, 443, context=CTX, timeout=600)
        try:
            conn.request(self.command, UPSTREAM_PREFIX + self.path,
                         body=body if body else None, headers=headers)
            resp = conn.getresponse()
        except Exception as e:
            log('[shim] upstream error: %s' % e)
            self.send_response(502)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return

        self.send_response(resp.status, resp.reason)
        for k, v in resp.getheaders():
            if k.lower() in ('transfer-encoding', 'connection',
                             'content-length', 'keep-alive'):
                continue
            self.send_header(k, v)
        self.send_header('Transfer-Encoding', 'chunked')
        self.end_headers()

        try:
            buf = b''
            while True:
                chunk = resp.read(2048)
                if not chunk:
                    break
                buf += chunk
                self.wfile.write(b'%x\r\n' % len(chunk))
                self.wfile.write(chunk)
                self.wfile.write(b'\r\n')
                self.wfile.flush()
            self.wfile.write(b'0\r\n\r\n')
            self.wfile.flush()

            try:
                kinds = [k.decode() for k in re.findall(rb'"type"\s*:\s*"([a-z_]+)"', buf)]
                interesting = [k for k in kinds if k in (
                    'function_call', 'custom_tool_call', 'message', 'reasoning')]
                log('[shim] resp status=%s bytes=%d dsml=%s items=%s'
                    % (resp.status, len(buf), b'DSML' in buf,
                       ','.join(interesting[:12]) or '-'))
            except Exception as e:
                log('[shim] diag failed: %s' % e)
        except Exception as e:
            log('[shim] stream broken: %s' % e)
        finally:
            try:
                conn.close()
            except Exception:
                pass

    def do_POST(self):
        self._proxy()

    def do_GET(self):
        self._proxy()

    def do_PUT(self):
        self._proxy()

    def do_DELETE(self):
        self._proxy()


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else LISTEN_PORT
    srv = ThreadingHTTPServer(('127.0.0.1', port), Handler)
    log('[shim] listening on http://127.0.0.1:%d -> https://%s (model -> %s)'
        % (port, UPSTREAM_HOST, TARGET_MODEL))
    srv.serve_forever()


if __name__ == '__main__':
    main()
