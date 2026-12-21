#!/usr/bin/env bash
# selftest.sh - prueft das INSTALLIERTE Harness Ende-zu-Ende in Wegwerf-Repos und einem Wegwerf-Zustandsordner.
# Beruehrt weder echte Repos noch den echten Harness-Zustand. rc 0 = alles gruen.
set -u
CL="$(node -p 'require("path").join(require("os").homedir(), ".claude").replace(/\\/g, "/")')"
T="$(mktemp -d 2>/dev/null || mktemp -d -t harness)"; trap 'rm -rf "$T"' EXIT
# Den Test-Ordner in node's KANONISCHE Form bringen (realpath, Vorwaertsschraegstriche):
# mktemp liefert unter Git Bash einen POSIX-/tmp-Pfad, den node-auf-Windows anders aufloest
# als der Hook (der /tmp-Mount ist kein echter C:\-Pfad). Danach rechnen Test UND Hooks mit
# demselben Pfad, und die within()-/Evidenz-Root-Vergleiche stimmen auch unter Windows.
T="$(node -e 'process.stdout.write(require("fs").realpathSync(process.argv[1]).replace(/\\/g,"/"))' "$T" 2>/dev/null || printf '%s' "$T")"
export CLAUDE_HARNESS_STATE="$T/state"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  GRUEN $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  ROT   $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (ist=$2 soll=$3)"; fi; }
mkdir -p "$T/keinehooks" "$T/leervorlage"
G()     { GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-t@t}" git -C "$R" -c user.email=t@t -c user.name=t -c commit.gpgsign=false -c core.hooksPath="$T/keinehooks" "$@" >/dev/null 2>&1; }
ginit() { git -C "$1" init -q --template="$T/leervorlage" 2>/dev/null; }
gate()  { printf '{"session_id":"%s"}' "$1" | node "$CL/hooks/stop-gate.js" >/dev/null 2>"$T/gate.err"; echo $?; }
track() { printf '{"session_id":"%s","tool_name":"Write","tool_input":{"file_path":"%s"}}' "$1" "$2" | node "$CL/hooks/write-tracker.js" >/dev/null 2>&1; }
# guard <tool> <json-tool_input> -> exit-code des state-guard (2 = blockt)
guard() { printf '{"tool_name":"%s","tool_input":%s}' "$1" "$2" | node "$CL/hooks/state-guard.js" >/dev/null 2>"$T/guard.err"; echo $?; }
hashof(){ node -e 'process.stdout.write(require(process.argv[2]).treeHash(process.argv[1]))' "$1" "$CL/hooks/lib/hook-io.js"; }
# Evidenz-Schluessel GENAU wie bin/checks-run bilden: sha1(realpathSync(git-toplevel)).
# NICHT sha1(realpathSync($R)) — unter Windows kann git-toplevel anders lauten als der
# bash-Pfad, dann landet manuell geschriebene Fake-Evidenz auf einem anderen Dateinamen als
# der, den das Gate sucht (dann blockt es aus "keine Checks" statt "unsigniert").
keyof() { node -e 'const cp=require("child_process"),fs=require("fs"),c=require("crypto");const top=cp.execFileSync("git",["-C",process.argv[1],"rev-parse","--show-toplevel"],{encoding:"utf8"}).trim();process.stdout.write(c.createHash("sha1").update(fs.realpathSync(top)).digest("hex"))' "$1"; }

for f in hooks/lib/hook-io.js hooks/stop-gate.js hooks/write-tracker.js hooks/state-guard.js hooks/prod-access-audit.js hooks/memory-commit.js hooks/lib/review.js bin/checks-run bin/journal bin/review-run; do
  [ -f "$CL/$f" ] || { echo "  ROT   fehlt: $CL/$f"; exit 1; }
done
node -e 'require(process.argv[1])' "$CL/hooks/lib/hook-io.js" 2>/dev/null && ok "hook-io.js laedt" || bad "hook-io.js laedt nicht"

