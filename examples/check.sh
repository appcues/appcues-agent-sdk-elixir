#!/usr/bin/env bash
# Runs each example end to end against the stub (no keys, no network beyond Hex), with a short
# scripted chat, and checks that the identify, context (once, then kept by its state), a tool
# load, the app's own tool, a track, the score and traces got through, and that the rated
# answer's trace names the user and the conversation.
set -euo pipefail
cd "$(dirname "$0")"
# No real service: every Appcues, OpenAI and Anthropic setting is unset, so each example uses
# the stub, and each run checks that it did.
for name in $(compgen -e | grep -E '^(APPCUES|ANTHROPIC|OPENAI)_' || true); do unset "$name"; done

# The rated answer's trace: the score names it, and its spans name the user and the
# conversation. The raw examples trace each reply as an SDK turn (`invoke_agent`); the framework
# example has no turn, so its own `chat` span names them, with LangChain's spans in the same
# trace. No span is of a request to Appcues itself.
check_trace() {
  local example=$1 kind=$2 out=$3 trace
  trace=$(grep -oE 'appcues score up on [0-9a-f]{32}' <<<"$out" | head -1 | awk '{print $NF}')
  [ -n "$trace" ] || { echo "$example: no score with a trace id"; exit 1; }
  grep -qE "appcues span [^ ].* trace=$trace user\.id=example-user session\.id=[^ ]+" <<<"$out" ||
    { echo "$example: no span of trace $trace names the user and the conversation"; exit 1; }
  if [ "$kind" = turn ]; then
    grep -qE "appcues span invoke_agent trace=$trace user\.id=example-user" <<<"$out" ||
      { echo "$example: trace $trace has no turn"; exit 1; }
  else
    grep -qE "appcues span chat trace=$trace user\.id=example-user session\.id=" <<<"$out" ||
      { echo "$example: trace $trace has no chat span"; exit 1; }
    grep -qE "appcues span chat gpt-6-luna trace=$trace" <<<"$out" ||
      { echo "$example: trace $trace has no LangChain model call"; exit 1; }
    ! grep -qE "appcues span invoke_agent trace=" <<<"$out" ||
      { echo "$example: an SDK turn was traced"; exit 1; }
  fi
  ! grep -q "(own request traced)" <<<"$out" || { echo "$example: the SDK traced its own request"; exit 1; }
}

(cd stub && mix deps.get && mix format --check-formatted && mix compile --warnings-as-errors)

for example in openai anthropic langchain; do
  echo "== $example"
  cd "$example"
  mix deps.get
  mix format --check-formatted
  mix compile --warnings-as-errors
  out=$(printf "What's a good weekend trip?\nAny ski resorts with good snow?\nWhat are the front desk's hours?\nThat's wrong.\n\n2 y\n" | mix chat)
  echo "$out"
  for expected in "model: stub" "Appcues: stub" "appcues identify example-user" "appcues context: 1 immediate, 1 conditional, new state.*plan=pro" "appcues context: no new items for stub-" "appcues tool load" "open 7 am to 10 pm" "appcues tool track" "appcues score up" "appcues traces received"; do
    grep -q "$expected" <<<"$out" || { echo "$example: missing \"$expected\""; exit 1; }
  done
  ! grep -q "state was lost" <<<"$out" || { echo "$example: Appcues' state was lost"; exit 1; }
  if [ "$example" = langchain ]; then check_trace "$example" framework "$out"; else check_trace "$example" turn "$out"; fi
  cd ..
done

# A turn with no answer keeps no answer, but keeps Appcues' state: Appcues gives an item once,
# so the next turn sends the state back and still works.
for example in openai anthropic; do
  echo "== $example, a turn with no answer"
  out=$(cd "$example" && printf "Say nothing.\nWhat's a good weekend trip?\n\n\n" | mix chat)
  echo "$out"
  for expected in "model: stub" "Appcues: stub" "(no answer; ask again)" "appcues context: no new items for stub-" "You said: What's a good weekend trip?"; do
    grep -qF "$expected" <<<"$out" || { echo "$example: missing \"$expected\""; exit 1; }
  done
  ! grep -q "state was lost" <<<"$out" || { echo "$example: Appcues' state was lost"; exit 1; }
done

