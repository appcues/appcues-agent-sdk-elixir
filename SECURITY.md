# Security

Please do not report security vulnerabilities in public issues.

Report them privately through GitHub: open the **Security** tab of this repository and choose **Report a vulnerability**. We will acknowledge your report and keep you updated while we investigate and fix it. If you can't use GitHub's form, email security@appcues.com.

## What this SDK sends

The SDK runs on your server and sends data to Appcues (`https://otlp.appcues.net`, or `https://otlp.eu.appcues.net` with `endpoint: "https://otlp.eu.appcues.net"`) over HTTPS, verifying the host's certificate:

- The user and group ids and properties you pass in.
- For each chat turn: the user's message, the reply, model and tool call details, token counts, and your `metadata`.
- With tracing (`Appcues.Agent.Tracing.processor/0,1`): by default only spans with a `gen_ai.*` attribute, or a `user.id` or `session.id`, leave your app, with their attributes: your agent's turns, model and tool calls, and a framework's AI spans, not your web requests or database queries. `should_export_span:` narrows that (only your turns) or widens it (an OpenInference framework, or every span, which can include database queries, request URLs and routes, as your instrumentation records them). See [What is sent](README.md#what-is-sent) in the README.

Message text, model input and output, and tool arguments and results go only where you pass them (`input:`, `output:`, `arguments:`, `result:`), as given: the SDK doesn't cut them. When a turn or span fails, its span carries the error's message. The app key is sent only to the Appcues host, never logged, and never in a failure the SDK builds; a response body is passed on as Appcues returned it, and Appcues doesn't echo the key. Never put secrets or personal data in `metadata`.
