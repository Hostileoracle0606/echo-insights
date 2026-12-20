// Saving anchor drafts, the owner's yes/no confirmation page, and recording a batch into anchor.jsonl.
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';

import { recordConfirmations } from './draft.mjs';

const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const readJson = (p) => JSON.parse(readFileSync(p, 'utf8'));

/** Writes items.json (what pages may show), key.json (private; git-ignored) and one page per batch. */
export function saveDrafts({ dir, shown, key, batchSize = 36 }) {
  mkdirSync(dir, { recursive: true });
  const items = shown.map((s, i) => ({ ...s, batch: Math.floor(i / batchSize) + 1 }));
  const text = `${JSON.stringify(items, null, 2)}\n`;
  const version = createHash('sha256').update(text).digest('hex').slice(0, 12);
  writeFileSync(join(dir, 'items.json'), text);
  writeFileSync(join(dir, 'key.json'), `${JSON.stringify({ version, key }, null, 2)}\n`);
  const batches = Math.max(...items.map((i) => i.batch));
  for (let b = 1; b <= batches; b += 1) {
    writeFileSync(join(dir, `confirm-batch${b}.html`), confirmPage({ items: items.filter((i) => i.batch === b), batch: b, version }));
  }
  if (!existsSync(join(dir, 'recorded.json'))) writeFileSync(join(dir, 'recorded.json'), `${JSON.stringify({ version, batches: {} }, null, 2)}\n`);
  return { version, batches };
}

/** A self-contained page: history, question, proposed answer, yes/no, optional note, download. */
export function confirmPage({ items, batch, version }) {
  const cards = items.map((it, n) => `
<section class="card" data-id="${esc(it.id)}">
  <h2>${n + 1}. ${it.kind === 'alias' ? 'Who is meant?' : 'Memory question'}</h2>
  ${it.history.map((s) => `<div class="session"><span class="tag">Session ${s.session}</span>${s.turns.map((t) => `<p>${esc(t)}</p>`).join('')}</div>`).join('')}
  <p class="ask"><strong>Question:</strong> ${esc(it.ask)}</p>
  <p class="answer"><strong>Proposed answer:</strong> ${esc(it.display)}</p>
  <div class="choice">
    <label><input type="radio" name="${esc(it.id)}" value="yes"> Yes, that's right</label>
    <label><input type="radio" name="${esc(it.id)}" value="no"> No</label>
    <input class="note" type="text" placeholder="Why not? (optional)">
  </div>
</section>`).join('');
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Anchor batch ${batch}</title>
<style>
:root{--bg:#fafaf7;--fg:#1d1d1b;--card:#fff;--line:#e3e1da;--muted:#6b6a64;--accent:#2f5d50}
@media (prefers-color-scheme:dark){:root{--bg:#161615;--fg:#ecebe6;--card:#20201e;--line:#34332f;--muted:#a3a19a;--accent:#8fc1ad}}
body{background:var(--bg);color:var(--fg);font:16px/1.5 system-ui,sans-serif;margin:0;padding:16px}
main{max-width:760px;margin:0 auto}.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:16px;margin:12px 0}
.session{border-left:3px solid var(--line);padding-left:10px;margin:8px 0}.session p{margin:4px 0}.tag{font-size:12px;color:var(--muted)}
.answer{color:var(--accent)}.choice{display:flex;gap:16px;flex-wrap:wrap;align-items:center}.note{flex:1;min-width:180px;padding:6px}
footer{position:sticky;bottom:0;background:var(--bg);padding:12px 0;display:flex;gap:12px;align-items:center}
button{padding:10px 16px;border-radius:8px;border:0;background:var(--accent);color:var(--bg);font-weight:600}
</style></head><body><main>
<h1>Anchor batch ${batch}</h1>
<p>For each item: is the proposed answer right, given only what was said? Answer every item, then download. Some answers are deliberately wrong, so read each one.</p>
${cards}
<footer><button id="dl">Download verdicts</button><span id="count"></span></footer>
</main><script>
const ids=[...document.querySelectorAll('.card')].map(c=>c.dataset.id);
const count=()=>{const n=ids.filter(id=>document.querySelector('input[name="'+CSS.escape(id)+'"]:checked')).length;document.getElementById('count').textContent=n+' of '+ids.length+' answered';};
document.addEventListener('change',count);count();
document.getElementById('dl').onclick=()=>{const verdicts={};for(const c of document.querySelectorAll('.card')){const v=c.querySelector('input[type=radio]:checked');if(v)verdicts[c.dataset.id]={verdict:v.value,note:c.querySelector('.note').value};}
if(Object.keys(verdicts).length<ids.length&&!confirm('Some items are unanswered; recording will refuse this file. Download anyway?'))return;
const blob=new Blob([JSON.stringify({batch:${batch},version:${JSON.stringify(version)},verdicts},null,2)],{type:'application/json'});
const a=document.createElement('a');a.href=URL.createObjectURL(blob);a.download='anchor-batch${batch}-verdicts.json';a.click();};
</script></body></html>
`;
}

/** Records one batch's verdicts into the anchor file (once per batch, same drafts version only). */
export function recordBatch({ dir, batch, verdictsPath, anchorPath, now = new Date().toISOString() }) {
  const { version, key } = readJson(join(dir, 'key.json'));
  const file = readJson(verdictsPath);
  if (file.version !== version) throw new Error(`verdicts are for drafts version ${file.version}, current drafts are ${version}`);
  if (file.batch !== batch) throw new Error(`verdicts file is for batch ${file.batch}, not ${batch}`);
  const recordedPath = join(dir, 'recorded.json');
  const recorded = existsSync(recordedPath) ? readJson(recordedPath) : { version, batches: {} };
  if (recorded.batches[batch]?.refused === false) throw new Error(`batch ${batch} is already recorded`);
  const shown = readJson(join(dir, 'items.json')).filter((i) => i.batch === batch);
  const out = recordConfirmations({ shown, key, verdicts: file.verdicts, now });
  if (!out.refused && out.rows.length) {
    const have = existsSync(anchorPath) ? readFileSync(anchorPath, 'utf8') : '';
    const fresh = out.rows.filter((r) => !have.includes(`"id":"${r.id}"`));
    const sep = have && !have.endsWith('\n') ? '\n' : '';
    appendFileSync(anchorPath, sep + fresh.map((r) => JSON.stringify(r)).join('\n') + (fresh.length ? '\n' : ''));
  }
  recorded.batches[batch] = { at: now, refused: out.refused, caught: out.caught, planted: out.plantedTotal, added: out.rows.length, rejected: out.rejected };
  writeFileSync(recordedPath, `${JSON.stringify(recorded, null, 2)}\n`);
  return out;
}