# ---------- Stop-Gate: Grundverhalten ----------
R="$T/repo mit leerzeichen"; mkdir -p "$R"; ginit "$R"
printf 'exit 0\n' > "$R/.checksrc"; printf 'eins\n' > "$R/code.py"; G add -A; G commit -m init
RR="$(git -C "$R" rev-parse --show-toplevel)"
eq "ohne Schreibzugriff in der Sitzung: Gate laesst durch" "$(gate s0)" "0"
track s1 "$RR/code.py"; printf 'zwei\n' > "$R/code.py"
[ -s "$CLAUDE_HARNESS_STATE/sessions/s1-writes.json" ] && ok "write-tracker hat das Repo erkannt und notiert" || bad "write-tracker hat NICHTS notiert ($RR)"
eq "geschrieben, keine Checks gelaufen: Gate blockt (rc 2)" "$(gate s1)" "2"
( cd "$R" && bash "$CL/bin/checks-run" . >/dev/null 2>&1 ); eq "checks-run gruen" "$?" "0"
eq "nach gruenen Checks: Gate laesst durch" "$(gate s1)" "0"
G add -A; G commit -m "commit desselben Inhalts"
eq "Commit desselben Inhalts entwertet die Evidenz NICHT" "$(gate s1)" "0"
printf 'drei\n' > "$R/code.py"
eq "echte Aenderung nach dem Check: Gate blockt wieder" "$(gate s1)" "2"
grep -q 'veraltet' "$T/gate.err" && ok "Blockgrund: Evidenz veraltet" || bad "Blockgrund veraltet fehlt"
printf 'exit 1\n' > "$R/.checksrc"; ( cd "$R" && bash "$CL/bin/checks-run" . >/dev/null 2>&1 ); eq "rote Checks: checks-run rc 1" "$?" "1"
track s2 "$RR/code.py"; eq "rote Checks: Gate blockt" "$(gate s2)" "2"
gate s2 >/dev/null; gate s2 >/dev/null; eq "nach 3 Blocks laesst das Gate durch (kein Endlos-Loop)" "$(gate s2)" "0"

# ---------- Kein blindes pytest ----------
R="$T/pyrepo"; mkdir -p "$R"; ginit "$R"
printf 'pytest\n' > "$R/requirements.txt"; printf 'def test_live():\n    raise SystemExit("LIVE-TEST LIEF")\n' > "$R/test_live.py"; G add -A; G commit -m init
( cd "$R" && bash "$CL/bin/checks-run" . >"$T/py.out" 2>&1 ); eq "Python-Repo OHNE .checksrc: fail-closed rot" "$?" "1"
grep -q 'blindes pytest ist deaktiviert' "$T/py.out" && ok "Meldung nennt den Grund" || bad "Meldung fehlt"
grep -q 'LIVE-TEST LIEF' "$T/py.out" && bad "der Live-Test wurde AUSGEFUEHRT" || ok "der Live-Test wurde NICHT ausgefuehrt"

# ---------- State-Guard: blockt den direkten Schreibweg ueber die Datei-Werkzeuge ----------
EVJSON="$CLAUDE_HARNESS_STATE/checks-evidence/deadbeef.json"
eq "Write in den checks-evidence-Ordner wird geblockt" "$(guard Write "$(printf '{"file_path":"%s","content":"x"}' "$EVJSON")")" "2"
eq "Edit einer Evidenzdatei wird geblockt" "$(guard Edit "$(printf '{"file_path":"%s"}' "$EVJSON")")" "2"
eq "Write auf das Signatur-Secret wird geblockt" "$(guard Write "$(printf '{"file_path":"%s/.gate-secret","content":"x"}' "$CLAUDE_HARNESS_STATE")")" "2"
LEAF="$T/leaf.json"; ln -s "$EVJSON" "$LEAF" 2>/dev/null
if [ -L "$LEAF" ]; then
  eq "Write auf Blatt-Symlink, der in den Evidenz-Ordner zeigt, wird geblockt" "$(guard Write "$(printf '{"file_path":"%s"}' "$LEAF")")" "2"
else
  echo "  UEBERSPRUNGEN Blatt-Symlink-Test (Symlinks hier nicht unterstuetzt, z.B. Windows ohne Entwicklermodus)"
fi
eq "Write einer normalen Code-Datei laeuft durch" "$(guard Write '{"file_path":"/tmp/egal/code.py","content":"x"}')" "0"
eq "NotebookEdit ausserhalb laeuft durch" "$(guard NotebookEdit '{"notebook_path":"/tmp/x.ipynb"}')" "0"
# Bash ist BEWUSST nicht der Job des Guards (Regex auf Kommandozeilen ist unsicher + macht Fehlalarme);
# Bash-Faelschung faengt die SIGNATUR unten. Der Guard laesst Bash daher durch:
eq "Bash wird vom Guard nicht bewertet (auch mit Evidenz-Bezug) -> durch" "$(guard Bash '{"command":"echo x > ~/.claude/state/checks-evidence/x.json"}')" "0"

