# Plug: a streamed chat endpoint

A chat endpoint on Plug and Bandit that streams each answer from OpenAI's Responses API (called with Req) as it arrives, with Listen and Act together. The code is in [`lib/web/router.ex`](lib/web/router.ex).

A Phoenix controller uses the same loop: `send_chunked/2`, then `chunk/2` for each piece of text, all inside `Agent.with_turn/3`, so the turn ends when the answer has.

## Run it

With no keys it runs against the local stub (`../stub`), like the other examples. To use the real services, set the keys in `.env.example` (see the [examples README](../README.md#use-the-real-services)).

```bash
cd examples/plug
mix deps.get
mix run --no-halt          # listens on port 4000, or PORT
```

Then, from another terminal:

```bash
curl -N -D - -X POST localhost:4000/chat -H 'content-type: application/json' \
  -d '{"user_id": "example-user", "message": "Any ski resorts with good snow?"}'
```

The answer streams in. The `x-conversation-id` header names the conversation: send it back as `conversation_id` to continue it. A conversation takes one message at a time; another while it answers gets a 409. `x-answer-id` is the answer's id, for a rating, once the answer completes:

```bash
curl -X POST localhost:4000/rate -H 'content-type: application/json' \
  -d '{"user_id": "example-user", "conversation_id": "<id>", "answer_id": "<answer id>", "up": true}'
```

## What reaches Appcues

- **Listen, out of the box:** the SDK's span processor in `config/runtime.exs` sends the spans Appcues uses (any with a `gen_ai.*` attribute, or `user.id` or `session.id`), here the turn's, model calls' and tool calls'. With no Appcues key the SDK is disabled, and the endpoint still answers and takes ratings.
- **Name the user and the conversation:** each request makes its own session from the user and the conversation's id, and the turn below puts them on its span as `user.id` and `session.id`. An app with OpenTelemetry request spans (`opentelemetry_bandit`, `opentelemetry_phoenix`) can set the two on its request span instead. A new conversation writes the user's profile with `identify`, in the background; `context` gets the properties its targeting needs itself.
- **More control, with a turn:** nothing else traces Req, so each message is a turn, with a model call span per request to OpenAI, ended with the usage from `response.completed`. Only an answer that completed is kept, with its turn's trace id, and only it can be rated, by its id. A blank answer, one cut off, or one whose client went away is not kept, and the turn ends without an error. Only a completed response's tool calls run.
- **Act:** each turn asks Appcues for context with the conversation's stored `state`, and saves the new state and text at once, apart from the answer, so a failed model call doesn't lose them. The text joins the conversation as a developer message with the next completed answer. The model can call the Appcues tool, beside the app's own `check_hours`; calls are routed by name, and a turn makes at most 5 model calls.

The conversations live in memory (an ETS table) for the example; your app keeps the messages, Appcues' state and text and each answer's trace id with its conversation record, and holds its per-conversation lock in its database or a process per conversation.
