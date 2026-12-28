# Huginn OpenRouter Agent

Huginn agents for [OpenRouter](https://openrouter.ai/) chat completions. Forked from Huginn's `OpenaiLlmAgent`, with structured output and configurable message history.

Add this to Huginn's `.env` (keep any gems already listed):

```
ADDITIONAL_GEMS=huginn_openrouter_agent(github: black-roland/huginn-openrouter-agent)
```

Then `bundle install` and restart Huginn. Create a credential named `openrouter_api_key`.

## OpenrouterLlmAgent

Synchronous `POST /chat/completions`. Dry run performs a real request. Default schedule is `never`.

`memory_messages` is how many previous user and assistant messages are sent with the next request. `0` disables history. The system prompt is always sent and is not counted. Each agent keeps one transcript.

`response_format` is `text`, `json_object`, or `json_schema`. For `json_schema`, set `json_schema` to a raw JSON Schema or to `{ "name", "strict", "schema" }`. Parsed output is added as `json`; the raw text stays in `message`.

`output_mode` `merge` keeps the incoming payload and overlays the completion fields.