# ---------- Signierte Evidenz: DAS ist der Faelschungsschutz ----------
R="$T/hmacrepo"; mkdir -p "$R"; ginit "$R"; printf 'exit 1\n' > "$R/.checksrc"; printf 'c\n' > "$R/c.py"; G add -A; G commit -m init
track sh "$(git -C "$R" rev-parse --show-toplevel)/c.py"
THH="$(hashof "$R")"; KEYH="$(keyof "$R")"; RP="$(cd "$R" && pwd -P)"; mkdir -p "$CLAUDE_HARNESS_STATE/checks-evidence"
printf '{"root":"%s","green":true,"treeHash":"%s"}' "$RP" "$THH" > "$CLAUDE_HARNESS_STATE/checks-evidence/$KEYH.json"
eq "unsignierte Fake-Evidenz (green:true) -> Gate blockt trotzdem" "$(gate sh)" "2"
grep -qi 'signiert\|ungültig\|ungueltig' "$T/gate.err" && ok "Blockgrund nennt die fehlende Signatur" || bad "HMAC-Blockgrund fehlt"
printf '{"root":"%s","green":true,"treeHash":"%s","sig":"deadbeefdeadbeef"}' "$RP" "$THH" > "$CLAUDE_HARNESS_STATE/checks-evidence/$KEYH.json"
eq "Fake-Evidenz mit falscher Signatur -> Gate blockt" "$(gate sh)" "2"
( cd "$R" && printf 'exit 0\n' > .checksrc; bash "$CL/bin/checks-run" . >/dev/null 2>&1 )
eq "echte checks-run erzeugt gueltig signierte Evidenz -> Gate laesst durch" "$(gate sh)" "0"
[ -f "$CLAUDE_HARNESS_STATE/.gate-secret" ] && ok "Signatur-Secret angelegt" || bad "Secret fehlt"

