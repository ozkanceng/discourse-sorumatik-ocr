# frozen_string_literal: true
require "minitest/autorun"

class Integer
  def seconds; self; end
  def minute; self * 60; end
  def minutes; self * 60; end
  def hours; self * 3600; end
  def ago; Time.now - self; end
end

module Jobs
  class Scheduled
    def self.every(*); end
  end
  class << self
    attr_accessor :enqueued
    def enqueue(name, args = {}); enqueued << args[:generation_id]; end
  end
end

class Object
  def present?; !to_s.strip.empty?; end
end

module Rails
  def self.logger; @logger ||= Class.new { def info(*); end; def warn(*); end }.new; end
end

module SorumatikOcr
  class AnswerGeneration
    MAX_SECONDS = 220
    MAX_RECOVER_ATTEMPTS = 2
    CREDIT_EXHAUSTED = "provider_402"
  end
  class GeminiAnswerStream
    WRITING_SECONDS = 40
  end
  module SecurityPolicy
    def self.spam_or_ineligible_post?(*); false; end
  end
  class AiGeneration
    class << self
      attr_accessor :rows
      def where(*); self; end
      def find_each(&block); rows.each(&block); end
    end
  end
end

require_relative "../app/jobs/scheduled/sorumatik_recover_answers"

class RecoverAnswersTest < Minitest::Test
  Row = Struct.new(:id, :generation_id, :topic_id, :state, :raw, :error, :metrics, :updated_at, :sequence) do
    def source_post; :post; end
    def with_lock; yield; end
    def update!(attrs); attrs.each { |key, value| self[key] = value }; end
  end

  def row(code, retryable: true, age: 60, recovered: 0, raw: "")
    Row.new(1, "g1", 5, "failed", raw, { "code" => code, "retryable" => retryable }, { "recover_attempts" => recovered }, Time.now - age, 1)
  end

  def recover(generation)
    Jobs.enqueued = []
    SorumatikOcr::AiGeneration.rows = [generation]
    Jobs::SorumatikRecoverAnswers.new.send(:recover_failed_generations!)
    Jobs.enqueued
  end

  def test_credit_failures_wait_ten_minutes_between_tries
    assert_empty recover(row("provider_402", age: 9 * 60))
    assert_equal [1], recover(row("provider_402", age: 11 * 60))
  end

  def test_credit_failures_never_use_up_the_recovery_attempts
    generation = row("provider_402", age: 11 * 60, recovered: 2)
    assert_equal [1], recover(generation)
    assert_equal "queued", generation.state
    assert_equal 2, generation.metrics["recover_attempts"]
  end

  def test_timeouts_are_recovered_twice
    generation = row("generation_timeout", recovered: 1)
    assert_equal [1], recover(generation)
    assert_equal 2, generation.metrics["recover_attempts"]
    assert_empty recover(row("generation_timeout", recovered: 2))
  end

  def test_a_ready_answer_is_saved_not_generated_again
    generation = row("persistence_failed", raw: "Hazır cevap")
    recover(generation)
    assert_equal "persisting", generation.state
  end

  def test_final_errors_stay_final
    assert_empty recover(row("quota_exceeded", retryable: false))
    assert_empty recover(row("blocked", retryable: false))
  end
end
