// review.js - Codex-Pflicht (opt-in je Repo ueber `.reviewrc`): welche Aenderungen brauchen eine zweite Pruefung,
// was davon ist schon geprueft, und was darf das Pruefwerkzeug ueberhaupt zu sehen bekommen.
// Genutzt von hooks/stop-gate.js (nur lesend) und bin/review-run (schreibt den signierten Beleg).
const fs = require('fs'); const path = require('path'); const crypto = require('crypto');
const { execFileSync } = require('child_process');
const { stateDir, hmac } = require('./hook-io.js');

const RUNDEN_MAX = 3, RUNDEN_FENSTER_MS = 6 * 3600e3, VORLAUF_MS = 10 * 60e3, BELEGE_MAX = 300;

function git(cwd, args, input) {
  return execFileSync('git', ['-C', cwd, ...args], { input: input === undefined ? '' : input, stdio: ['pipe', 'pipe', 'ignore'], maxBuffer: 1 << 28 });
}
const gitText = (cwd, args, input) => git(cwd, args, input).toString();
const sha1 = (b) => crypto.createHash('sha1').update(b).digest('hex');
const real = (p) => { try { return fs.realpathSync(p); } catch { return path.resolve(p); } };

// Gemeinsames Git-Verzeichnis: fuer alle Worktrees eines Repos gleich. Daran haengen Konfiguration und Belege.
function gemeinsam(root) { return real(path.resolve(root, gitText(root, ['rev-parse', '--git-common-dir']).trim())); }