# ---------- Codex-Pflicht (.reviewrc): opt-in, Schwelle, Datenschutz, Runden-Obergrenze. Codex wird durch eine Attrappe ersetzt ----------
cat > "$T/attrappe.js" <<'JS'
const fs=require('fs'),path=require('path'),cp=require('child_process');
const a=process.argv.slice(2), dir=a[a.indexOf('--cwd')+1], base=a[a.indexOf('--base')+1], ziel=path.join(__dirname,'gesehen');
fs.rmSync(ziel,{recursive:true,force:true}); fs.cpSync(dir,ziel,{recursive:true});
fs.writeFileSync(path.join(__dirname,'aufruf.json'),JSON.stringify({a,env:Object.keys(process.env),diff:cp.execFileSync('git',['-C',dir,'diff','--name-only',base,'HEAD']).toString().split('\n').filter(Boolean),commits:cp.execFileSync('git',['-C',dir,'rev-list','--count','HEAD']).toString().trim()}));
if(fs.existsSync(path.join(__dirname,'kaputt'))){console.log('usage limit reached');process.exit(1)}
const leer=fs.existsSync(path.join(__dirname,'leer')), adv=a[0]==='adversarial-review';
console.log(JSON.stringify({codex:{status:0,stdout:leer?'':'Keine Funde.',stderr:''},result:adv&&!leer?{verdict:'approve',summary:'Keine Funde.',findings:[],next_steps:[]}:null,parseError:leer?'kaputt':null}));
JS
export CERBERUS_REVIEW_CMD="$(node -e 'process.stdout.write(JSON.stringify([process.execPath,process.argv[1]]))' "$T/attrappe.js")"
mkdir -p "$T/kopien"; export CERBERUS_REVIEW_TMP="$T/kopien"
rr()    { node "$CL/bin/review-run" "$@" >"$T/rr.out" 2>&1; echo $?; }
sage()  { printf '{"session_id":"%s"}' "$1" | node "$CL/hooks/stop-gate.js" 2>/dev/null; }
seit()  { node -e 'const j=JSON.parse(require("fs").readFileSync(process.argv[1]));process.stdout.write(new Date(Object.values(j.seit)[0]).toISOString())' "$CLAUDE_HARNESS_STATE/sessions/$1-writes.json"; }
viele() { node -e 'let s="";for(let i=0;i<+process.argv[1];i++)s+=process.argv[2]+" = "+i+"\n";process.stdout.write(s)' "$1" "$2"; }
ALT="2020-01-01T00:00:00Z"
R="$T/review repo"; mkdir -p "$R/server" "$R/lib" "$R/studie"; ginit "$R"; git -C "$R" config user.email t@t
printf 'a = 1\n' > "$R/server/bot.py"; printf 'b = 1\n' > "$R/lib/hilfe.py"; printf 'c = 1\n' > "$R/studie/test.py"; printf 'KEY=geheim\n' > "$R/.env"; printf 'name,krank\n' > "$R/server/personen.csv"
FALSCH="abcd1234""efgh5678ijkl"   # erfunden und zerlegt, damit dieses Skript selbst nicht als Fund zaehlt
printf 'api_key = "%s"\n' "$FALSCH" > "$R/lib/alt.py"
G add -A -f; GIT_COMMITTER_DATE="$ALT" G commit -m init --date="$ALT"
RR="$(git -C "$R" rev-parse --show-toplevel)"
track r1 "$RR/server/bot.py"; printf 'a = 2\n' > "$R/server/bot.py"
eq "review: ohne .reviewrc keine Pflicht" "$(gate r1)" "0"
eq "review-run ohne .reviewrc: rc 3" "$(rr "$R")" "3"
printf 'live = server/, *.sql  # Kommentar\nanalyse = studie/\nzeilen = 50\nnie = intern/\n' > "$R/.git/reviewrc"
eq "review: eine Zeile Live-Code blockt" "$(gate r1)" "2"
grep -q 'review-run --seit' "$T/gate.err" && ok "review: Meldung nennt den Befehl" || bad "review: Befehl fehlt"
grep -q 'checks-run' "$T/gate.err" && bad "review: Meldung verlangt faelschlich Checks" || ok "review: Meldung verlangt keine Checks"
eq "review-run --status: offen = rc 1" "$(rr "$R" --status --seit "$(seit r1)")" "1"
eq "review-run mit --seit: rc 0" "$(OPENAI_API_KEY=x MEIN_TOKEN=y rr "$R" --seit "$(seit r1)")" "0"
eq "review: danach laesst das Gate durch" "$(gate r1)" "0"
eq "review: der Diff enthaelt nur die geaenderte Datei" "$(node -p 'require(process.argv[1]).diff.join()' "$T/aufruf.json")" "server/bot.py"
eq "review: Kopie ohne Verlauf (genau 2 Commits)" "$(node -p 'require(process.argv[1]).commits' "$T/aufruf.json")" "2"
{ [ -e "$T/gesehen/.env" ] || [ -e "$T/gesehen/server/personen.csv" ]; } && bad "review: .env oder Daten gingen an Codex" || ok "review: .env und CSV gehen nie an Codex"
[ -e "$T/gesehen/lib/alt.py" ] && bad "review: Datei mit Schluessel ging als Umfeld an Codex" || ok "review: Umfeld-Datei mit Schluessel bleibt weg"
[ -e "$T/gesehen/lib/hilfe.py" ] && ok "review: uebriger Code ist als Umfeld da" || bad "review: Umfeld fehlt"
grep -qE 'MEIN_TOKEN|OPENAI_API_KEY' "$T/aufruf.json" && bad "review: Umgebungs-Schluessel weitergereicht" || ok "review: keine Schluessel aus der Umgebung"
[ -z "$(ls -A "$T/kopien")" ] && ok "review: Wegwerf-Kopie ist geloescht" || bad "review: Kopie blieb liegen"
G add -A; G commit -m "gleicher Inhalt"; eq "review: Commit desselben Inhalts entwertet nichts" "$(gate r1)" "0"
printf 'a = 3\n' > "$R/server/bot.py"; G commit -am drei; eq "review: neue Live-Zeile blockt auch nach dem Commit" "$(gate r1)" "2"
WT="$T/review wt"; G worktree add "$WT" -b zweig; track r2 "$(git -C "$WT" rev-parse --show-toplevel)/server/bot.py"
printf 'a = 2\n' > "$WT/server/bot.py"; eq "review: Beleg gilt auch im anderen Worktree" "$(gate r2)" "0"
printf 'a = 9\n' > "$WT/server/bot.py"; eq "review: Konfiguration gilt auch im anderen Worktree" "$(gate r2)" "2"
track r3 "$RR/lib/hilfe.py"; G add -A; G commit -m x; rr "$R" --seit "$(seit r3)" >/dev/null
printf 'b = 2\n' > "$R/lib/hilfe.py"; eq "review: kleine Aenderung an uebrigem Code ist frei" "$(gate r3)" "0"
viele 60 b > "$R/lib/hilfe.py"; eq "review: ab 50 Zeilen blockt es" "$(gate r3)" "2"
rr "$R" --seit "$(seit r3)" >/dev/null; eq "review: geprueft, frei" "$(gate r3)" "0"
{ viele 60 b; echo 'z = 1'; } > "$R/lib/hilfe.py"; eq "review: kleine Korrektur nach der Pruefung loest nichts aus" "$(gate r3)" "0"
printf '# Text\n' > "$R/server/LIES.md"; printf 'x\n' > "$R/server/neu.csv"; eq "review: Texte und Daten sind keine Pflicht" "$(gate r3)" "0"
printf 'x = 1\nauth_token = "%s"\n' "$FALSCH" > "$R/server/neu.py"
rm -f "$T/aufruf.json"; eq "review: Geheimnis im geaenderten Code stoppt (rc 4)" "$(rr "$R" --seit "$(seit r3)")" "4"
[ -e "$T/aufruf.json" ] && bad "review: Codex lief trotz Geheimnis" || ok "review: Codex wurde nicht gestartet"
grep -q "$FALSCH" "$T/rr.out" && bad "review: Geheimnis in der Ausgabe" || ok "review: Ausgabe nennt nur Datei und Zeile"
eq "review: --selbst ohne Grund wird abgelehnt" "$(rr "$R" --selbst kurz)" "64"
eq "review: --selbst mit Grund" "$(rr "$R" --seit "$(seit r3)" --selbst "Codex-Guthaben leer, selbst gelesen")" "0"
eq "review: danach frei" "$(gate r3)" "0"; sage r3 | grep -q 'OHNE Codex' && ok "review: der Mensch sieht 'OHNE Codex'" || bad "review: Hinweis fehlt"
rm "$R/server/neu.py"; printf 'c = 2\n' > "$R/studie/test.py"; printf 'Ergebnis\n' > "$R/studie/bericht.md"
touch "$T/kaputt"; eq "review: Codex gescheitert = rc 1" "$(rr "$R" --seit "$(seit r3)")" "1"; eq "review: und kein Beleg" "$(gate r3)" "2"; rm "$T/kaputt"
touch "$T/leer"; eq "review: leere Antwort zaehlt nicht" "$(rr "$R" --seit "$(seit r3)")" "1"; rm "$T/leer"
printf 'a = 77\n' > "$R/server/bot.py"; mv "$R/studie" "$T/weg"; touch "$T/leer"; eq "review: leere Antwort zaehlt auch ohne Analyse nicht" "$(rr "$R" --seit "$(seit r3)")" "1"; rm "$T/leer"; mv "$T/weg" "$R/studie"
eq "review: Analyse geprueft" "$(rr "$R" --seit "$(seit r3)")" "0"
grep -q 'adversarial-review' "$T/aufruf.json" && grep -q 'bericht.md' "$T/aufruf.json" && ok "review: Analyse mit Methodenpruefung und Ergebnistext" || bad "review: Analyse falsch aufgerufen"
for i in 11 12 13; do printf 'c = %s\n' "$i" > "$R/studie/test.py"; rr "$R" --seit "$(seit r3)" >/dev/null; done
printf 'c = 99\n' > "$R/studie/test.py"; eq "review: nach 3 Runden kein weiterer Block" "$(gate r3)" "0"
sage r3 | grep -q 'NICHT geprueft' && ok "review: der Mensch sieht den ungeprueften Rest" || bad "review: Hinweis nach 3 Runden fehlt"
R2="$R"; R="$T/fremd"; mkdir -p "$R/server"; ginit "$R"; git -C "$R" config user.email ich@x; printf 'live = server/\n' > "$R/.git/reviewrc"; printf 'eins\n' > "$R/server/a.py"; G add -A; GIT_COMMITTER_DATE="$ALT" G commit -m init --date="$ALT"
track r4 "$(git -C "$R" rev-parse --show-toplevel)/server/a.py"; printf 'zwei\n' > "$R/server/a.py"; G commit -am "von jemand anderem"
eq "review: hereingeholte fremde Commits sind nicht meine Pflicht" "$(gate r4)" "0"
eq "review: --basis erfasst sie trotzdem (vor Deploy)" "$(rr "$R" --basis HEAD~1 --status)" "1"
KEYR="$(node -e 'const R=require(process.argv[1]);const p=require("path");process.stdout.write(p.join(R.belegOrdner(),require("crypto").createHash("sha1").update(R.gemeinsam(process.argv[2])).digest("hex")+".json"))' "$CL/hooks/lib/review.js" "$R")"
printf 'drei\n' > "$R/server/a.py"; mkdir -p "$(dirname "$KEYR")"
node -e 'const R=require(process.argv[1]),fs=require("fs");const e=[{ts:Date.now(),art:"codex",dateien:{"server/a.py":R.blob(fs.readFileSync(process.argv[2]+"/server/a.py"))}}];fs.writeFileSync(process.argv[3],JSON.stringify({eintraege:e,sig:"ab".repeat(32)}))' "$CL/hooks/lib/review.js" "$R" "$KEYR"
eq "review: von Hand geschriebener Beleg zaehlt nicht" "$(gate r4)" "2"
printf '{"session_id":"r5","cwd":"%s","tool_name":"Bash","tool_input":{"command":"cd \\"%s\\" && sed -i s/a/b/ server/a.py"}}' "$T" "$R" | node "$CL/hooks/write-tracker.js"
eq "review: Arbeit per cd in ein anderes Repo wird erkannt" "$(gate r5)" "2"
printf 'live server\n' > "$R/.git/reviewrc"; eq "review: kaputte .reviewrc blockt nicht" "$(gate r5)" "0"; sage r5 | grep -q 'nicht pruefbar' && ok "review: kaputte .reviewrc wird gemeldet" || bad "review: kaputte .reviewrc bleibt stumm"
printf 'live = server/\n' > "$R/.git/reviewrc"; rr "$R" --basis HEAD >/dev/null; track r6 "$R/server/a.py"; eq "review: vor dem Loeschen frei" "$(gate r6)" "0"
rm "$R/server/a.py"; eq "review: offenes Loeschen von Live-Code blockt" "$(gate r6)" "2"
mkdir "$T/aussen"; printf 'draussen = 1\n' > "$T/aussen/a.py"; rmdir "$R/server"
if ln -s "$T/aussen" "$R/server" 2>/dev/null && [ -L "$R/server" ]; then
  rm -rf "$T/gesehen"; rr "$R" --basis HEAD >/dev/null; [ -e "$T/gesehen/server/a.py" ] && bad "review: Datei hinter Ordner-Symlink ging an Codex" || ok "review: Ordner-Symlink wird nicht verfolgt"
