'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const http = require('node:http');

function matchesToken(header, token) {
  if (typeof header !== 'string' || !header.startsWith('Bearer ')) return false;
  const supplied = Buffer.from(header.slice(7), 'utf8');
  const expected = Buffer.from(token, 'utf8');
  return supplied.length === expected.length && crypto.timingSafeEqual(supplied, expected);
}

function createRemoteProxy({ token, upstreamPort = 8100, onStop }) {
  if (!/^[A-Za-z0-9_-]{43,}$/.test(token || '')) throw new Error('Missing or invalid proxy token');
  return http.createServer((req, res) => {
    if (!matchesToken(req.headers.authorization, token)) {
      res.writeHead(401, { 'cache-control': 'no-store' });
      res.end('Unauthorized');
      return;
    }
    if (req.url === '/__midscene_stop' && req.method === 'POST') {
      try {
        onStop();
        res.end('Stopping');
      } catch {
        res.writeHead(500);
        res.end('Unable to stop');
      }
      return;
    }
    const headers = { ...req.headers, host: `127.0.0.1:${upstreamPort}` };
    delete headers.authorization;
    delete headers['proxy-authorization'];
    delete headers.connection;
    const upstream = http.request({
      hostname: '127.0.0.1',
      port: upstreamPort,
      method: req.method,
      path: req.url,
      headers,
      timeout: 120000,
    }, (response) => {
      res.writeHead(response.statusCode, response.headers);
      response.pipe(res);
    });
    upstream.on('timeout', () => upstream.destroy());
    upstream.on('error', () => {
      if (!res.headersSent) {
        res.writeHead(502);
        res.end('WDA unavailable');
      } else {
        res.destroy();
      }
    });
    req.pipe(upstream);
  });
}

if (require.main === module) {
  const stopFile = process.env.WDA_STOP_FILE;
  if (!stopFile) throw new Error('Missing stop file');
  const server = createRemoteProxy({
    token: process.env.WDA_PROXY_TOKEN,
    onStop: () => fs.writeFileSync(stopFile, 'stop'),
  });
  server.listen(18100, '127.0.0.1', () => console.log('Authenticated proxy listening on loopback'));
}

module.exports = { createRemoteProxy };