# A model call that fails (here a reply the client can't read) fails the turn, and the chat goes
# on: the conversation keeps the Appcues state and text the first message got.
for example in openai anthropic; do
  echo "== $example, a model call that fails"
  out=$(cd "$example" && printf "Garble.\nWhat's a good weekend trip?\n\n\n" | mix chat 2>&1)
  echo "$out"
  for expected in "model: stub" "(the model failed; ask again)" "appcues context: no new items for stub-" "[1] (stub model) You said: What's a good weekend trip?"; do
    grep -qF "$expected" <<<"$out" || { echo "$example: missing \"$expected\""; exit 1; }
  done
  ! grep -q "state was lost" <<<"$out" || { echo "$example: Appcues' state was lost"; exit 1; }
done

# A stream that ends before its terminal event isn't a finished response, even when its text or
# tool call item finished: nothing is kept or rated, and the tool call doesn't run.
echo "== langchain, a stream that ends early"
out=$(cd langchain && printf "Hang up.\nWhat are the front desk's hours? Hang up.\nWhat's a good weekend trip?\n\n\n" | mix chat 2>&1)
echo "$out"
[ "$(grep -cF "(no answer; ask again)" <<<"$out")" = 2 ] || { echo "langchain: an unfinished stream was kept"; exit 1; }
for expected in "model: stub" "[1] (stub model) You said: What's a good weekend trip?"; do
  grep -qF "$expected" <<<"$out" || { echo "langchain: missing \"$expected\""; exit 1; }
done
! grep -qF "open 7 am to 10 pm" <<<"$out" || { echo "langchain: an unfinished tool call ran"; exit 1; }

