'use strict';

const fs = require('node:fs');
const http = require('node:http');
const https = require('node:https');
const path = require('node:path');

const PORT = Number(process.env.TORRENTIO_ORDER_PROXY_PORT || 8082);
const CACHE_ROOT = process.env.STREMIO_CACHE_ROOT ||
  '/root/.stremio-server/cache/stremio-cache';
const UPSTREAM_HOST = 'torrentio.strem.fun';
const UPSTREAM_CONFIG = process.env.TORRENTIO_STREAM_CONFIG ||
  'qualityfilter=4k,brremux,other,unknown,cam,scr|sort=seeders|minseeders=5';
const UI_ORIGIN = process.env.STREMIO_UI_ORIGIN ||
  'https://stremio.electronerds.com';
// Torrentio supplies the quality and minimum-seeder filters. This second pass
// only changes the order: persistent Stremio cache progress comes first, then
// seeder count, quality and original position. The bitfield is Stremio's
// verified-piece cache, so it remains useful after playback stops and across
// container restarts; the in-memory /stats.json endpoint does not.
// Stremio persists the torrent metadata beside its bitfield in the cache
// directory's "cache" file. Decode just enough bencode to use it without
// starting a torrent or asking the in-memory stats endpoint for progress.
function parseBencode(buffer) {
  let offset = 0;

  function readString() {
    const start = offset;
    while (offset < buffer.length && buffer[offset] >= 48 && buffer[offset] <= 57) {
      offset++;
    }
    if (offset === start || buffer[offset] !== 58) {
      throw new Error('invalid bencode string');
    }
    const length = Number(buffer.toString('ascii', start, offset));
    offset++;
    if (!Number.isSafeInteger(length) || length < 0 || length > buffer.length - offset) {
      throw new Error('invalid bencode string length');
    }
    const value = buffer.subarray(offset, offset + length);
    offset += length;
    return value;
  }

  function readValue(depth = 0) {
    if (depth > 64 || offset >= buffer.length) throw new Error('invalid bencode value');
    const marker = buffer[offset];
    if (marker === 105) { // i
      const end = buffer.indexOf(101, offset + 1);
      if (end < 0) throw new Error('unterminated bencode integer');
      const text = buffer.toString('ascii', offset + 1, end);
      if (!/^-?\d+$/.test(text)) throw new Error('invalid bencode integer');
      const value = Number(text);
      if (!Number.isSafeInteger(value)) throw new Error('bencode integer is too large');
      offset = end + 1;
      return value;
    }
    if (marker === 108) { // l
      offset++;
      const values = [];
      while (offset < buffer.length && buffer[offset] !== 101) {
        values.push(readValue(depth + 1));
      }
      if (buffer[offset] !== 101) throw new Error('unterminated bencode list');
      offset++;
      return values;
    }
    if (marker === 100) { // d
      offset++;
      const values = new Map();
      while (offset < buffer.length && buffer[offset] !== 101) {
        const key = readString().toString('utf8');
        values.set(key, readValue(depth + 1));
      }
      if (buffer[offset] !== 101) throw new Error('unterminated bencode dictionary');
      offset++;
      return values;
    }
    return readString();
  }

  const value = readValue();
  if (offset !== buffer.length) throw new Error('trailing bencode data');
  return value;
}

function readTorrentMetadata(directory) {
  let root;
  try {
    root = parseBencode(fs.readFileSync(path.join(directory, 'cache')));
  } catch {
    return null;
  }
  if (!(root instanceof Map)) return null;
  const info = root.get('info');
  if (!(info instanceof Map)) return null;

  const pieceLength = info.get('piece length');
  const pieces = info.get('pieces');
  if (!Number.isSafeInteger(pieceLength) || pieceLength <= 0 || !Buffer.isBuffer(pieces)) {
    return null;
  }
  const pieceCount = pieces.length / 20;
  if (!Number.isSafeInteger(pieceCount) || pieceCount <= 0) return null;

  const files = [];
  let totalLength = 0;
  const listedFiles = info.get('files');
  if (Array.isArray(listedFiles) && listedFiles.length) {
    for (const listed of listedFiles) {
      const length = listed instanceof Map ? listed.get('length') : null;
      if (!Number.isSafeInteger(length) || length < 0 || !Number.isSafeInteger(totalLength + length)) {
        return null;
      }
      files.push({ offset: totalLength, length });
      totalLength += length;
    }
  } else {
    const length = info.get('length');
    if (!Number.isSafeInteger(length) || length < 0) return null;
    files.push({ offset: 0, length });
    totalLength = length;
  }
  if (pieceCount !== Math.ceil(totalLength / pieceLength)) return null;
  return { pieceLength, pieceCount, files };
}

function cacheProgress(infoHash, cacheRoot = CACHE_ROOT, fileIdx) {
  if (!/^[0-9a-f]{40}$/i.test(String(infoHash || ''))) return 0;

  const directory = path.join(cacheRoot, infoHash.toLowerCase());
  let bitfield;
  try {
    bitfield = fs.readFileSync(path.join(directory, 'bitfield'));
  } catch {
    return 0;
  }
  if (!bitfield.length) return 0;

  const metadata = readTorrentMetadata(directory);
  if (!metadata) {
    // Older/incomplete cache entries have no metadata to provide the exact
    // piece count. Retain the bitfield-capacity estimate as a fallback.
    let availablePieces = 0;
    for (const byte of bitfield) {
      for (let mask = 128; mask; mask >>= 1) {
        if (byte & mask) availablePieces++;
      }
    }
    return availablePieces / (bitfield.length * 8);
  }

  let firstPiece = 0;
  let lastPiece = metadata.pieceCount - 1;
  if (Number.isInteger(fileIdx) && fileIdx >= 0) {
    const file = metadata.files[fileIdx];
    if (!file || file.length === 0) return 0;
    firstPiece = Math.floor(file.offset / metadata.pieceLength);
    lastPiece = Math.floor((file.offset + file.length - 1) / metadata.pieceLength);
  }

  let availablePieces = 0;
  for (let piece = firstPiece; piece <= lastPiece; piece++) {
    const byte = bitfield[piece >> 3];
    if (byte !== undefined && (byte & (128 >> (piece & 7)))) availablePieces++;
  }
  const pieceTotal = lastPiece - firstPiece + 1;
  return pieceTotal > 0 ? availablePieces / pieceTotal : 0;
}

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

function rankStreams(streams, cacheRoot = CACHE_ROOT) {
  return streams
    .map((stream, index) => ({
      stream,
      index,
      metadata: {
        ...streamMetadata(stream),
        cacheProgress: cacheProgress(stream.infoHash, cacheRoot, stream.fileIdx),
      },
    }))
    .sort((a, b) => {
      const left = a.metadata;
      const right = b.metadata;
      return right.cacheProgress - left.cacheProgress ||
        right.seeders - left.seeders ||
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

module.exports = { rankStreams, streamMetadata, upstreamPath, cacheProgress };
