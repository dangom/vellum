// vellum.js --- the viewer: pdf.js, driven from Emacs
//
// Emacs calls the functions on `window.vellum`; the viewer answers with
// `post`, which reaches Emacs as one line of JSON.  The viewer has no
// keyboard handling of its own, since it never has the keyboard.

import * as pdfjsLib from './pdfjs/build/pdf.min.mjs';

globalThis.pdfjsLib = pdfjsLib;
pdfjsLib.GlobalWorkerOptions.workerSrc = new URL('pdfjs/build/pdf.worker.min.mjs', location.href).href;

const { EventBus, PDFViewer, PDFLinkService, PDFFindController, LinkTarget, FindState, SpreadMode } =
  await import('./pdfjs/web/pdf_viewer.mjs');

const ASSET = (path) => new URL(`pdfjs/${path}/`, location.href).href;

function post(type, data = {}) {
  window.webkit?.messageHandlers?.vellum?.postMessage({ type, ...data });
}

window.addEventListener('error', (e) => post('error', { message: String(e.message) }));
window.addEventListener('unhandledrejection', (e) =>
  post('error', { message: String(e.reason?.message ?? e.reason) }));


// --- Stages ---------------------------------------------------------------

class Stage {
  constructor(element) {
    this.container = element;
    this.bus = new EventBus();
    this.links = new PDFLinkService({ eventBus: this.bus, externalLinkTarget: LinkTarget.TOP });
    this.finder = new PDFFindController({ eventBus: this.bus, linkService: this.links });
    this.viewer = new PDFViewer({
      container: element,
      viewer: element.firstElementChild,
      eventBus: this.bus,
      linkService: this.links,
      findController: this.finder,
      removePageBorders: true,
      textLayerMode: 1,
      annotationMode: pdfjsLib.AnnotationMode.ENABLE,
      enableAutoLinking: true,   // a web address in plain text is a link too
      supportsPinchToZoom: false,
      maxCanvasPixels: 2 ** 25,
    });
    this.links.setViewer(this.viewer);
    this.doc = null;

    // A followed link is a jump, and the place it left is remembered.
    for (const name of ['goToDestination', 'goToPage', 'setHash', 'executeNamedAction']) {
      const follow = this.links[name].bind(this.links);
      this.links[name] = (...args) => {
        if (this === front) remember();
        return follow(...args);
      };
    }

    this.bus.on('pagechanging', (e) => { if (this === front) reportPlace(); });
    this.bus.on('scalechanging', () => { if (this === front) reportPlace(); });
    this.bus.on('updatefindcontrolstate', (e) => { if (this === front) reportFind(e); });
    this.bus.on('updatefindmatchescount', (e) => {
      if (this === front) post('find', { state: 'count', ...e.matchesCount });
    });
    element.addEventListener('scroll', () => { if (this === front) reportPlaceSoon(); },
                             { passive: true });
  }

  // Where the reader is, in terms that survive a rebuild of the document:
  // a page, and how far down and across it the top left of the view sits.
  get place() {
    const v = this.viewer;
    if (!v.pagesCount) return null;
    const c = this.container;
    let number = v.currentPageNumber;
    // The current page by pdf.js's reckoning is the most visible one; the
    // anchor is the page under the top edge of the view.
    for (let n = 1; n <= v.pagesCount; n++) {
      const div = v.getPageView(n - 1).div;
      if (div.offsetTop + div.offsetHeight > c.scrollTop) { number = n; break; }
    }
    const div = v.getPageView(number - 1).div;
    return {
      page: number,
      current: v.currentPageNumber,
      pages: v.pagesCount,
      top: (c.scrollTop - div.offsetTop) / div.offsetHeight,
      left: c.scrollWidth > c.clientWidth ? c.scrollLeft / c.scrollWidth : 0,
      scale: v.currentScaleValue,
      zoom: v.currentScale,
    };
  }

  set place(p) {
    const v = this.viewer;
    if (!p || !v.pagesCount) return;
    if (p.scale != null) v.currentScaleValue = String(p.scale);
    const number = Math.min(Math.max(1, p.page | 0), v.pagesCount);
    const div = v.getPageView(number - 1).div;
    const c = this.container;
    c.scrollTop = div.offsetTop + (p.top ?? 0) * div.offsetHeight;
    c.scrollLeft = (p.left ?? 0) * c.scrollWidth;
    v.update();
  }

  // Resolves when the pages now in view have been painted (or soon enough).
  // A hidden page (its frame covered, or its buffer out of sight) paints
  // nothing, and no one would see the swap anyway: there is nothing to wait for.
  painted(timeout = 2500) {
    const v = this.viewer;
    return new Promise((resolve) => {
      const check = () => {
        if (document.hidden) {
          this.bus.off('pagerendered', check);
          resolve();
          return true;
        }
        const views = v._getVisiblePages().views;
        if (views.length && views.every((x) => x.view.renderingState === 3)) {
          this.bus.off('pagerendered', check);
          resolve();
          return true;
        }
        return false;
      };
      if (check()) return;
      this.bus.on('pagerendered', check);
      setTimeout(() => { this.bus.off('pagerendered', check); resolve(); }, timeout);
    });
  }

  async close() {
    const doc = this.doc;
    this.doc = null;
    this.viewer.setDocument(null);
    this.links.setDocument(null);
    this.finder.setDocument(null);
    if (doc) await doc.loadingTask.destroy().catch(() => {});
  }
}

let front = new Stage(document.getElementById('stage-a'));
let back = new Stage(document.getElementById('stage-b'));
front.container.classList.add('front');

const notice = document.getElementById('notice');
function say(text) {
  notice.textContent = text || '';
  notice.classList.toggle('shown', !!text);
}


// --- Reporting to Emacs ----------------------------------------------------

let placeTimer = null;
function reportPlace() {
  const p = front.place;
  if (p) post('place', p);
}
function reportPlaceSoon() {
  if (placeTimer) return;
  placeTimer = setTimeout(() => { placeTimer = null; reportPlace(); }, 150);
}

function reportFind(e) {
  const names = { [FindState.FOUND]: 'found', [FindState.NOT_FOUND]: 'missing',
                  [FindState.WRAPPED]: 'wrapped', [FindState.PENDING]: 'pending' };
  post('find', { state: names[e.state], ...e.matchesCount });
}


// --- Loading -----------------------------------------------------------------

let loadSerial = 0;
let currentFile = null;
let defaultScale = 'page-width';

