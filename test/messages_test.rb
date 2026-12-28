require 'minitest/autorun'
require_relative '../lib/huginn_openrouter_agent/messages'

class MessagesTest < Minitest::Test
  Messages = HuginnOpenrouterAgent::Messages

  def test_build_messages_skips_blank_system_and_keeps_history
    messages = Messages.build_messages(
      system_message: '',
      history: [{ 'role' => 'user', 'content' => 'earlier' }, { 'role' => 'assistant', 'content' => 'reply' }],
      user_message: 'now'
    )

    assert_equal [
      { 'role' => 'user', 'content' => 'earlier' },
      { 'role' => 'assistant', 'content' => 'reply' },
      { 'role' => 'user', 'content' => 'now' }
    ], messages
  end

  def test_remember_keeps_the_newest_messages_and_zero_clears
    history = Messages.remember([], 3, 'one', 'two')
    history = Messages.remember(history, 3, 'three', 'four')

    assert_equal [
      { 'role' => 'assistant', 'content' => 'two' },
      { 'role' => 'user', 'content' => 'three' },
      { 'role' => 'assistant', 'content' => 'four' }
    ], history
    assert_equal [], Messages.remember(history, 0, 'x', 'y')
  end

  def test_raw_schema_is_wrapped_and_wrapper_is_kept
    wrapped = Messages.load_schema('{"type":"object","properties":{"ok":{"type":"boolean"}}}')
    assert_equal 'response', wrapped['name']
    assert_equal true, wrapped['strict']
    assert_equal 'object', wrapped['schema']['type']

    explicit = Messages.load_schema('name' => 'dialogue', 'strict' => false, 'schema' => { 'type' => 'object' })
    assert_equal 'dialogue', explicit['name']
    assert_equal false, explicit['strict']
  end

  def test_chat_body_omits_blank_params_and_adds_json_mode
    body = Messages.chat_request_body(
      model: 'deepseek/deepseek-v4.1-flash-1214',
      messages: [{ 'role' => 'user', 'content' => 'hi' }],
      params: { 'temperature' => '', 'max_tokens' => '40' },
      response_format: 'json_object',
      json_schema: ''
    )

    assert_equal 'deepseek/deepseek-v4.1-flash-1214', body['model']
    assert_equal 40, body['max_tokens']
    refute body.key?('temperature')
    assert_equal({ 'type' => 'json_object' }, body['response_format'])
  end

  def test_completion_fields_and_fenced_json
    fields = Messages.completion_fields(
      'choices' => [{ 'message' => { 'content' => "```json\n{\"ok\":true}\n```" }, 'finish_reason' => 'stop' }],
      'model' => 'm',
      'usage' => { 'total_tokens' => 3 }
    )

    assert_equal "```json\n{\"ok\":true}\n```", fields['message']
    assert_equal true, Messages.parse_json_message(fields['message'])['ok']
  end

  def test_wrapped_completion_is_unwrapped
    fields = Messages.completion_fields('body' => { 'choices' => [{ 'message' => { 'content' => 'hi' } }] })
    assert_equal 'hi', fields['message']
  end

  def test_submission_plan_is_sequential_only_when_memory_is_on
    queue = [
      { 'model' => 'a', 'custom_id' => '1' },
      { 'model' => 'a', 'custom_id' => '2' },
      { 'model' => 'b', 'custom_id' => '3' }
    ]

    assert_equal [queue.first(1)], Messages.submission_plan(queue, 4, 0)
    assert_equal [], Messages.submission_plan(queue, 4, 1)
    assert_equal [
      [queue[0], queue[1]],
      [queue[2]]
    ], Messages.submission_plan(queue, 0, 2)
  end
end
