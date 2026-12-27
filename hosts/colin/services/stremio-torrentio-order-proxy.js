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
// Bounded reads keep a malformed cache entry or upstream response from
// exhausting the container. Normal torrent metadata and stream responses are
// far below these limits; oversized entries simply use the safe fallback.
const MAX_CACHE_METADATA_BYTES = 16 * 1024 * 1024;
const MAX_CACHE_BITFIELD_BYTES = 64 * 1024 * 1024;
const MAX_UPSTREAM_RESPONSE_BYTES = 32 * 1024 * 1024;
const MAX_BENCODE_DEPTH = 64;

// Torrentio supplies the quality and minimum-seeder filters. This second pass
// only changes the order: direct links and fully cached torrents come first,
// followed by H.264/AAC-compatible streams, persistent cache progress, seeders,
// quality and original position. The bitfield is Stremio's verified-piece cache,
// so it remains useful after playback stops and across container restarts; the
// in-memory /stats.json endpoint does not.
// Stremio persists the torrent metadata beside its bitfield in the cache
// directory's "cache" file. Decode just enough bencode to use it without
// starting a torrent or asking the in-memory stats endpoint for progress.
function parseBencode(buffer) {
  if (!Buffer.isBuffer(buffer) || buffer.length > MAX_CACHE_METADATA_BYTES) {
    throw new Error('invalid bencode buffer');
  }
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
    if (depth > MAX_BENCODE_DEPTH || offset >= buffer.length) {
      throw new Error('invalid bencode value');
    }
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

function readCacheFile(directory, name, maxBytes) {
  try {
    const filename = path.join(directory, name);
    const stat = fs.statSync(filename);
    if (!stat.isFile() || stat.size > maxBytes) return null;
    const contents = fs.readFileSync(filename);
    // The file may have grown between stat and read; never trust that race.
    return contents.length <= maxBytes ? contents : null;
  } catch {
    return null;
  }
}

function readTorrentMetadata(directory) {
  const cache = readCacheFile(directory, 'cache', MAX_CACHE_METADATA_BYTES);
  if (!cache) return null;

  let root;
  try {
    root = parseBencode(cache);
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
  if (pieces.length === 0 || pieces.length % 20 !== 0) return null;
  const pieceCount = pieces.length / 20;
  if (!Number.isSafeInteger(pieceCount)) return null;

  const files = [];
  let totalLength = 0;
  const listedFiles = info.get('files');
  if (Array.isArray(listedFiles) && listedFiles.length) {
    for (const listed of listedFiles) {
      const length = listed instanceof Map ? listed.get('length') : null;
      if (!Number.isSafeInteger(length) || length < 0 ||
          !Number.isSafeInteger(totalLength + length)) {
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
  if (typeof infoHash !== 'string' || !/^[0-9a-f]{40}$/i.test(infoHash)) return 0;
  if (typeof cacheRoot !== 'string' || !cacheRoot) return 0;

  // The info hash is restricted to hex above, so this cannot escape cacheRoot.
  const directory = path.join(cacheRoot, infoHash.toLowerCase());
  const bitfield = readCacheFile(directory, 'bitfield', MAX_CACHE_BITFIELD_BYTES);
  if (!bitfield || !bitfield.length) return 0;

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
  const source = stream && typeof stream === 'object' ? stream : {};
  const title = String(source.title || '');
  const hints = source.behaviorHints && typeof source.behaviorHints === 'object'
    ? source.behaviorHints
    : {};
  const description = [title, hints.filename || '', hints.bingeGroup || '']
    .join('\n')
    .toLowerCase();

  const seedersMatch = title.match(/👤\s*([\d,]+)/);
  const parsedSeeders = seedersMatch
    ? Number(seedersMatch[1].replace(/,/g, ''))
    : 0;
  const seeders = Number.isSafeInteger(parsedSeeders) ? parsedSeeders : 0;
  const qualityMatch = description.match(/torrentio\|(1080p|720p|480p)\b/);
  const quality = qualityMatch
    ? { '1080p': 3, '720p': 2, '480p': 1 }[qualityMatch[1]]
    : 0;

  // Torrentio usually puts the codec in bingeGroup or the filename rather than
  // in structured behaviorHints. Prefer H.264/AAC for Fire TV, while leaving
  // HEVC, AV1, HDR and other audio sources available as transcoding fallbacks.
  const hintedVideo = String(hints.videoCodec || '').toLowerCase().replace(/[^a-z0-9]/g, '');
  const videoCodec = ['h264', 'x264', 'avc'].includes(hintedVideo) ? 'h264' :
    ['hevc', 'h265', 'x265', 'av1'].includes(hintedVideo) ? 'hevc/av1' :
      hintedVideo ||
      (/\b(?:x265|h[ ._-]*265|hevc|av1)\b/.test(description) ? 'hevc/av1' :
        /\b(?:x264|h[ ._-]*264|avc)\b/.test(description) ? 'h264' : 'unknown');
  const hintedAudio = String(hints.audioCodec || '').toLowerCase().replace(/[^a-z0-9]/g, '');
  const audioCodec = hintedAudio.startsWith('aac') ? 'aac' :
    hintedAudio && hintedAudio !== 'unknown' ? 'other' :
      (/\baac(?:\d|[^a-z0-9]|$)/.test(description) ? 'aac' :
        /\b(?:truehd|atmos|dts|opus)\b/.test(description) ? 'other' : 'unknown');
  const hintedHdr = String(hints.hdrType || '').toLowerCase().replace(/[^a-z0-9]/g, '');
  const hdr = hintedHdr ? (['sdr', 'none', 'unknown'].includes(hintedHdr) ? 'unknown' : 'hdr') :
    (/\b(?:hdr|hdr10|dolby vision|dovi|10[ ._-]*bit)\b/.test(description) ? 'hdr' : 'unknown');
  const compatibility = videoCodec === 'h264' && hdr === 'unknown'
    ? (audioCodec === 'aac' ? 2 : audioCodec === 'unknown' ? 1 : 0)
    : 0;
  const torrent = typeof source.infoHash === 'string' &&
    /^[0-9a-f]{40}$/i.test(source.infoHash);

  return {
    seeders,
    quality,
    videoCodec,
    audioCodec,
    hdr,
    compatibility,
    torrent,
    direct: !torrent && typeof source.url === 'string' && source.url.length > 0,
  };
}

function rankStreams(streams, cacheRoot = CACHE_ROOT) {
  if (!Array.isArray(streams)) return [];
  return streams
    .map((stream, index) => {
      const metadata = streamMetadata(stream);
      const progress = cacheProgress(stream && stream.infoHash, cacheRoot, stream && stream.fileIdx);
      return {
        stream,
        index,
        metadata: {
          ...metadata,
          cacheProgress: progress,
          // A direct link needs no torrent start. A fully cached torrent needs
          // no cold swarm analysis; partially cached torrents retain their
          // existing cache-first ordering below the ready group.
          ready: metadata.direct || (metadata.torrent && progress === 1),
          sortProgress: metadata.direct ? 1 : progress,
        },
      };
    })
    .sort((a, b) => {
      const left = a.metadata;
      const right = b.metadata;
      return Number(right.ready) - Number(left.ready) ||
        right.sortProgress - left.sortProgress ||
        right.compatibility - left.compatibility ||
        Number(right.direct) - Number(left.direct) ||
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

function upstreamPath(requestPath, configured = false) {
  if (typeof requestPath !== 'string' || !requestPath) {
    throw new Error('invalid Torrentio path');
  }
  const clean = requestPath.startsWith('/') ? requestPath.slice(1) : requestPath;
  if (!clean || clean.includes('\\') || clean.includes('#') || /[\0-\x1f\x7f]/.test(clean)) {
    throw new Error('invalid Torrentio path');
  }

  const queryAt = clean.indexOf('?');
  const pathname = queryAt < 0 ? clean : clean.slice(0, queryAt);
  const segments = pathname.split('/');
  for (const segment of segments) {
    if (!segment || segment === '.' || segment === '..') {
      throw new Error('invalid Torrentio path');
    }
    let decoded;
    try {
      decoded = decodeURIComponent(segment);
    } catch {
      throw new Error('invalid Torrentio path');
    }
    if (decoded === '.' || decoded === '..' || decoded.includes('/') ||
        decoded.includes('\\') || decoded.includes('?') || decoded.includes('#') ||
        /[\0-\x1f\x7f]/.test(decoded)) {
      throw new Error('invalid Torrentio path');
    }
  }
  return `/${configured ? `${UPSTREAM_CONFIG}/` : ''}${clean}`;
}

function fetchTorrentio(requestPath, configured = false) {
  return new Promise((resolve, reject) => {
    let settled = false;
    const fail = (error) => {
      if (!settled) {
        settled = true;
        reject(error);
      }
    };
    const request = https.request({
      hostname: UPSTREAM_HOST,
      path: upstreamPath(requestPath, configured),
      method: 'GET',
      headers: {
        Origin: 'https://torrentio.strem.fun',
        'Accept-Encoding': 'identity',
      },
      timeout: 60000,
    }, (response) => {
      const chunks = [];
      let size = 0;
      response.on('data', (chunk) => {
        chunks.push(chunk);
        size += chunk.length;
        if (size > MAX_UPSTREAM_RESPONSE_BYTES) {
          response.destroy(new Error('Torrentio upstream response too large'));
          fail(new Error('Torrentio upstream response too large'));
        }
      });
      response.on('end', () => {
        if (settled) return;
        settled = true;
        resolve({
          status: response.statusCode || 502,
          contentType: response.headers['content-type'] || 'application/json',
          body: Buffer.concat(chunks),
        });
      });
      response.on('aborted', () => fail(new Error('Torrentio upstream response aborted')));
      response.on('error', fail);
    });
    request.on('timeout', () => {
      request.destroy(new Error('Torrentio upstream timed out'));
    });
    request.on('error', fail);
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

  const requestUrl = typeof req.url === 'string' ? req.url : '';
  const match = requestUrl.match(/^\/torrentio\/(.+)$/);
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
    const invalidPath = error.message === 'invalid Torrentio path';
    if (!res.headersSent) {
      res.writeHead(invalidPath ? 400 : 504,
        responseHeaders({ 'Content-Type': 'text/plain' }));
    }
    res.end(invalidPath ? 'Invalid Torrentio path' : 'Torrentio upstream unavailable');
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
