require 'json'

module HuginnOpenrouterAgent
  DEFAULT_BASE_URL = 'https://openrouter.ai/api/v1'.freeze
  DEFAULT_MODEL = 'deepseek/deepseek-v4.1-flash-1214'.freeze
  BATCH_ENDPOINT = '/v1/chat/completions'.freeze
  MAX_QUEUE = 200
  MAX_INFLIGHT_BATCHES = 10
  RESPONSE_FORMATS = %w[text json_object json_schema].freeze
  OUTPUT_MODES = %w[clean merge].freeze

  # Pure request, history, and response helpers shared by both agents.
  module Messages
    module_function

    def blank?(value)
      value.nil? || (value.respond_to?(:empty?) && value.empty?)
    end

    def build_messages(system_message:, history:, user_message:)
      messages = []
      messages << { 'role' => 'system', 'content' => system_message.to_s } unless blank?(system_message)
      Array(history).each do |message|
        next unless message.is_a?(Hash)

        role = message['role'] || message[:role]
        content = message['content'] || message[:content]
        next if blank?(role)

        messages << { 'role' => role.to_s, 'content' => content.to_s }
      end
      messages << { 'role' => 'user', 'content' => user_message.to_s }
      messages
    end

    # Keep the newest `limit` messages. Zero or less clears history.
    def remember(history, limit, user_message, assistant_message)
      limit = limit.to_i
      return [] if limit <= 0

      updated = Array(history).filter_map { |message|
        next unless message.is_a?(Hash)

        role = message['role'] || message[:role]
        next if blank?(role)

        content = message['content'] || message[:content]
        { 'role' => role.to_s, 'content' => content.to_s }
      }
      updated << { 'role' => 'user', 'content' => user_message.to_s }
      updated << { 'role' => 'assistant', 'content' => assistant_message.to_s }
      overflow = updated.length - limit
      overflow.positive? ? updated.drop(overflow) : updated
    end

    def load_schema(value)
      parsed = value.is_a?(String) ? JSON.parse(value) : value
      normalize_json_schema(parsed)
    end

    def normalize_json_schema(parsed)
      raise ArgumentError, 'json_schema must be a JSON object' unless parsed.is_a?(Hash)

      if parsed.key?('schema') || parsed.key?(:schema)
        schema = parsed.key?('schema') ? parsed['schema'] : parsed[:schema]
        name = parsed.key?('name') ? parsed['name'] : parsed[:name]
        if parsed.key?('strict')
          strict = parsed['strict']
        elsif parsed.key?(:strict)
          strict = parsed[:strict]
        else
          strict = true
        end
        {
          'name' => blank?(name) ? 'response' : name.to_s,
          'strict' => strict,
          'schema' => schema
        }
      else
        {
          'name' => 'response',
          'strict' => true,
          'schema' => parsed
        }
      end
    end

    def apply_response_format(body, response_format, json_schema_raw)
      case response_format.to_s
      when '', 'text'
        body
      when 'json_object'
        body.merge('response_format' => { 'type' => 'json_object' })
      when 'json_schema'
        body.merge(
          'response_format' => {
            'type' => 'json_schema',
            'json_schema' => load_schema(json_schema_raw)
          }
        )
      else
        raise ArgumentError, "response_format must be text, json_object, or json_schema"
      end
    end

    def chat_request_body(messages:, params:, response_format:, json_schema:, model: nil)
      params ||= {}
      body = { 'messages' => messages }
      body['model'] = model unless blank?(model)
      %w[temperature top_p frequency_penalty presence_penalty].each do |key|
        value = params[key] || params[key.to_sym]
        next if blank?(value)

        body[key] = Float(value)
      end
      max_tokens = params['max_tokens'] || params[:max_tokens]
      unless blank?(max_tokens)
        tokens = Integer(max_tokens)
        raise ArgumentError, 'max_tokens must be a positive integer' if tokens <= 0

        body['max_tokens'] = tokens
      end
      apply_response_format(body, response_format, json_schema)
    end

    def message_text(content)
      case content
      when String
        content
      when Array
        content.filter_map { |part|
          case part
          when String
            part
          when Hash
            part['text'] || part['content'] || part[:text] || part[:content]
          end
        }.join
      when nil
        nil
      else
        content.to_s
      end
    end

    def unwrap_completion(response)
      return response if chat_completion?(response)
      return response unless response.is_a?(Hash)

      %w[body result output].each do |key|
        inner = response[key] || response[key.to_sym]
        return inner if chat_completion?(inner)
      end
      response
    end

    def chat_completion?(response)
      response.is_a?(Hash) && (response['choices'] || response[:choices]).is_a?(Array)
    end

    def completion_fields(response)
      response = unwrap_completion(response)
      return nil unless chat_completion?(response)

      choices = response['choices'] || response[:choices]
      choice = choices.first
      return nil unless choice.is_a?(Hash)

      message = choice['message'] || choice[:message] || {}
      content = message.is_a?(Hash) ? (message['content'] || message[:content]) : message
      {
        'message' => message_text(content),
        'finish_reason' => choice['finish_reason'] || choice[:finish_reason],
        'model' => response['model'] || response[:model],
        'usage' => response['usage'] || response[:usage]
      }
    end

    def parse_json_message(text)
      return nil unless text.is_a?(String)

      stripped = text.strip
      return nil if stripped.empty?

      if stripped.start_with?('```')
        stripped = stripped.sub(/\A```(?:json)?\s*/i, '').sub(/\s*```\z/, '')
      end
      JSON.parse(stripped)
    rescue JSON::ParserError
      nil
    end

    # When history is on, only the oldest queued request can run, and only
    # while nothing is in flight. Otherwise each model becomes one batch.
    def submission_plan(queue, memory_messages, inflight_count)
      items = Array(queue)
      return [] if items.empty?

      if memory_messages.to_i > 0
        return [] if inflight_count.to_i > 0

        return [items.first(1)]
      end

      items.group_by { |item| (item['model'] || item[:model]).to_s }.values
    end
  end
end
