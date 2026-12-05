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

echo; [ $fails = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