fi
printf '{"session_id":"r7","cwd":"%s","tool_name":"Bash","tool_input":{"command":"git cherry-pick abc"}}' "$R" | node "$CL/hooks/write-tracker.js"
grep -q '"seit":{"' "$CLAUDE_HARNESS_STATE/sessions/r7-writes.json" 2>/dev/null && ok "review: git cherry-pick im aktuellen Ordner wird gemerkt" || bad "review: git cherry-pick entgeht dem Gate"
R="$T/merge"; mkdir -p "$R/server"; ginit "$R"; git -C "$R" config user.email ich@x; printf 'live = server/\n' > "$R/.git/reviewrc"
printf 'eins\n' > "$R/server/a.py"; printf 'eins\n' > "$R/server/b.py"; printf 'auth_token = "%s"\n' "$FALSCH" > "$R/server/geheim.py"; G add -A; GIT_COMMITTER_DATE="$ALT" G commit -m init --date="$ALT"
HAUPT="$(git -C "$R" symbolic-ref --short HEAD)"; G checkout -b fremd; printf 'fremd\n' > "$R/server/a.py"; printf 'fremd\n' > "$R/server/b.py"; G commit -am fremd
G checkout "$HAUPT"; printf 'ich\n' > "$R/server/a.py"; GIT_COMMITTER_DATE="$ALT" G commit -am ich --date="$ALT"; track r8 "$(git -C "$R" rev-parse --show-toplevel)/server/a.py"
G merge fremd; printf 'geloest\n' > "$R/server/a.py"; G add -A; GIT_COMMITTER_EMAIL=ich@x G commit -m merge; rr "$R" --status --seit "$(seit r8)" >/dev/null
grep -q 'server/a.py' "$T/rr.out" && ok "review: eigene Merge-Aufloesung ist Pflicht" || bad "review: Merge-Aufloesung entgeht dem Gate"
grep -q 'server/b.py' "$T/rr.out" && bad "review: fremder Teil des Merges faelschlich Pflicht" || ok "review: fremder Teil des Merges zaehlt nicht"
rm "$R/server/geheim.py"; eq "review: geloeschte Datei mit Geheimnis: kein Beleg ohne Codex-Blick (rc 4)" "$(rr "$R" --basis HEAD)" "4"
G add -A; GIT_COMMITTER_EMAIL=ich@x G commit -m sauber; :
printf '{"name":"Muster","befund":"x"}\n' > "$R/server/kunden.json"; printf 'Muster, krank\n' > "$R/server/liste"; printf '#!/bin/sh\necho 1\n' > "$R/server/werkzeug"
rm -rf "$T/gesehen"; eq "review: Live-Ordner mit Datendateien: Lauf geht" "$(rr "$R" --basis HEAD)" "0"
{ [ -e "$T/gesehen/server/kunden.json" ] || [ -e "$T/gesehen/server/liste" ]; } && bad "review: Datendatei aus Live-Ordner ging an Codex" || ok "review: JSON und Listen aus Live-Ordnern gehen nie an Codex"
[ -e "$T/gesehen/server/werkzeug" ] && ok "review: Skript ohne Endung wird geprueft" || bad "review: Skript ohne Endung fehlt"
rm "$R/server/b.py"; rr "$R" --basis HEAD >/dev/null; eq "review: Loeschen geprueft" "$(rr "$R" --basis HEAD --status)" "0"
printf 'ganz anderer Inhalt\n' > "$R/server/b.py"; G add server/b.py; GIT_COMMITTER_EMAIL=ich@x G commit -m neu; rm "$R/server/b.py"
eq "review: Loeschen eines anderen Inhalts ist wieder offen" "$(rr "$R" --basis HEAD --status)" "1"
unset CERBERUS_REVIEW_CMD CERBERUS_REVIEW_TMP

