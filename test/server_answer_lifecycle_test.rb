# frozen_string_literal: true

require "minitest/autorun"
require "digest"
require "securerandom"

class Numeric
  def minutes; self * 60; end
  def seconds; self; end
  def megabytes; self * 1024 * 1024; end
end

class Time
  def self.current; Time.now; end
end

module SiteSetting
  def self.gemini_ai_solve_enabled; true; end
  def self.gemini_ai_solve_bot_username; "sorumatik_ai"; end
  def self.gemini_ai_solve_rate_limit_per_minute; 60; end
  def self.gemini_ai_solve_model; "gemini-2.5-flash"; end
  def self.gemini_ai_solve_system_prompt; "Prompt"; end
  def self.sorumatik_ai_generation_streaming_enabled; true; end
  def self.gemini_ai_solve_thinking_level; "default"; end
  def self.gemini_ai_solve_category_ids; ""; end
end

module SorumatikOcr
  def self.resolve_api_key; "test-key"; end
end

class MessageBus
  def self.publish(*_args); true; end
end

class FakeLogger
  def info(*); end
  def warn(*); end
  def error(*); end
end

class Rails
  def self.logger
    @logger ||= FakeLogger.new
  end
end

class RateLimiter
  def initialize(*_args); end
  def performed!; true; end
end

class Jobs
  @enqueued = []
  class << self
    attr_accessor :enqueued
    def enqueue(name, args = {}); @enqueued << [name, args]; end
    def enqueue_in(delay, name, args = {}); @enqueued << [name, args, delay]; end
  end
end

class Guardian
  def initialize(*); end
  def can_see?(*); true; end
end

class Post
  def self.types; { regular: 1 }; end
end

require "minitest/mock"
require_relative "../lib/sorumatik_ocr/gemini_answer_stream"
require_relative "../lib/sorumatik_ocr/api_answer_stream"
require_relative "../lib/sorumatik_ocr/answer_generation"