# A refused write shows its reason: a wrong key, against the local stub.
echo "== openai, a refused write"
out=$(cd openai && printf "\n" | APPCUES_APP_KEY=wrong:key APPCUES_ENDPOINT=http://127.0.0.1:4010/appcues mix chat 2>&1)
echo "$out"
for expected in "model: stub" "Appcues: http://127.0.0.1:4010/appcues" "Appcues agent SDK: identify request failed: {:http, 401, \"unauthorized\"}"; do
  grep -qF "$expected" <<<"$out" || { echo "openai: missing \"$expected\""; exit 1; }
done

# With no Appcues key the SDK's client is disabled: each chat still runs on the stub model, sends
# nothing to Appcues, and takes a rating with nothing reported: a missing key is off and silent.
for example in openai anthropic langchain; do
  echo "== $example, Appcues off"
  out=$(cd "$example" && printf "Any ski resorts with good snow?\nWhat are the front desk's hours?\n\n1 y\n" | STUB_APPCUES=off mix chat 2>&1)
  echo "$out"
  for expected in "model: stub" "Appcues: off (no key)" "You said: Any ski resorts with good snow?" "open 7 am to 10 pm"; do
    grep -qF "$expected" <<<"$out" || { echo "$example, Appcues off: missing \"$expected\""; exit 1; }
  done
  ! grep -qE "\[stub\] appcues|Appcues agent SDK|\*\* \(" <<<"$out" || { echo "$example, Appcues off: something reached Appcues or failed"; exit 1; }
done

echo "== plug"
cd plug
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
log=$(mktemp)
PORT=4001 mix run --no-halt >"$log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null; wait "$server" 2>/dev/null || true' EXIT
for _ in $(seq 1 60); do curl -s -o /dev/null 127.0.0.1:4001/ && break; sleep 1; done
chat() { curl -sN -D "$log.h" -X POST 127.0.0.1:4001/chat -H 'content-type: application/json' -d "$1"; }
header() { awk -F': ' -v name="$1" 'tolower($1)==name{print $2}' "$log.h" | tr -d '\r'; }
out=$(chat '{"user_id":"example-user","message":"Any ski resorts with good snow?"}')
id=$(header x-conversation-id)
answer=$(header x-answer-id)
out+=$(chat "{\"user_id\":\"example-user\",\"conversation_id\":\"$id\",\"message\":\"What are the front desk's hours?\"}")
# A cut-off answer (CRLF-framed) is shown but not kept, and can't be rated; a turn with no answer
# isn't kept either. The next one still works.
out+=$(chat "{\"user_id\":\"example-user\",\"conversation_id\":\"$id\",\"message\":\"Stop early.\"}")
cut_off=$(header x-answer-id)
out+=$(chat "{\"user_id\":\"example-user\",\"conversation_id\":\"$id\",\"message\":\"Say nothing.\"}")
out+=$(chat "{\"user_id\":\"example-user\",\"conversation_id\":\"$id\",\"message\":\"What's a good weekend trip?\"}")
post() { curl -s -o /dev/null -w '%{http_code}' -X POST "127.0.0.1:4001/$1" -H 'content-type: application/json' -d "$2"; }
# A second message while the conversation is answering is turned away.
post chat "{\"user_id\":\"example-user\",\"conversation_id\":\"$id\",\"message\":\"Take your time.\"}" >/dev/null &
slow=$!
sleep 1
overlap=$(post chat "{\"user_id\":\"example-user\",\"conversation_id\":\"$id\",\"message\":\"Hi\"}")
wait "$slow"
status=$(post rate "{\"user_id\":\"example-user\",\"conversation_id\":\"$id\",\"answer_id\":\"$answer\",\"up\":true}")
cut_off_status=$(post rate "{\"user_id\":\"example-user\",\"conversation_id\":\"$id\",\"answer_id\":\"$cut_off\",\"up\":true}")
# A model that fails on a conversation's first message keeps no answer, but keeps Appcues' state.
chat '{"user_id":"example-user","message":"Fail."}' >/dev/null || true
failed=$(header x-conversation-id)
out+=$(chat "{\"user_id\":\"example-user\",\"conversation_id\":\"$failed\",\"message\":\"What's a good weekend trip?\"}")
# Another user's conversation is not found.
other_chat=$(post chat "{\"user_id\":\"other-user\",\"conversation_id\":\"$id\",\"message\":\"Hi\"}")
other_rate=$(post rate "{\"user_id\":\"other-user\",\"conversation_id\":\"$id\",\"answer_id\":\"$answer\",\"up\":true}")
# A malformed or incomplete body is a 400.
bad=$(post chat '{"message":"Hi"}') bad+=" $(post chat 'not json')" bad+=" $(post rate '{"user_id":"example-user"}')"
# Spans and scores are sent in the background: wait for the score and its trace, up to 30 seconds.
for _ in $(seq 1 30); do
  trace=$(grep -oE 'appcues score up on [0-9a-f]{32}' "$log" | head -1 | awk '{print $NF}' || true)
  [ -n "$trace" ] && grep -q "appcues span invoke_agent trace=$trace" "$log" && break
  sleep 1
done
out+=$(cat "$log")
echo "$out"
[ "$status" = 204 ] || { echo "plug: rate answered $status"; exit 1; }
[ "$cut_off_status" = 404 ] || { echo "plug: rating a cut-off answer answered $cut_off_status"; exit 1; }
[ "$overlap" = 409 ] || { echo "plug: a message during another answered $overlap"; exit 1; }
! grep -q "state was lost" <<<"$out" || { echo "plug: Appcues' state was lost"; exit 1; }
[ "$bad" = "400 400 400" ] || { echo "plug: bad bodies answered $bad"; exit 1; }
[ "$other_chat $other_rate" = "404 404" ] || { echo "plug: another user's conversation answered $other_chat, $other_rate"; exit 1; }
for expected in "model: stub" "Appcues: stub" "appcues identify example-user" "appcues context: 1 immediate, 1 conditional, new state plan=pro" "appcues context: no new items for stub-" "appcues tool load" "open 7 am to 10 pm" "(stub model) Cut off" "(no answer; ask again)" "You said: What's a good weekend trip?" "appcues score up" "appcues traces received"; do
  grep -qF "$expected" <<<"$out" || { echo "plug: missing \"$expected\""; exit 1; }
done
check_trace plug turn "$out"

# The same endpoint with no Appcues key: it answers and takes a rating, and sends nothing.
kill "$server" 2>/dev/null; wait "$server" 2>/dev/null || true
echo "== plug, Appcues off"
STUB_APPCUES=off PORT=4001 mix run --no-halt >"$log" 2>&1 &
server=$!
for _ in $(seq 1 60); do curl -s -o /dev/null 127.0.0.1:4001/ && break; sleep 1; done
out=$(chat '{"user_id":"example-user","message":"Any ski resorts with good snow?"}')
status=$(post rate "{\"user_id\":\"example-user\",\"conversation_id\":\"$(header x-conversation-id)\",\"answer_id\":\"$(header x-answer-id)\",\"up\":true}")
sleep 1
out+=$(cat "$log")
echo "$out"
[ "$status" = 204 ] || { echo "plug, Appcues off: rate answered $status"; exit 1; }
for expected in "model: stub" "Appcues: off (no key)" "You said: Any ski resorts with good snow?"; do
  grep -qF "$expected" <<<"$out" || { echo "plug, Appcues off: missing \"$expected\""; exit 1; }
done
! grep -qE "\[stub\] appcues|Appcues agent SDK|\*\* \(" <<<"$out" || { echo "plug, Appcues off: something reached Appcues or failed"; exit 1; }
