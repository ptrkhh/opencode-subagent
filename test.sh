#!/usr/bin/env bash
# Offline tests: a fake `opencode` stands in for the real one, so no model or server is needed.
set -u
ROOT=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/proj"
cat >"$T/bin/opencode" <<'EOF'
#!/usr/bin/env bash
printf 'ARGS:'; printf ' %s' "$@"; echo
echo "DISABLE_PROJECT=${OPENCODE_DISABLE_PROJECT_CONFIG:-} CONTENT=${OPENCODE_CONFIG_CONTENT:-}"
case ${FAKE:-ok} in
  sleep) sleep 5 ;;
  infra) echo "Error: connect ECONNREFUSED 127.0.0.1:8080"; exit 1 ;;
  ten)   exit 10 ;;
  web)   echo "PWD=$PWD"; printf '\033[0m✱ \033[0mGrep "a search pattern that is not on the page" in . · 0 matches\n'
         echo "It says \"The max-age directive sets the 'freshness' lifetime.\" and \"this sentence is nowhere on the page\"."
         printf '%s\n' 'Also "Hobby projects get 3 custom firewall rules each" and "Every plan follows the \"fair use\" terms".' ;;
esac
EOF
chmod +x "$T/bin/opencode"
export PATH="$T/bin:$PATH" XDG_CACHE_HOME="$T/cache" OPENCODE_SUBAGENT_MODEL=
unset OPENCODE_DISABLE_PROJECT_CONFIG OPENCODE_CONFIG_CONTENT
cd "$T/proj"
S="$ROOT/opencode-subagent"
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }
fresh() { rm -rf "$T/cache"; }

out=$("$S" -r 'find x'); rc=$?
check "read-only run uses the injected deny-all agent" '[ $rc = 0 ] && grep -q -- "--agent subagent-consult" <<<"$out" && grep -q "DISABLE_PROJECT=1" <<<"$out" && grep -q "\"\\*\":\"deny\"" <<<"$out"'
check "read-only run uses a private server so injected permissions apply" '[ $rc = 0 ] && grep -q -- "--standalone" <<<"$out"'
check "read-only run sends no -m by default" '! grep -q -- " -m " <<<"$out"'
sid=$(grep -o 'ses_[A-Za-z0-9]*' <<<"$out" | tail -1)
out=$("$S" -s "$sid" 'more'); rc=$?
check "resuming a read-only session without -r stays read-only" '[ $rc = 0 ] && grep -q -- "--agent subagent-consult" <<<"$out"'

out=$("$S" -m prov/model 'fix it'); rc=$?
check "writable run uses build --auto and passes -m" '[ $rc = 0 ] && grep -q -- "--agent build --auto" <<<"$out" && grep -q -- "-m prov/model" <<<"$out" && grep -q "DISABLE_PROJECT= CONTENT=$" <<<"$out"'
bsid=$(grep -o 'ses_[A-Za-z0-9]*' <<<"$out" | tail -1)
"$S" -r -s "$bsid" 'x' >/dev/null 2>&1; rc=$?
check "-r on a writable session is refused" '[ $rc = 2 ]'
OPENCODE_SUBAGENT_MODEL=env/model "$S" 'x' >"$T/o" 2>&1; rc=$?
check "model comes from OPENCODE_SUBAGENT_MODEL" '[ $rc = 0 ] && grep -q -- "-m env/model" "$T/o"'

out=$("$S" -m prov/model -e high 'x'); rc=$?
check "effort is sent with the model" '[ $rc = 0 ] && grep -q -- "-m prov/model#high" <<<"$out"'
esid=$(grep -o 'ses_[A-Za-z0-9]*' <<<"$out" | tail -1)
out=$("$S" -m prov/model -s "$esid" 'more'); rc=$?
check "effort persists on session resume" '[ $rc = 0 ] && grep -q -- "-m prov/model#high" <<<"$out"'
out=$("$S" -m prov/model -e low -s "$esid" 'more'); rc=$?
check "effort can be changed on session resume" '[ $rc = 0 ] && grep -q -- "-m prov/model#low" <<<"$out"'
"$S" -m prov/model -e medium 'x' >/dev/null 2>&1; check "invalid effort is refused" '[ $? = 2 ]'
"$S" -e high 'x' >/dev/null 2>&1; check "effort without an explicit model is refused" '[ $? = 2 ]'