# ---------- Optionaler Hook prod-access-audit: protokolliert bei Konfig-Treffer, blockt NIE, no-op ohne Konfig ----------
# Audit-Ordner via $CLAUDE_HARNESS_AUDIT_DIR umlenken (portabel — funktioniert auch dort,
# wo os.homedir() NICHT per $HOME umlenkbar ist, z.B. Windows).
AUD="$T/auditdir"
printf '{"tool_name":"Bash","tool_input":{"command":"ssh mein-prod-host uptime"},"session_id":"s"}' > "$T/audit-in.json"
CLAUDE_HARNESS_AUDIT_DIR="$AUD" node "$CL/hooks/prod-access-audit.js" < "$T/audit-in.json" >/dev/null 2>&1
eq "prod-audit ohne Konfig: exit 0 (no-op)" "$?" "0"
[ -e "$AUD" ] && bad "prod-audit hat OHNE Konfig protokolliert" || ok "prod-audit ohne Konfig: kein Log"
printf '{"tool_name":"Bash","tool_input":{"command":"psql -h mein-prod-host -c drop"},"session_id":"s"}' > "$T/audit-in2.json"
CLAUDE_HARNESS_AUDIT_DIR="$AUD" HARNESS_PROD_PATTERN='mein-prod-host' node "$CL/hooks/prod-access-audit.js" < "$T/audit-in2.json" >/dev/null 2>&1
eq "prod-audit mit Konfig+Treffer: exit 0 (blockt nie)" "$?" "0"
grep -q 'mein-prod-host' "$AUD/"*.jsonl 2>/dev/null && ok "prod-audit protokolliert den Treffer" || bad "prod-audit hat NICHT protokolliert"
grep -q '"touchesData":true' "$AUD/"*.jsonl 2>/dev/null && ok "prod-audit flaggt Daten-Befehl (touchesData)" || bad "touchesData fehlt"

