# frozen_string_literal: true
require "minitest/autorun"
require_relative "../lib/sorumatik_ocr/gemini_answer_stream"

class GeminiAnswerStreamTest < Minitest::Test
  Stream = SorumatikOcr::GeminiAnswerStream
  Response = Struct.new(:code, :chunks, :headers) do
    def [](key); (headers || {})[key]; end
    def read_body
      chunks.each { |chunk| chunk.is_a?(Exception) ? raise(chunk) : yield(chunk) }
    end
  end

  def frame(text = "Çözüm: ığüşöç", finish: "STOP", thought: false)
    parts = [{ text: text, thought: thought }]
    "data: #{JSON.generate(candidates: [{ content: { parts: parts }, finishReason: finish }], usageMetadata: { thoughtsTokenCount: 12 })}\n\n"
  end

  def run_stream(responses, deadline: 3, &callback)
    metrics = {}
    requests = []
    transport = Object.new
    transport.define_singleton_method(:request) do |request, &block|
      requests << request
      block.call(responses.shift || raise("Unexpected extra provider request"))
    end
    provider = Stream.new(model: "gemini-2.5-flash", api_key: "test-key", payload: {},
                          deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline, metrics: metrics)
    provider.define_singleton_method(:sleep) { |_| } # No wall-clock backoff in unit tests.
    text = +""
    Net::HTTP.stub(:start, ->(*_args, &block) { block.call(transport) }) do
      provider.each_delta { |delta| text << delta; callback.call(delta) if callback }
    end
    [text, metrics, requests]
  end

  def test_split_utf8_and_thought_filtering
    bytes = (frame("private reasoning", finish: nil, thought: true) + frame).bytes.map { |b| b.chr }
    text, metrics, requests = run_stream([Response.new("200", bytes)])
    assert_equal "Çözüm: ığüşöç", text
    assert_equal 12, metrics.dig("tokens", "thoughtsTokenCount")
    assert_equal "test-key", requests.first["x-goog-api-key"]
    refute_includes requests.first.path, "test-key"
  end

  def test_one_transient_retry_before_output_uses_same_key
    _, metrics, requests = run_stream([Response.new("429", []), Response.new("200", [frame])])
    assert_equal 2, metrics["provider_attempts"]
    assert_equal ["test-key", "test-key"], requests.map { |r| r["x-goog-api-key"] }
  end

  def test_no_retry_after_partial_text
    emitted = []
    responses = [Response.new("200", [frame("partial", finish: nil), EOFError.new("disconnected")]), Response.new("200", [frame])]
    error = assert_raises(Stream::Failure) { run_stream(responses) { |delta| emitted << delta } }
    assert_equal ["partial"], emitted
    assert_equal 1, responses.length
    assert_equal "provider_connection_failed", error.code
  end

  def test_eof_without_stop_is_not_success
    error = assert_raises(Stream::Failure) { run_stream([Response.new("200", [frame("partial", finish: nil)])]) }
    assert_equal "incomplete_stream", error.code
  end

  def test_token_limit_is_not_success
    error = assert_raises(Stream::Failure) { run_stream([Response.new("200", [frame("partial", finish: "MAX_TOKENS")])]) }
    assert_equal "incomplete_max_tokens", error.code
  end

  def test_thought_only_stop_is_not_an_answer
    error = assert_raises(Stream::Failure) { run_stream([Response.new("200", [frame("secret", thought: true)])]) }
    assert_equal "incomplete_stream", error.code
  end

  def test_authorization_errors_are_not_retried
    responses = [Response.new("403", []), Response.new("200", [frame])]
    assert_raises(Stream::Failure) { run_stream(responses) }
    assert_equal 1, responses.length
  end

  def test_transient_failure_stops_after_two_attempts
    responses = [Response.new("503", []), Response.new("503", []), Response.new("200", [frame])]
    assert_raises(Stream::Failure) { run_stream(responses) }
    assert_equal 1, responses.length
  end

  def test_retry_after_cannot_extend_absolute_deadline
    responses = [Response.new("429", [], { "retry-after" => "10" }), Response.new("200", [frame])]
    error = assert_raises(Stream::Failure) { run_stream(responses, deadline: 0.1) }
    assert_equal "generation_timeout", error.code
    assert_equal 1, responses.length
  end

  # chunks: [seconds since the start, bytes]; the clock jumps as they are read.
  def timed_stream(chunks, deadline: 220)
    now = 1000.0
    reply = Response.new("200", nil)
    reply.define_singleton_method(:read_body) { |&block| chunks.each { |at, chunk| now = 1000.0 + at; block.call(chunk) } }
    http = Object.new
    http.define_singleton_method(:request) { |_request, &block| block.call(reply) }
    text = +""
    result = :ok
    Process.stub(:clock_gettime, ->(*_) { now }) do
      provider = Stream.new(model: "gemini-3.8-flash", api_key: "k", payload: {}, metrics: {}, deadline: 1000.0 + deadline)
      Net::HTTP.stub(:start, ->(*_args, **_options, &block) { block.call(http) }) { provider.each_delta { |delta| text << delta } }
    rescue Stream::Failure => e
      result = e.code
    end
    [result, text]
  end

  def test_an_answer_being_written_is_not_cut_at_the_deadline
    assert_equal [:ok, "Uzun cevap"], timed_stream([[215, frame("Uzun ", finish: nil)], [240, frame("cevap")]])
  end

  def test_writing_time_is_limited_too
    assert_equal ["generation_timeout", "Uzun "], timed_stream([[215, frame("Uzun ", finish: nil)], [256, frame("cevap")]])
  end

  def test_early_text_does_not_shorten_the_deadline
    assert_equal [:ok, "Uzun cevap"], timed_stream([[5, frame("Uzun ", finish: nil)], [200, frame("cevap")]])
  end

  def test_keep_alive_pings_do_not_extend_the_deadline
    ping = ": ping\n\n"
    assert_equal ["generation_timeout", ""], timed_stream([[210, ping], [225, ping], [230, frame("geç")]])
  end

  def test_without_text_the_deadline_still_holds
    assert_equal ["generation_timeout", ""], timed_stream([[221, frame("geç")]])
  end

  def test_malformed_frame_cannot_succeed
    error = assert_raises(Stream::Failure) { run_stream([Response.new("200", ["data: {broken}\n\n"])]) }
    assert_equal "invalid_stream_frame", error.code
  end
end
