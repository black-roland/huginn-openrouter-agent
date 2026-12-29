require 'securerandom'

module Agents
  class OpenrouterBatchLlmAgent < Agent
    include OpenrouterLlmConcern

    default_schedule 'every_10m'

    STALE_AFTER = 96.hours
    STALE_AFTER_LABEL = '96 hours'.freeze

    description do
      <<~MD
        The OpenRouter Batch LLM Agent enqueues chat completions and finishes them through OpenRouter's Batch API (`POST /api/v1/batches`, then poll). Give it a schedule. The default is every minute. There is no dry run; use Openrouter LLM Agent to test a prompt against `/chat/completions`.

        `receive` only stores the rendered request. `check` submits queued requests and polls batches that are already in flight. This is OpenRouter's inline batch API, not OpenAI's file-upload batch API.

        With `memory_messages` set to `0`, queued events that use the same model are sent as one batch. Requests in a batch run in parallel and cannot see each other's replies. With `memory_messages` greater than 0, one request is in flight at a time, and its reply is appended before the next request is submitted.

        A batch costs less only when that model's batch price is below its synchronous price. Unfinished work is discarded after #{STALE_AFTER_LABEL}.

        ### Configuration

        #{OpenrouterLlmConcern::OPTIONS_MARKDOWN}
      MD
    end

    event_description <<~MD
      Events match Openrouter LLM Agent, plus the OpenRouter batch id:

          {
            "message": "The assistant's response text",
            "json": { },
            "finish_reason": "stop",
            "model": "deepseek/deepseek-v4.1-flash-1214",
            "usage": { },
            "batch_id": "batch_...",
            "full_response": { }
          }

      `json` is present only for structured output that parses. Incoming fields are kept when `output_mode` is `merge`.
    MD

    def receive(incoming_events)
      drop_stale_work
      incoming_events.sort_by { |event| event.id.to_i }.each do |event|
        interpolate_with(event) do
          enqueue(event)
        end
      end
    end

    def check
      drop_stale_work
      poll_batches
      submit_available
    end

    private

    def enqueue(event)
      queue = queue_items
      if queue.size >= HuginnOpenrouterAgent::MAX_QUEUE
        error "OpenRouter batch queue is full (#{HuginnOpenrouterAgent::MAX_QUEUE}). Event #{event&.id} was not queued."
        return
      end

      item = {
        'custom_id' => unique_custom_id(event, queue),
        'event_id' => event&.id,
        'created_at' => Time.now.utc.iso8601,
        'user_message' => interpolated['user_message'].to_s,
        'system_message' => interpolated['system_message'].to_s,
        'model' => interpolated['model'].to_s,
        'output_mode' => interpolated['output_mode'].to_s,
        'response_format' => interpolated['response_format'].to_s,
        'json_schema' => snapshot_schema,
        'temperature' => interpolated['temperature'].to_s,
        'max_tokens' => interpolated['max_tokens'].to_s,
        'top_p' => interpolated['top_p'].to_s,
        'frequency_penalty' => interpolated['frequency_penalty'].to_s,
        'presence_penalty' => interpolated['presence_penalty'].to_s
      }
      if item['output_mode'] == 'merge' && event
        payload = event.payload
        item['event_payload'] = payload.respond_to?(:deep_dup) ? payload.deep_dup : payload.dup
      end

      assign_memory('queue', queue + [item])
      log "Queued #{item['custom_id']} for an OpenRouter batch"
    end

    def snapshot_schema
      value = interpolated['json_schema']
      value.is_a?(Hash) ? value : value.to_s
    end

    def unique_custom_id(event, queue)
      base = event&.id ? "evt-#{event.id}" : "evt-#{SecureRandom.hex(8)}"
      taken = queue.map { |item| item['custom_id'] }
      taken = queue.map { |item| item['custom_id'] }
      batches_hash.each_value do |batch|
        Array(batch['items']).each { |item| taken << item['custom_id'] }
      end
      return base unless taken.include?(base)

      "#{base}-#{SecureRandom.hex(2)}"
    end

    def queue_items
      value = memory['queue']
      value.is_a?(Array) ? value : []
    end

    def batches_hash
      value = memory['batches']
      value.is_a?(Hash) ? value : {}
    end

    def drop_stale_work
      queue = queue_items
      fresh, stale = queue.partition { |item| fresh?(item['created_at']) }
      stale.each do |item|
        error "Discarding queued OpenRouter request #{item['custom_id']} after #{STALE_AFTER_LABEL}"
      end
      assign_memory('queue', fresh) if stale.any?

      batches_hash.each do |batch_id, record|
        next if record.is_a?(Hash) && fresh?(record['submitted_at'])

        error "Discarding OpenRouter batch #{batch_id} after #{STALE_AFTER_LABEL}"
        forget_batch(batch_id)
      end
    end

    def fresh?(timestamp)
      time = Time.zone.parse(timestamp.to_s)
      time && time >= STALE_AFTER.ago
    rescue ArgumentError, TypeError
      false
    end

    def poll_batches
      batches_hash.keys.each do |batch_id|
        poll_batch(batch_id.to_s)
      end
    end

    def poll_batch(batch_id)
      record = memory.dig('batches', batch_id)
      return unless record.is_a?(Hash)

      result = openrouter_json(:get, "batches/#{batch_id}")
      case result
      when :retry, nil
        return
      when :not_found
        error "OpenRouter batch #{batch_id} was not found. Discarding #{Array(record['items']).size} request(s)."
        forget_batch(batch_id)
        return
      end

      unless result.is_a?(Hash)
        error "OpenRouter batch #{batch_id} returned an unexpected response"
        return
      end

      case result['status'].to_s
      when 'validating', 'in_progress', 'finalizing', ''
        nil
      when 'completed', 'failed', 'expired', 'cancelled'
        finalize_batch(batch_id, record, result)
      else
        log "OpenRouter batch #{batch_id} has status #{result['status']}"
      end
    end

    def finalize_batch(batch_id, record, result)
      status = result['status'].to_s
      rows = result_rows(batch_id, result)
      if rows == :retry
        return if status == 'completed'

        error "OpenRouter batch #{batch_id} #{status}: #{extract_api_error(result) || 'no results'}"
        forget_batch(batch_id)
        return
      end

      if !rows.is_a?(Array) || rows.empty?
        error "OpenRouter batch #{batch_id} #{status} with no results: #{extract_api_error(result) || 'no details'}"
        forget_batch(batch_id)
        return
      end

      by_id = {}
      rows.each do |row|
        next unless row.is_a?(Hash)

        by_id[row['custom_id'].to_s] = row
      end

      succeeded = 0
      Array(record['items']).each do |item|
        row = by_id[item['custom_id'].to_s]
        if row.nil?
          error "OpenRouter batch #{batch_id} has no result for #{item['custom_id']}"
          next
        end
        if (message = row_error_message(row))
          error "OpenRouter request #{item['custom_id']} failed: #{message}"
          next
        end

        emit_completion(
          event_payload: item['event_payload'],
          output_mode: item['output_mode'],
          response_format: item['response_format'],
          user_message: item['user_message'],
          response: row['response'],
          extra: { 'batch_id' => batch_id }
        ) && (succeeded += 1)
      end

      log "OpenRouter batch #{batch_id} #{status} (#{succeeded}/#{Array(record['items']).size} emitted)"
      forget_batch(batch_id)
    end

    def result_rows(batch_id, result)
      inline = result['results'].is_a?(Array) ? result['results'] : nil
      fetched = fetch_all_results(batch_id)
      case fetched
      when Array
        return fetched if fetched.any? || inline.nil?

        inline
      when :not_found
        return inline if inline

        :not_found
      else
        return inline if inline

        :retry
      end
    end

    def fetch_all_results(batch_id)
      rows = []
      cursor = nil
      50.times do
        params = { 'limit' => 1000 }
        params['cursor'] = cursor if cursor.present?
        page = openrouter_json(:get, "batches/#{batch_id}/results", params: params)
        return page unless page.is_a?(Hash)

        rows.concat(Array(page['data']))
        break unless page['has_more']

        cursor = page['next_cursor']
        break if cursor.blank?
      end
      rows
    end

    def submit_available
      queue = queue_items
      inflight = batches_hash.size
      if inflight >= HuginnOpenrouterAgent::MAX_INFLIGHT_BATCHES
        log "Leaving #{queue.size} OpenRouter request(s) queued; #{inflight} batches are already in flight" if queue.any?
        return
      end

      plan = HuginnOpenrouterAgent::Messages.submission_plan(queue, memory_messages_limit, inflight)
      consumed = []
      plan.each do |group|
        break if batches_hash.size >= HuginnOpenrouterAgent::MAX_INFLIGHT_BATCHES

        consumed.concat(submit_group(group))
      end
      return if consumed.empty?

      assign_memory('queue', queue.reject { |item| consumed.include?(item['custom_id']) })
    end

    # Returns custom ids to remove from the queue. Raises nothing.
    # On a retryable submit failure, only requests that can never be sent are returned.
    def submit_group(group)
      requests = []
      dropped = []
      group.each do |item|
        requests << { 'custom_id' => item['custom_id'], 'body' => body_for(item) }
      rescue JSON::ParserError, ArgumentError, TypeError => e
        error "OpenRouter request #{item['custom_id']} was not submitted: #{e.message}"
        dropped << item['custom_id']
      end
      return dropped if requests.empty?

      model = group.find { |item| requests.any? { |request| request['custom_id'] == item['custom_id'] } }
      model = model && model['model'].to_s
      if model.nil? || model.empty?
        requests.each { |request| error "model is blank for #{request['custom_id']}" }
        return dropped + requests.map { |request| request['custom_id'] }
      end

      result = openrouter_json(:post, 'batches', {
        'endpoint' => HuginnOpenrouterAgent::BATCH_ENDPOINT,
        'model' => model,
        'requests' => requests
      })
      return dropped if result == :retry

      unless result.is_a?(Hash) && result['id'].present?
        error "OpenRouter batch was not accepted: #{result.to_s[0, 300]}" unless result.nil?
        return dropped + requests.map { |request| request['custom_id'] }
      end

      kept = group.select { |item| requests.any? { |request| request['custom_id'] == item['custom_id'] } }
      store_batch(result['id'], kept)
      log "Submitted OpenRouter batch #{result['id']} with #{kept.size} request(s) for #{model}"
      dropped + kept.map { |item| item['custom_id'] }
    end

    def body_for(item)
      HuginnOpenrouterAgent::Messages.chat_request_body(
        messages: HuginnOpenrouterAgent::Messages.build_messages(
          system_message: item['system_message'],
          history: history_for_request,
          user_message: item['user_message']
        ),
        params: item,
        response_format: item['response_format'],
        json_schema: item['json_schema']
      )
    end

    def store_batch(batch_id, items)
      batches = batches_hash.dup
      batches[batch_id.to_s] = {
        'submitted_at' => Time.now.utc.iso8601,
        'items' => items
      }
      assign_memory('batches', batches)
    end

    def forget_batch(batch_id)
      batches = batches_hash.dup
      batches.delete(batch_id)
      batches.delete(batch_id.to_s)
      assign_memory('batches', batches)
    end
  end
end
