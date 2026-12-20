/*
  Tests for manual_locations.js. Run: node test_manual_locations.mjs

  The cases that matter are the rejections. A coordinate parser that quietly
  accepts bad input puts a confident pin in the wrong place, and a wrong pin is
  worse than no pin — someone bids on a parcel they have not actually seen.
*/
import { createRequire } from 'node:module';
const require = createRequire(import.meta.url);

// Minimal localStorage so the module's storage half can be exercised in Node.
const mem = new Map();
globalThis.localStorage = {
  getItem: (k) => (mem.has(k) ? mem.get(k) : null),
  setItem: (k, v) => mem.set(k, String(v)),
  removeItem: (k) => mem.delete(k)
};

const ManualLoc = require('./manual_locations.js');

let pass = 0, fail = 0;
function check(name, cond) {
  if (cond) { console.log(`  PASS  ${name}`); pass++; }
  else      { console.log(`  FAIL  ${name}`); fail++; }
}

// A real parcel centroid from auctions.json (village 112 / block 1 / plot 1575).
const LAT = 32.032061, LNG = 35.865351;

console.log('\n[1] accepts the formats DLS and Google Maps actually produce');
for (const [label, text] of [
  ['comma separated',    `${LAT}, ${LNG}`],
  ['space separated',    `${LAT} ${LNG}`],
  ['labelled',           `lat: ${LAT} lng: ${LNG}`],
  ['parenthesised',      `(${LAT}, ${LNG})`],
  ['newline separated',  `${LAT}\n${LNG}`],
  ['with RTL marks',     `\u200f${LAT}\u200e, ${LNG}`]
]) {
  const r = ManualLoc.parseCoordInput(text);
  check(`${label} -> ok`, r.ok === true && r.mode === 'wgs84');
  check(`${label} -> correct values`,
    r.ok && Math.abs(r.lat - LAT) < 1e-9 && Math.abs(r.lng - LNG) < 1e-9);
}

console.log('\n[2] Arabic-Indic digits and the Arabic decimal separator');
const arabic = '٣٢٫٠٣٢٠٦١، ٣٥٫٨٦٥٣٥١';
const ar = ManualLoc.parseCoordInput(arabic);
check('parses Arabic-Indic input', ar.ok === true);
check('Arabic input gives the same point',
  ar.ok && Math.abs(ar.lat - LAT) < 1e-6 && Math.abs(ar.lng - LNG) < 1e-6);

console.log('\n[3] lng,lat paste order is corrected AND flagged');
const sw = ManualLoc.parseCoordInput(`${LNG}, ${LAT}`);
check('swapped order still resolves', sw.ok === true);
check('swapped order returns lat as lat', sw.ok && Math.abs(sw.lat - LAT) < 1e-9);
check('swapped order is flagged, not silent', sw.swapped === true);

console.log('\n[4] REJECTIONS — the cases that protect the data');
const outside = ManualLoc.parseCoordInput('48.8566, 2.3522'); // Paris
check('point outside Jordan rejected', outside.ok === false && outside.error === 'outside-jordan');

const one = ManualLoc.parseCoordInput('32.032061');
check('single number rejected', one.ok === false && one.error === 'need-two-numbers');

const empty = ManualLoc.parseCoordInput('');
check('empty input rejected', empty.ok === false);

const junk = ManualLoc.parseCoordInput('قطعة رقم');
check('text with no numbers rejected', junk.ok === false);

const many = ManualLoc.parseCoordInput('1, 2, 3, 4');
check('ambiguous 4-number paste rejected', many.ok === false && many.error === 'too-many-numbers');

const nul = ManualLoc.parseCoordInput(null);
check('null input rejected without throwing', nul.ok === false);

console.log('\n[5] Palestine grid is detected, never silently treated as degrees');
const grid = ManualLoc.parseCoordInput('238000, 150000');
check('grid magnitude detected', grid.mode === 'grid');
check('grid is NOT reported as success', grid.ok === false);

console.log('\n[6] save() refuses what parse() would have refused');
mem.clear();
check('save rejects out-of-Jordan', ManualLoc.save('1', { lat: 48.85, lng: 2.35 }) === false);
check('save rejects NaN',           ManualLoc.save('1', { lat: NaN, lng: LNG }) === false);
check('save rejects missing id',    ManualLoc.save('', { lat: LAT, lng: LNG }) === false);
check('nothing was stored',         ManualLoc.count() === 0);
check('save accepts a valid point', ManualLoc.save('53194', { lat: LAT, lng: LNG, raw: 'x' }) === true);
check('stored and retrievable',     ManualLoc.get('53194') !== null);
check('round-trips exactly',        Math.abs(ManualLoc.get('53194').lat - LAT) < 1e-12);
check('records a timestamp',        !!ManualLoc.get('53194').addedAt);
check('count reflects the save',    ManualLoc.count() === 1);
check('remove works',               ManualLoc.remove('53194') === true && ManualLoc.count() === 0);

console.log('\n[7] merge() — local entries win over the committed file');
mem.clear();
const fileData = { schema: 1, locations: {
  '111': { lat: 31.95, lng: 35.90, srs: 'wgs84' },
  '222': { lat: 32.55, lng: 35.85, srs: 'wgs84' }
} };
ManualLoc.save('222', { lat: LAT, lng: LNG });
const merged = ManualLoc.merge(fileData);
check('file-only entry survives', Math.abs(merged['111'].lat - 31.95) < 1e-9);
check('local entry overrides file', Math.abs(merged['222'].lat - LAT) < 1e-9);
check('merge covers both sources', Object.keys(merged).length === 2);
const payload = ManualLoc.exportPayload(fileData);
check('export payload is schema 1', payload.schema === 1);
check('export payload carries merged set', Object.keys(payload.locations).length === 2);
check('export round-trips through JSON', (() => {
  try { return Object.keys(JSON.parse(JSON.stringify(payload)).locations).length === 2; }
  catch { return false; }
})());

console.log(`\nRESULT: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
