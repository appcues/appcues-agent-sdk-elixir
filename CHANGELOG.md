# Changelog

All notable changes to this project are documented here. The project follows [Semantic Versioning](https://semver.org). Until 1.0, a minor version may include breaking changes, and each one is called out below.

Changes to event names or attribute names are breaking changes for Appcues analytics and are always listed.

## Unreleased

First public release: identify, group, track, score, session context and the context tool, and Listen tracing. See the README.

- Configuration in one `config :appcues_agent` block, read at every call, so a key set after boot is picked up. `client: {app, key}` names a second app's block.
- Without a key, or with `enabled: false`, the SDK is off and silent. A bad config value is reported to `on_error` and never crashes your app.
- Listen: `with_turn/3`, `start_turn/2`, model and tool call spans, and `start_mcp_tool_call/3`, as OpenTelemetry spans.
- `Appcues.Agent.Tracing.processor/0`, a span processor that sends agent spans to Appcues and keeps your other spans in your service. `should_export_span:` chooses what is sent.
- `usage:` takes the usage object from OpenAI, Anthropic or LangChain as it came.
- Act: `context/2` gets each turn's context, and `tool/0` with `handle_tool_call/3` runs the `appcues_agent_context` tool. Both fail open.
- `identify/3`, `group/4`, `track/4` and `score/3` write to Appcues in the background.
- `flush/1` and `shutdown/0,1` for scripts and releases.
- `on_error` hears every failure; `http:` takes a stub transport for tests.
