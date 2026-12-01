#!/usr/bin/env node
// Writes fixtures/renderer_parity.json: what the float JS renderer (art/render-archive.mjs) draws, as sha256 hashes
// that the on-chain ArchiveRenderer must reproduce (test/ArchiveRenderer.t.sol).
//
//   cd contracts && node tools/gen-renderer-parity.mjs            # ART=<path to render-archive.mjs> to override
//
// Per seed 1–512: the palette, all five 12×12 covers, the collection at 1–5 volumes, every file 0–99 (R + pixels), and
// the composed archive at 1, 2, 20, 21, 41, 61, 76, 81 and 100 files. Plus full-SVG hashes for sample pieces, in the
// renderer's own SVG format (integer pixel units, one path of runs per colour), built here from the JS pixels.
// SVG=<dir> also writes those sample SVGs to <dir>.
import { createHash } from 'node:crypto';
import { mkdirSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const ART = process.env.ART ? pathToFileURL(process.env.ART).href : new URL('../../art/render-archive.mjs', import.meta.url).href;
const { archive } = await import(ART);

const ALL = ['#E4452F', '#2A4FD6', '#F2B92E', '#1D8F63', '#E07BA6', '#7A56C9'];
const FILES = [1, 2, 20, 21, 41, 61, 76, 81, 100];
const ROMAN = ['I', 'II', 'III', 'IV', 'V'];
const sha = (b) => '0x' + createHash('sha256').update(Buffer.from(b)).digest('hex');
const at = (seed, F) => archive(seed, (F - 1) * 25); // F = 1 + ⌊bps / 25⌋

// ───── pixel parity ─────
const out = { palette: [], covers: [], collections: [], files: [], renders: [], fileCounts: FILES };
for (let seed = 1; seed <= 512; seed++) {
  const A = at(seed, 100);
  const pal = A.colors.slice(2).map((c) => ALL.indexOf(c));
  out.palette.push(pal[0] | (pal[1] << 8) | (pal[2] << 16));
  out.covers.push(sha(A.covers.flatMap((c) => c.px)));
  out.collections.push(sha([1, 2, 3, 4, 5].flatMap((b) => at(seed, 20 * b).collection.px)));
  out.files.push(sha([...Array(100).keys()].flatMap((i) => { const f = A.file(i); return [f.R, ...f.px]; })));
  for (const F of FILES) {
    const B = at(seed, F);
    const bytes = [...pal, B.F, B.bound, ...B.covers.flatMap((c) => c.px), ...(B.collection ? B.collection.px : []), ...B.open.flatMap((f) => [f.R, ...f.px])];
    out.renders.push(sha(bytes));
  }
}

// ───── the renderer's SVG format, from the JS pixels ─────
const MONO = `font-family="'JetBrains Mono', 'DejaVu Sans Mono', monospace"`;
const text = (x, y) => `<text x="${x}" y="${y}" ${MONO} font-size="`;
function img(px, R, X, Y, S, sw, colors) {
  let s = `<svg x="${X}" y="${Y}" width="${S}" height="${S}" viewBox="0 0 ${R} ${R}" shape-rendering="crispEdges"><rect width="${R}" height="${R}" fill="#F7F5EF"/>`;
  for (let c = 1; c < 5; c++) {
    let d = '';
    for (let y = 0; y < R; y++) {
      let x = 0;
      while (x < R) {
        if (px[y * R + x] !== c) { x++; continue; }
        const x0 = x;
        while (x < R && px[y * R + x] === c) x++;
        d += `M${x0} ${y}h${x - x0}v1h-${x - x0}z`;
      }
    }
    if (d) s += `<path fill="${colors[c]}" d="${d}"/>`;
  }
  return s + `</svg><rect x="${X}" y="${Y}" width="${S}" height="${S}" fill="none" stroke="#111111" stroke-width="${sw}"/>`;
}
const dash = (X, Y, S, thin) => thin
  ? `<rect x="${X}.75" y="${Y}.75" width="${S - 2}.5" height="${S - 2}.5" fill="none" stroke="#B9B6AC" stroke-width="1.5" stroke-dasharray="6 5"/>`
  : `<rect x="${X + 1}" y="${Y + 1}" width="${S - 2}" height="${S - 2}" fill="none" stroke="#B9B6AC" stroke-width="2" stroke-dasharray="6 5"/>`;

export function svgInt(seed, F, bps) {
  const A = F > 0 ? at(seed, Math.min(F, 100)) : null;
  F = A ? A.F : 0;
  const bound = A ? A.bound : 0;
  let s = `<svg xmlns="http://www.w3.org/2000/svg" width="1080" height="1080" viewBox="0 0 1080 1080"><rect width="1080" height="1080" fill="#FAFAF7"/>`;
  s += text(56, 76) + `14" letter-spacing="4" fill="#111111">ARCHIVE</text>`;
  s += text(1024, 76) + `14" letter-spacing="4" fill="#111111" text-anchor="end">N° ${String(seed).padStart(3, '0')}</text>`;
  s += bound ? img(A.collection.px, A.collection.R, 56, 112, 600, '3', A.colors) : dash(56, 112, 600, false);
  for (let v = 0; v < 5; v++) {
    const x = 696 + (v % 2) * 180, y = 112 + Math.floor(v / 2) * 196;
    s += v < bound ? img(A.covers[v].px, 12, x, y, 148, '2', A.colors) : dash(x, y, 148, false);
    s += text(x, y + 166) + (v < bound ? `11" fill="#111111">VOL. ` : `11" fill="#8A877E">VOL. `) + ROMAN[v];
    s += (v < bound ? ' · 20 FILES' : v === bound && F < 100 && F !== 0 ? ' · OPEN' : '') + '</text>';
  }
  const open = A ? A.open : [];
  for (let k = 0; k < 20; k++) {
    const x = 56 + k * 48;
    s += k < open.length ? img(open[k].px, open[k].R, x, 752, 40, '1.5', A.colors) : dash(x, 752, 40, true);
  }
  s += `<line x1="56" y1="958" x2="1024" y2="958" stroke="#111111" stroke-width="2"/>`;
  s += text(56, 988) + `13" letter-spacing="1" fill="#111111">+${(bps / 100).toFixed(2)}% EARNED</text>`;
  s += text(330, 988) + `13" letter-spacing="1" fill="#111111">${F} ${F === 1 ? 'FILE' : 'FILES'} · ${bound} OF 5 VOLUMES</text>`;
  const label = F === 0 ? 'EMPTY' : F < 100 ? `VOL. ${ROMAN[bound]} OPEN · ${open.length}/20` : 'SEALED';
  s += text(690, 988) + `13" letter-spacing="1" fill="#111111">${label}</text>`;
  s += text(1024, 988) + `13" letter-spacing="1" fill="#111111" text-anchor="end">OWNER SEALED</text></svg>`;
  return s;
}

const CASES = [];
for (const seed of [1, 3, 58, 101, 256, 512]) for (const F of [0, 1, 20, 21, 76, 99, 100]) CASES.push([seed, F, F === 0 ? 0 : (F - 1) * 25]);
CASES.push([58, 150, 3000], [7, 41, 1003]);
out.svgSeeds = CASES.map((c) => c[0]);
out.svgFiles = CASES.map((c) => c[1]);
out.svgBps = CASES.map((c) => c[2]);
out.svgHashes = CASES.map(([seed, F, bps]) => sha(Buffer.from(svgInt(seed, F, bps), 'utf8')));
if (process.env.SVG) {
  mkdirSync(process.env.SVG, { recursive: true });
  for (const [seed, F, bps] of CASES) writeFileSync(`${process.env.SVG}/ref-n${String(seed).padStart(3, '0')}-f${F}.svg`, svgInt(seed, F, bps));
}

mkdirSync('fixtures', { recursive: true });
writeFileSync('fixtures/renderer_parity.json', JSON.stringify(out) + '\n');
console.log(`wrote fixtures/renderer_parity.json: ${out.palette.length} seeds, ${out.renders.length} renders, ${CASES.length} SVGs`);
