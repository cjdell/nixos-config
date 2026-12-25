'use strict';

const http = require('node:http');
const https = require('node:https');

const PORT = Number(process.env.TORRENTIO_ORDER_PROXY_PORT || 8082);
const UPSTREAM_HOST = 'torrentio.strem.fun';
const UPSTREAM_CONFIG = process.env.TORRENTIO_STREAM_CONFIG ||
  'qualityfilter=4k,brremux,other,unknown,cam,scr|sort=seeders|minseeders=5';
const UI_ORIGIN = process.env.STREMIO_UI_ORIGIN ||
  'https://stremio.electronerds.com';
// Torrentio supplies the quality and minimum-seeder filters. This second pass
// only changes the order: every stream is ranked by seeder count descending,
// regardless of codec or transcoding needs. Quality and original position are
// the tie-breakers.
function streamMetadata(stream) {
  const title = String(stream.title || '');
  const hints = stream.behaviorHints || {};
  const description = [title, hints.filename || '', hints.bingeGroup || '']
    .join('\n')
    .toLowerCase();

  const seedersMatch = title.match(/👤\s*([\d,]+)/);
  const seeders = seedersMatch
    ? Number(seedersMatch[1].replace(/,/g, ''))
    : 0;
  const qualityMatch = description.match(/torrentio\|(1080p|720p|480p)\b/);
  const quality = qualityMatch
    ? { '1080p': 3, '720p': 2, '480p': 1 }[qualityMatch[1]]
    : 0;

  return { seeders, quality };
}

function rankStreams(streams) {
  return streams
    .map((stream, index) => ({ stream, index, metadata: streamMetadata(stream) }))
    .sort((a, b) => {
      const left = a.metadata;
      const right = b.metadata;
      return right.seeders - left.seeders ||
        right.quality - left.quality ||
        a.index - b.index;
    })
    .map(({ stream }) => stream);
}

function responseHeaders(extra = {}) {
  return {
    'Access-Control-Allow-Origin': UI_ORIGIN,
    'Cache-Control': 'no-store',
    ...extra,
  };
}

function upstreamPath(path, configured = false) {
  const clean = path.startsWith('/') ? path.slice(1) : path;
  if (clean.split('/').includes('..')) throw new Error('invalid Torrentio path');
  return configured ? `/${UPSTREAM_CONFIG}/${clean}` : `/${clean}`;
}

function fetchTorrentio(path, configured = false) {
  return new Promise((resolve, reject) => {
    const request = https.request({
      hostname: UPSTREAM_HOST,
      path: upstreamPath(path, configured),
      method: 'GET',
      headers: {
        Origin: 'https://torrentio.strem.fun',
        'Accept-Encoding': 'identity',
      },
      timeout: 60000,
    }, (response) => {
      const chunks = [];
      response.on('data', (chunk) => chunks.push(chunk));
      response.on('end', () => resolve({
        status: response.statusCode || 502,
        contentType: response.headers['content-type'] || 'application/json',
        body: Buffer.concat(chunks),
      }));
      response.on('error', reject);
    });
    request.on('timeout', () => {
      request.destroy(new Error('Torrentio upstream timed out'));
    });
    request.on('error', reject);
    request.end();
  });
}

async function handleRequest(req, res) {
  const cors = responseHeaders();
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405, cors);
    res.end('Method not allowed');
    return;
  }

  const match = req.url.match(/^\/torrentio\/(.+)$/);
  if (!match) {
    res.writeHead(404, cors);
    res.end('Not found');
    return;
  }
  const suffix = match[1];
  const streamMatch = suffix.match(
    /^stream\/(movie|series|anime)\/([^/?]+)\.json(?:\?.*)?$/,
  );
  const isStream = suffix.startsWith('stream/');
  if (isStream && !streamMatch) {
    res.writeHead(404, cors);
    res.end('Not found');
    return;
  }

  try {
    const upstream = await fetchTorrentio(
      isStream ? `stream/${streamMatch[1]}/${streamMatch[2]}.json` : suffix,
      isStream,
    );
    if (upstream.status !== 200) {
      res.writeHead(upstream.status, cors);
      res.end(req.method === 'HEAD' ? undefined : upstream.body);
      return;
    }

    // Assets and other Torrentio routes are proxied without JSON rewriting.
    if (!isStream) {
      res.writeHead(200, responseHeaders({
        'Content-Type': upstream.contentType,
        'Content-Length': upstream.body.length,
      }));
      res.end(req.method === 'HEAD' ? undefined : upstream.body);
      return;
    }

    let payload;
    try {
      payload = JSON.parse(upstream.body.toString('utf8'));
    } catch {
      res.writeHead(502, cors);
      res.end('Torrentio returned invalid JSON');
      return;
    }

    if (Array.isArray(payload)) {
      payload = rankStreams(payload);
    } else if (payload && Array.isArray(payload.streams)) {
      payload.streams = rankStreams(payload.streams);
    } else {
      res.writeHead(502, cors);
      res.end('Torrentio returned an unexpected response');
      return;
    }

    const body = Buffer.from(JSON.stringify(payload));
    res.writeHead(200, responseHeaders({
      'Content-Type': 'application/json',
      'Content-Length': body.length,
    }));
    res.end(req.method === 'HEAD' ? undefined : body);
  } catch (error) {
    console.error(`[torrentio-order] ${error.message}`);
    if (!res.headersSent) {
      res.writeHead(504, responseHeaders({ 'Content-Type': 'text/plain' }));
    }
    res.end('Torrentio upstream unavailable');
  }
}

function start() {
  const server = http.createServer((req, res) => {
    handleRequest(req, res).catch((error) => {
      console.error(`[torrentio-order] ${error.stack || error.message}`);
      if (!res.headersSent) res.writeHead(500);
      res.end();
    });
  });
  server.listen(PORT, '127.0.0.1', () => {
    console.log(`[torrentio-order] listening on 127.0.0.1:${PORT}`);
  });
}

if (require.main === module) start();

module.exports = { rankStreams, streamMetadata, upstreamPath };