# ---------- Optionaler Hook memory-commit: no-op ohne Memory-Repo, committet mit Repo, blockt NIE ----------
printf '{"session_id":"s"}' > "$T/mem-in.json"
CLAUDE_HARNESS_MEMORY_REPO="$T/kein_repo" node "$CL/hooks/memory-commit.js" < "$T/mem-in.json" >/dev/null 2>&1
eq "memory-commit ohne Memory-Repo: exit 0 (no-op)" "$?" "0"
MR="$T/memrepo"; mkdir -p "$MR"; git -C "$MR" init -q 2>/dev/null; printf 'x\n' > "$MR/note.md"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t \
  CLAUDE_HARNESS_MEMORY_REPO="$MR" node "$CL/hooks/memory-commit.js" < "$T/mem-in.json" >/dev/null 2>&1
eq "memory-commit mit Repo: exit 0" "$?" "0"
[ -z "$(git -C "$MR" -c core.hooksPath="$T/keinehooks" status --porcelain)" ] && ok "memory-commit hat die Aenderung committet" || bad "memory-commit hat NICHT committet"

# ---------- CLI journal: Lauf-Zustand (start/checkpoint/effect-Idempotenz/repair-Budget/run_id-Schutz/resume) ----------
JR="rsel-$$"; jj() { node "$CL/bin/journal" "$@" >/dev/null 2>&1; echo $?; }
eq "journal start: rc0" "$(jj start "$JR" Selbsttest)" "0"
eq "journal checkpoint: rc0" "$(jj checkpoint "$JR" --schritt 2 --status laeuft)" "0"
eq "journal effect neu: rc0" "$(jj effect "$JR" --key k1 --was x)" "0"
eq "journal effect wiederholt: rc3 (idempotent, Wirkung NICHT doppelt)" "$(jj effect "$JR" --key k1 --was x)" "3"
eq "journal repair im Budget: rc0" "$(jj repair "$JR" --max 1)" "0"
eq "journal repair ueber Budget: rc4 (Aufrufer MUSS eskalieren)" "$(jj repair "$JR" --max 1)" "4"
eq "journal run_id mit Pfadanteil wird abgelehnt: rc64" "$(jj show ../etc/passwd)" "64"
eq "journal run_id '.' wird abgelehnt (kein runs/-Kollaps): rc64" "$(jj show .)" "64"
eq "journal run_id '..' wird abgelehnt (kein Ausbruch aus runs/): rc64" "$(jj show ..)" "64"
node "$CL/bin/journal" resume "$JR" 2>/dev/null | grep -q '"weiter_bei_schritt": 2' && ok "journal resume liefert den Stand (Rehydrierung)" || bad "journal resume falsch"