class ServerAnswerLifecycleTest < Minitest::Test
  FakeSource = Struct.new(:id, :topic_id, :user_id, :post_number, :post_type, :deleted_at, :user, :topic, :raw, :custom_fields, :created_at) do
    def with_lock; yield; end
    def reply_to_post; nil; end
  end

  FakeTopic = Struct.new(:id, :first_post, :custom_fields, :tags) do
    def posts
      scope = Object.new
      scope.define_singleton_method(:where) { |*| scope }
      scope.define_singleton_method(:order) { |*| scope }
      scope.define_singleton_method(:limit) { |*| scope }
      scope.define_singleton_method(:to_a) { [] }
      scope.define_singleton_method(:first) { nil }
      scope
    end
  end

  FakeUser = Struct.new(:id, :username)

  FakeGeneration = Struct.new(
    :id, :generation_id, :topic_id, :source_post_id, :user_id, :post_id,
    :state, :sequence, :raw, :metrics, :error, :save_attempts,
    :content_sha256, :execution_id, :heartbeat_at, :provider_completed, :attempts,
    :created_at, :updated_at, :source_post
  ) do
    def with_lock; yield; end
    def terminal?; %w[completed failed].include?(state); end
    def publish!; true; end
    def reload; self; end
    def update!(attrs)
      attrs.each { |k, v| send("#{k}=", v) if respond_to?("#{k}=") }
    end
    def update_columns(attrs)
      update!(attrs)
    end
    def assign_attributes(attrs)
      attrs.each { |k, v| send("#{k}=", v) if respond_to?("#{k}=") }
    end
    def save!
      (@saves ||= []) << raw
    end
    def saves; @saves || []; end
  end

  def setup
    Jobs.enqueued = []
  end

  def test_protocol_3_is_never_client_owned
    source = FakeSource.new(10, 100, 1, 1, 1, nil, FakeUser.new(1, "alice"), nil, "Question", {
      "mobile_answer_protocol" => "3",
      "client_edge_solve" => "false"
    }, Time.now)

    refute SorumatikOcr::AnswerGeneration.client_owned_source?(source)
  end

  def test_protocol_2_remains_client_owned_during_lease
    source = FakeSource.new(10, 100, 1, 1, 1, nil, FakeUser.new(1, "alice"), nil, "Question", {
      "mobile_answer_protocol" => "2",
      "client_edge_solve" => "true"
    }, Time.now)

    assert SorumatikOcr::AnswerGeneration.client_owned_source?(source)
  end

  def test_protocol_3_is_managed_source
    topic = FakeTopic.new(100, nil, {}, [])
    source = FakeSource.new(10, 100, 1, 1, 1, nil, FakeUser.new(1, "alice"), topic, "Question", {
      "mobile_answer_protocol" => "3"
    }, Time.now)

    assert SorumatikOcr::AnswerGeneration.managed_source?(source)
  end

  def protocol_4_source(age_seconds: 0)
    topic = FakeTopic.new(100, nil, {}, [])
    FakeSource.new(10, 100, 1, 1, 1, nil, FakeUser.new(1, "alice"), topic, "Question", {
      "mobile_answer_protocol" => "4",
      "client_edge_solve" => "true"
    }, Time.now - age_seconds)
  end

  def test_protocol_4_is_client_owned_without_a_lease
    assert SorumatikOcr::AnswerGeneration.client_owned_source?(protocol_4_source)
    assert SorumatikOcr::AnswerGeneration.client_owned_source?(protocol_4_source(age_seconds: 3600))
  end

  def test_protocol_4_is_not_started_by_the_server
    source = protocol_4_source
    refute SorumatikOcr::AnswerGeneration.managed_source?(source)
    error = assert_raises(SorumatikOcr::GeminiAnswerStream::Failure) do
      SorumatikOcr::AnswerGeneration.start!(source)
    end
    assert_equal "client_owned_source", error.code
  end

  def test_protocol_4_without_client_flag_stays_server_owned
    source = protocol_4_source
    source.custom_fields["client_edge_solve"] = "false"
    refute SorumatikOcr::AnswerGeneration.client_owned_source?(source)
  end

  def test_client_heartbeat_timeout_defaults_to_60_seconds
    assert_equal 60, SorumatikOcr::AnswerGeneration.client_heartbeat_timeout
  end

  def test_snapshot_without_persist_publishes_without_writing
    gen = FakeGeneration.new(
      1, "gen-uuid", 100, 10, 1, nil,
      "generating", 3, "", {}, nil, 0,
      nil, "worker-1", Time.now, false, 1,
      Time.now, Time.now, nil
    )
    published = []
    gen.define_singleton_method(:publish!) { published << [raw, sequence] }
    runner = SorumatikOcr::AnswerGeneration.new(gen)

    runner.send(:save_snapshot!, "Kısmi", persist: false)
    runner.send(:save_snapshot!, "Kısmi cevap", persist: true)

    assert_equal [["Kısmi", 4], ["Kısmi cevap", 5]], published
    assert_equal ["Kısmi cevap"], gen.saves
  end

  def test_incomplete_provider_cannot_be_persisted_as_completed
    gen = FakeGeneration.new(
      1, "gen-uuid", 100, 10, 1, nil,
      "persisting", 1, "Partial text...", {}, nil, 0,
      nil, "worker-1", Time.now, false, 1, # provider_completed is FALSE
      Time.now, Time.now, FakeSource.new(10, 100, 1, 1, 1, nil, FakeUser.new(1, "alice"), nil, "Q", {}, Time.now)
    )

    runner = SorumatikOcr::AnswerGeneration.new(gen)
    runner.persist!

    refute_equal "completed", gen.state
    assert_equal "persisting", gen.state
    assert_equal "persistence_failed", gen.error[:code]
  end

  def test_transient_error_retries_up_to_3_attempts
    gen = FakeGeneration.new(
      1, "gen-uuid", 100, 10, 1, nil,
      "queued", 0, "", {}, nil, 0,
      nil, nil, nil, false, 0,
      Time.now, Time.now, FakeSource.new(10, 100, 1, 1, 1, nil, FakeUser.new(1, "alice"), FakeTopic.new(100, nil, {}, []), "Q", {}, Time.now)
    )

    runner = SorumatikOcr::AnswerGeneration.new(gen)
    # Simulate a transient connection failure
    SorumatikOcr::GeminiAnswerStream.stub(:new, ->(*){ raise SorumatikOcr::GeminiAnswerStream::Failure.new("upstream_503") }) do
      runner.run!
    end

    assert_equal "queued", gen.state
    assert_equal 1, gen.attempts
    assert gen.error[:retryable]
    assert_equal :sorumatik_generate_answer, Jobs.enqueued.last[0]
  end

  def test_max_attempts_exceeded_fails
    gen = FakeGeneration.new(
      1, "gen-uuid", 100, 10, 1, nil,
      "queued", 0, "", {}, nil, 0,
      nil, nil, nil, false, 3, # already 3 attempts
      Time.now, Time.now, FakeSource.new(10, 100, 1, 1, 1, nil, FakeUser.new(1, "alice"), FakeTopic.new(100, nil, {}, []), "Q", {}, Time.now)
    )

    runner = SorumatikOcr::AnswerGeneration.new(gen)
    runner.run!

    assert_equal "failed", gen.state
    assert_equal "max_attempts_exceeded", gen.error[:code]
  end

  class FakeStream
    def initialize(deltas, error); @deltas, @error = deltas, error; end
    def each_delta
      @deltas.each { |delta| yield delta }
      raise @error if @error
    end
  end

  def with_api_backend
    {
      sorumatik_answer_backend: "api", sorumatik_api_service_token: "tok", sorumatik_answer_api_percent: 100,
      sorumatik_api_beta_usernames: "", sorumatik_api_base_url: "http://172.17.0.1:8000"
    }.each { |name, value| SiteSetting.define_singleton_method(name) { value } }
    yield
  ensure
    %i[sorumatik_answer_backend sorumatik_api_service_token sorumatik_answer_api_percent
       sorumatik_api_beta_usernames sorumatik_api_base_url].each { |name| SiteSetting.singleton_class.send(:remove_method, name) }
  end

  def queued_generation
    FakeGeneration.new(
      1, "gen-uuid", 100, 10, 1, nil, "queued", 0, "", {}, nil, 0, nil, nil, nil, false, 0, Time.now, Time.now,
      FakeSource.new(10, 100, 1, 1, 1, nil, FakeUser.new(1, "alice"), FakeTopic.new(100, nil, {}, []), "Q", {}, Time.now)
    )
  end

  def test_api_failure_before_text_falls_back_to_gemini_once
    gen = queued_generation
    used = []
    api = ->(**) { used << :api; FakeStream.new([], SorumatikOcr::GeminiAnswerStream::Failure.new("provider_503", retryable: true)) }
    direct = ->(**) { used << :gemini; FakeStream.new([], SorumatikOcr::GeminiAnswerStream::Failure.new("provider_503", retryable: true)) }
    with_api_backend do
      SorumatikOcr::ApiAnswerStream.stub(:new, api) do
        SorumatikOcr::GeminiAnswerStream.stub(:new, direct) { SorumatikOcr::AnswerGeneration.new(gen).run! }
      end
    end
    assert_equal %i[api gemini], used
    assert_equal "api", gen.metrics["backend"]
    assert_equal "provider_503", gen.metrics["api_fallback"]
    assert_equal "queued", gen.state  # Both failed transiently: the normal retry path.
  end

  def test_api_failure_after_text_does_not_switch_provider
    gen = queued_generation
    used = []
    api = ->(**) { used << :api; FakeStream.new(["Kısmi "], SorumatikOcr::GeminiAnswerStream::Failure.new("provider_connection_failed")) }
    direct = ->(**) { used << :gemini; FakeStream.new(["x"], nil) }
    with_api_backend do
      SorumatikOcr::ApiAnswerStream.stub(:new, api) do
        SorumatikOcr::GeminiAnswerStream.stub(:new, direct) { SorumatikOcr::AnswerGeneration.new(gen).run! }
      end
    end
    assert_equal %i[api], used
    refute gen.metrics.key?("api_fallback")
  end

  def test_gemini_backend_never_calls_the_api
    gen = queued_generation
    used = []
    direct = ->(**) { used << :gemini; FakeStream.new([], SorumatikOcr::GeminiAnswerStream::Failure.new("provider_503", retryable: true)) }
    SorumatikOcr::ApiAnswerStream.stub(:new, ->(**) { used << :api; raise "must not be used" }) do
      SorumatikOcr::GeminiAnswerStream.stub(:new, direct) { SorumatikOcr::AnswerGeneration.new(gen).run! }
    end
    assert_equal %i[gemini], used
    assert_equal "gemini", gen.metrics["backend"]
  end

  Failure = SorumatikOcr::GeminiAnswerStream::Failure

  # Runs one generation against one scripted Gemini call.
  def run_with(gen, deltas, error, level: "high", model: "gemini-3.8-flash")
    levels = []
    provider = lambda do |**options|
      levels << options[:payload][:generationConfig].dig(:thinkingConfig, :thinkingLevel)
      FakeStream.new(deltas, error && Failure.new(error))
    end
    alerts = []
    runner = SorumatikOcr::AnswerGeneration.new(gen)
    runner.define_singleton_method(:persist!) { gen.update!(state: "completed") }
    SiteSetting.stub(:gemini_ai_solve_thinking_level, level) do
      SiteSetting.stub(:gemini_ai_solve_model, model) do
        SorumatikOcr::CreditAlert.stub(:notify!, -> { alerts << gen.state }) do
          SorumatikOcr::GeminiAnswerStream.stub(:new, provider) { runner.run! }
        end
      end
    end
    [levels, alerts]
  end

  def test_timeout_waits_for_recovery_and_thinks_less_next_time
    gen = queued_generation
    levels, = run_with(gen, [], "generation_timeout")
    assert_equal ["high"], levels
    assert_equal "failed", gen.state
    assert_equal true, gen.error[:retryable]
    assert_match(/haber vereceğiz/, gen.error[:message])
    assert_equal 1, gen.attempts, "a long answer costs money, so it uses up an attempt"
    assert_empty Jobs.enqueued

    gen.update!(state: "queued", metrics: gen.metrics.merge("recover_attempts" => 1))
    levels, = run_with(gen, ["Cevap 4"], nil)
    assert_equal ["medium"], levels
    assert_equal "completed", gen.state
    assert_equal "Cevap 4", gen.raw
  end

  def test_last_recovery_does_not_promise_another_one
    gen = queued_generation
    gen.metrics = { "recover_attempts" => 2, "timed_out" => true }
    run_with(gen, [], "generation_timeout")
    assert_equal 2, gen.metrics["recover_attempts"], "a new run must not reset the recovery count"
    assert_equal "Yanıt tamamlanamadı.", gen.error[:message]
  end

  def test_a_lower_thinking_setting_is_never_raised
    gen = queued_generation
    gen.metrics = { "timed_out" => true }
    levels, = run_with(gen, ["Cevap"], nil, level: "low")
    assert_equal ["low"], levels
  end

  def test_timeout_after_text_is_final
    gen = queued_generation
    run_with(gen, ["Yarım"], "generation_timeout")
    assert_equal "failed", gen.state
    assert_equal "Yarım", gen.raw
    assert_equal false, gen.error[:retryable]
  end

  def test_missing_credit_waits_without_using_attempts_and_alerts_once_failed
    gen = queued_generation
    _, alerts = run_with(gen, [], "provider_402")
    assert_equal "failed", gen.state
    assert_equal true, gen.error[:retryable]
    assert_equal 0, gen.attempts
    assert_match(/haber vereceğiz/, gen.error[:message])
    assert_equal ["failed"], alerts
    assert_empty Jobs.enqueued, "no quick retries: the credit does not come back in seconds"
  end

  def test_provider_outage_is_left_to_recovery_after_three_quick_tries
    gen = queued_generation
    gen.attempts = 2
    _, alerts = run_with(gen, [], "provider_503")
    assert_equal "failed", gen.state
    assert_equal true, gen.error[:retryable]
    assert_equal 0, gen.attempts
    assert_empty alerts
  end

  def test_unknown_errors_stay_final
    gen = queued_generation
    run_with(gen, [], "blocked")
    assert_equal false, gen.error[:retryable]
    assert_equal "Yanıt tamamlanamadı.", gen.error[:message]
  end

  def test_fallback_mark_survives_a_second_run
    gen = queued_generation
    gen.metrics = { "fallback" => true }
    run_with(gen, [], "provider_503")
    assert_equal "queued", gen.state
    assert_equal true, gen.metrics["fallback"]
  end

  def test_quota_exceeded_is_final_and_never_goes_to_gemini
    gen = queued_generation
    used = []
    api = ->(**) { used << :api; FakeStream.new([], SorumatikOcr::GeminiAnswerStream::Failure.new("quota_exceeded")) }
    direct = ->(**) { used << :gemini; FakeStream.new(["free answer"], nil) }
    with_api_backend do
      SorumatikOcr::ApiAnswerStream.stub(:new, api) do
        SorumatikOcr::GeminiAnswerStream.stub(:new, direct) { SorumatikOcr::AnswerGeneration.new(gen).run! }
      end
    end
    assert_equal %i[api], used
    assert_equal "failed", gen.state
    assert_equal "quota_exceeded", gen.error[:code]
    assert_empty Jobs.enqueued
  end
end
