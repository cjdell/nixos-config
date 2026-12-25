'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {
  rankStreams,
  streamMetadata,
  upstreamPath,
  cacheProgress,
} = require('./stremio-torrentio-order-proxy.js');

function stream(title) {
  return { title };
}

function cacheMetadata({ pieceLength, pieceCount, files }) {
  const totalLength = files.reduce((total, file) => total + file.length, 0);
  const fileList = files.length > 1
    ? `5:filesl${files.map((file) => `d6:lengthi${file.length}ee`).join('')}e`
    : `6:lengthi${totalLength}e`;
  const pieces = Buffer.alloc(pieceCount * 20);
  return Buffer.concat([
    Buffer.from(`d4:infod${fileList}12:piece lengthi${pieceLength}e6:pieces${pieces.length}:`, 'ascii'),
    pieces,
    Buffer.from('ee', 'ascii'),
  ]);
}

test('torrent ordering always puts the highest seeder counts first', () => {
  const streams = [
    stream('Compatible x264/AAC | torrentio|1080p | 👤 20'),
    stream('HEVC/TrueHD | torrentio|1080p | 👤 1,200'),
    stream('Unknown | torrentio|720p | 👤 500'),
    stream('Compatible x264/AAC | torrentio|1080p | 👤 50'),
  ];

  assert.deepEqual(
    rankStreams(streams).map((item) => item.title),
    [streams[1].title, streams[2].title, streams[3].title, streams[0].title],
  );
});

test('equal seeder counts use quality and then original order', () => {
  const streams = [
    stream('First | torrentio|720p | 👤 100'),
    stream('Second | torrentio|1080p | 👤 100'),
    stream('Third | torrentio|720p | 👤 100'),
  ];

  assert.deepEqual(
    rankStreams(streams).map((item) => item.title),
    [streams[1].title, streams[0].title, streams[2].title],
  );
});

test('seeder metadata handles comma-separated counts and missing values', () => {
  assert.equal(streamMetadata(stream('👤 1,234')).seeders, 1234);
  assert.equal(streamMetadata(stream('No seeder count')).seeders, 0);
});

test('stream and asset paths use the configured upstream routes', () => {
  assert.equal(
    upstreamPath('stream/movie/tt0000001.json', true),
    '/qualityfilter=4k,brremux,other,unknown,cam,scr|sort=seeders|minseeders=5/stream/movie/tt0000001.json',
  );
  assert.equal(upstreamPath('images/logo_v1.png'), '/images/logo_v1.png');
  assert.throws(() => upstreamPath('../etc/passwd'), /invalid Torrentio path/);
});

test('persistent cache progress outranks seeders and quality', (t) => {
  const cacheRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'polyfin-cache-'));
  t.after(() => fs.rmSync(cacheRoot, { recursive: true, force: true }));

  const lessCached = 'a'.repeat(40);
  const moreCached = 'b'.repeat(40);
  const uncached = 'c'.repeat(40);
  for (const [infoHash, bitfield] of [
    [lessCached, Buffer.from([0x80])],
    [moreCached, Buffer.from([0xc0])],
  ]) {
    fs.mkdirSync(path.join(cacheRoot, infoHash), { recursive: true });
    fs.writeFileSync(path.join(cacheRoot, infoHash, 'bitfield'), bitfield);
  }

  assert.equal(cacheProgress(lessCached, cacheRoot), 1 / 8);
  assert.equal(cacheProgress(moreCached, cacheRoot), 2 / 8);
  assert.equal(cacheProgress(uncached, cacheRoot), 0);
  assert.equal(cacheProgress('../not-an-info-hash', cacheRoot), 0);

  const streams = [
    {
      title: 'Uncached | torrentio|1080p | 👤 1,000',
      infoHash: uncached,
    },
    {
      title: 'Less cached | torrentio|1080p | 👤 100',
      infoHash: lessCached,
    },
    {
      title: 'More cached | torrentio|720p | 👤 1',
      infoHash: moreCached,
    },
  ];

  assert.deepEqual(
    rankStreams(streams, cacheRoot).map((item) => item.infoHash),
    [moreCached, lessCached, uncached],
  );
});

test('persisted torrent metadata gives exact whole-torrent and file progress', (t) => {
  const cacheRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'polyfin-cache-'));
  t.after(() => fs.rmSync(cacheRoot, { recursive: true, force: true }));

  const infoHash = 'd'.repeat(40);
  const directory = path.join(cacheRoot, infoHash);
  fs.mkdirSync(directory, { recursive: true });
  fs.writeFileSync(path.join(directory, 'bitfield'), Buffer.from([0x80]));
  fs.writeFileSync(path.join(directory, 'cache'), cacheMetadata({
    pieceLength: 4,
    pieceCount: 2,
    files: [{ length: 3 }, { length: 5 }],
  }));

  assert.equal(cacheProgress(infoHash, cacheRoot), 1 / 2);
  assert.equal(cacheProgress(infoHash, cacheRoot, 0), 1);
  assert.equal(cacheProgress(infoHash, cacheRoot, 1), 1 / 2);
  assert.equal(cacheProgress(infoHash, cacheRoot, 2), 0);

  const streams = [
    { title: 'Second file | torrentio|1080p | 👤 100', infoHash, fileIdx: 1 },
    { title: 'First file | torrentio|720p | 👤 1', infoHash, fileIdx: 0 },
  ];
  assert.deepEqual(
    rankStreams(streams, cacheRoot).map((item) => item.fileIdx),
    [0, 1],
  );
});
