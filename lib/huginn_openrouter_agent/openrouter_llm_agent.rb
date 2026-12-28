module Agents
  class OpenrouterLlmAgent < Agent
    include OpenrouterLlmConcern

    can_dry_run!
    no_bulk_receive!
    default_schedule 'never'

    description do
      <<~MD
        The OpenRouter LLM Agent sends a synchronous chat completion and emits the response.

        It talks to OpenRouter by default, and to any other service that implements `POST /v1/chat/completions`. Dry run performs a real request. History shown in the dry-run result is not saved.

        ### Configuration

        #{OpenrouterLlmConcern::OPTIONS_MARKDOWN}
        The system prompt is sent on every request. Only user and assistant messages are stored, up to `memory_messages` (the newest ones).

        ### Event handling

        `user_message` is interpolated with each incoming event. `check` runs the same request without an event.

        When `response_format` is `json_object` or `json_schema` and the text parses, the event also includes `json`.
      MD
    end

    event_description <<~MD
      Events look like this:

          {
            "message": "The assistant's response text",
            "json": { },
            "finish_reason": "stop",
            "model": "deepseek/deepseek-v4.1-flash-1214",
            "usage": {
              "prompt_tokens": 50,
              "completion_tokens": 100,
              "total_tokens": 150
            },
            "full_response": { }
          }

      `json` is present only for structured output that parses. Incoming fields are kept when `output_mode` is `merge`.
    MD

    def receive(incoming_events)
      incoming_events.each do |event|
        interpolate_with(event) do
          perform_completion(event)
        end
      end
    end

    def check
      perform_completion
    end

    private

    def perform_completion(event = nil)
      user_message = interpolated['user_message'].to_s
      response_format = interpolated['response_format'].to_s
      body = HuginnOpenrouterAgent::Messages.chat_request_body(
        model: interpolated['model'],
        messages: HuginnOpenrouterAgent::Messages.build_messages(
          system_message: interpolated['system_message'],
          history: history_for_request,
          user_message: user_message
        ),
        params: generation_params_from(interpolated),
        response_format: response_format,
        json_schema: interpolated['json_schema']
      )
      result = openrouter_json(:post, 'chat/completions', body)
      return unless result.is_a?(Hash)

      emit_completion(
        event: event,
        output_mode: interpolated['output_mode'],
        response_format: response_format,
        user_message: user_message,
        response: result
      )
    rescue JSON::ParserError, ArgumentError, TypeError => e
      error "OpenRouter request was not sent: #{e.message}"
    end
  end
end
