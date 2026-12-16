# frozen_string_literal: true
require "minitest/autorun"
require "yaml"
require_relative "../lib/sorumatik_ocr/credit_alert"

class CreditAlertTest < Minitest::Test
  class FakeRedis
    def initialize; @keys = {}; end
    def set(key, value, ex:, nx:)
      return false if nx && @keys.key?(key)
      @keys[key] = [value, ex]
      true
    end
  end

  def setup
    redis = FakeRedis.new
    Object.const_set(:Discourse, Class.new { define_singleton_method(:redis) { redis } })
    admins = [:owner]
    Object.const_set(:User, Class.new do
      define_singleton_method(:human_users) { self }
      define_singleton_method(:where) { |**filter| filter == { admin: true, active: true } ? admins : raise(filter.inspect) }
    end)
    @sent = sent = []
    Object.const_set(:SystemMessage, Class.new { define_singleton_method(:create_from_system_user) { |user, type| sent << [user, type] } })
    logger = Object.new
    def logger.error(*); end
    Object.const_set(:Rails, Class.new { define_singleton_method(:logger) { logger } })
  end

  def teardown
    %i[Discourse User SystemMessage Rails].each { |name| Object.send(:remove_const, name) }
  end

  def test_admins_get_one_message_per_window
    assert SorumatikOcr::CreditAlert.notify!
    refute SorumatikOcr::CreditAlert.notify!
    assert_equal [%i[owner sorumatik_ai_credit]], @sent
  end

  def test_a_failing_alert_never_raises
    SystemMessage.define_singleton_method(:create_from_system_user) { |*| raise "mail down" }
    refute SorumatikOcr::CreditAlert.notify!
  end

  def test_every_locale_has_the_message
    %w[en tr tr_TR].each do |locale|
      texts = YAML.load_file(File.join(__dir__, "../config/locales/server.#{locale}.yml")).fetch(locale).fetch("system_messages").fetch("sorumatik_ai_credit")
      assert_equal %w[subject_template text_body_template title], texts.keys.sort
      texts.each_value { |text| refute_empty text }
    end
  end
end
