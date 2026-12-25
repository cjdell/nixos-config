'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const history = require('./stremio-local-history.js');

function mockStorage(initial = {}) {
  const values = new Map(Object.entries(initial));
  return {
    getItem(key) {
      return values.has(key) ? values.get(key) : null;
    },
    setItem(key, value) {
      values.set(key, String(value));
    },
    removeItem(key) {
      values.delete(key);
    },
    values,
  };
}

function bucket(items) {
  return JSON.stringify({
    uid: null,
    items: Object.fromEntries(items.map((item) => [item._id, item])),
  });
}

function item(id, name, overrides = {}) {
  return {
    _id: id,
    name,
    type: 'movie',
    removed: false,
    temp: false,
    _mtime: '2026-12-23T12:00:00.000Z',
    state: {
      timeOffset: 0,
      duration: 100000,
      timesWatched: 0,
      flaggedWatched: 0,
    },
    ...overrides,
  };
}

const admin = { id: '00000000-0000-0000-0000-000000000000', name: 'admin' };
const other = { id: '11111111-1111-1111-1111-111111111111', name: 'other' };

test('the first Kanidm user adopts existing guest library storage', () => {
  const recent = bucket([item('tt1', 'First')]);
  const storage = mockStorage({ library_recent: recent });
  history.initialize(storage, admin);
  assert.equal(storage.getItem(history.constants.OWNER_KEY), admin.id);
  assert.equal(storage.getItem('library_recent'), recent);
  assert.equal(history.readState(storage, admin.id).recent, recent);
});

test('switching Kanidm users preserves and restores independent history', () => {
  const recentA = bucket([item('tt-a', 'A')]);
  const recentB = bucket([item('tt-b', 'B')]);
  const storage = mockStorage({ library_recent: recentA });

  history.initialize(storage, admin);
  history.initialize(storage, other);
  assert.equal(storage.getItem('library_recent'), null);
  assert.equal(storage.getItem(history.constants.OWNER_KEY), other.id);

  storage.setItem('library_recent', recentB);
  const manager = history.createManager(storage, other);
  storage.setItem('library_recent', bucket([item('tt-b2', 'B updated')]));
  manager.sync();
  const savedB = history.readState(storage, other.id).recent;
  assert.match(savedB, /B updated/);

  history.initialize(storage, admin);
  assert.equal(storage.getItem('library_recent'), recentA);
  assert.equal(history.readState(storage, other.id).recent, savedB);
});

test('same-user synchronization captures Stremio writes without cloud auth', () => {
  const storage = mockStorage({ profile: JSON.stringify({ auth: null }) });
  const manager = history.createManager(storage, admin);
  const updated = bucket([item('tt-new', 'New playback')]);
  storage.setItem('library_recent', updated);
  manager.sync();
  assert.equal(history.readState(storage, admin.id).recent, updated);
  assert.equal(history.hasNativeAuth(storage), false);
});

test('a native Stremio auth object is left authoritative', () => {
  const storage = mockStorage({ profile: JSON.stringify({ auth: { key: 'real-stremio-key' } }) });
  assert.equal(history.hasNativeAuth(storage), true);
});

test('history exposes local progress and watched state', () => {
  const storage = mockStorage();
  const watched = item('tt-watch', 'Watched', {
    state: { timeOffset: 50000, duration: 100000, timesWatched: 1, flaggedWatched: 1 },
  });
  history.writeState(storage, admin.id, bucket([watched]), null);
  const items = history.readHistory(storage, admin);
  assert.equal(items.length, 1);
  assert.equal(history.progress(items[0]), 50);
  assert.equal(history.isContinueWatching(items[0]), true);
  assert.equal(history.isWatched(items[0]), true);
});