# ---------- journal Nebenläufigkeit: die eigentlichen Sicherheitszusagen (mit Test-Lücke, sonst starten die Prozesse nicht eng genug) ----------
JC="rsel-conc-$$"; node "$CL/bin/journal" start "$JC" >/dev/null 2>&1
CF="$CLAUDE_HARNESS_STATE/runs/$JC/commitments.jsonl"; KF="$CLAUDE_HARNESS_STATE/runs/$JC/checkpoint.json"
for i in 1 2 3 4 5; do JOURNAL_TEST_LUECKE_MS=200 node "$CL/bin/journal" effect "$JC" --key kx --was w >/dev/null 2>&1 & done; wait
CN=$(node -e 'try{const l=require("fs").readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean).map(JSON.parse).filter(e=>e.key==="kx");process.stdout.write(String(l.length))}catch{process.stdout.write("E")}' "$CF")
eq "journal effect 5x parallel: genau 1 commitment (TOCTOU-sicher, Wirkung nicht doppelt)" "$CN" "1"
for i in 1 2 3 4 5; do JOURNAL_TEST_LUECKE_MS=200 node "$CL/bin/journal" repair "$JC" --max 99 >/dev/null 2>&1 & done; wait
RN=$(node -e 'try{process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).reparaturen))}catch{process.stdout.write("E")}' "$KF")
eq "journal repair 5x parallel: 5 Inkremente, keins verloren (Budget bleibt zählbar)" "$RN" "5"

# journal: verwaiste (>Verwaist-Schwelle) Sperre wird gebrochen statt den Lauf für immer stillzulegen
JS="rsel-stale-$$"; node "$CL/bin/journal" start "$JS" >/dev/null 2>&1
mkdir -p "$CLAUDE_HARNESS_STATE/runs/$JS/.lock"; touch -t 200001010000 "$CLAUDE_HARNESS_STATE/runs/$JS/.lock" 2>/dev/null
eq "journal bricht verwaiste Sperre (rc0 statt Timeout)" "$(jj checkpoint "$JS" --schritt 5)" "0"

# journal: nach "kein Lauf"-Fehler bleibt KEINE Sperre liegen (fehler->process.exit räumt via exit-Handler auf)
JE="rsel-nolauf-$$"; jj checkpoint "$JE" --schritt 1 >/dev/null 2>&1
[ ! -e "$CLAUDE_HARNESS_STATE/runs/$JE/.lock" ] && ok "journal Sperre nach Fehler freigegeben (kein Lock-Leak)" || bad "journal Lock-Leak nach Fehler"
eq "journal start direkt nach Fehler geht sofort durch (rc0)" "$(jj start "$JE")" "0"

# journal: grosse resume-Ausgabe wird nicht von process.exit abgeschnitten (bleibt gültiges JSON durch die Pipe)
JB="rsel-big-$$"; node "$CL/bin/journal" start "$JB" >/dev/null 2>&1
node -e 'const fs=require("fs");let s="";for(let i=0;i<4000;i++)s+=JSON.stringify({zeit:"t",art:"artefakt",pfad:"/ein/recht/langer/pfad/zu/artefakt/nummer/"+i+"/ergebnis.json",von:"agent"})+"\n";fs.appendFileSync(process.argv[1],s)' "$CLAUDE_HARNESS_STATE/runs/$JB/history.jsonl"
BIG=$(node "$CL/bin/journal" resume "$JB" | node -e 'let d="";process.stdin.on("data",c=>d+=c);process.stdin.on("end",()=>{try{JSON.parse(d);process.stdout.write("OK")}catch{process.stdout.write("TRUNC")}})')
eq "journal resume: grosse Ausgabe bleibt vollständig (kein stdout-Abschnitt)" "$BIG" "OK"

echo "  SUMME: $PASS gruen, $FAIL rot"; [ "$FAIL" -eq 0 ]
