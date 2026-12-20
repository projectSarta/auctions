/*
  manual_locations.js — manually entered parcel locations.

  WHY THIS EXISTS
  ---------------
  aradi.io resolves most real-estate lots to a parcel polygon. The rest come
  back `no-plot` (aradi's dataset is a 2019-12-25 snapshot; its API returns a
  500 for parcels it does not hold) or `no-codes`. Those lots can never be
  resolved automatically, so the only source is dairat al-aradi (DLS), read by
  hand. This module stores what a human reads off that map.

  COORDINATE SYSTEM
  -----------------
  The DLS web GIS queries features with `outSpatialReference: { wkid: 4326 }`
  and reads `longitude`/`latitude` (dls_app.js:197 and :1193), so the
  coordinates shown there are plain WGS84 decimal degrees. That is the default
  and needs no transform.

  Palestine 1923 grid input is detected but NOT converted here — this module
  only classifies it, and the caller does the proj4 work. Jordan Transverse
  Mercator is deliberately unsupported: dls_search.js gives it only as ESRI
  wkid 102158, resolved server-side, so its parameters are not known locally
  and would have to be guessed. Guessed projection parameters produce
  confidently wrong pins, which is worse than no pin at all.

  NOTHING IS SAVED WITHOUT A HUMAN SEEING THE PIN FIRST. The UI previews the
  point on the map and the operator confirms before it is stored.
*/
(function (root) {
  'use strict';

  // Matches the `mojAuctions.` prefix already used for dashboard preferences.
  var STORAGE_KEY = 'mojAuctions.manualLocations.v1';

  // Jordan's bounding box, loosened by ~0.1 deg on each side.
  var JORDAN = { minLat: 29.18, maxLat: 33.38, minLng: 34.95, maxLng: 39.31 };

  // Palestine 1923 grid values for Jordan are in the hundreds of thousands of
  // metres. Anything this large is certainly not decimal degrees.
  var GRID_MIN = 1000;

  function inJordan(lat, lng) {
    return lat >= JORDAN.minLat && lat <= JORDAN.maxLat &&
           lng >= JORDAN.minLng && lng <= JORDAN.maxLng;
  }

  /*
    Pull the numbers out of whatever was pasted. Handles "32.0320, 35.8653",
    "32.0320 35.8653", "lat: 32.03 lng: 35.86", Arabic-Indic digits, the Arabic
    decimal separator, and stray bidirectional marks.
  */
  function extractNumbers(text) {
    if (typeof text !== 'string') return [];
    var normalised = text
      .replace(/[\u0660-\u0669]/g, function (d) { return String(d.charCodeAt(0) - 0x0660); })
      .replace(/[\u06F0-\u06F9]/g, function (d) { return String(d.charCodeAt(0) - 0x06F0); })
      .replace(/[\u200e\u200f\u202a-\u202e]/g, '')
      .replace(/\u066B/g, '.');
    var found = normalised.match(/-?\d+(?:\.\d+)?/g);
    return found ? found.map(Number).filter(function (n) { return isFinite(n); }) : [];
  }

  /*
    Classify a pasted coordinate pair. Returns one of:

      { ok:true,  mode:'wgs84', lat, lng }
      { ok:true,  mode:'wgs84', lat, lng, swapped:true }  // pasted lng,lat
      { ok:false, mode:'grid',  x, y }                    // caller converts
      { ok:false, error:'<code>' }

    `mode:'grid'` carries ok:false deliberately: this module cannot finish that
    conversion itself, so it never reports success for it.
  */
  function parseCoordInput(text) {
    var nums = extractNumbers(text);
    if (nums.length < 2) return { ok: false, error: 'need-two-numbers', count: nums.length };
    if (nums.length > 2) return { ok: false, error: 'too-many-numbers', count: nums.length };

    var a = nums[0], b = nums[1];

    if (Math.abs(a) >= GRID_MIN || Math.abs(b) >= GRID_MIN) {
      return { ok: false, mode: 'grid', x: a, y: b };
    }
    if (inJordan(a, b)) return { ok: true, mode: 'wgs84', lat: a, lng: b };
    // Tolerate the common lng,lat paste order, but flag that it was reordered.
    if (inJordan(b, a)) return { ok: true, mode: 'wgs84', lat: b, lng: a, swapped: true };

    return { ok: false, error: 'outside-jordan', lat: a, lng: b };
  }

  function readStore() {
    try {
      var raw = root.localStorage && root.localStorage.getItem(STORAGE_KEY);
      if (!raw) return {};
      var parsed = JSON.parse(raw);
      return (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) ? parsed : {};
    } catch (err) { return {}; }
  }

  function writeStore(obj) {
    try {
      root.localStorage.setItem(STORAGE_KEY, JSON.stringify(obj));
      return true;
    } catch (err) { return false; }
  }

  function get(id) { return readStore()[String(id)] || null; }
  function all() { return readStore(); }
  function count() { return Object.keys(readStore()).length; }

  function save(id, rec) {
    if (id === null || id === undefined || id === '') return false;
    if (!rec || !isFinite(rec.lat) || !isFinite(rec.lng)) return false;
    if (!inJordan(rec.lat, rec.lng)) return false;
    var store = readStore();
    store[String(id)] = {
      lat: Number(rec.lat),
      lng: Number(rec.lng),
      srs: rec.srs || 'wgs84',
      raw: rec.raw || '',
      source: rec.source || 'dls-manual',
      addedAt: new Date().toISOString()
    };
    return writeStore(store);
  }

  function remove(id) {
    var store = readStore();
    if (!(String(id) in store)) return false;
    delete store[String(id)];
    return writeStore(store);
  }

  /*
    Merge the committed file with anything entered locally. Local wins: the
    committed file only changes when an operator exports and commits, so a
    local entry is newer by definition.
  */
  function merge(fileData) {
    var merged = {};
    var fileLocs = (fileData && fileData.locations) ? fileData.locations : {};
    Object.keys(fileLocs).forEach(function (k) { merged[k] = fileLocs[k]; });
    var local = readStore();
    Object.keys(local).forEach(function (k) { merged[k] = local[k]; });
    return merged;
  }

  /* The exact shape to commit back into manual_locations.json. */
  function exportPayload(fileData) {
    return {
      schema: 1,
      note: 'Parcel locations read by hand from maps.dls.gov.jo, for lots aradi.io cannot resolve. WGS84 decimal degrees.',
      updatedAt: new Date().toISOString(),
      locations: merge(fileData)
    };
  }

  root.ManualLoc = {
    STORAGE_KEY: STORAGE_KEY,
    JORDAN: JORDAN,
    inJordan: inJordan,
    extractNumbers: extractNumbers,
    parseCoordInput: parseCoordInput,
    get: get,
    all: all,
    count: count,
    save: save,
    remove: remove,
    merge: merge,
    exportPayload: exportPayload
  };

  if (typeof module !== 'undefined' && module.exports) module.exports = root.ManualLoc;
})(typeof window !== 'undefined' ? window : globalThis);