// ---------------------------------------------------------------- Konfiguration
// Muster: `/` am Ende = ganzer Ordner, `**` = beliebig tief, `*` = innerhalb einer Ebene. Ohne `/` gilt das Muster fuer den Dateinamen.
function musterRe(m, flags) {
  m = m.trim().replace(/^\.\//, ''); if (m.endsWith('/')) m += '**';
  const nurName = !m.includes('/');
  let r = '';
  for (let i = 0; i < m.length; i++) {
    if (m.startsWith('**/', i)) { r += '(?:.*/)?'; i += 2; } else if (m.startsWith('**', i)) { r += '.*'; i++; } else if (m[i] === '*') r += '[^/]*';
    else if (m[i] === '?') r += '[^/]'; else r += m[i].replace(/[.+^${}()|[\]\\]/g, '\\$&');
  }
  return new RegExp((nurName ? '^(?:.*/)?' : '^') + r.replace(/^\//, '') + '$', flags);
}
const passt = (liste, rel) => liste.some((re) => re.test(rel));

function konfigDatei(root) {
  for (const f of [path.join(root, '.reviewrc'), path.join(gemeinsam(root), 'reviewrc')]) if (fs.existsSync(f)) return f;
  return null;
}
function konfig(root) {
  let f = null; try { f = konfigDatei(root); } catch { } if (!f) return null;
  const c = { datei: f, live: [], analyse: [], nie: [], zeilen: 50, modell: '' }; const fehler = [];
  fs.readFileSync(f, 'utf8').split(/\r?\n/).forEach((z, i) => {
    z = z.replace(/(^|\s)#.*$/, '').trim(); if (!z) return;
    const m = /^(\w+)\s*=\s*(.*)$/.exec(z);
    if (!m) { fehler.push(`Zeile ${i + 1}`); return; }
    const [, k, v] = m;
    if (k === 'live' || k === 'analyse') c[k].push(...v.split(',').filter((x) => x.trim()).map((x) => musterRe(x)));
    else if (k === 'nie') c.nie.push(...v.split(',').filter((x) => x.trim()).map((x) => musterRe(x, 'i')));
    else if (k === 'zeilen' && /^\d+$/.test(v)) c.zeilen = +v;
    else if (k === 'modell' && /^[\w.:-]+$/.test(v)) c.modell = v;
    else fehler.push(`Zeile ${i + 1}`);
  });
  if (fehler.length) throw new Error(`${path.basename(f)} nicht lesbar: ${fehler.join(', ')}`);
  return c;
}

// ---------------------------------------------------------------- Was darf raus, was nie
const NIE = ['.env', '.env.*', '*.env', '.bot_env', '*.pem', '*.key', '*.p12', '*.pfx', '*.jks', '*.keystore', 'id_rsa*', 'id_ed25519*', 'id_ecdsa*', '*keypair*',
  '*credentials*', '*secret*.*', '.netrc', '.npmrc', '.pypirc', '*.rpc', '*.sqlite*', '*.db', '*.dump', '*.bak*', '*.csv', '*.tsv', '*.jsonl', '*.ndjson', '*.parquet',
  '*.feather', '*.npz', '*.npy', '*.pkl', '*.xlsx', '*.xls', '*.ods', '*.docx', '*.pdf', '*.zst', '*.gz', '*.zip', '*.7z', '*.tar', '*.log', '*.eml', '*.vcf',
  '*.png', '*.jpg', '*.jpeg', '*.heic', '*.ogg', '*.opus', '*.mp3', '*.m4a', '*.wav', '*.mp4', '*.mov', '.ssh/', '.aws/', 'node_modules/'].flatMap((m) =>
  m.endsWith('/') ? [musterRe('**/' + m, 'i')] : [musterRe(m, 'i')]);
const CODE = /(\.(py|pyi|js|mjs|cjs|ts|tsx|jsx|vue|svelte|sh|bash|zsh|sql|go|rs|rb|php|java|kt|swift|c|h|cc|cpp|hpp|cs|lua|html|css|scss|toml|ya?ml|service|timer|socket|conf|tf|graphql|proto|gradle)|(^|\/)(Dockerfile|Makefile|Caddyfile|Jenkinsfile|package\.json|tsconfig\.json|\.checksrc|\.reviewrc))$/i;
const TEXT = /\.(md|txt|rst|adoc)$/i;
const ohneEndung = (rel) => !path.basename(rel).includes('.') && !CODE.test(rel);   // z. B. bin/werkzeug: zaehlt nur mit #! am Anfang (offen)
const verboten = (cfg, rel) => passt(NIE, rel) || passt(cfg.nie, rel);

// Klasse einer Datei: live / analyse (jede Zeile zaehlt), code (erst ab `zeilen`), null (nie pruefpflichtig)
function klasse(cfg, rel) {
  if (verboten(cfg, rel)) return null;
  const code = CODE.test(rel) || ohneEndung(rel);                             // Positivliste auch hier: JSON & Co. koennen Personendaten sein
  if (passt(cfg.analyse, rel) && (code || TEXT.test(rel))) return 'analyse';
  if (passt(cfg.live, rel) && code) return 'live';
  return CODE.test(rel) ? 'code' : null;
}

const GEHEIM = [
  ['privater Schluessel', /-----BEGIN [A-Z ]*PRIVATE KEY/], ['API-Schluessel', /\b(sk|rk|pk)[-_](live|test|ant|proj|or)?[-_]?[A-Za-z0-9_-]{24,}/],
  ['GitHub-Token', /\b(gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})/], ['AWS-Schluessel', /\bAKIA[0-9A-Z]{16}\b/], ['Slack-Token', /\bxox[abprs]-[A-Za-z0-9-]{10,}/],
  ['Google-Schluessel', /\bAIza[0-9A-Za-z_-]{35}/], ['Telegram-Token', /\b\d{8,12}:AA[A-Za-z0-9_-]{30,}/], ['JWT', /\beyJ[A-Za-z0-9_-]{15,}\.eyJ[A-Za-z0-9_-]{15,}\./],
  ['Schluessel in Adresse', /[?&](api[-_]?key|token|access_token)=[A-Za-z0-9-]{16,}/i], ['Passwort in Adresse', /\b[a-z][a-z0-9+]*:\/\/[^\s:/@'"{}$<>]+:[^\s@'"{}$<>]{6,}@(?!localhost|127\.)/i],
  ['Wallet-Schluessel (Zahlenfeld)', /\[\s*(\d{1,3}\s*,\s*){63}\d{1,3}\s*\]/],
  ['fester Geheimwert', /\b[\w-]*(api[-_]?key|secret|passwo?r[dt]|private[-_]?key|access[-_]?token|auth[-_]?token|bearer|seed[-_]?phrase|mnemonic)[\w-]*["']?\s*[:=]\s*["'](?=[^"']*[0-9])[^"'\s{}$<>]{12,}["']/i],
];
// Nur Zeilennummer und Art, nie der Inhalt.
function geheimnisse(text) {
  const t = []; for (const [art, re] of GEHEIM) { const m = re.exec(text); if (m) t.push({ zeile: text.slice(0, m.index).split('\n').length, art }); }
  return t;
}

// ---------------------------------------------------------------- Belege
const belegOrdner = () => path.join(stateDir(), 'review-evidence');
const belegDatei = (gem) => path.join(belegOrdner(), sha1(gem) + '.json');
const kanon = (gem, e) => gem + '\0' + JSON.stringify(e);
function belege(gem) {
  let j; try { j = JSON.parse(fs.readFileSync(belegDatei(gem), 'utf8')); } catch { return []; }
  if (!Array.isArray(j.eintraege) || typeof j.sig !== 'string' || !/^[0-9a-f]{64}$/.test(j.sig)) return [];
  return crypto.timingSafeEqual(Buffer.from(j.sig, 'hex'), Buffer.from(hmac(kanon(gem, j.eintraege)), 'hex')) ? j.eintraege : [];
}
function belegSchreiben(gem, eintrag, inhalte) {
  const ordner = belegOrdner(); fs.mkdirSync(path.join(ordner, 'inhalt'), { recursive: true, mode: 0o700 });
  const sperre = belegDatei(gem) + '.lock'; const ende = Date.now() + 15000;
  for (;;) {                                                                   // zwei Sitzungen am selben Repo: nacheinander schreiben
    try { fs.mkdirSync(sperre); break; } catch (e) {
      if (e.code !== 'EEXIST') throw e;
      let alt = 0; try { alt = Date.now() - fs.statSync(sperre).mtimeMs; } catch { continue; }
      if (alt > 60000) { try { fs.rmdirSync(sperre); } catch { } continue; }
      if (Date.now() > ende) throw new Error('Beleg gesperrt: ' + sperre);
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
  }
  try {
    for (const [blob, buf] of inhalte || []) fs.writeFileSync(path.join(ordner, 'inhalt', blob), buf, { mode: 0o600 });
    const e = [...belege(gem), eintrag].slice(-BELEGE_MAX); const tmp = belegDatei(gem) + '.' + process.pid + '.tmp';
    fs.writeFileSync(tmp, JSON.stringify({ gemeinsam: gem, eintraege: e, sig: hmac(kanon(gem, e)) }), { mode: 0o600 }); fs.renameSync(tmp, belegDatei(gem));
    for (const f of fs.readdirSync(path.join(ordner, 'inhalt'))) {
      const p = path.join(ordner, 'inhalt', f); try { if (Date.now() - fs.statSync(p).mtimeMs > 30 * 86400e3) fs.unlinkSync(p); } catch { }
    }
  } finally { try { fs.rmdirSync(sperre); } catch { } }
}

// ---------------------------------------------------------------- Aenderungen
const nul = (s) => s.split('\0').filter(Boolean);
function hatHead(root) { try { git(root, ['rev-parse', '--verify', '-q', 'HEAD^{commit}']); return true; } catch { return false; } }
function schmutzig(root) {
  const a = hatHead(root) ? nul(gitText(root, ['diff', '--name-only', '--no-renames', '--relative', '-z', 'HEAD'])) : nul(gitText(root, ['ls-files', '-z']));
  return [...a, ...nul(gitText(root, ['ls-files', '-o', '--exclude-standard', '-z']))];
}
// Was hat diese Sitzung geaendert? Eigene Commits seit dem ersten Schreibzugriff und seitdem beruehrte offene Dateien.
// Fremde Commits, die nur per pull/merge hereinkommen, zaehlen nicht; von Merges zaehlt (-c), was von allen Eltern abweicht, also die eigene Aufloesung.
function seitDateien(root, seitMs) {
  const s = new Set(); const ab = seitMs - VORLAUF_MS;
  if (hatHead(root)) {
    let mail = ''; try { mail = gitText(root, ['config', 'user.email']).trim(); } catch { }
    const format = ['log', '-c', '--no-renames', '--name-only', '-z', '--format=%x01%ce%x00', '--since=' + new Date(ab).toISOString(), 'HEAD'];
    let eigen = false;
    for (const t of nul(gitText(root, format))) {
      const x = t.replace(/^\n+/, ''); if (x.startsWith('\x01')) { eigen = !mail || x.slice(1).trim() === mail; continue; }
      if (eigen && x) s.add(x);
    }
  }
  for (const rel of schmutzig(root)) {
    let p = path.join(root, rel), st = null;                                   // geloescht: dann zaehlt die Zeit des naechsten Ordners darueber
    while (!st && p.length >= root.length) { try { st = fs.lstatSync(p); } catch { p = path.dirname(p); } }
    if (!st || Math.max(st.mtimeMs, st.ctimeMs) >= ab) s.add(rel);
  }
  return [...s];
}
function altCommit(root, seitMs) {
  try { return gitText(root, ['rev-list', '-1', '--before=' + new Date(seitMs - VORLAUF_MS).toISOString(), 'HEAD']).trim() || null; } catch { return null; }
}
function altInhalt(root, commit, rel) { if (!commit) return null; try { return git(root, ['cat-file', 'blob', commit + ':' + rel]); } catch { return null; } }
function neuInhalt(root, rel) {                                                // Symlinks nie folgen, auch nicht im Ordnerpfad: das Ziel kann ausserhalb liegen
  const p = path.join(root, rel); let st;
  try { st = fs.lstatSync(p); if (fs.realpathSync(path.dirname(p)) !== path.dirname(path.join(fs.realpathSync(root), rel))) return null; } catch { return null; }
  return st.isFile() ? fs.readFileSync(p) : null;
}
const blob = (buf) => sha1(Buffer.concat([Buffer.from('blob ' + buf.length + '\0'), buf]));
const kennung = (neu, alt) => neu === null ? 'geloescht-' + (alt ? blob(alt) : 'leer') : blob(neu);   // Loeschen gilt nur fuer genau diesen alten Inhalt
function zeilenDiff(a, b) {                                                    // geaenderte Zeilen: max(neu, weg), Reihenfolge egal
  const z = (x) => x === null || !x.length ? [] : x.toString('utf8').replace(/\n$/, '').split('\n');
  const m = new Map(); for (const l of z(a)) m.set(l, (m.get(l) || 0) + 1);
  let neu = 0; for (const l of z(b)) { const n = m.get(l) || 0; if (n) m.set(l, n - 1); else neu++; }
  let weg = 0; for (const n of m.values()) weg += n;
  return Math.max(neu, weg);
}

// Offene Pruefpflicht fuer eine Dateiliste gegen den Alt-Stand `commit`.
function offen(root, cfg, rels, commit) {
  const gem = gemeinsam(root); const b = belege(gem);
  const geprueft = new Map(); const eigen = new Map();                         // rel -> Set(blob); eigen: ohne Codex, mit Grund
  for (const e of b) for (const [rel, bl] of Object.entries(e.dateien || {})) {
    if (!geprueft.has(rel)) geprueft.set(rel, []); geprueft.get(rel).push(bl); if (e.art === 'eigen') eigen.set(rel + '\0' + bl, e.grund);
  }
  const d = []; const ohneCodex = [];
  for (const rel of [...new Set(rels)].sort()) {
    const k = klasse(cfg, rel); if (!k) continue;
    let st = null; try { st = fs.lstatSync(path.join(root, rel)); } catch { }
    if (st && !st.isFile()) continue;
    const neu = neuInhalt(root, rel); const alt = altInhalt(root, commit, rel); const bl = kennung(neu, alt);
    if (neu === null && alt === null) continue;
    if (ohneEndung(rel) && ![neu, alt].some((x) => x && x.subarray(0, 2).toString() === '#!')) continue;
    if (alt !== null && neu !== null && blob(alt) === bl) continue;            // am Ende unveraendert
    const g = geprueft.get(rel) || [];
    if (g.includes(bl)) { if (eigen.has(rel + '\0' + bl)) ohneCodex.push({ rel, grund: eigen.get(rel + '\0' + bl) }); continue; }
    let bezug = alt; for (const x of [...g].reverse()) { try { bezug = fs.readFileSync(path.join(belegOrdner(), 'inhalt', x)); break; } catch { } }
    d.push({ rel, klasse: k, blob: bl, zeilen: zeilenDiff(bezug, neu) });
  }
  const pflicht = d.filter((x) => x.klasse !== 'code'); const summe = d.reduce((s, x) => s + x.zeilen, 0);
  const jung = b.filter((e) => e.art === 'codex' && Date.now() - e.ts < RUNDEN_FENSTER_MS);
  const runden = d.length ? Math.min(...(pflicht.length ? pflicht : d).map((x) => jung.filter((e) => x.rel in (e.dateien || {})).length)) : 0;
  return { gem, dateien: d, pflicht, summe, runden, ohneCodex, noetig: pflicht.length > 0 || (d.length > 0 && summe >= cfg.zeilen) };
}

module.exports = { konfig, konfigDatei, klasse, verboten, geheimnisse, CODE, seitDateien, schmutzig, altCommit, altInhalt, neuInhalt, blob, kennung, zeilenDiff, offen, belege,
  belegSchreiben, belegOrdner, gemeinsam, git, gitText, hatHead, nul, musterRe, RUNDEN_MAX };