async function load(file, place) {
  const serial = ++loadSerial;
  const again = file === currentFile && front.doc;
  let doc;
  try {
    const task = pdfjsLib.getDocument({
      url: 'vellum://file' + encodeURI(file).replace(/[?#]/g, encodeURIComponent)
        + '?' + Date.now(),
      cMapUrl: ASSET('cmaps'),
      cMapPacked: true,
      standardFontDataUrl: ASSET('standard_fonts'),
      wasmUrl: ASSET('wasm'),
      iccUrl: ASSET('iccs'),
      disableRange: true,
      disableStream: true,
      disableAutoFetch: true,
      isEvalSupported: false,   // fonts are drawn without compiling code from the PDF
    });
    doc = await task.promise;
  } catch (error) {
    // A PDF caught half written by the compiler: the one on screen stays.
    if (serial === loadSerial) {
      if (!front.doc) say(`${file}\n${error.message}`);
      post('failed', { file, message: String(error.message) });
    }
    return;
  }
  if (serial !== loadSerial) { doc.loadingTask.destroy(); return; }

  // A rebuild is shown at once with the cut it had; whether the cut still
  // fits is looked at after.
  let recheck = false;
  if (trimming) {
    let margins = trimKept?.file === file ? trimKept.margins : undefined;
    recheck = margins !== undefined;
    if (!recheck) {
      margins = await measureMargins(doc).catch(() => null);
      if (serial !== loadSerial) { doc.loadingTask.destroy(); return; }
      trimKept = { file, margins };
    }
    trimDocument(doc, margins);
  }

  const stage = back;
  await stage.close();
  stage.doc = doc;
  stage.viewer.setDocument(doc);
  stage.links.setDocument(doc);
  stage.finder.setDocument(doc);
  await stage.viewer.firstPagePromise;
  if (serial !== loadSerial) return;

  stage.viewer.spreadMode = spread;
  // Where the reader is now, not when the file was asked for.
  const keep = place ?? (again ? front.place : null);
  stage.viewer.currentScaleValue = String(keep?.scale ?? defaultScale);
  if (keep) stage.place = keep;
  await stage.painted();
  if (serial !== loadSerial) return;

  const old = front;
  front = stage;
  back = old;
  front.container.classList.add('front');
  back.container.classList.remove('front');
  back.close();
  currentFile = file;
  say('');

  // New highlights not yet saved stay with a rebuilt file; once saved, the
  // file has them.  What was to be taken away was the old file's.
  if (annotationsSaved || !again) pending = [];
  annotationsSaved = false;
  removed = [];
  for (const p of pending) storageOf(front).setValue(p.key, p.value);
  drawAnnotations();
  if (again) reportUnsaved();
  buildThumbs();

  const meta = await doc.getMetadata().catch(() => null);
  post('loaded', { file, pages: doc.numPages, title: meta?.info?.Title || '', again: !!again });
  reportPlace();

  if (recheck) {
    const margins = await measureMargins(doc).catch(() => null);
    if (serial === loadSerial && trimming && !sameMargins(margins, trimKept?.margins)) {
      trimKept = { file, margins };
      load(file);
    }
  }
}


// --- Trimming margins ---------------------------------------------------------

// With margins trimmed, each page is shown cut to the box that holds the
// ink of the whole document, so the text fills the window.  The cut is
// made where pdf.js reads a page's size (its `view`), so drawing, text,
// links and destinations all follow it; SyncTeX keeps the whole page.

let trimming = false;
let trimKept = null;       // {file, margins}: the cut, kept across rebuilds

function fullBox(pdfPage) {
  return pdfPage ? (pdfPage.vellumFull ?? pdfPage.view) : null;
}

// Cut every page DOC gives out by MARGINS ({odd, even}, each {left, right,
// top, bottom} in PDF units), or not at all if null.
function trimDocument(doc, cuts) {
  const getPage = doc.getPage.bind(doc);
  doc.getPage = async (n) => {
    const page = await getPage(n);
    const margins = cuts && (n % 2 ? cuts.odd : cuts.even);
    if (!page.vellumFull) {
      const full = page.view;
      page.vellumFull = full;
      Object.defineProperty(page, 'view', {
        configurable: true,
        get() {
          const m = page.vellumMargins;
          if (!m || page.vellumWhole) return full;
          return [full[0] + m.left, full[1] + m.bottom, full[2] - m.right, full[3] - m.top];
        },
      });
    }
    const [x0, y0, x1, y1] = page.vellumFull;
    const fits = margins && x1 - x0 - margins.left - margins.right > (x1 - x0) * 0.3
      && y1 - y0 - margins.top - margins.bottom > (y1 - y0) * 0.3;
    page.vellumMargins = fits ? margins : null;
    return page;
  };
}

// The margins no page of DOC puts ink in, found by drawing a sample of its
// pages small (without the boxes around links) and looking.  Odd and even
// pages are measured apart, since a two-sided document sets their text
// differently.
async function measureMargins(doc) {
  let odd = await measureSome(doc, 1);
  let even = await measureSome(doc, 0);
  if (!odd || !even) return odd || even ? { odd: odd ?? even, even: even ?? odd } : null;
  // Both are cut to the same size, the smaller widened evenly about its
  // text, so pages keep one width as they go by.
  const widen = (m, by, a, b) => {
    const half = by / 2;
    const first = Math.min(m[a], half);
    return { ...m, [a]: m[a] - first, [b]: Math.max(0, m[b] - (by - first)) };
  };
  const across = (m) => m.left + m.right, down = (m) => m.top + m.bottom;
  if (across(odd) > across(even)) odd = widen(odd, across(odd) - across(even), 'left', 'right');
  else even = widen(even, across(even) - across(odd), 'left', 'right');
  if (down(odd) > down(even)) odd = widen(odd, down(odd) - down(even), 'top', 'bottom');
  else even = widen(even, down(even) - down(odd), 'top', 'bottom');
  return { odd, even };
}

async function measureSome(doc, parity) {
  const all = Array.from({ length: doc.numPages }, (_, i) => i + 1).filter((k) => k % 2 === parity);
  const sample = 12;
  const numbers = all.length <= sample ? all
    : Array.from({ length: sample }, (_, i) => all[Math.round((i * (all.length - 1)) / (sample - 1))]);
  const canvas = document.createElement('canvas');
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  const scale = 0.5;
  let m = null;
  for (const number of numbers) {
    const page = await doc.getPage(number);
    if (page.rotate % 360) continue;
    page.vellumWhole = true;
    let viewport;
    try { viewport = page.getViewport({ scale }); } finally { page.vellumWhole = false; }
    const width = canvas.width = Math.ceil(viewport.width);
    const height = canvas.height = Math.ceil(viewport.height);
    ctx.fillStyle = '#ffffff';
    ctx.fillRect(0, 0, width, height);
    try {
      await page.render({ canvasContext: ctx, viewport,
                          annotationMode: pdfjsLib.AnnotationMode.DISABLE }).promise;
    } catch { continue; }
    const data = ctx.getImageData(0, 0, width, height).data;
    let minX = width, maxX = -1, minY = height, maxY = -1;
    for (let y = 0; y < height; y++) {
      let row = y * width * 4;
      for (let x = 0; x < width; x++, row += 4) {
        if (data[row] < 235 || data[row + 1] < 235 || data[row + 2] < 235) {
          if (x < minX) minX = x;
          if (x > maxX) maxX = x;
          if (y < minY) minY = y;
          if (y > maxY) maxY = y;
        }
      }
    }
    if (maxX < 0) continue;   // a blank page
    const here = { left: minX / scale, right: (width - 1 - maxX) / scale,
                   top: minY / scale, bottom: (height - 1 - maxY) / scale };
    m = m ? { left: Math.min(m.left, here.left), right: Math.min(m.right, here.right),
              top: Math.min(m.top, here.top), bottom: Math.min(m.bottom, here.bottom) } : here;
  }
  if (!m) return null;
  const pad = 8;
  return { left: Math.max(0, m.left - pad), right: Math.max(0, m.right - pad),
           top: Math.max(0, m.top - pad), bottom: Math.max(0, m.bottom - pad) };
}

function sameMargins(a, b) {
  if (!a || !b) return a === b;
  return ['odd', 'even'].every((side) => ['left', 'right', 'top', 'bottom'].every(
    (k) => Math.abs(a[side][k] - b[side][k]) < 2));
}

function trim(on) {
  if (!!on === trimming) return;
  trimming = !!on;
  trimKept = null;
  if (currentFile) load(currentFile);
}


// --- Two pages side by side ----------------------------------------------------

// 'none', one page to a row; 'odd', pages side by side from the first;
// 'even', the first page alone and then pairs, as a book opens.
let spread = SpreadMode.NONE;

function spreads(mode) {
  spread = { odd: SpreadMode.ODD, even: SpreadMode.EVEN }[mode] ?? SpreadMode.NONE;
  for (const stage of [front, back]) {
    if (!stage.doc) continue;
    const place = stage.place;
    stage.viewer.spreadMode = spread;
    if (place) stage.place = { ...place, scale: null };
  }
  reportPlace();
}


// --- Moving about ------------------------------------------------------------

function scroll(unit, amount, smooth = true) {
  const c = front.container;
  const sizes = {
    line: [40, 40],
    screen: [c.clientWidth * 0.9, c.clientHeight * 0.9],
    half: [c.clientWidth * 0.5, c.clientHeight * 0.5],
  };
  if (unit === 'left' || unit === 'right') {
    c.scrollBy({ left: (unit === 'left' ? -1 : 1) * amount * 40,
                 behavior: smooth ? 'smooth' : 'instant' });
    return;
  }
  const [, dy] = sizes[unit] ?? sizes.line;
  c.scrollBy({ top: amount * dy, behavior: smooth ? 'smooth' : 'instant' });
}

function page(n, relative = false) {
  const v = front.viewer;
  if (!v.pagesCount) return;
  if (!relative) remember();
  let target = Math.min(Math.max(1, relative ? v.currentPageNumber + n : n), v.pagesCount);
  if (relative && v.spreadMode !== SpreadMode.NONE) {
    // Side by side, a page further is a row further: the next page that
    // starts lower (or higher) than the last.
    const step = Math.sign(n);
    target = front.place?.page ?? v.currentPageNumber;
    for (let rows = Math.abs(n); rows > 0; rows--) {
      const top = v.getPageView(target - 1).div.offsetTop;
      let next = target;
      while (next + step >= 1 && next + step <= v.pagesCount
             && v.getPageView(next - 1).div.offsetTop === top) next += step;
      if (v.getPageView(next - 1).div.offsetTop === top) break;
      // Going back, land on the first page of that row.
      const rowTop = v.getPageView(next - 1).div.offsetTop;
      while (step < 0 && next > 1 && v.getPageView(next - 2).div.offsetTop === rowTop) next--;
      target = next;
    }
  }
  const div = v.getPageView(target - 1).div;
  front.container.scrollTo({ top: div.offsetTop, behavior: 'instant' });
}

function edge(which) {
  remember();
  const c = front.container;
  c.scrollTo({ top: which === 'end' ? c.scrollHeight : 0, behavior: 'instant' });
}

// Places left by jumps (links, a page by number, the ends), to go back to;
// and those gone back from, to go forward to again.  They are kept apart
// from the stages, so they survive a rebuild of the document.
const behind = [], ahead = [];

function remember() {
  const here = front.place;
  if (!here) return;
  const last = behind.at(-1);
  if (last && last.page === here.page && Math.abs(last.top - here.top) < 0.01) return;
  behind.push(here);
  if (behind.length > 100) behind.shift();
  ahead.length = 0;
}

// STEP is -1 to go back, 1 to go forward.  The zoom stays as it is now.
function history(step) {
  const [from, to] = step < 0 ? [behind, ahead] : [ahead, behind];
  const there = from.pop();
  if (!there) {
    post('history', { empty: step < 0 ? 'back' : 'forward' });
    return;
  }
  const here = front.place;
  if (here) to.push(here);
  front.place = { ...there, scale: null };
  reportPlace();
}

function zoom(how) {
  const v = front.viewer;
  if (!v.pagesCount) return;
  if (how === 'in') v.updateScale({ steps: 1 });
  else if (how === 'out') v.updateScale({ steps: -1 });
  else v.currentScaleValue = String(how);
  if (typeof how === 'string' && !/^(in|out)$/.test(how)) defaultScale = how;
}

// A named destination or outline item.
function goto(dest) {
  front.links.goToDestination(dest);
}


// --- A floor under zooming out ------------------------------------------------

// Nothing is gained by a page smaller than the window: once a whole page
// fits, zooming out stops there.
function fitScale(stage) {
  const v = stage.viewer;
  const view = v.pagesCount && v.getPageView(v.currentPageNumber - 1);
  if (!view || !v.currentScale) return 0;
  const c = stage.container;
  const across = v.spreadMode === SpreadMode.NONE ? 1 : 2;
  const width = (across * view.viewport.width) / v.currentScale;
  const height = view.viewport.height / v.currentScale;
  return Math.min(c.clientWidth / width, c.clientHeight / height);
}

for (const stage of [front, back]) {
  stage.bus.on('scalechanging', (e) => {
    const floor = fitScale(stage);
    if (floor && e.scale < floor * 0.995) {
      requestAnimationFrame(() => { stage.viewer.currentScaleValue = 'page-fit'; });
    }
  });
}


// --- Zooming by hand ---------------------------------------------------------

// Trackpad pinch arrives as WebKit gesture events; pdf.js scales what is
// painted at once and repaints sharply when the fingers rest.
let gestureScale = 1;
document.addEventListener('gesturestart', (e) => { e.preventDefault(); gestureScale = 1; });
document.addEventListener('gesturechange', (e) => {
  e.preventDefault();
  const factor = e.scale / gestureScale;
  gestureScale = e.scale;
  front.viewer.updateScale({ drawingDelay: 300, scaleFactor: factor,
                             origin: [e.clientX, e.clientY] });
});
document.addEventListener('gestureend', (e) => e.preventDefault());

document.addEventListener('wheel', (e) => {
  if (!(e.ctrlKey || e.metaKey)) return;
  e.preventDefault();
  front.viewer.updateScale({ drawingDelay: 300, scaleFactor: Math.exp(-e.deltaY / 200),
                             origin: [e.clientX, e.clientY] });
}, { passive: false });

// Named scales follow the window as Emacs resizes it.  Only a change that
// matters to the scale lays the pages out again: the minibuffer growing by a
// line must not disturb a page fitted to the window's width.
let lastWidth = innerWidth, lastHeight = innerHeight;
addEventListener('resize', () => {
  const wider = innerWidth !== lastWidth, taller = innerHeight !== lastHeight;
  lastWidth = innerWidth;
  lastHeight = innerHeight;
  refit(wider, taller);
});

function refit(wider, taller) {
  for (const stage of [front, back]) {
    const v = stage.viewer;
    if (!v.pagesCount) continue;
    const value = v.currentScaleValue;
    const refit = (value === 'page-width' && wider)
      || ((value === 'page-fit' || value === 'auto') && (wider || taller));
    if (refit) {
      const place = stage.place;
      v.currentScaleValue = value;
      stage.place = { ...place, scale: null };
    } else {
      v.update();
    }
  }
}


// --- SyncTeX -----------------------------------------------------------------

// Coordinates here are SyncTeX's: big points from the top left of the page.
function pagePoint(event) {
  const pageDiv = event.target.closest?.('.page');
  if (!pageDiv) return null;
  const number = Number(pageDiv.dataset.pageNumber);
  const view = front.viewer.getPageView(number - 1);
  const rect = pageDiv.getBoundingClientRect();
  const [px, py] = view.viewport.convertToPdfPoint(event.clientX - rect.left - pageDiv.clientLeft,
                                                    event.clientY - rect.top - pageDiv.clientTop);
  const [x0, , , y1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
  return { page: number, x: px - x0, y: y1 - py };
}

// How a page is shown, in SyncTeX's terms: where the part shown starts on
// the whole page (it is less when margins are trimmed), and its size.
function frameOf(view) {
  const [x0, y0, x1, y1] = view.viewport.viewBox;
  const [fx0, , , fy1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
  return { dx: x0 - fx0, dy: fy1 - y1, width: x1 - x0, height: y1 - y0 };
}

function wordAt(event) {
  const range = document.caretRangeFromPoint?.(event.clientX, event.clientY);
  const node = range?.startContainer;
  if (!node || node.nodeType !== Node.TEXT_NODE) return '';
  const text = node.textContent;
  let a = range.startOffset, b = range.startOffset;
  while (a > 0 && /[\p{L}\p{N}]/u.test(text[a - 1])) a--;
  while (b < text.length && /[\p{L}\p{N}]/u.test(text[b])) b++;
  return text.slice(a, b);
}

function inverse(event) {
  const point = pagePoint(event);
  if (!point) return;
  event.preventDefault();
  getSelection().removeAllRanges();
  post('inverse', { ...point, word: wordAt(event) });
}

document.addEventListener('mousedown', (e) => {
  post('focus');
  if (e.metaKey) inverse(e);
}, true);
document.addEventListener('dblclick', inverse, true);
document.addEventListener('contextmenu', (e) => e.preventDefault());

// Show where a source line landed.  BOXES are {page, h, v, W, H}: the left
// end of the baseline, and the width and height of the line above it.
function sync(boxes, tick = true) {
  const v = front.viewer;
  if (!boxes?.length || !v.pagesCount) return;
  const first = boxes[0];
  const view = v.getPageView(first.page - 1);
  if (!view) return;
  const { dx, dy, width, height } = frameOf(view);
  const div = view.div;
  const c = front.container;

  // Bring the line a third of the way down the view, unless it is already
  // comfortably in sight: the eye should not have to chase the page.
  const y = div.offsetTop + div.clientTop + ((first.v - dy) / height) * div.clientHeight;
  const margin = c.clientHeight * 0.15;
  if (y < c.scrollTop + margin || y > c.scrollTop + c.clientHeight - margin) {
    const target = y - c.clientHeight / 3;
    const far = Math.abs(target - c.scrollTop) > c.clientHeight * 3;
    c.scrollTo({ top: target, behavior: far ? 'instant' : 'smooth' });
  }

  for (const old of document.querySelectorAll('.sync-band, .sync-tick')) old.remove();
  // SyncTeX may answer with every box a line had a hand in; the first is
  // the line itself, and its neighbours are the rest of a wrapped sentence.
  const near = boxes.filter((b) => b.page === first.page && Math.abs(b.v - first.v) < 3 * Math.max(first.H, 8));
  for (const box of near.slice(0, 3)) {
    const band = document.createElement('div');
    band.className = 'sync-band';
    const pad = 2;
    band.style.left = `calc(${((box.h - dx) / width) * 100}% - ${pad}px)`;
    band.style.top = `calc(${((box.v - box.H - dy) / height) * 100}% - ${pad}px)`;
    band.style.width = `calc(${(box.W / width) * 100}% + ${2 * pad}px)`;
    band.style.height = `calc(${(Math.max(box.H, 6) / height) * 100}% + ${2 * pad}px)`;
    div.append(band);
    band.addEventListener('animationend', () => band.remove());
  }
  if (!tick) return;
  const mark = document.createElement('div');
  mark.className = 'sync-tick';
  mark.style.left = `calc(${((first.h - dx) / width) * 100}% - 12px)`;
  mark.style.top = `${((first.v - first.H - dy) / height) * 100}%`;
  mark.style.width = '2px';
  mark.style.height = `${(Math.max(first.H, 6) / height) * 100}%`;
  div.append(mark);
  mark.addEventListener('animationend', () => mark.remove());
}


// --- Search, outline, selection -------------------------------------------------

let lastQuery = '';
function find(query, backward = false) {
  const again = query === lastQuery;
  lastQuery = query;
  front.bus.dispatch('find', {
    source: window, type: again ? 'again' : '', query,
    caseSensitive: /\p{Lu}/u.test(query), entireWord: false, highlightAll: true,
    findPrevious: backward, matchDiacritics: false,
  });
}

function findClose() {
  lastQuery = '';
  front.bus.dispatch('findbarclose', { source: window });
}

async function outline() {
  const doc = front.doc;
  if (!doc) return;
  const items = [];
  const walk = async (nodes, depth) => {
    for (const node of nodes ?? []) {
      let number = null;
      try {
        const dest = typeof node.dest === 'string' ? await doc.getDestination(node.dest) : node.dest;
        if (dest?.[0]) number = (await doc.getPageIndex(dest[0])) + 1;
      } catch {}
      items.push({ title: node.title, depth, page: number, dest: node.dest });
      await walk(node.items, depth + 1);
    }
  };
  await walk(await doc.getOutline(), 0);
  post('outline', { items });
}

// The text of every page, for Emacs to search with its own regexps.  A
// page's text is its items run together, a line ending where pdf.js saw
// one; each item remembers where in it it starts.
const pageTextCache = new WeakMap();
function pageTextsOf(stage) {
  const doc = stage.doc;
  let found = pageTextCache.get(doc);
  if (!found) {
    found = (async () => {
      const pages = [];
      for (let n = 1; n <= doc.numPages; n++) {
        const content = await (await doc.getPage(n)).getTextContent().catch(() => ({ items: [] }));
        let text = '';
        const items = [];
        for (const item of content.items) {
          if (typeof item.str !== 'string') continue;
          items.push({ start: text.length, item });
          text += item.str;
          if (item.hasEOL) text += '\n';
        }
        pages.push({ text, items });
      }
      found.done = pages;
      return pages;
    })();
    pageTextCache.set(doc, found);
  }
  return found;
}

async function pageTexts() {
  if (!front.doc) return;
  const pages = await pageTextsOf(front);
  post('text', { pages: pages.map((p) => p.text) });
}

// Emacs counts characters, JavaScript UTF-16 units: the index of the
// COUNT-th character of TEXT.
function unitIndex(text, count) {
  let i = 0;
  for (let n = 0; n < count && i < text.length; n++) {
    const code = text.charCodeAt(i);
    i += code >= 0xd800 && code < 0xdc00 ? 2 : 1;
  }
  return i;
}

// Show characters START to END (Emacs's count) of page PAGE's text, as
// a SyncTeX line is shown.  Within an item, letters are taken to be of
// equal width: near enough to mark a word.
// The boxes, in SyncTeX's terms, over units FROM to TO of a page's text
// ENTRY, shown in VIEW.  A box reaches below the baseline, for descenders.
function textBoxes(page, entry, view, from, to) {
  const [x0, , , y1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
  const boxes = [];
  for (const { start: s, item } of entry.items) {
    const e = s + item.str.length;
    if (e <= from || s >= to || !item.str.length) continue;
    const [, , c, d, x, y] = item.transform;
    const height = item.height || Math.hypot(c, d);
    const a = (Math.max(from, s) - s) / item.str.length;
    const b = (Math.min(to, e) - s) / item.str.length;
    boxes.push({ page, h: x - x0 + a * item.width, v: y1 - y + 0.22 * height,
                 W: (b - a) * item.width, H: 1.1 * height });
  }
  return boxes;
}

async function mark(page, start, end) {
  if (!front.doc) return;
  const pages = await pageTextsOf(front);
  const entry = pages[page - 1];
  const view = front.viewer.getPageView(page - 1);
  if (!entry || !view) return;
  const boxes = textBoxes(page, entry, view, unitIndex(entry.text, start), unitIndex(entry.text, end));
  if (!boxes.length) return;
  remember();
  sync(boxes, false);
}

function selection() {
  post('selection', { text: String(getSelection()) });
}


// --- The caret -------------------------------------------------------------------

// In caret mode the PDF's buffer holds the document's text and point is a
// caret in it: Emacs moves it, and says where it is and where the mark is
// (a page and a count of characters into that page's text).  The viewer
// draws them, the region as the selection, and keeps the caret in sight.

let caretState = null;     // {pos, mark}, each {page, offset}
let caretLine = true;      // a band along the caret's line, to read by

// Characters into TEXT (Emacs's count) at UTF-16 index INDEX.
function charCount(text, index) {
  let n = 0;
  for (let i = 0; i < index && i < text.length; n++) {
    const code = text.charCodeAt(i);
    i += code >= 0xd800 && code < 0xdc00 ? 2 : 1;
  }
  return n;
}

// Where the caret stands before unit AT of a page's text: {h, v, H} as a
// SyncTeX box has them.  At a line's end it follows the last letter.
function caretBox(entry, view, at) {
  const [x0, , , y1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
  let chosen = null, frac = 0;
  for (const { start, item } of entry.items) {
    if (!item.str.length) continue;
    if (at >= start && at < start + item.str.length) {
      chosen = item; frac = (at - start) / item.str.length; break;
    }
    if (start + item.str.length <= at) { chosen = item; frac = 1; }
    else break;
  }
  if (!chosen) {
    chosen = entry.items.find((x) => x.item.str.length)?.item;
    if (!chosen) return null;
  }
  const [, , c, d, x, y] = chosen.transform;
  const height = chosen.height || Math.hypot(c, d);
  // The whole line the caret is on: every item sharing its baseline.
  let left = x, right = x + chosen.width;
  for (const { item } of entry.items) {
    if (!item.str.trim() || Math.abs(item.transform[5] - y) > 0.4 * height) continue;
    left = Math.min(left, item.transform[4]);
    right = Math.max(right, item.transform[4] + item.width);
  }
  return { h: x - x0 + frac * chosen.width, v: y1 - y + 0.22 * height, H: 1.1 * height,
           line: { h: left - x0, v: y1 - y + 0.22 * height, W: right - left, H: 1.1 * height } };
}

function placeBox(element, view, box, width) {
  const f = frameOf(view);
  element.style.left = `${((box.h - f.dx) / f.width) * 100}%`;
  element.style.top = `${((box.v - box.H - f.dy) / f.height) * 100}%`;
  element.style.width = width ?? `${(box.W / f.width) * 100}%`;
  element.style.height = `${(box.H / f.height) * 100}%`;
}

function caretBefore(a, b) {
  return a.page < b.page || (a.page === b.page && a.offset < b.offset);
}

async function caret(pos, markPos, line) {
  caretState = pos ? { pos, mark: markPos ?? null } : null;
  if (line != null) caretLine = !!line;
  if (front.doc) await pageTextsOf(front);
  drawCaret(true);
}

// Drawn again whenever a page is, since pdf.js clears a page it repaints.
function drawCaret(follow = false) {
  for (const old of document.querySelectorAll('.caret, .region, .caret-line')) old.remove();
  document.body.classList.toggle('caret-on', !!caretState);
  if (!caretState || !front.doc) return;
  const texts = pageTextCache.get(front.doc);
  if (!texts?.done) return;
  const pages = texts.done;
  const v = front.viewer;
  const { pos, mark: other } = caretState;

  if (other && (other.page !== pos.page || other.offset !== pos.offset)) {
    const [a, b] = caretBefore(other, pos) ? [other, pos] : [pos, other];
    // Only the pages in view or near it: a region may run on for a book.
    const near = new Set(v._getVisiblePages().views.map((x) => x.id));
    for (let page = a.page; page <= b.page; page++) {
      const entry = pages[page - 1];
      const view = v.getPageView(page - 1);
      if (!entry || !view || (!near.has(page) && page !== a.page && page !== b.page)) continue;
      const from = page === a.page ? unitIndex(entry.text, a.offset) : 0;
      const to = page === b.page ? unitIndex(entry.text, b.offset) : entry.text.length;
      for (const box of textBoxes(page, entry, view, from, to)) {
        const band = document.createElement('div');
        band.className = 'region';
        placeBox(band, view, box);
        view.div.append(band);
      }
    }
  }

  const entry = pages[pos.page - 1];
  const view = v.getPageView(pos.page - 1);
  if (!entry || !view) return;
  const box = caretBox(entry, view, unitIndex(entry.text, pos.offset));
  if (!box) return;
  const bar = document.createElement('div');
  bar.className = 'caret';
  placeBox(bar, view, box, '2px');
  view.div.append(bar);
  if (caretLine && !other && box.line) {
    const band = document.createElement('div');
    band.className = 'caret-line';
    placeBox(band, view, { ...box.line, h: box.line.h - 4, W: box.line.W + 8 });
    view.div.append(band);
  }
  if (follow) keepInSight(bar);
}

// Scroll as Emacs does with point: as little as will show it, with a margin.
function keepInSight(element) {
  const c = front.container;
  const r = element.getBoundingClientRect(), box = c.getBoundingClientRect();
  const margin = Math.min(80, c.clientHeight * 0.2);
  if (r.top < box.top + margin) c.scrollTop -= box.top + margin - r.top;
  else if (r.bottom > box.bottom - margin) c.scrollTop += r.bottom - (box.bottom - margin);
  const side = Math.min(40, c.clientWidth * 0.1);
  if (r.left < box.left + side) c.scrollLeft -= box.left + side - r.left;
  else if (r.right > box.right - side) c.scrollLeft += r.right - (box.right - side);
}

for (const stage of [front, back]) {
  stage.bus.on('pagerendered', () => { if (stage === front && caretState) drawCaret(); });
}

// The character a point on a page is at: {page, offset}, or null.
function offsetAt(point) {
  const texts = pageTextCache.get(front.doc)?.done;
  const entry = texts?.[point.page - 1];
  if (!entry) return null;
  let best = null;
  for (const { start, item } of entry.items) {
    if (!item.str.length) continue;
    const [, , c, d, x, y] = item.transform;
    const view = front.viewer.getPageView(point.page - 1);
    const [x0, , , y1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
    const height = item.height || Math.hypot(c, d);
    const left = x - x0, right = left + item.width, base = y1 - y;
    const dy = point.y < base - height ? base - height - point.y : point.y > base + 0.3 * height ? point.y - base - 0.3 * height : 0;
    const dx = point.x < left ? left - point.x : point.x > right ? point.x - right : 0;
    const score = dy * 1000 + dx;
    if (!best || score < best.score) {
      const frac = item.width ? Math.min(1, Math.max(0, (point.x - left) / item.width)) : 0;
      best = { score, unit: start + Math.round(frac * item.str.length) };
    }
  }
  return best && { page: point.page, offset: charCount(entry.text, best.unit) };
}

// A click puts the caret there, starting caret mode if need be; a stroke
// of the mouse becomes the region.  A click on a link only follows it.
document.addEventListener('mouseup', async (e) => {
  if (e.button !== 0 || e.metaKey || e.detail > 1 || !front.doc) return;
  if (e.target.closest?.('.linkAnnotation, #preview')) return;
  const at = (x, y) => {
    const target = document.elementFromPoint(x, y);
    return target ? pagePoint({ target, clientX: x, clientY: y }) : null;
  };
  // Where the stroke began and ended, read before anything can change it.
  const sel = getSelection();
  let a = null, b = null;
  if (sel.rangeCount && !sel.isCollapsed) {
    const rects = sel.getRangeAt(0).getClientRects();
    const first = rects[0], last = rects[rects.length - 1];
    a = first && at(first.left + 1, first.top + first.height / 2);
    b = last && at(last.right - 1, last.top + last.height / 2);
    sel.removeAllRanges();
  } else {
    b = pagePoint(e);
  }
  if (!b) return;
  await pageTextsOf(front);
  const pos = offsetAt(b);
  const start = a && offsetAt(a);
  if (pos) post('caret', { pos, mark: start ?? undefined, click: true });
});

// Where the caret starts: the first line wholly in view.
async function caretStart() {
  if (!front.doc) return;
  const pages = await pageTextsOf(front);
  const c = front.container;
  const v = front.viewer;
  for (const { id } of v._getVisiblePages().views) {
    const entry = pages[id - 1];
    const view = v.getPageView(id - 1);
    if (!entry || !view) continue;
    const f = frameOf(view);
    for (const { start, item } of entry.items) {
      if (!item.str.trim()) continue;
      const [x0, , , y1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
      const top = y1 - item.transform[5] - (item.height || 10) - f.dy;
      const y = view.div.offsetTop + (top / f.height) * view.div.clientHeight;
      if (y >= c.scrollTop) {
        post('caret', { pos: { page: id, offset: charCount(entry.text, start) }, start: true });
        return;
      }
    }
  }
  post('caret', { pos: { page: v.currentPageNumber, offset: 0 }, start: true });
}


// --- Highlights and notes ------------------------------------------------------

// A highlight is made from a stretch of the text (the region in caret mode)
// and may carry a note.  Until the file is saved it is kept in the
// document's annotation storage, where pdf.js writes it into the PDF when
// asked for the bytes, and drawn over the page; after, the PDF draws it.
// Removing an annotation the file already has is kept there the same way.

const EDITOR = 'pdfjs_internal_editor_vellum';
const HIGHLIGHT = pdfjsLib.AnnotationEditorType.HIGHLIGHT;
let pending = [];     // [{key, page, boxes, value, text}] new, not yet saved
let removed = [];     // [{key, id, page}] the file's, to go when saved
let annotationSerial = 0;
let annotationsSaved = false;   // the file is being rewritten with them

function storageOf(stage) {
  return stage.doc?.annotationStorage;
}

// Lines of BOXES (SyncTeX's terms) made one box each, so a highlight's
// outline has no overlaps for the even-odd fill to leave empty.
function mergeLines(boxes) {
  const lines = [];
  for (const b of boxes) {
    const line = lines.find((l) => Math.abs(l.v - b.v) < 0.5 * Math.min(l.H, b.H));
    if (line) {
      const left = Math.min(line.h, b.h), right = Math.max(line.h + line.W, b.h + b.W);
      line.h = left; line.W = right - left; line.H = Math.max(line.H, b.H);
    } else lines.push({ ...b });
  }
  return lines;
}

// The annotation value pdf.js saves for a highlight over BOXES on PAGE.
function highlightValue(page, boxes, color, note) {
  const view = front.viewer.getPageView(page - 1);
  const [fx0, , , fy1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
  const quadPoints = [], outlines = [];
  let rect = null;
  for (const b of boxes) {
    const x0 = fx0 + b.h, x1 = x0 + b.W, y0 = fy1 - b.v, y1 = y0 + b.H;
    quadPoints.push(x0, y1, x1, y1, x0, y0, x1, y0);
    outlines.push([x0, y0, x0, y1, x1, y1, x1, y0]);
    rect = rect ? [Math.min(rect[0], x0), Math.min(rect[1], y0), Math.max(rect[2], x1), Math.max(rect[3], y1)]
      : [x0, y0, x1, y1];
  }
  const value = {
    annotationType: HIGHLIGHT, pageIndex: page - 1, color, opacity: 1, thickness: 12,
    quadPoints: new Float32Array(quadPoints), outlines, rect, rotation: 0,
    structTreeParentId: null, user: userName, date: new Date(),
  };
  if (note) value.popup = popupFor(rect, note);
  return value;
}

// A note's popup, beside the highlight's right edge; readers want a box.
function popupFor(rect, note) {
  return { contents: note, deleted: false,
           rect: [rect[2] + 4, rect[3] - 60, rect[2] + 184, rect[3]] };
}

let userName = '';

// Highlight from FROM to TO ({page, offset} each, Emacs's count), with a
// NOTE if given: one highlight to a page.
async function highlight(from, to, color, note) {
  if (!front.doc) return;
  const pages = await pageTextsOf(front);
  const [a, b] = caretBefore(to, from) ? [to, from] : [from, to];
  for (let page = a.page; page <= b.page; page++) {
    const entry = pages[page - 1];
    const view = front.viewer.getPageView(page - 1);
    if (!entry || !view) continue;
    const start = page === a.page ? unitIndex(entry.text, a.offset) : 0;
    const end = page === b.page ? unitIndex(entry.text, b.offset) : entry.text.length;
    const boxes = mergeLines(textBoxes(page, entry, view, start, end));
    if (!boxes.length) continue;
    const key = `${EDITOR}_${++annotationSerial}`;
    const value = highlightValue(page, boxes, color, page === a.page ? note : null);
    storageOf(front).setValue(key, value);
    pending.push({ key, page, boxes, value, text: entry.text.slice(start, end) });
  }
  drawAnnotations();
  reportUnsaved();
}

function reportUnsaved() {
  post('unsaved', { count: pending.length + removed.length });
}

// The covered text of an annotation the file has: the items under its quads.
function coveredText(entry, view, quads) {
  if (!entry || !quads) return '';
  const [fx0, , , fy1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
  const rects = [];
  for (let i = 0; i + 7 < quads.length; i += 8) {
    const xs = [quads[i], quads[i + 2], quads[i + 4], quads[i + 6]];
    const ys = [quads[i + 1], quads[i + 3], quads[i + 5], quads[i + 7]];
    rects.push([Math.min(...xs), Math.min(...ys), Math.max(...xs), Math.max(...ys)]);
  }
  let out = '';
  for (const { item } of entry.items) {
    if (!item.str) continue;
    const [, , , , x, y] = item.transform;
    const height = item.height || 10;
    const n = item.str.length;
    let piece = '';
    for (let k = 0; k < n; k++) {
      const cx = x + ((k + 0.5) / n) * item.width, cy = y + 0.35 * height;
      if (rects.some((r) => cx >= r[0] && cx <= r[2] && cy >= r[1] && cy <= r[3])) piece += item.str[k];
    }
    if (piece) out += (out && !out.endsWith(' ') ? ' ' : '') + piece;
  }
  return out.trim();
}

const KINDS = new Set(['Highlight', 'Underline', 'StrikeOut', 'Squiggly', 'Text', 'FreeText', 'Ink', 'Square', 'Circle']);

// Every annotation, the file's and the new, for Emacs to list.
async function annotations() {
  if (!front.doc) return;
  const pages = await pageTextsOf(front);
  const list = [];
  for (let n = 1; n <= front.doc.numPages; n++) {
    const pdfPage = await front.doc.getPage(n);
    const view = front.viewer.getPageView(n - 1);
    for (const a of await annotationsOf(pdfPage)) {
      if (!KINDS.has(a.subtype)) continue;
      list.push({
        id: a.id, page: n, kind: a.subtype,
        text: coveredText(pages[n - 1], view, a.quadPoints),
        note: a.contentsObj?.str || '',
        removed: removed.some((r) => r.id === a.id),
        top: a.rect ? (fullBox(pdfPage)[3] - a.rect[3]) : 0,
      });
    }
    for (const p of pending.filter((x) => x.page === n)) {
      list.push({ id: p.key, page: n, kind: 'Highlight', text: p.text.replace(/\s+/g, ' ').trim(),
                  note: p.value.popup?.contents || '', unsaved: true, top: p.boxes[0].v - p.boxes[0].H });
    }
  }
  list.sort((a, b) => a.page - b.page || a.top - b.top);
  post('annotations', { items: list });
}

// Take away the annotation ID: a new one is forgotten, one the file has is
// marked to go when the file is saved.
async function annotationRemove(id) {
  const i = pending.findIndex((p) => p.key === id);
  if (i >= 0) {
    storageOf(front).remove(id);
    pending.splice(i, 1);
  } else if (!removed.some((r) => r.id === id)) {
    for (let n = 1; n <= front.doc.numPages; n++) {
      const a = (await annotationsOf(await front.doc.getPage(n))).find((x) => x.id === id);
      if (!a) continue;
      const key = `${EDITOR}_${++annotationSerial}`;
      storageOf(front).setValue(key, { id, deleted: true, pageIndex: n - 1, popupRef: a.popupRef ?? null });
      removed.push({ key, id, page: n, rect: a.rect });
      break;
    }
  }
  drawAnnotations();
  reportUnsaved();
}

// Give the new highlight ID the note NOTE.  One the file has is taken away
// and made again, with its place and colour, carrying the note.
async function annotationNote(id, note) {
  const p = pending.find((x) => x.key === id);
  if (p) {
    if (note) p.value.popup = popupFor(p.value.rect, note);
    else delete p.value.popup;
    storageOf(front).setValue(p.key, { ...p.value });
  } else {
    for (let n = 1; n <= front.doc.numPages; n++) {
      const pdfPage = await front.doc.getPage(n);
      const a = (await annotationsOf(pdfPage)).find((x) => x.id === id);
      if (!a) continue;
      if (a.subtype !== 'Highlight' || !a.quadPoints) {
        post('error', { message: 'Only a highlight takes a note here' });
        return;
      }
      await annotationRemove(id);
      const [fx0, , , fy1] = fullBox(pdfPage);
      const boxes = [];
      for (let i = 0; i + 7 < a.quadPoints.length; i += 8) {
        const q = a.quadPoints;
        const x0 = Math.min(q[i], q[i + 4]), x1 = Math.max(q[i + 2], q[i + 6]);
        const y0 = Math.min(q[i + 5], q[i + 7]), y1 = Math.max(q[i + 1], q[i + 3]);
        boxes.push({ page: n, h: x0 - fx0, v: fy1 - y0, W: x1 - x0, H: y1 - y0 });
      }
      const color = a.color ? Array.from(a.color) : [255, 235, 59];
      const key = `${EDITOR}_${++annotationSerial}`;
      const value = highlightValue(n, boxes, color, note);
      storageOf(front).setValue(key, value);
      const pages = await pageTextsOf(front);
      pending.push({ key, page: n, boxes, value,
                     text: coveredText(pages[n - 1], front.viewer.getPageView(n - 1), a.quadPoints) });
      break;
    }
  }
  drawAnnotations();
  reportUnsaved();
}

// Show the annotation ID: bring it into view and flash it.
async function annotationShow(id) {
  const p = pending.find((x) => x.key === id);
  if (p) { remember(); sync(p.boxes, false); return; }
  for (let n = 1; n <= front.doc.numPages; n++) {
    const pdfPage = await front.doc.getPage(n);
    const a = (await annotationsOf(pdfPage)).find((x) => x.id === id);
    if (!a?.rect) continue;
    const [fx0, , , fy1] = fullBox(pdfPage);
    const [x0, y0, x1, y1] = a.rect;
    remember();
    sync([{ page: n, h: x0 - fx0, v: fy1 - y0, W: x1 - x0, H: y1 - y0 }], false);
    return;
  }
}

// New highlights over their pages, and a mark on those to be taken away;
// drawn again whenever a page is.
function drawAnnotations() {
  for (const old of document.querySelectorAll('.pending-highlight, .pending-removal')) old.remove();
  const v = front.viewer;
  if (!v.pagesCount) return;
  for (const p of pending) {
    const view = v.getPageView(p.page - 1);
    if (!view) continue;
    const [r, g, b] = p.value.color;
    for (const box of p.boxes) {
      const band = document.createElement('div');
      band.className = 'pending-highlight';
      band.style.background = `rgb(${r}, ${g}, ${b})`;
      if (p.value.popup?.contents) band.title = p.value.popup.contents;
      placeBox(band, view, box);
      view.div.append(band);
    }
  }
  for (const r of removed) {
    const view = v.getPageView(r.page - 1);
    if (!view || !r.rect) continue;
    const [fx0, , , fy1] = fullBox(view.pdfPage) ?? view.viewport.viewBox;
    const [x0, y0, x1, y1] = r.rect;
    const mark = document.createElement('div');
    mark.className = 'pending-removal';
    placeBox(mark, view, { h: x0 - fx0, v: fy1 - y0, W: x1 - x0, H: y1 - y0 });
    view.div.append(mark);
  }
}

for (const stage of [front, back]) {
  stage.bus.on('pagerendered', () => {
    if (stage === front && (pending.length || removed.length)) drawAnnotations();
  });
}

// The PDF with its annotations as they now are, for Emacs to write.
async function saveBytes() {
  if (!front.doc) return;
  try {
    const bytes = await front.doc.saveDocument();
    let binary = '';
    for (let i = 0; i < bytes.length; i += 0x8000) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    }
    annotationsSaved = true;
    post('saved', { data: btoa(binary) });
  } catch (error) {
    post('saved', { error: String(error.message ?? error) });
  }
}

function setUser(name) { userName = name || ''; }


// --- Thumbnails ------------------------------------------------------------------

// A column of the pages, small, beside the document.  It opens at once:
// each page is a box of the right shape, drawn only when it scrolls into
// sight.  A page the document has already painted is drawn by shrinking
// that painting; any other is rendered small.  After a rebuild the old
// pictures stay until the new ones are ready.

const strip = document.getElementById('thumbs');
const THUMB = 116;            // CSS pixels across
let thumbsOn = false;
let thumbCells = [];          // [{div, page, drawn: doc|null}]
let thumbQueue = [];
let thumbBusy = false;
const thumbSeen = new IntersectionObserver((entries) => {
  for (const e of entries) {
    const cell = thumbCells[Number(e.target.dataset.page) - 1];
    if (!cell) continue;
    cell.visible = e.isIntersecting;
    if (e.isIntersecting && cell.drawn !== front.doc) wantThumb(cell);
  }
}, { root: strip, rootMargin: '400px 0px' });

function thumbnails(on) {
  thumbsOn = !!on;
  document.body.classList.toggle('thumbs-on', thumbsOn);
  refit(true, false);
  if (thumbsOn) buildThumbs();
  reportPlace();
}

// Boxes for the pages of the document in front, keeping the pictures of
// any that were there before.
function buildThumbs() {
  if (!thumbsOn || !front.doc) return;
  const v = front.viewer;
  const count = v.pagesCount;
  if (thumbCells.length > count) {
    for (const cell of thumbCells.splice(count)) { thumbSeen.unobserve(cell.div); cell.div.remove(); }
  }
  for (let n = 1; n <= count; n++) {
    let cell = thumbCells[n - 1];
    if (!cell) {
      const div = document.createElement('div');
      div.className = 'thumb';
      div.dataset.page = String(n);
      const label = document.createElement('span');
      label.textContent = String(n);
      div.append(label);
      div.addEventListener('click', () => page(n));
      strip.append(div);
      cell = { div, page: n, drawn: null, visible: false };
      thumbCells.push(cell);
      thumbSeen.observe(div);
    }
    const vp = v.getPageView(n - 1)?.viewport;
    if (vp) cell.div.style.height = `${Math.round((THUMB * vp.height) / vp.width)}px`;
    if (cell.drawn && cell.drawn !== front.doc && cell.visible) wantThumb(cell);
  }
  markCurrentThumb(true);
}

function wantThumb(cell) {
  if (!thumbQueue.includes(cell)) thumbQueue.push(cell);
  drainThumbs();
}

// Many at a time: pdf.js paints a page a frame at a time, so drawn one
// after another each costs a frame; drawn together they share them.
const THUMBS_AT_ONCE = 8;
let thumbActive = 0;
function drainThumbs() {
  while (thumbActive < THUMBS_AT_ONCE && thumbQueue.length && thumbsOn) {
    // The ones in sight first.
    const i = Math.max(0, thumbQueue.findIndex((c) => c.visible));
    const [cell] = thumbQueue.splice(i, 1);
    const doc = front.doc;
    if (!doc || cell.drawn === doc || cell.busy || cell.page > doc.numPages) continue;
    thumbActive++;
    cell.busy = true;
    drawThumb(doc, cell.page).then((canvas) => {
      if (canvas && doc === front.doc) {
        cell.div.querySelector('canvas')?.remove();
        cell.div.prepend(canvas);
        cell.drawn = doc;
      }
    }).finally(() => {
      cell.busy = false;
      thumbActive--;
      if (thumbQueue.length) drainThumbs();
      else fillThumbsSoon();
    });
  }
}

// With nothing in sight left to draw, the rest are drawn quietly, nearest
// the page in view first, so a jump down the column finds them ready.  The
// document's own painting goes first: while it paints, this waits.
let fillTimer = null;
function fillThumbsSoon(delay = 4) {
  if (fillTimer || !thumbsOn) return;
  fillTimer = setTimeout(() => {
    fillTimer = null;
    if (!thumbsOn || !front.doc || thumbQueue.length || thumbActive) return;
    if (front.viewer._pages?.some((p) => p.renderingState === 1)) { fillThumbsSoon(50); return; }
    const here = front.viewer.currentPageNumber;
    const left = thumbCells.filter((c) => c.drawn !== front.doc && !c.busy)
      .sort((a, b) => Math.abs(a.page - here) - Math.abs(b.page - here));
    for (const cell of left.slice(0, THUMBS_AT_ONCE)) wantThumb(cell);
  }, delay);
}

async function drawThumb(doc, n) {
  const ratio = devicePixelRatio || 1;
  const canvas = document.createElement('canvas');
  const view = front.viewer.getPageView(n - 1);
  // Shrinking the page the document painted costs next to nothing.
  if (view?.renderingState === 3 && view.canvas?.width && front.doc === doc) {
    canvas.width = Math.round(THUMB * ratio);
    canvas.height = Math.round((canvas.width * view.canvas.height) / view.canvas.width);
    const ctx = canvas.getContext('2d');
    ctx.imageSmoothingQuality = 'high';
    ctx.drawImage(view.canvas, 0, 0, canvas.width, canvas.height);
    return canvas;
  }
  try {
    const pdfPage = await doc.getPage(n);
    const base = pdfPage.getViewport({ scale: 1 });
    const viewport = pdfPage.getViewport({ scale: (THUMB * ratio) / base.width });
    canvas.width = Math.round(viewport.width);
    canvas.height = Math.round(viewport.height);
    const ctx = canvas.getContext('2d');
    ctx.fillStyle = '#ffffff';
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    await pdfPage.render({ canvasContext: ctx, viewport }).promise;
    return canvas;
  } catch {
    return null;
  }
}

// The page being read is marked, and kept in sight in the column.
function markCurrentThumb(center = false) {
  if (!thumbsOn) return;
  const n = front.place?.current ?? front.viewer.currentPageNumber;
  for (const cell of thumbCells) cell.div.classList.toggle('current', cell.page === n);
  const cell = thumbCells[n - 1];
  if (!cell) return;
  const r = cell.div.getBoundingClientRect(), box = strip.getBoundingClientRect();
  if (center || r.top < box.top || r.bottom > box.bottom) {
    strip.scrollTop += r.top - box.top - (strip.clientHeight - r.height) / 2;
  }
}

for (const stage of [front, back]) {
  stage.bus.on('pagechanging', () => { if (stage === front) markCurrentThumb(); });
  // A page the document has just painted makes its picture at once.
  stage.bus.on('pagerendered', (e) => {
    if (stage !== front || !thumbsOn) return;
    const cell = thumbCells[e.pageNumber - 1];
    if (cell && cell.drawn !== front.doc) wantThumb(cell);
  });
}


// --- Previews ------------------------------------------------------------------

// A link within the PDF shows where it leads while the pointer rests on it:
// the target page drawn into a card from a little above the destination,
// so "Figure 3" or "[12]" can be checked without leaving the page.

const card = document.getElementById('preview');
let previewFor = null;     // the link section the card is for (or is coming for)
let previewTimer = null;
let previewTask = null;

const annotationCache = new WeakMap();
function annotationsOf(pdfPage) {
  let found = annotationCache.get(pdfPage);
  if (!found) {
    found = pdfPage.getAnnotations().catch(() => []);
    annotationCache.set(pdfPage, found);
  }
  return found;
}

// The destination of the link SECTION, as a page number and the height on
// that page (in PDF units, from the bottom) it points at, if it says.
async function linkTarget(section) {
  const pageDiv = section.closest('.page');
  const doc = front.doc;
  if (!pageDiv || !doc) return null;
  const view = front.viewer.getPageView(Number(pageDiv.dataset.pageNumber) - 1);
  if (!view?.pdfPage) return null;
  const id = section.dataset.annotationId;
  const annotation = (await annotationsOf(view.pdfPage)).find((a) => a.id === id);
  if (!annotation?.dest) return null;
  const dest = typeof annotation.dest === 'string'
    ? await doc.getDestination(annotation.dest) : annotation.dest;
  if (!Array.isArray(dest)) return null;
  const index = typeof dest[0] === 'object' && dest[0] !== null
    ? await doc.getPageIndex(dest[0]) : dest[0];
  if (!Number.isInteger(index)) return null;
  const top = { XYZ: dest[3], FitH: dest[2], FitBH: dest[2], FitR: dest[5] }[dest[1]?.name];
  return { page: index + 1, top: typeof top === 'number' ? top : null };
}

// Whether the first line under the height TOP of PDFPAGE is a caption.
async function startsCaption(pdfPage, top) {
  const content = await pdfPage.getTextContent().catch(() => null);
  let first = null;
  for (const item of content?.items ?? []) {
    const y = item.transform?.[5];
    if (!item.str?.trim() || y == null || y > top || y < top - 40) continue;
    if (!first || y > first.y + 1 || (Math.abs(y - first.y) <= 1 && item.transform[4] < first.x)) {
      first = { y, x: item.transform[4], str: item.str };
    }
  }
  return !!first && /^\s*(Figure|Fig\.|Table|Tab\.|Listing|Algorithm|Abbildung|Tabelle)\b/i.test(first.str);
}

function hidePreview() {
  clearTimeout(previewTimer);
  previewTimer = null;
  previewFor = null;
  previewTask?.cancel();
  previewTask = null;
  card.classList.remove('shown');
}

async function showPreview(section) {
  const target = await linkTarget(section).catch(() => null);
  if (previewFor !== section || !target) return;
  const doc = front.doc;
  const pdfPage = await doc.getPage(target.page);
  if (previewFor !== section) return;

  // As wide as the page would be at the current zoom, within the window.
  const c = front.container;
  const base = pdfPage.getViewport({ scale: 1 });
  const width = Math.min(base.width * front.viewer.currentScale, c.clientWidth * 0.92, 900);
  const scale = width / base.width;
  const height = Math.min(Math.round(c.clientHeight * 0.4), 360, base.height * scale);
  const ratio = devicePixelRatio || 1;
  const viewport = pdfPage.getViewport({ scale: scale * ratio });
  let from = 0;
  if (target.top != null) {
    const [, y] = viewport.convertToViewportPoint(0, target.top);
    // A float's anchor is at its caption unless hypcap moved it to the top:
    // when a caption follows the anchor, the float is above it.
    const above = await startsCaption(pdfPage, target.top);
    if (previewFor !== section) return;
    const lead = above ? height * ratio * 0.8 : 24 * ratio;
    from = Math.max(0, Math.min(y - lead, viewport.height - height * ratio));
  }

  const canvas = document.createElement('canvas');
  canvas.width = Math.round(width * ratio);
  canvas.height = Math.round(height * ratio);
  canvas.style.width = `${width}px`;
  canvas.style.height = `${height}px`;
  previewTask?.cancel();
  previewTask = pdfPage.render({
    canvasContext: canvas.getContext('2d'),
    viewport,
    transform: [1, 0, 0, 1, 0, -from],
    annotationMode: pdfjsLib.AnnotationMode.ENABLE,
  });
  try {
    await previewTask.promise;
  } catch {
    return;    // cancelled: the pointer moved on
  }
  if (previewFor !== section) return;
  previewTask = null;

  card.replaceChildren(canvas);
  // Below the link if it fits there, else above; never off the window.
  const link = section.getBoundingClientRect();
  const gap = 6;
  const below = link.bottom + gap + height <= innerHeight || link.top < innerHeight / 2;
  const top = below ? Math.min(link.bottom + gap, innerHeight - height - 2)
    : Math.max(2, link.top - gap - height);
  const left = Math.max(2, Math.min(link.left + link.width / 2 - width / 2, innerWidth - width - 2));
  card.style.left = `${left}px`;
  card.style.top = `${top}px`;
  card.classList.add('shown');
}

document.addEventListener('mouseover', (e) => {
  const section = e.target.closest?.('.linkAnnotation');
  if (section === previewFor) return;
  hidePreview();
  if (!section || !section.querySelector('a[href^="#"]')) return;
  previewFor = section;
  previewTimer = setTimeout(() => showPreview(section), 300);
});
document.addEventListener('mousedown', hidePreview, true);
document.addEventListener('scroll', hidePreview, { capture: true, passive: true });
document.addEventListener('wheel', hidePreview, { passive: true });
document.addEventListener('gesturestart', hidePreview);
document.addEventListener('mouseleave', hidePreview);


// --- Following links by keyboard -------------------------------------------------

// Each link in view gets a label drawn over it; Emacs reads the label from
// the keyboard and says which to follow.  A web address goes back to Emacs
// to open: the viewer never sends the browser anywhere itself.

let hinted = [];   // [{label, anchor, badge}]

// As many single letters as can be had, then pairs, and so on; no label
// begins another.
function labels(count, alphabet) {
  const out = [''];
  let used = 0;
  while (out.length - used < count || out.length === 1) {
    const stem = out[used++];
    for (const ch of alphabet) out.push(stem + ch);
  }
  return out.slice(used, used + count);
}

function hints(alphabet) {
  hintsClear();
  const c = front.container.getBoundingClientRect();
  const found = [];
  for (const anchor of front.container.querySelectorAll('.linkAnnotation > a[href]')) {
    const r = anchor.getBoundingClientRect();
    if (!r.width || r.bottom < c.top || r.top > c.bottom || r.right < c.left || r.left > c.right) continue;
    const href = anchor.getAttribute('href');
    const url = href.startsWith('#') ? null : anchor.href;
    if (url && !/^(https?|mailto):/i.test(url)) continue;
    found.push({ anchor, url, top: r.top, left: r.left });
  }
  found.sort((a, b) => (Math.abs(a.top - b.top) > 4 ? a.top - b.top : a.left - b.left));
  const names = labels(found.length, alphabet || 'asdfghjkl');
  hinted = found.map((link, i) => {
    const badge = document.createElement('div');
    badge.className = 'hint';
    badge.textContent = names[i];
    const section = link.anchor.parentElement;
    badge.style.left = section.style.left;
    badge.style.top = section.style.top;
    section.parentElement.append(badge);
    return { label: names[i], anchor: link.anchor, badge, url: link.url };
  });
  post('hints', { links: hinted.map(({ label, url }) => ({ label, url })) });
}

// Show only the labels that start with PREFIX, the typed part set apart.
function hintsFilter(prefix) {
  for (const h of hinted) {
    const on = h.label.startsWith(prefix);
    h.badge.hidden = !on;
    if (on) {
      const typed = document.createElement('span');
      typed.className = 'typed';
      typed.textContent = prefix;
      h.badge.replaceChildren(typed, h.label.slice(prefix.length));
    }
  }
}

function hintsClear() {
  for (const h of hinted) h.badge.remove();
  hinted = [];
}

function hintFollow(label) {
  const h = hinted.find((x) => x.label === label);
  hintsClear();
  if (h && !h.url) h.anchor.click();
}


// --- Paper ---------------------------------------------------------------------

function theme(colours) {
  const style = document.documentElement.style;
  for (const [name, value] of Object.entries(colours)) style.setProperty(`--${name}`, value);
}

// Pages in the dark: white paper turns the theme's background and black ink
// its foreground, while colours keep their hue (an inversion of lightness,
// then a half turn of hue to undo the inversion's). One linear map, so one
// colour matrix, which the stylesheet lays over every painted page.
function hexRGB(hex) {
  const n = parseInt(hex.slice(1), 16);
  return [(n >> 16) & 255, (n >> 8) & 255, n & 255].map((c) => c / 255);
}

function dark(colours) {
  document.body.classList.toggle('dark', !!colours);
  if (!colours) return;
  const paper = hexRGB(colours.paper), ink = hexRGB(colours.ink);
  // The CSS hue-rotate(180deg) matrix: cos = -1, sin = 0.
  const H = [[-0.574, 1.430, 0.144], [0.426, 0.430, 0.144], [0.426, 1.430, -0.856]];
  // out = ink - (ink - paper) * H * in: white goes to paper, black to ink.
  const rows = [0, 1, 2].map((c) => {
    const k = ink[c] - paper[c];
    return [...H[c].map((h) => -k * h), 0, ink[c]];
  });
  rows.push([0, 0, 0, 1, 0]);
  document.getElementById('dark-matrix').setAttribute(
    'values', rows.map((r) => r.map((x) => x.toFixed(4)).join(' ')).join('  '));
}

window.vellum = {
  load, scroll, page, edge, history, zoom, goto, sync, find, findClose, outline, selection, theme, dark,
  hints, hintsFilter, hintsClear, hintFollow, pageTexts, mark, trim, spreads,
  caret, caretStart,
  highlight, annotations, annotationRemove, annotationNote, annotationShow, saveBytes, setUser,
  thumbnails,
  place: (p) => { front.place = p; reportPlace(); },
  // A place kept in a bookmark or a register: a jump, at the zoom of now.
  jump: (p) => { remember(); front.place = { ...p, scale: null }; reportPlace(); },
};

post('ready');
