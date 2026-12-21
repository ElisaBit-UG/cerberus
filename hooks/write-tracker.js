#!/usr/bin/env node
// PostToolUse: merkt pro Session, in welchen Git-Repos Code geändert wurde.
// Grundlage für die Stop-Gate: nur wo geschrieben wurde, wird Verifikation verlangt.
const fs = require('fs'); const path = require('path'); const os = require('os');
const { readStdinJson, gitRoot, stateDir, safeMain, isBashWrite } = require('./lib/hook-io.js');
safeMain(async () => {
  const ev = await readStdinJson();
  const sid = ev.session_id; if (!sid) return;
  let root = null; const auch = new Set();
  const t = ev.tool_name;
  if (t === 'Edit' || t === 'Write' || t === 'MultiEdit' || t === 'NotebookEdit') {
    const fp = ev.tool_input && (ev.tool_input.file_path || ev.tool_input.notebook_path);
    if (fp) root = gitRoot(path.dirname(fp));
  } else if (t === 'Bash') {
    const cmd = ev.tool_input && ev.tool_input.command;
    if (cmd && ev.cwd && isBashWrite(cmd)) root = gitRoot(ev.cwd);
    // Arbeit in anderen Ordnern (`cd <pfad>`, `git -C <pfad>`): nur fuer die Codex-Pflicht gemerkt, das Checks-Gate bleibt wie es war.
    if (cmd && (isBashWrite(cmd) || /\bgit\b[^\n;|&]*\b(commit|merge|cherry-pick|am)\b/.test(cmd))) {
      if (ev.cwd) { const r = gitRoot(ev.cwd); if (r) auch.add(r); }
      for (const m of cmd.matchAll(/(?:^|[\s;&|(])(?:cd|git\s+-C)\s+("[^"\n]+"|'[^'\n]+'|[^\s;&|()<>]+)/g)) {
        let p = m[1].replace(/^["']|["']$/g, '').replace(/^~(?=\/|$)/, os.homedir()).replace(/^\$HOME(?=\/|$)/, os.homedir());
        if (p.includes('$') || p.startsWith('-')) continue;
        const r = gitRoot(path.resolve(ev.cwd || '.', p)); if (r) auch.add(r);
      }
    }
  }
  if (root) auch.add(root);
  if (!auch.size) return;
  const file = path.join(stateDir(), 'sessions', `${sid}-writes.json`);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  let j = { repos: {} };
  try { j = JSON.parse(fs.readFileSync(file, 'utf8')); } catch {}
  if (root) j.repos[root] = (j.repos[root] || 0) + 1;
  j.seit = j.seit || {}; for (const r of auch) j.seit[r] = j.seit[r] || Date.now(); // erster Schreibzugriff je Repo (Codex-Pflicht)
  fs.writeFileSync(file, JSON.stringify(j));
});
