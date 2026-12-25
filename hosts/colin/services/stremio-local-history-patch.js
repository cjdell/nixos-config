#!/usr/bin/env node
'use strict';

// Prepare Stremio Web for the local Kanidm history userscript. This does not
// patch Stremio's application logic. It adds the two blocking scripts, activates
// updated precache workers, and removes edits made by the retired guest-label
// shim, if they are present.
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const buildDir = process.env.STREMIO_BUILD_DIR || '/srv/stremio-server/build';
const identityScript = '<script src="/kanidm-user.js"></script>';
const historyScript = '<script src="/kanidm-local-history.js"></script>';

function md5(value) {
  return crypto.createHash('md5').update(value).digest('hex');
}

function updateRevision(source, url, revision) {
  const pattern = new RegExp(`(url:"${url.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}",revision:")[^"]+(")`);
  if (!pattern.test(source)) throw new Error(`Service worker has no precache entry for ${url}`);
  return source.replace(pattern, (match, prefix, suffix) => `${prefix}${revision}${suffix}`);
}

function restoreOnce(source, patched, original) {
  // The original avatar expression is a substring of the patched expression,
  // so checking for both would produce a false conflict. Patched text is the
  // authoritative signal here; an untouched bundle needs no action.
  if (source.includes(patched)) return source.replace(patched, original);
  return source;
}

const indexPath = path.join(buildDir, 'index.html');
let index = fs.readFileSync(indexPath, 'utf8');
if (!index.includes(historyScript)) {
  if (!index.includes('</head>')) throw new Error('Stremio index.html has no </head> insertion point');
  const addition = `${index.includes(identityScript) ? '' : identityScript}${historyScript}`;
  index = index.replace('</head>', () => `${addition}</head>`);
} else if (!index.includes(identityScript)) {
  index = index.replace(historyScript, () => `${identityScript}${historyScript}`);
}
fs.writeFileSync(indexPath, index);

// Remove the retired minified guest-label patch, if an old container is being
// restarted rather than recreated. Native Stremio authentication is untouched.
const versionDir = fs.readdirSync(buildDir, { withFileTypes: true })
  .filter((entry) => entry.isDirectory() && entry.name.startsWith('v'))
  .map((entry) => entry.name)
  .find((name) => fs.existsSync(path.join(buildDir, name, 'scripts', 'main.js')));
if (!versionDir) throw new Error('Could not locate Stremio Web main.js');

const mainPath = path.join(buildDir, versionDir, 'scripts', 'main.js');
let main = fs.readFileSync(mainPath, 'utf8');
const replacements = [
  ['anonymous:!d.auth&&!window.__kanidmUser', 'anonymous:!d.auth'],
  [
    'C=!d.auth&&window.__kanidmUser?window.__kanidmUser.name:d.auth?c&&(null==N?void 0:N.name)?N.name:d.auth.user.email:_("ANONYMOUS_USER")',
    'C=d.auth?c&&(null==N?void 0:N.name)?N.name:d.auth.user.email:_("ANONYMOUS_USER")',
  ],
  ['anonymous:!e.auth&&!window.__kanidmUser', 'anonymous:!e.auth'],
  [
    'return !e.auth&&window.__kanidmUser?window.__kanidmUser.name:e.auth?S&&(null==T?void 0:T.name)&&!T.isMaster?T.name:e.auth.user.email:n("ANONYMOUS_USER")',
    'return e.auth?S&&(null==T?void 0:T.name)&&!T.isMaster?T.name:e.auth.user.email:n("ANONYMOUS_USER")',
  ],
];
for (const [patched, original] of replacements) {
  main = restoreOnce(main, patched, original);
}
fs.writeFileSync(mainPath, main);

const serviceWorkerPath = path.join(buildDir, 'service-worker.js');
let serviceWorker = fs.readFileSync(serviceWorkerPath, 'utf8');
const activateMarker = '// Activate updated Stremio precache without waiting for existing tabs.';
if (!serviceWorker.includes(activateMarker)) {
  serviceWorker = `${activateMarker}\nself.addEventListener('install', () => self.skipWaiting());\n${serviceWorker}`;
}
serviceWorker = updateRevision(serviceWorker, 'index.html', md5(index));
const mainUrl = `${versionDir}/scripts/main.js`;
serviceWorker = updateRevision(serviceWorker, mainUrl, md5(main));
fs.writeFileSync(serviceWorkerPath, serviceWorker);
console.log('Stremio local Kanidm history userscript prepared (no application patch)');