cat >"$T/bin/gtimeout" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$TIMEOUT_LOG"
exec /usr/bin/timeout "$@"
EOF
chmod +x "$T/bin/gtimeout"
TIMEOUT_LOG="$T/timeout" "$S" 'x' >/dev/null 2>&1; rc=$?
check "default deadline is 3600 seconds" '[ $rc = 0 ] && grep -q -- "^-k 10 3600 " "$T/timeout"'
rm "$T/bin/gtimeout"

"$S" -s ses_unknown 'x' >/dev/null 2>&1; check "unknown session is refused" '[ $? = 2 ]'
"$S" -t 0 'x' >/dev/null 2>&1;          check "bad deadline is refused" '[ $? = 2 ]'
(cd "$HOME" && "$S" -r 'x' >/dev/null 2>&1); check "refuses to run in \$HOME" '[ $? = 2 ]'

FAKE=ten "$S" 'x' >/dev/null 2>&1;      check "child exit 10 becomes 3" '[ $? = 3 ]'

fresh; FAKE=sleep "$S" -t 1 'x' >/dev/null 2>&1; rc=$?
check "deadline gives exit 11" '[ $rc = 11 ]'
"$S" 'x' >/dev/null 2>&1;               check "then cooldown gives exit 10" '[ $? = 10 ]'
fresh; FAKE=infra "$S" 'x' >/dev/null 2>&1; check "unreachable server gives exit 11" '[ $? = 11 ]'

fresh; mkdir -p "$T/cache/opencode-subagent"
flock "$T/cache/opencode-subagent/run.lock" sleep 4 & sleep 0.5
OPENCODE_SUBAGENT_QUEUE_WAIT=1 "$S" 'x' >"$T/o" 2>&1; rc=$?
check "queue wait over the limit gives exit 10" '[ $rc = 10 ] && grep -q busy "$T/o"'
wait

# --- web mode: a local server stands in for the web
mkdir -p "$T/www"
printf '<html><head><title>Doc</title><script>var s = "script text"</script></head><body><p>The max-age directive\n  sets the "freshness" lifetime.</p><p>Hobby projects get 3 [custom firewall rules](/docs/rules) each. Every plan follows the "fair use" terms.</p></body></html>' >"$T/www/doc.html"
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
(cd "$T/www" && exec python3 -m http.server -b 127.0.0.1 "$port") >/dev/null 2>&1 & srv=$!
for i in $(seq 50); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; sleep 0.1; done
U="http://127.0.0.1:$port/doc.html"
fresh; out=$(cd "$HOME" && FAKE=web "$S" -w "What does $U say?"); rc=$?
page=$(ls "$T"/cache/opencode-subagent/web-ses_*/page-*.txt)
check "-w saves the page as text, without scripts" 'grep -q "^URL: $U" "$page" && grep -q "^The max-age directive sets the \"freshness\" lifetime.$" "$page" && ! grep -q "script text" "$page"'
check "-w starts even in \$HOME and runs the read-only agent in the pages folder" '[ $rc = 0 ] && grep -q -- "--agent subagent-consult" <<<"$out" && grep -q "^PWD=$T/cache/opencode-subagent/web-ses_" <<<"$out"'
check "-w checks the answer's quotes: markdown links and escaped quotes match, tool-call lines are skipped" 'grep -q "NOT found: \"this sentence is nowhere on the page\"" <<<"$out" && ! grep -qE "NOT found: \"(The max-age|Hobby|Every plan|a search pattern)" <<<"$out"'
wsid=$(grep -o 'ses_[A-Za-z0-9]*' <<<"$out" | tail -1)
out=$(FAKE=web "$S" -s "$wsid" 'and more?'); rc=$?
check "a -w session resumes in its pages folder" '[ $rc = 0 ] && grep -q "^PWD=$T/cache/opencode-subagent/web-$wsid$" <<<"$out"'
rsid=$("$S" -r 'x' | grep -o 'ses_[A-Za-z0-9]*' | tail -1)
"$S" -w -s "$rsid" 'x' >"$T/o" 2>&1; check "-w on a session started without it is refused" '[ $? = 2 ] && grep -q "started without -w" "$T/o"'
"$S" -w "http://127.0.0.1:$port/missing.html" >"$T/o" 2>&1; check "-w exits 2 when no page loads" '[ $? = 2 ] && grep -q 404 "$T/o"'
kill "$srv"; wait "$srv" 2>/dev/null

