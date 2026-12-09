// One gate over a synthetic split version:
//   npm run data:check -- --split-dir <dir> --reference <version_dir> [--previous <version_dir>] [--calibration <file>]
// Runs every check built so far (card lineage/depth/label error/upstream, role separation,
// held-out leakage, within-split duplicates, diversity skew and drift, fidelity) and prints one line per check:
//   <check>: <ok|warn|fail|skipped|insufficient|exploratory> — <reason>
// Exits 1 iff any line is `fail`. Failure lines name their check and reason so they can be grepped.
import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, rmSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

import { duplicateReport, heldOutItems, leakageReport, nameCollisions } from './stages/gen/leakage.mjs';
import { SUBJECT_MODELS, checkRoles, effectiveModel, isCalibrated, judgeFor, loadCalibration } from './lib/roles.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
// Gated unless the split is known to be ungated: a missing or unknown split gets the test/val rules (fail closed).
const UNGATED = ['train'];

export const formatLine = (l) => `${l.check}: ${l.status} — ${l.reason}`;
export const exitCode = (lines) => (lines.some((l) => l.status === 'fail') ? 1 : 0);

/** Runs a dataqa module through uv from ml/dataqa (so `dataqa` imports; paths passed in are absolute); `runner(cmd, args)` returns { status, stdout, stderr }. */
export function defaultRunner(cmd, args) {
  const r = spawnSync(cmd, args, { cwd: join(root, 'ml/dataqa'), encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  return { status: r.status ?? 2, stdout: r.stdout ?? '', stderr: r.stderr ?? '' };
}
const dataqa = (module, args) => ['run', 'python', '-m', `dataqa.${module}`, ...args];

const readJson = (p) => (existsSync(p) ? JSON.parse(readFileSync(p, 'utf8')) : null);
const readJsonl = (p) => (existsSync(p) ? readFileSync(p, 'utf8').split('\n').filter((l) => l.trim()).map((l) => JSON.parse(l)) : []);
const line = (check, status, reason) => ({ check, status, reason });
const uniq = (xs) => [...new Set(xs)];

// The alias QA judge (Qwen, Data Designer judge column) is calibrated as kind 'alias' (R16), like the
// primary alias judges; it is told apart by its model, never by a separate 'qa' kind (rowKindFor has none).
const QA_KIND = 'alias';

// --- card: lineage, depth, upstream, label error ---
function cardLines(splitDir, card, run) {
  if (!card) {
    const why = `card did not run: ${(run.stderr || run.stdout || `exit ${run.status}`).trim().split('\n').pop()}`;
    return ['lineage', 'depth', 'upstream', 'label-error'].map((c) => line(c, 'fail', why));
  }
  const violations = (run.stdout ?? '').split('\n').filter((l) => l.startsWith('violation: ')).map((l) => l.slice(11));
  const isLabel = (v) => v === 'unreviewed' || /^label error/.test(v);
  const pick = (re) => violations.filter((v) => !isLabel(v) && re.test(v));
  const depth = pick(/depth/);
  const upstream = pick(/upstream/);
  const lineage = violations.filter((v) => !isLabel(v) && !depth.includes(v) && !upstream.includes(v));
  const out = [
    lineage.length ? line('lineage', 'fail', lineage.join('; ')) : line('lineage', 'ok', `writers ${(card.writers ?? []).map((w) => w.family).join(', ') || 'none'}`),
    depth.length ? line('depth', 'fail', depth.join('; ')) : line('depth', 'ok', `label depth ${card.lineage?.labelDepth ?? '?'}, input depth ${card.lineage?.inputDepth ?? '?'}`),
    upstream.length ? line('upstream', 'fail', upstream.join('; ')) : line('upstream', 'ok', `${(card.upstream ?? []).length} upstream stage(s) with error rates`),
  ];
  if (run.status !== 0 && !violations.length) out[0] = line('lineage', 'fail', `card exited ${run.status} with no violation named`);

  const le = card.labelError ?? { status: 'unreviewed' };
  const gated = !UNGATED.includes(card.summary?.split);
  const bad = gated ? 'fail' : 'warn';
  const n = le.reviewed ?? 0;
  const stats = typeof le.point === 'number' ? ` (${le.point.toFixed(3)} of ${n} reviewed, upper95 ${le.upper95?.toFixed?.(3)})` : '';
  if (le.status === 'pass') out.push(line('label-error', 'ok', `pass${stats}`));
  else if (le.status === 'unreviewed') out.push(line('label-error', bad, `unreviewed: no labels reviewed yet${gated ? '' : ' (not gated on this split)'}`));
  else if (le.status === 'continue') out.push(line('label-error', bad, `continue: review the next batch${stats}`));
  else out.push(line('label-error', bad, `label error ${le.status}${stats}`));
  return out;
}

// --- roles ---
function rolesLine(card, manifest, records, calibration, env) {
  const subjects = SUBJECT_MODELS;
  const families = uniq(records.map((r) => r.writer?.family ?? manifest.writers?.[0]?.family).filter(Boolean));
  if (!families.length) return line('roles', 'fail', 'writer family unknown: no record or manifest names a writer');
  const recorded = card?.judges ?? manifest.judges ?? [];
  const violations = [];
  const overrides = [];
  const judges = [];
  let exploratory = false;
  const check = (writer, model) => {
    let r;
    try { r = checkRoles({ writer, judge: model, subjects, env }); } catch (e) { violations.push(`${writer}: ${e.message}`); return; }
    violations.push(...r.violations.filter(() => !r.ok));
    if (r.override) overrides.push(r.override.reason);
  };
  if (recorded.length) {
    for (const j of recorded) {
      // The judge the build recorded, as recorded: today's JUDGE_MODEL never rewrites a past judge.
      const model = j.model ?? (j.backend ? effectiveModel(j.backend, env) : undefined);
      judges.push(`${model} (${j.role ?? 'judge'})`);
      const calibrated = j.backend
        ? isCalibrated(calibration, { backend: j.backend, model, kind: j.kind ?? 'stage' })
        : isCalibrated(calibration, { model, kind: QA_KIND });
      if (!calibrated) exploratory = true;
      for (const w of j.writerFamily ? [j.writerFamily] : families) check(w, model);
    }
  } else {
    for (const w of families) {
      try {
        const j = judgeFor({ writerFamily: w, kind: 'stage', calibration, env });
        judges.push(`${j.model} (${w} writer)`);
        if (j.exploratory) exploratory = true;
        check(w, j.model);
      } catch (e) { violations.push(`${w}: ${e.message}`); }
    }
  }
  const who = `writers ${families.join(', ')}; judges ${judges.join(', ')}; subjects ${subjects.join(', ')}`;
  if (violations.length) return line('roles', 'fail', `${uniq(violations).join('; ')} (${who})`);
  if (overrides.length) return line('roles', 'warn', `SAME-FAMILY JUDGE OVERRIDE: ${uniq(overrides).join('; ')} (${who})`);
  if (exploratory) return line('roles', 'exploratory', `${who}; judge not calibrated`);
  return line('roles', 'ok', who);
}

function qaLine(card, calibration) {
  const qa = card?.qa;
  if (!qa) return line('qa', 'skipped', 'no second-family QA recorded');
  const model = qa.judge?.model;
  const calibrated = isCalibrated(calibration, { model, kind: QA_KIND });
  const dis = qa.disagreements ?? qa.disagree ?? 0;
  const reason = `${model ?? 'unknown judge'} reviewed ${qa.rows ?? '?'} rows, ${qa.passed ?? '?'} agreed, ${dis} flagged for adjudication`;
  return line('qa', calibrated ? 'ok' : 'exploratory', calibrated ? reason : `${reason}; judge not calibrated`);
}

// --- leakage: recorded at build, and held-out names/text re-checked now ---
function leakageLine(splitDir, manifest, records, layout, opts) {
  const problems = [];
  for (const k of ['leakage', 'heldOutLeakage', 'heldOutNameCollisions']) {
    const v = manifest[k];
    if (Array.isArray(v) && v.length) problems.push(`${v.length} recorded ${k === 'leakage' ? 'cross-split' : k === 'heldOutLeakage' ? 'held-out text' : 'held-out name'} collision(s) in manifest`);
  }
  const heldOut = heldOutItems({ memoryScenariosDir: opts.memoryScenariosDir, anchorPath: opts.anchorPath });
  const named = layout === 'alias'
    ? records.map((r) => ({ id: r.id, names: (r.candidates ?? []).map((c) => c.name) }))
    : records.map((r) => ({ id: r.world?.id, names: (r.world?.finalGraph?.entities ?? []).flatMap((e) => [e.name, ...(e.aliases ?? [])]) }));
  const names = nameCollisions(named, heldOut);
  if (names.length) problems.push(`${names.length} held-out name collision(s): ${uniq(names.map((n) => n.name)).slice(0, 5).join(', ')}`);
  const items = layout === 'alias'
    ? records.map((r) => ({ id: r.id, kind: 'query', text: r.text }))
    : records.flatMap((r) => [
      ...(r.written?.turns ?? []).map((t, i) => ({ id: `${r.world.id}-t${i + 1}`, kind: 'turn', text: t.text })),
      ...(r.written?.queries ?? []).map((q) => ({ id: q.id, kind: 'query', text: q.text })),
    ]);
  const text = leakageReport(items, heldOut);
  if (text.length) problems.push(`${text.length} held-out text collision(s), e.g. ${text[0].testId} vs ${text[0].otherId} (${text[0].reason})`);
  return problems.length ? line('leakage', 'fail', problems.join('; ')) : line('leakage', 'ok', `clean against ${heldOut.length} held-out item(s)`);
}

// --- duplicates: deterministic, within the split (the drift statistics are too weak to catch duplication) ---
export const MAX_DUPLICATE_SHARE = 0.05;
function duplicateLine(manifest, records, layout) {
  const items = layout === 'alias'
    ? records.map((r) => ({ id: r.id, text: r.text ?? '' }))
    : records.flatMap((r) => (r.written?.turns ?? []).map((t, i) => ({ id: `${r.world?.id}-t${i + 1}`, text: t.text ?? '' })));
  const what = layout === 'alias' ? 'case lines' : 'turns';
  if (!items.length) return line('duplicates', 'fail', `no ${what} to check`);
  const d = duplicateReport(items);
  const exact = d.duplicates.filter((x) => x.reason === 'exact').length;
  const reason = `duplicate ${what}: ${d.duplicates.length} of ${d.n} (${(d.share * 100).toFixed(1)}%; ${exact} exact, ${d.duplicates.length - exact} near-duplicate at Jaccard >= 0.8), limit ${MAX_DUPLICATE_SHARE * 100}%`;
  if (d.share > MAX_DUPLICATE_SHARE) return line('duplicates', 'fail', `${reason}; e.g. ${d.duplicates.slice(0, 3).map((x) => `${x.id} ~ ${x.of}`).join(', ')}`);
  return line('duplicates', 'ok', reason);
}

// --- diversity ---
// Names of drift checks against the reference (not prev:, not the sibling-split mix, not family skew).
const isReferenceCheck = (name) => !/^(prev:|mix:family-vs-|family_skew:)/.test(name);

function diversityLines(splitDir, run, { selfReference = null } = {}) {
  // diversity.json was removed before the child ran, so anything on disk now was written by this run.
  const d = readJson(join(splitDir, 'diversity.json'));
  const exitOk = run.status === 0 || run.status === 1;
  const mismatch = d && exitOk && (run.status === 1) !== (d.status === 'fail');
  if (!exitOk || !d || mismatch) {
    const tail = (run.stderr || run.stdout || '').trim().split('\n').pop();
    const why = `diversity child exited ${run.status}${!d ? ' without writing diversity.json' : mismatch ? ` but diversity.json status is ${d.status}` : ''}${tail && !exitOk ? `: ${tail}` : ''}`;
    return [line('diversity-skew', 'fail', why), line('diversity-drift', 'fail', why)];
  }
  const alarms = (d.familySkew ?? []).filter((f) => f.alarm).map((f) => `${f.family} loss ${f.lossRate} vs overall ${f.overall}`);
  const skewBad = d.skewOk === false || alarms.length > 0;
  const flagged = (d.checks ?? []).filter((c) => c.flagged || c.failed);
  const failed = flagged.filter((c) => c.failed);
  const names = (cs) => cs.map((c) => `${c.name} (p=${c.p})`).join(', ');
  if (d.status === 'insufficient') {
    return [line('diversity-skew', 'insufficient', 'too few rows to judge family skew'), line('diversity-drift', 'insufficient', 'too few rows to judge drift; not a pass')];
  }
  const skew = skewBad ? line('diversity-skew', d.status === 'fail' ? 'fail' : 'warn', `family loss skew: ${alarms.join('; ') || 'skew not ok'}`) : line('diversity-skew', 'ok', 'no family loss skew');
  if (selfReference) {
    // A version compared with itself says nothing: only the checks against something else count.
    const rest = (d.checks ?? []).filter((c) => !isReferenceCheck(c.name) && !/^family_skew:/.test(c.name));
    const why = `reference is this version itself (${selfReference}), so the reference comparison is vacuous`;
    if (!rest.length) return [skew, line('diversity-drift', 'skipped', `${why}; no previous version to compare either. Not a pass.`)];
    const restFailed = rest.filter((c) => c.failed);
    const restFlagged = rest.filter((c) => c.flagged || c.failed);
    if (restFailed.length) return [skew, line('diversity-drift', 'fail', `failed: ${names(restFailed)} (${why})`)];
    if (restFlagged.length) return [skew, line('diversity-drift', 'warn', `first-time drift flag: ${names(restFlagged)} (${why})`)];
    return [skew, line('diversity-drift', 'ok', `${rest.length} checks against the previous version / sibling split, none flagged (${why})`)];
  }
  let drift;
  if (failed.length || (d.status === 'fail' && !skewBad)) drift = line('diversity-drift', 'fail', `failed: ${names(failed) || 'status fail'}`);
  else if (flagged.length || d.status === 'warn') drift = line('diversity-drift', 'warn', `first-time drift flag: ${names(flagged) || 'status warn'}`);
  else drift = line('diversity-drift', 'ok', `${(d.checks ?? []).length} checks, none flagged`);
  return [skew, drift];
}

function fidelityLine(splitDir) {
  const f = readJson(join(splitDir, 'fidelity.json'));
  if (!f) return line('fidelity', 'skipped', 'fidelity.json not produced (style fidelity is optional)');
  if (f.status === 'skipped') return line('fidelity', 'skipped', f.reason ?? 'no reference');
  if (f.status !== 'ok') return line('fidelity', 'warn', `fidelity ${f.status}: not a pass`);
  if (f.gap) return line('fidelity', 'warn', 'synthetic turn style falls outside the reference interval');
  return line('fidelity', 'ok', 'turn style inside the reference interval');
}

/** Without --previous: the archived previous build, versions/<manifest.previousVersion>, when it exists. */
export function defaultPrevious(splitDir, manifest) {
  const id = manifest?.previousVersion;
  if (typeof id !== 'string' || !id || id === manifest.version) return undefined;
  const dir = join(splitDir, 'versions', id);
  return existsSync(dir) ? dir : undefined;
}

/** The version id when `reference` is the split itself (same dir, or the same manifest.version), else null. */
export function selfReferenceOf(splitDir, reference, manifest) {
  if (!reference) return null;
  if (resolve(reference) === resolve(splitDir)) return manifest?.version ?? 'the split dir itself';
  const ref = readJson(join(reference, 'manifest.json'));
  return manifest?.version && ref?.version === manifest.version ? manifest.version : null;
}

export function runChecks({
  splitDir, reference, previous, runner = defaultRunner, env = process.env,
  calibration = loadCalibration(join(root, 'eval/results/calibration.json')),
  memoryScenariosDir = join(root, 'eval/memory/scenarios'), anchorPath = join(root, 'eval/anchor/anchor.jsonl'),
}) {
  const layout = existsSync(join(splitDir, 'cases.jsonl')) ? 'alias' : 'stage';
  const manifest = readJson(join(splitDir, 'manifest.json')) ?? {};
  const records = readJsonl(join(splitDir, layout === 'alias' ? 'cases.jsonl' : 'worlds.jsonl'));
  const lines = [];

  const cardRun = runner('uv', dataqa('card', [splitDir]));
  const card = readJson(join(splitDir, 'card.json'));
  lines.push(...cardLines(splitDir, cardRun.status === 2 ? null : card, cardRun));
  lines.push(rolesLine(card, manifest, records, calibration, env));
  lines.push(qaLine(card, calibration));
  lines.push(leakageLine(splitDir, manifest, records, layout, { memoryScenariosDir, anchorPath }));
  lines.push(duplicateLine(manifest, records, layout));
  rmSync(join(splitDir, 'diversity.json'), { force: true });
  const prev = previous ?? defaultPrevious(splitDir, manifest);
  const divRun = runner('uv', dataqa('diversity', [splitDir, '--reference', reference, ...(prev ? ['--previous', prev] : [])]));
  lines.push(...diversityLines(splitDir, divRun, { selfReference: selfReferenceOf(splitDir, reference, manifest) }));
  lines.push(fidelityLine(splitDir));
  return lines;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const { values } = parseArgs({ options: { 'split-dir': { type: 'string' }, reference: { type: 'string' }, previous: { type: 'string' }, calibration: { type: 'string' } } });
  if (!values['split-dir'] || !values.reference) {
    console.error('usage: npm run data:check -- --split-dir <dir> --reference <version_dir> [--previous <version_dir>] [--calibration <file>]');
    process.exit(2);
  }
  const lines = runChecks({ splitDir: resolve(values['split-dir']), reference: resolve(values.reference), previous: values.previous && resolve(values.previous), ...(values.calibration ? { calibration: loadCalibration(resolve(values.calibration)) } : {}) });
  for (const l of lines) console.log(formatLine(l));
  const failed = lines.filter((l) => l.status === 'fail').map((l) => l.check);
  console.log(failed.length ? `data:check: FAIL (${failed.join(', ')})` : 'data:check: pass');
  process.exit(exitCode(lines));
}
