#!/usr/bin/env node
// Stop-Gate: verhindert "fertig", solange Code geändert wurde, ohne dass die
// Checks (typecheck/lint/test) grün gegen den AKTUELLEN Stand gelaufen sind.
// Blockt bis zu MAX_BLOCKS-mal, danach durchlassen (kein Endlos-Loop).
const fs = require('fs'); const path = require('path'); const crypto = require('crypto');
const { readStdinJson, gitRoot, isCodeRepo, treeHash, stateDir, safeMain, evidenceValid } = require('./lib/hook-io.js');
const MAX_BLOCKS = 3;
safeMain(async () => {
  const ev = await readStdinJson();
  const sid = ev.session_id; if (!sid) return;
  // Endlosschutz von Claude Code selbst: wenn wir bereits blocken, nicht erneut aufsummieren
  if (ev.stop_hook_active) { /* weiter, wir prüfen unten sauber */ }
  const writesFile = path.join(stateDir(), 'sessions', `${sid}-writes.json`);
  let writes = { repos: {} };
  try { writes = JSON.parse(fs.readFileSync(writesFile, 'utf8')); } catch { return; } // nichts geschrieben → nichts zu prüfen
  const codeRepos = Object.keys(writes.repos || {}).filter((r) => { try { return isCodeRepo(r); } catch { return false; } });

  const problems = [];
  for (const root of codeRepos) {
    let realRoot; try { realRoot = fs.realpathSync(root); } catch { realRoot = root; }
    const key = crypto.createHash('sha1').update(realRoot).digest('hex');
    let evd = null;
    try { evd = JSON.parse(fs.readFileSync(path.join(stateDir(), 'checks-evidence', key + '.json'), 'utf8')); } catch {}
    if (!evd) problems.push(`${path.basename(root)}: keine Checks gelaufen`);
    else if (!evidenceValid(evd)) problems.push(`${path.basename(root)}: Beleg ungültig oder nicht von checks-run signiert (nicht vertrauenswürdig) — checks-run erneut fahren`);
    else if (!evd.green) problems.push(`${path.basename(root)}: letzte Checks ROT`);
    else if (evd.treeHash !== treeHash(root)) problems.push(`${path.basename(root)}: Code seit dem letzten grünen Check geändert (Evidenz veraltet)`);
  }

  const checksOffen = problems.length > 0; const hinweise = []; const befehle = [];
  // Codex-Pflicht: nur in Repos mit `.reviewrc`. Ein Fehler hier darf das Checks-Gate darueber nie aushebeln.
  for (const [root, seit] of Object.entries(writes.seit || {})) {
    const name = path.basename(root);
    try {
      if (!fs.existsSync(root)) continue;
      const R = require('./lib/review.js'); const cfg = R.konfig(root); if (!cfg) continue;
      const o = R.offen(root, cfg, R.seitDateien(root, seit), R.altCommit(root, seit));
      if (o.ohneCodex.length) hinweise.push(`${name}: ${o.ohneCodex.length} Datei(en) nur selbst geprueft, OHNE Codex (${o.ohneCodex[0].grund})`);
      if (!o.noetig) continue;
      const liste = (o.pflicht.length ? o.pflicht : o.dateien).map((x) => x.rel); const kurz = liste.slice(0, 5).join(', ') + (liste.length > 5 ? ` und ${liste.length - 5} weitere` : '');
      if (o.runden >= R.RUNDEN_MAX) { hinweise.push(`${name}: nach ${o.runden} Codex-Runden wieder geaendert, letzter Stand NICHT geprueft: ${kurz}`); continue; }
      problems.push(`${name}: Codex hat diesen Stand nicht geprueft (${o.pflicht.length ? 'Live- oder Analyse-Code' : o.summe + ' geaenderte Zeilen'}): ${kurz}`);
      befehle.push(`~/.claude/bin/review-run --seit ${new Date(seit).toISOString()} "${root}"`);
    } catch (e) { hinweise.push(`${name}: Codex-Pflicht nicht pruefbar (${String(e.message).split('\n')[0]})`); }
  }
  // exit 0 mit systemMessage: der Mensch sieht den Hinweis, auch wenn das Gate durchlaesst.
  const melde = (h) => { if (h.length) process.stdout.write(JSON.stringify({ systemMessage: 'CERBERUS: ' + h.join(' | ') }) + '\n'); };

  const cntFile = path.join(stateDir(), 'sessions', `${sid}-blocks`);
  if (!problems.length) { try { fs.unlinkSync(cntFile); } catch {}; melde(hinweise); return; } // verifiziert → durchlassen + zähler reset

  let n = 0; try { n = parseInt(fs.readFileSync(cntFile, 'utf8'), 10) || 0; } catch {}
  if (n >= MAX_BLOCKS) { // eskalations-schutz: durchlassen, aber SICHTBAR unverifiziert
    process.stderr.write('STOP-GATE: ' + MAX_BLOCKS + 'x geblockt - lasse UNVERIFIZIERT durch: ' + problems.join('; ') + '\n');
    melde([`nach ${MAX_BLOCKS} Blocks UNVERIFIZIERT durchgelassen: ` + problems.join('; '), ...hinweise]);
    return;
  }
  try { fs.writeFileSync(cntFile, String(n + 1)); } catch {}
  process.stderr.write(
    'STOP-GATE: Du willst fertig melden, aber der Code ist nicht verifiziert.\n' +
    problems.map((p) => '  - ' + p).join('\n') +
    '\n' + (checksOffen ? '\nFühre die Checks aus, bevor du "fertig" sagst:\n  ~/.claude/bin/checks-run\n' +
    '(läuft typecheck/lint/test im Repo; grün = du darfst stoppen). Erst nach grün erneut fertig melden.\n' : '') +
    (befehle.length ? '\nLass Codex prüfen (dauert einige Minuten, im Hintergrund starten und auf das Ergebnis warten):\n' + befehle.map((b) => '  ' + b + '\n').join('') +
    'Jeden Fund selbst nachprüfen. Geht Codex nicht (Guthaben, Datenschutz): selbst prüfen und offen eintragen mit --selbst "<Grund>".\n' : '')
  );
  process.exit(2);
});
