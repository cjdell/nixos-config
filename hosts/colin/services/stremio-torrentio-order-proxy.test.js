'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { rankStreams, streamMetadata, upstreamPath } = require('./stremio-torrentio-order-proxy.js');

function stream(title) {
  return { title };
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
