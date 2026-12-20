/*
  overview_map.js — one map of every filtered lot that has a location.

  WHY THIS EXISTS
  ---------------
  dashboard.html already maps ONE lot, inside the detail modal: you have to
  open a lot to find out where it is. That answers "where is this?" but never
  "what is for sale near me?", which is the question a map is for. This module
  plots the whole filtered set at once and hands a click back to the same
  modal, so the two views share one record and one set of filters.

  WHERE THE COORDINATES COME FROM
  -------------------------------
  Two sources, in the same order the detail map prefers them:

    1. a.aradiPlot.geometry — the parcel polygon, pre-fetched by
       enrich_aradi.ps1 from aradi.io's 2019-12-25 snapshot. WGS84 degrees,
       GeoJSON [lng, lat] order. This is the richer source: it carries the
       parcel's actual shape, not just a point.
    2. manual_locations.json — read by hand off maps.dls.gov.jo for lots
       aradi.io cannot resolve. A point only.

  NOTHING IS INVENTED. A lot with neither source is NOT drawn and NOT quietly
  dropped: countFor() returns the exact breakdown of what is missing and why,
  and the caller prints it beside the map. A map that silently shows 232 of 319
  lots is a map that lies about the market.

  WHY CIRCLES AND NOT THE POLYGONS AT EVERY ZOOM
  ----------------------------------------------
  A town parcel is tens of metres across. Below roughly zoom 15 it is smaller
  than one screen pixel, so a map of 1900 polygons renders as an empty country.
  Circle markers stay visible at every zoom; the real outlines are added on top
  only once the viewport is close enough for them to mean something.

  Canvas, not SVG: 1900 individual SVG nodes is 1900 DOM elements and a
  scroll-janking layout cost. L.canvas() draws them all into one element.
*/
(function (root) {
  'use strict';

  var TILE_URL  = 'https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png';
  var TILE_ATTR = '&copy; <a href="https://openstreetmap.org/copyright">OpenStreetMap</a>' +
                  ' \u00b7 \u0627\u0644\u0642\u0637\u0639 \u0645\u0646 <a href="https://aradi.io">aradi.io</a>' +
                  ' \u0648<a href="https://maps.dls.gov.jo">\u062f\u0627\u0626\u0631\u0629 \u0627\u0644\u0623\u0631\u0627\u0636\u064a</a>';

  // Below this zoom a parcel outline is sub-pixel, so drawing it costs a
  // redraw and shows nothing.
  var POLYGON_ZOOM = 15;
  // Most outlines one canvas redraw carries without a visible stall. Beyond
  // this the viewport is showing more parcels than anyone can read anyway.
  var POLYGON_CAP = 500;

  var ENDING_SOON_MS = 24 * 60 * 60 * 1000;

  var R_DEFAULT = 5;
  var R_URGENT  = 7;

  // Palette comes from DESIGN.md through tokens.css. Read at runtime rather
  // than restated here, so the stylesheet stays the single source of truth.
  function token(name, fallback) {
    try {
      var v = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
      return v || fallback;
    } catch (err) { return fallback; }
  }

  var _map = null;
  var _markerLayer = null;
  var _shapeLayer = null;
  var _canvas = null;
  var _cfg = null;
  var _placed = [];       // [{ a, lat, lng, ring }] currently drawn
  var _zoomBound = false;
  var _touchGuard = null;

  /* ---- geometry ---------------------------------------------------------- */

  /*
    Area-weighted centroid of a polygon ring (shoelace). The plain average of
    the vertices is NOT the same thing: it drifts toward whichever edge was
    surveyed with more points, which on a long thin parcel puts the pin off the
    plot entirely.

    EVERY TERM IS TAKEN RELATIVE TO THE FIRST VERTEX, and this is not a
    micro-optimisation. Run on raw degrees, the cross products are around
    36 x 32 = 1152 while a town parcel spans about 1e-4 of a degree, so the
    quantities being subtracted agree to twelve significant figures and double
    precision cancels the answer away. Measured on this file's 1900 parcels,
    the un-shifted form put 108 centroids off their own plot, including points
    below the polygon's own minimum latitude — arithmetically impossible for a
    centroid. Shifting to a local origin keeps every term at parcel scale.

    A ring with zero signed area (a straight line, or three identical points)
    would divide by zero and yield NaN, and Leaflet renders NaN as a marker at
    the top-left corner of the world. Fall back to the bounding-box centre.
  */
  function ringCentroid(ring) {
    var n = ring.length;
    var ox = ring[0][0], oy = ring[0][1];
    var twiceArea = 0, cx = 0, cy = 0;
    for (var i = 0, j = n - 1; i < n; j = i++) {
      var px = ring[j][0] - ox, py = ring[j][1] - oy;
      var qx = ring[i][0] - ox, qy = ring[i][1] - oy;
      var f = (px * qy) - (qx * py);
      twiceArea += f;
      cx += (px + qx) * f;
      cy += (py + qy) * f;
    }
    if (twiceArea !== 0) {
      var d = twiceArea * 3;
      return { lng: ox + (cx / d), lat: oy + (cy / d) };
    }
    var minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
    for (var k = 0; k < n; k++) {
      if (ring[k][0] < minX) minX = ring[k][0];
      if (ring[k][0] > maxX) maxX = ring[k][0];
      if (ring[k][1] < minY) minY = ring[k][1];
      if (ring[k][1] > maxY) maxY = ring[k][1];
    }
    return { lng: (minX + maxX) / 2, lat: (minY + maxY) / 2 };
  }

  /* Ray-casting point-in-polygon, used to check the centroid landed on the plot. */
  function pointInRing(lng, lat, ring) {
    var inside = false;
    for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      var xi = ring[i][0], yi = ring[i][1], xj = ring[j][0], yj = ring[j][1];
      if (((yi > lat) !== (yj > lat)) &&
          (lng < (xj - xi) * (lat - yi) / (yj - yi) + xi)) {
        inside = !inside;
      }
    }
    return inside;
  }

  /*
    A point that is actually ON the parcel.

    The area centroid of a CONCAVE polygon can sit outside it: an L-shaped or
    crescent plot puts its centroid in the notch, and a pin in the neighbour's
    field is a wrong answer however small the distance. When the centroid
    misses, scan the horizontal line through it, find the widest span that is
    inside the ring, and take that span's midpoint — inside by construction.

    No parcel in the current file needs this (all 1900 centroids land on their
    own plot once ringCentroid works in local coordinates), so this is a guard
    against the shapes the next snapshot brings, not a fix for today's data.
    It is covered by an L-shaped unit case rather than by live parcels.

    Holes are not consulted: only ring[0] is scanned. A parcel whose hole
    straddles the chosen midpoint would still get a pin in the hole. 72 of 1900
    polygons here carry more than one ring, and the outline drawn at zoom 15+
    shows the truth in every case.
  */
  function representativePoint(ring) {
    var c = ringCentroid(ring);
    if (!isFinite(c.lat) || !isFinite(c.lng)) return c;
    if (pointInRing(c.lng, c.lat, ring)) return c;

    var y = c.lat;
    var xs = [];
    for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      var xi = ring[i][0], yi = ring[i][1], xj = ring[j][0], yj = ring[j][1];
      if ((yi > y) !== (yj > y)) {
        xs.push(xi + ((y - yi) * (xj - xi)) / (yj - yi));
      }
    }
    xs.sort(function (p, q) { return p - q; });

    var bestMid = null, bestWidth = -1;
    for (var k = 0; k + 1 < xs.length; k += 2) {
      var w = xs[k + 1] - xs[k];
      if (w > bestWidth) { bestWidth = w; bestMid = (xs[k] + xs[k + 1]) / 2; }
    }
    if (bestMid === null || !isFinite(bestMid)) return c;
    return { lng: bestMid, lat: y };
  }

  function outerRing(plot) {
    if (!plot || plot.status !== 'ok') return null;
    var g = plot.geometry;
    if (!g || g.type !== 'Polygon' || !g.coordinates || !g.coordinates.length) return null;
    var ring = g.coordinates[0];
    return (ring && ring.length >= 3) ? ring : null;
  }

  /*
    The one place that decides where a lot sits. aradi.io first, matching the
    order the detail map already uses (dashboard.html, showMapForAuction), so
    the two views never disagree about a lot that happens to carry both.
  */
  function locationFor(a, manualLocs) {
    var ring = outerRing(a.aradiPlot);
    if (ring) {
      var c = representativePoint(ring);
      if (isFinite(c.lat) && isFinite(c.lng)) {
        return { lat: c.lat, lng: c.lng, ring: ring, source: 'aradi' };
      }
    }
    var man = manualLocs && manualLocs[String(a.id)];
    if (man && isFinite(man.lat) && isFinite(man.lng)) {
      return { lat: Number(man.lat), lng: Number(man.lng), ring: null, source: 'dls' };
    }
    return null;
  }

  /* ---- coverage ---------------------------------------------------------- */

  /*
    Why each unmapped lot is unmapped. The test for "this lot stands on a
    parcel at all" is details['المحافظة'], because that is the same field
    enrich_aradi.ps1:140 uses to pick candidates — not the category name, which
    would be a guess about which categories own land. Two real-estate-category
    lots in the current file carry no governorate, and this test gets them
    right where a category test would not.
  */
  function countFor(rows, manualLocs) {
    var out = { total: rows.length, mapped: 0, noPlot: 0, noCodes: 0, notTried: 0, noLandRecord: 0 };
    for (var i = 0; i < rows.length; i++) {
      var a = rows[i];
      if (locationFor(a, manualLocs)) { out.mapped++; continue; }
      var st = a.aradiPlot && a.aradiPlot.status;
      if (st === 'no-plot')  { out.noPlot++;  continue; }
      if (st === 'no-codes') { out.noCodes++; continue; }
      if (a.details && a.details['\u0627\u0644\u0645\u062d\u0627\u0641\u0638\u0629']) { out.notTried++; continue; }
      out.noLandRecord++;
    }
    return out;
  }

  /* ---- drawing ----------------------------------------------------------- */

  function isEndingSoon(a) {
    if (a._endDateMs == null) return false;
    var left = a._endDateMs - Date.now();
    return left >= 0 && left <= ENDING_SOON_MS;
  }

  function markerStyle(urgent) {
    return {
      radius: urgent ? R_URGENT : R_DEFAULT,
      color: token('--color-paper-2', '#FFFFFF'),
      weight: 1.25,
      opacity: 1,
      fillColor: urgent ? token('--color-urgent', '#B73E3E') : token('--color-accent', '#1B3A57'),
      fillOpacity: urgent ? 0.95 : 0.78
    };
  }

  function shapeStyle(urgent) {
    return {
      color: urgent ? token('--color-urgent', '#B73E3E') : token('--color-accent', '#1B3A57'),
      weight: 1.5,
      opacity: 0.9,
      fill: true,
      fillOpacity: 0.12,
      interactive: false
    };
  }

  function escapeHtml(s) {
    return String(s == null ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  function popupHtml(a, loc) {
    var parts = [];
    parts.push('<div class="omap-pop">');
    parts.push('<div class="omap-pop-h">' + escapeHtml(a.header || ('\u0645\u0632\u0627\u062f \u0631\u0642\u0645 ' + a.id)) + '</div>');
    var meta = [];
    if (a.category) meta.push(escapeHtml(a.category));
    if (a.court)    meta.push(escapeHtml(a.court));
    if (meta.length) parts.push('<div class="omap-pop-m">' + meta.join(' \u2014 ') + '</div>');

    // Amounts go through the dashboard's own formatter so a popup and a table
    // cell never print the same figure two different ways. د.أ matches the
    // detail view, which is where these numbers are read next.
    var money = function (v) {
      var f = (_cfg && _cfg.fmtAmount) ? _cfg.fmtAmount(v) : v;
      return f + ' \u062f.\u0623';
    };

    var rows = [];

    // The parcel's own identity leads, because it answers the question a pin
    // on a map actually raises: which parcel is this? Read from a.details, the
    // same place countFor reads المحافظة, rather than the row aliases the
    // dashboard adds — رقم القطعة has no alias, and one source beats two.
    // Measured on the real file: all three are present on every one of the
    // 1927 mapped lots (1900 from aradi.io, 27 hand-read from DLS), so these
    // rows are not a sometimes-thing. The guards stand anyway: a lot with no
    // land record would reach this only if it somehow gained a location.
    var det = a.details || {};
    if (det['\u0627\u0644\u0642\u0631\u064a\u0629']) {
      rows.push(['\u0627\u0644\u0642\u0631\u064a\u0629', det['\u0627\u0644\u0642\u0631\u064a\u0629']]);
    }
    if (det['\u0627\u0644\u062d\u0648\u0636']) {
      rows.push(['\u0627\u0644\u062d\u0648\u0636', det['\u0627\u0644\u062d\u0648\u0636']]);
    }
    if (det['\u0631\u0642\u0645 \u0627\u0644\u0642\u0637\u0639\u0629']) {
      rows.push(['\u0631\u0642\u0645 \u0627\u0644\u0642\u0637\u0639\u0629',
                 det['\u0631\u0642\u0645 \u0627\u0644\u0642\u0637\u0639\u0629']]);
    }

    if (a.endDate)        rows.push(['\u0627\u0644\u0627\u0646\u062a\u0647\u0627\u0621', a.endDate]);
    if (a.startingAmount) rows.push(['\u0627\u0644\u0627\u0628\u062a\u062f\u0627\u0626\u064a', money(a.startingAmount)]);
    if (a.currentAmount)  rows.push(['\u0627\u0644\u0639\u0631\u0636 \u0627\u0644\u062d\u0627\u0644\u064a', money(a.currentAmount)]);
    var area = a.aradiPlot && a.aradiPlot.properties && a.aradiPlot.properties.area;
    if (area) {
      var m2 = Math.round(Number(area));
      rows.push(['\u0627\u0644\u0645\u0633\u0627\u062d\u0629 (aradi.io)',
                 m2.toLocaleString('en-US') + ' \u0645\u00b2']);
    }
    if (rows.length) {
      parts.push('<dl class="omap-pop-dl">');
      for (var i = 0; i < rows.length; i++) {
        parts.push('<dt>' + escapeHtml(rows[i][0]) + '</dt><dd>' + escapeHtml(rows[i][1]) + '</dd>');
      }
      parts.push('</dl>');
    }

    // Say which source placed the pin. A parcel centroid and a hand-read DLS
    // point are not the same claim, and the reader is entitled to know which
    // one they are looking at.
    parts.push('<div class="omap-pop-src">' + (loc.source === 'aradi'
      ? '\u0645\u0631\u0643\u0632 \u0627\u0644\u0642\u0637\u0639\u0629 \u0645\u0646 aradi.io'
      : '\u0645\u0648\u0642\u0639 \u0645\u0642\u0631\u0648\u0621 \u064a\u062f\u0648\u064a\u0627\u064b \u0645\u0646 \u062f\u0627\u0626\u0631\u0629 \u0627\u0644\u0623\u0631\u0627\u0636\u064a') + '</div>');

    parts.push('<button type="button" class="omap-open" data-omap-id="' + escapeHtml(a.id) + '">' +
               '\u0639\u0631\u0636 \u0627\u0644\u062a\u0641\u0627\u0635\u064a\u0644</button>');
    parts.push('</div>');
    return parts.join('');
  }

  /*
    Outlines for what is actually on screen, and only once the viewport is
    close enough that an outline is bigger than a pixel. Rebuilt on every
    move so the layer never holds more than POLYGON_CAP shapes.
  */
  function refreshShapes() {
    if (!_map || !_shapeLayer) return;
    _shapeLayer.clearLayers();
    if (_map.getZoom() < POLYGON_ZOOM) return;
    var view = _map.getBounds();
    var drawn = 0;
    for (var i = 0; i < _placed.length && drawn < POLYGON_CAP; i++) {
      var p = _placed[i];
      if (!p.ring) continue;
      if (!view.contains(root.L.latLng(p.lat, p.lng))) continue;
      var latlngs = new Array(p.ring.length);
      for (var k = 0; k < p.ring.length; k++) latlngs[k] = [p.ring[k][1], p.ring[k][0]];
      root.L.polygon(latlngs, shapeStyle(isEndingSoon(p.a))).addTo(_shapeLayer);
      drawn++;
    }
  }

  /* ---- touch guard -------------------------------------------------------- */

  /*
    A coarse pointer means a finger: the same finger scrolls the page and drags
    the map, and the map is full width, so one of the two has to ask first.

    L.Browser.mobile reads the user agent, which misses touch laptops and
    desktop-mode tablets, where the trap is identical. The media query asks the
    device what its pointer actually is, which is the question that matters;
    the user-agent test stays as a fallback for anything that cannot answer.
  */
  function isCoarsePointer() {
    try {
      if (root.matchMedia && root.matchMedia('(pointer: coarse)').matches) return true;
    } catch (err) { /* fall through to the user-agent test */ }
    return !!(root.L && root.L.Browser && root.L.Browser.mobile);
  }

  /*
    An invisible sheet over the map, armed whenever the map view opens.

    `touch-action: pan-y` is what makes this work rather than merely block: the
    BROWSER handles a vertical swipe over the sheet, so the page scrolls at
    native speed and no JavaScript is involved. A tap is not a vertical swipe,
    so it still arrives as a click, and that click retires the sheet and leaves
    the map fully draggable, pinchable and clickable underneath.

    Nothing is taken away permanently. The map is live after one tap, and the
    sheet only comes back when the reader leaves the map view and returns.
  */
  function buildTouchGuard() {
    if (_touchGuard || !isCoarsePointer()) return;
    var g = document.createElement('div');
    g.className = 'omap-guard';
    g.setAttribute('role', 'button');
    g.setAttribute('tabindex', '0');
    g.setAttribute('aria-label', '\u062a\u0641\u0639\u064a\u0644 \u0627\u0644\u062e\u0631\u064a\u0637\u0629 \u0644\u0644\u062a\u062d\u0631\u064a\u0643');
    g.innerHTML = '<span class="omap-guard-chip">' +
      '\u0627\u0636\u063a\u0637 \u0644\u062a\u062d\u0631\u064a\u0643 \u0627\u0644\u062e\u0631\u064a\u0637\u0629' +
      '</span>';
    var release = function (e) {
      e.preventDefault();
      e.stopPropagation();
      disarmTouchGuard();
    };
    g.addEventListener('click', release);
    g.addEventListener('keydown', function (e) {
      if (e.key === 'Enter' || e.key === ' ') release(e);
    });
    _map.getContainer().appendChild(g);
    _touchGuard = g;
  }

  function armTouchGuard()    { if (_touchGuard) _touchGuard.hidden = false; }
  function disarmTouchGuard() { if (_touchGuard) _touchGuard.hidden = true; }

  /* ---- public ------------------------------------------------------------ */

  /*
    cfg = {
      containerId : string,            // the div the map lives in
      loadLeaflet : () => Promise,     // caller owns how Leaflet gets loaded
      onOpen      : (id) => void,      // a marker's button was pressed
      fmtAmount   : (v) => string      // the dashboard's own money formatter
    }
  */
  function configure(cfg) { _cfg = cfg; }

  function ready() {
    return !!(_cfg && _map);
  }

  async function ensure() {
    if (_map) return _map;
    if (!_cfg) throw new Error('OverviewMap.configure() was never called');
    await _cfg.loadLeaflet();
    var L = root.L;
    _canvas = L.canvas({ padding: 0.3 });
    _map = L.map(_cfg.containerId, {
      zoomControl: true,
      attributionControl: true,
      preferCanvas: true,
      renderer: _canvas,
      // The wheel zooms straight away, with no click to arm it first. Gating it
      // behind a click protected the page scroll, but it cost the thing people
      // reach for first on a map: a wheel that does nothing reads as broken,
      // not as protected.
      //
      // The cost is real and is accepted here: with the pointer over the map,
      // the wheel zooms instead of scrolling the page. The map is 64vh, so
      // there is page above and below it to scroll with, and the view switch
      // is right above it.
      scrollWheelZoom: true,
      // wheelPxPerZoomLevel is deliberately left at Leaflet's default. Damping
      // it to 120 was tried and removed: country-to-street is nine levels, and
      // at that rate it is a long grind. The real feel of a wheel cannot be
      // measured through synthetic scroll events, so the default — what every
      // other map has calibrated people's hands to — beats a number picked by
      // guess.
      // Dragging stays ON everywhere, phones included. The same trap exists on
      // touch — the map is full width, so a one-finger swipe meant for the page
      // would pan the map and there is no edge to swipe on — but turning
      // dragging off is the wrong price to pay for it. The touch guard below
      // gives the page its swipe back until one tap hands the map over.
    });
    L.tileLayer(TILE_URL, { maxZoom: 19, attribution: TILE_ATTR }).addTo(_map);
    _shapeLayer  = L.layerGroup().addTo(_map);
    _markerLayer = L.layerGroup().addTo(_map);

    if (!_zoomBound) {
      _map.on('zoomend moveend', refreshShapes);
      _zoomBound = true;
    }

    // Leaflet binds the popup's DOM after the click, so the button inside it
    // cannot be wired at build time. One delegated listener on the map pane
    // covers every popup instead.
    _map.getContainer().addEventListener('click', function (e) {
      var btn = e.target && e.target.closest ? e.target.closest('.omap-open') : null;
      if (!btn) return;
      e.preventDefault();
      var id = Number(btn.getAttribute('data-omap-id'));
      if (_cfg.onOpen) _cfg.onOpen(id);
    });

    buildTouchGuard();
    return _map;
  }

  /*
    Draw `rows` (already filtered and sorted by the dashboard). Returns the
    coverage breakdown so the caller can state it in words — this function
    never writes that text itself, because the dashboard owns its own copy.

    `fit` re-frames the map on the new set. It is deliberately NOT done on
    every render: re-framing while someone is reading a street would yank the
    view out from under them.
  */
  async function render(rows, manualLocs, fit) {
    await ensure();
    var L = root.L;

    // `fit` is true only when the map view is being opened, which is exactly
    // when the page should get its swipe back. A filter change mid-read passes
    // false and leaves a map the reader already took over alone.
    if (fit === true) armTouchGuard();

    _markerLayer.clearLayers();
    _shapeLayer.clearLayers();
    _placed = [];

    var pts = [];
    for (var i = 0; i < rows.length; i++) {
      var a = rows[i];
      var loc = locationFor(a, manualLocs);
      if (!loc) continue;
      var urgent = isEndingSoon(a);
      var m = L.circleMarker([loc.lat, loc.lng], markerStyle(urgent));
      m.bindPopup(popupHtml(a, loc), { minWidth: 210, maxWidth: 280 });
      m.addTo(_markerLayer);
      _placed.push({ a: a, lat: loc.lat, lng: loc.lng, ring: loc.ring });
      pts.push([loc.lat, loc.lng]);
    }

    // The container is display:none until the toggle flips it, so Leaflet is
    // still holding a 0x0 size from before. Re-measure before fitting, or
    // every bound lands on one pixel.
    _map.invalidateSize();

    if (fit || !_map._loaded) {
      if (pts.length) {
        _map.fitBounds(L.latLngBounds(pts).pad(0.08), { maxZoom: 16 });
      } else {
        // Nothing to frame. Pull back to the country rather than leaving the
        // last filter's street on screen: a close-up of a field that none of
        // the current results stands on reads as if one of them does. The box
        // is Jordan's, the same one manual_locations.js validates against, so
        // even the empty view states something true.
        _map.fitBounds(L.latLngBounds([[29.18, 34.95], [33.38, 39.31]]));
      }
    }

    refreshShapes();
    return countFor(rows, manualLocs);
  }

  function invalidate() {
    if (_map) _map.invalidateSize();
  }

  root.OverviewMap = {
    configure: configure,
    ready: ready,
    render: render,
    invalidate: invalidate,
    countFor: countFor,
    locationFor: locationFor,
    ringCentroid: ringCentroid,
    representativePoint: representativePoint,
    pointInRing: pointInRing
  };

  if (typeof module !== 'undefined' && module.exports) module.exports = root.OverviewMap;
})(typeof window !== 'undefined' ? window : globalThis);
