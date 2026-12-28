require 'json'
require 'uri'
require_relative '../messages'

module OpenrouterLlmConcern
  extend ActiveSupport::Concern

  RETRYABLE_STATUSES = [408, 409, 425, 429, 500, 502, 503, 504].freeze
  DEFAULT_TIMEOUT = 60

  included do
    include WebRequestConcern
  end

  OPTIONS_MARKDOWN = <<~MD.freeze
    * `api_key` - OpenRouter API key. Use `{% credential openrouter_api_key %}`.
    * `base_url` - API base URL. Default: `https://openrouter.ai/api/v1`.
    * `model` - Model id. Default: `deepseek/deepseek-v4.1-flash-1214`.
    * `system_message` - System prompt. Always sent, and not counted as history.
    * `user_message` - User message. Supports [Liquid](https://github.com/huginn/huginn/wiki/Formatting-Events-using-Liquid).
    * `temperature` - Optional sampling temperature between 0 and 2. Omitted when blank.
    * `max_tokens` - Optional maximum tokens to generate.
    * `top_p` - Optional nucleus sampling parameter.
    * `frequency_penalty` - Optional penalty between -2.0 and 2.0.
    * `presence_penalty` - Optional penalty between -2.0 and 2.0.
    * `response_format` - `text` (default), `json_object`, or `json_schema`.
    * `json_schema` - Required for `json_schema`. A raw JSON Schema, or an OpenRouter wrapper with `name`, `strict`, and `schema`. A raw schema is sent as `response` with `strict: true`.
    * `memory_messages` - How many previous user and assistant messages to resend. `0` disables history. This agent keeps a single transcript.
    * `output_mode` - `clean` (default) or `merge` to copy the incoming payload under the completion fields.
    * `request_timeout` - Timeout in seconds. Default: 60. Max: 600.
    * `expected_receive_period_in_days` - How often you expect events to arrive.
  MD

  def default_options
    {
      'api_key' => '{% credential openrouter_api_key %}',
      'base_url' => HuginnOpenrouterAgent::DEFAULT_BASE_URL,
      'model' => HuginnOpenrouterAgent::DEFAULT_MODEL,
      'system_message' => 'You are a helpful assistant.',
      'user_message' => '{{ message }}',
      'temperature' => '',
      'max_tokens' => '',
      'top_p' => '',
      'frequency_penalty' => '',
      'presence_penalty' => '',
      'response_format' => 'text',
      'json_schema' => '',
      'memory_messages' => '0',
      'output_mode' => 'clean',
      'request_timeout' => DEFAULT_TIMEOUT.to_s,
      'expected_receive_period_in_days' => '1'
    }
  end

  def validate_options
    errors.add(:base, 'api_key is required') unless options['api_key'].present?
    errors.add(:base, 'model is required') unless options['model'].present?
    errors.add(:base, 'user_message is required') unless options['user_message'].present?

    validate_static_inclusion('response_format', HuginnOpenrouterAgent::RESPONSE_FORMATS)
    validate_static_inclusion('output_mode', HuginnOpenrouterAgent::OUTPUT_MODES)

    if static_option?(options['response_format']) && options['response_format'].to_s == 'json_schema'
      if options['json_schema'].blank?
        errors.add(:base, 'json_schema is required when response_format is json_schema')
      elsif !options['json_schema'].is_a?(String) || static_option?(options['json_schema'])
        begin
          HuginnOpenrouterAgent::Messages.load_schema(options['json_schema'])
        rescue JSON::ParserError, ArgumentError => e
          errors.add(:base, "json_schema must be a JSON object: #{e.message}")
        end
      end
    end

    if options['memory_messages'].present? && options['memory_messages'].to_s !~ /\A\d+\z/
      errors.add(:base, 'memory_messages must be a non-negative integer (0 disables history)')
    end

    if static_option?(options['temperature']) && options['temperature'].present?
      temperature = begin
        Float(options['temperature'])
      rescue ArgumentError, TypeError
        nil
      end
      errors.add(:base, 'temperature must be between 0 and 2') unless temperature && temperature >= 0 && temperature <= 2
    end

    if static_option?(options['max_tokens']) && options['max_tokens'].present?
      errors.add(:base, 'max_tokens must be a positive integer') unless options['max_tokens'].to_s =~ /\A[1-9]\d*\z/
    end

    if static_option?(options['base_url']) && options['base_url'].present?
      begin
        uri = URI.parse(options['base_url'])
        unless uri.is_a?(URI::HTTP) && uri.host
          errors.add(:base, 'base_url must be an http(s) URL')
        end
      rescue URI::InvalidURIError
        errors.add(:base, 'base_url must be an http(s) URL')
      end
    end

    if options['request_timeout'].present? && static_option?(options['request_timeout'])
      timeout = options['request_timeout'].to_i
      if timeout <= 0
        errors.add(:base, 'request_timeout must be a positive number of seconds')
      elsif timeout > 600
        errors.add(:base, 'request_timeout cannot exceed 600 seconds')
      end
    end

    if options['expected_receive_period_in_days'].present? && options['expected_receive_period_in_days'].to_i <= 0
      errors.add(:base, 'expected_receive_period_in_days must be a positive number')
    end

    validate_web_request_options!
  end

  def working?
    return false if recent_error_logs?

    period = interpolated['expected_receive_period_in_days'].presence
    return true unless period

    last_receive_at && last_receive_at > period.to_i.days.ago
  end

  private

  def static_option?(value)
    text = value.to_s
    !text.include?('{{') && !text.include?('{%')
  end

  def validate_static_inclusion(name, allowed)
    value = options[name]
    return if value.blank? || !static_option?(value)
    return if allowed.include?(value.to_s)

    errors.add(:base, "#{name} must be one of: #{allowed.join(', ')}")
  end

  def memory_messages_limit
    interpolated['memory_messages'].to_i
  end

  def history_for_request
    limit = memory_messages_limit
    return [] unless limit.positive?

    Array(memory['messages']).last(limit)
  end

  def generation_params_from(source)
    {
      'temperature' => source['temperature'],
      'max_tokens' => source['max_tokens'],
      'top_p' => source['top_p'],
      'frequency_penalty' => source['frequency_penalty'],
      'presence_penalty' => source['presence_penalty']
    }
  end

  def assign_memory(key, value)
    self.memory = memory.merge(key.to_s => value)
  end

  def append_history!(user_message, assistant_message)
    limit = memory_messages_limit
    return if limit <= 0

    assign_memory(
      'messages',
      HuginnOpenrouterAgent::Messages.remember(memory['messages'], limit, user_message, assistant_message)
    )
  end

  def emit_completion(event: nil, event_payload: nil, output_mode: nil, response_format: nil, user_message: nil, response: nil, extra: nil)
    fields = HuginnOpenrouterAgent::Messages.completion_fields(response)
    unless fields
      error 'OpenRouter response did not include a chat completion choice'
      return nil
    end

    payload = {}
    if output_mode.to_s == 'merge'
      source = event_payload || (event.payload if event)
      payload = source.respond_to?(:deep_dup) ? source.deep_dup : source.dup if source
    end

    payload = payload.merge(
      'message' => fields['message'].to_s,
      'finish_reason' => fields['finish_reason'],
      'model' => fields['model'],
      'usage' => fields['usage'],
      'full_response' => response
    )
    payload = payload.merge(extra) if extra.is_a?(Hash)

    if %w[json_object json_schema].include?(response_format.to_s)
      parsed = HuginnOpenrouterAgent::Messages.parse_json_message(fields['message'])
      if parsed
        payload['json'] = parsed
      else
        error 'OpenRouter structured output was not valid JSON'
      end
    end

    created = create_event(payload: payload)
    append_history!(user_message, fields['message']) if created
    created
  end

  def openrouter_base_uri
    raw = interpolated['base_url'].presence || HuginnOpenrouterAgent::DEFAULT_BASE_URL
    URI(raw.to_s.sub(%r{/?\z}, '/'))
  end

  def openrouter_url(path)
    openrouter_base_uri + path.to_s.delete_prefix('/')
  end

  def openrouter_timeout
    raw = interpolated['request_timeout'].presence
    seconds = raw ? raw.to_i : DEFAULT_TIMEOUT
    seconds = DEFAULT_TIMEOUT if seconds <= 0
    NetworkTimeout.timeout(seconds)
  end

  def openrouter_connection
    timeout = openrouter_timeout
    Faraday.new(
      ssl: { verify: !boolify(options['disable_ssl_verification']) },
      request: {
        timeout: timeout,
        open_timeout: NetworkTimeout.open_timeout(timeout)
      }
    ) do |builder|
      builder.response :json
      builder.headers[:user_agent] = user_agent
      if (proxy = request_proxy)
        builder.proxy = proxy
      end
      builder.use Faraday::Request::HttpOnly
      builder.request :json
      builder.request :gzip

      case backend = faraday_backend
      when :typhoeus
        require "faraday/#{backend}"
        builder.adapter backend, accept_encoding: nil
      when :httpclient, :em_http
        require "faraday/#{backend}"
        builder.adapter backend
      end
    end
  end

  # Hash/Array on success, :retry when the caller should try later,
  # :not_found on HTTP 404, nil after a hard failure has been logged.
  def openrouter_json(method, path, body = nil, params: nil)
    key = interpolated['api_key'].to_s
    if key.strip.empty?
      error 'api_key is blank'
      return nil
    end

    response = openrouter_connection.run_request(
      method,
      openrouter_url(path),
      body,
      { 'Authorization' => "Bearer #{key}" }
    ) do |request|
      request.params.update(params) if params
    end

    parsed = parse_response_body(response.body)
    return parsed if response.success?
    return :not_found if response.status == 404

    message = extract_api_error(parsed) || parsed
    summary = "#{method.to_s.upcase} #{path}: #{message.to_s[0, 500]}"
    if RETRYABLE_STATUSES.include?(response.status)
      log "OpenRouter HTTP #{response.status} #{summary}"
      return :retry
    end

    error "OpenRouter HTTP #{response.status} #{summary}"
    nil
  rescue Faraday::TimeoutError => e
    error "OpenRouter request timed out after #{openrouter_timeout}s: #{e.message}"
    :retry
  rescue Faraday::Error => e
    error "OpenRouter connection failed: #{e.message}"
    :retry
  end

  def parse_response_body(body)
    case body
    when Hash, Array, nil
      body
    when String
      return nil if body.strip.empty?

      JSON.parse(body)
    else
      body
    end
  rescue JSON::ParserError
    body
  end

  def extract_api_error(parsed)
    return unless parsed.is_a?(Hash)

    err = parsed['error'] || parsed['message']
    case err
    when Hash
      err['message'] || err.to_s
    else
      err
    end
  end

  def row_error_message(row)
    return 'response was empty' unless row.is_a?(Hash)

    err = row['error']
    message =
      case err
      when Hash
        err['message'] || (err.empty? ? nil : err.to_s)
      when String
        err unless err.strip.empty?
      when nil, false
        nil
      else
        err.to_s
      end
    return message if message
    return nil if row['response'].is_a?(Hash)

    'response was empty'
  end
end