# --- lookup-reminder hook ---
H="$ROOT/hooks/lookup-reminder.py"
ev() { printf '{"session_id":"t-%s","tool_name":"%s","tool_input":%s,"tool_response":%s}' "$$" "$1" "$2" "${3:-\"x\"}"; }
for i in 1 2 3 4 5 6 7; do r=$(ev Read '{"file_path":"a"}' | python3 "$H"); done
check "hook is quiet for 7 lookups" '[ -z "$r" ]'
r=$(ev Grep '{"pattern":"a"}' | python3 "$H")
check "hook reminds on the 8th lookup" 'grep -q "additionalContext" <<<"$r"'
for i in 1 2 3 4 5 6 7; do ev Bash '{"command":"cd src && grep -r foo ."}' | python3 "$H"; done
ev Bash '{"command":"cd src && opencode-subagent -r \"where is foo\""}' | python3 "$H"
r=$(ev Read '{"file_path":"a"}' | python3 "$H")
check "a subagent call resets the streak" '[ -z "$r" ]'
big=$(python3 -c 'import json; print(json.dumps("l\n"*600))')
r=$(ev Read '{"file_path":"b"}' "$big" | python3 "$H")
check "hook reminds after 500+ lines" 'grep -q "additionalContext" <<<"$r"'
rm -f "${TMPDIR:-/tmp}/subagent-reminder-$(id -u)-t-$$.json"

# --- claude-cold-resume: a fake `claude` logs its folder and arguments
C="$T/claude/projects/$(sed 's/[^A-Za-z0-9]/-/g' <<<"$T/proj")"; mkdir -p "$C" "$T/proj/sub"
printf '#!/usr/bin/env bash\necho "$PWD | $*" >>"$CLAUDE_LOG"\n' >"$T/bin/claude"; chmod +x "$T/bin/claude"
row() { printf '{"type":"assistant","timestamp":"%s","cwd":"%s","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":%s,"output_tokens":90}}}\n' "$(date -u -d "$1 seconds ago" +%FT%T.000Z)" "${3:-$T/proj}" "$2"; }
{ row 7300 90000; row 7200 150000 "$T/proj/sub"; } >"$C/cold.jsonl"; row 60 150000 >"$C/warm.jsonl"; row 7200 50000 >"$C/small.jsonl"
{ row 7200 150000; echo '{"type":"system","subtype":"compact_boundary"}'; } >"$C/done.jsonl"
R() { local d=$1; shift; : >"$T/log"; (cd "$d" && CLAUDE_LOG="$T/log" CLAUDE_CONFIG_DIR="$T/claude" "$ROOT/claude-cold-resume" "$@"); }
R "$T" cold --model opus; want="$T/proj | -p --resume cold --model haiku /compact
$T/proj | --resume cold --model opus"
check "cold-resume compacts a cold, big session on haiku, then resumes it in its folder" '[ "$(cat "$T/log")" = "$want" ]'
for s in warm small done; do R "$T" "$s"; check "cold-resume only resumes a $s session" '[ "$(cat "$T/log")" = "$T/proj | --resume $s" ]'; done
touch -d '+1 minute' "$C/cold.jsonl"; R "$T/proj"
check "cold-resume without an id takes the folder's newest session" '[ "$(head -1 "$T/log")" = "$T/proj | -p --resume cold --model haiku /compact" ]'
R "$T" nope 2>/dev/null; check "cold-resume refuses an unknown session" '[ $? = 2 ] && [ ! -s "$T/log" ]'

echo; [ $fails = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
