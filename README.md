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

## OpenrouterBatchLlmAgent

OpenRouter's inline Batch API (`POST /api/v1/batches`, then poll). This is not OpenAI's file-upload batch API. `receive` only enqueues. `check` submits and polls, so the agent needs a schedule (default `every_10m`). There is no dry run; use `OpenrouterLlmAgent` to test a prompt.

Queued events that share a model are submitted as one batch when `memory_messages` is `0`. When it is greater than 0, only one request is in flight, and its reply is stored before the next request is sent. Requests inside one batch cannot see each other's replies.

A batch is cheaper only when that model's batch price is lower than its sync price. The default model is `deepseek/deepseek-v4.1-flash-1214`.

Options match the synchronous agent. Batch events also include `batch_id`.
