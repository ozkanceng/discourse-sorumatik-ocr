# frozen_string_literal: true

require "minitest/autorun"
require "yaml"

# App shell rollout flag (`app_flags.chat_shell`) in /sorumatik/ai-config.
# Loads the real controller against minimal Discourse stand-ins (same
# approach as blackboard_v5_server_test.rb).
unless Object.method_defined?(:present?)
  Object.class_eval do
    def blank?
      respond_to?(:empty?) ? !!empty? : !self
    end

    def present?
      !blank?
    end

    def presence
      present? ? self : nil
    end
  end
end

class Numeric
  def minute; self * 60; end unless method_defined?(:minute)
end

module ActionController
  module Live; end
end unless defined?(ActionController::Live)

class ApplicationController
  def self.requires_plugin(*); end
  def self.skip_before_action(*); end
end unless defined?(ApplicationController)

class RateLimiter
  class LimitExceeded < StandardError; end
  def initialize(*_args); end
  def performed!; true; end
end unless defined?(RateLimiter)

class Rails
  class NullLogger
    def info(*); end
    def warn(*); end
    def error(*); end
  end

  def self.logger
    @logger ||= NullLogger.new
  end
end unless defined?(Rails)

module I18n
  def self.t(key, default: nil, **)
    default || key.to_s
  end
end unless defined?(I18n)

module SiteSetting
  class << self
    attr_accessor :gemini_ai_solve_bot_username,
                  :sorumatik_app_chat_shell_percent,
                  :sorumatik_app_chat_shell_beta_usernames,
                  :sorumatik_app_private_question_percent,
                  :sorumatik_app_private_question_beta_usernames
  end
end unless defined?(SiteSetting)

module SorumatikOcr
  PLUGIN_NAME = "discourse-sorumatik-ocr" unless const_defined?(:PLUGIN_NAME)
end

require_relative "../lib/sorumatik_ocr/security_policy"
require_relative "../lib/sorumatik_ocr/answer_generation"
require_relative "../lib/sorumatik_ocr/blackboard_flags"
require_relative "../lib/sorumatik_ocr/app_flags"
require_relative "../app/controllers/sorumatik_ocr/ai_controller"
require_relative "../app/controllers/sorumatik_ocr/ai_config_controller"

class AppFlagsTest < Minitest::Test
  FakeUser = Struct.new(:id, :username) do
    def active?; true; end
  end
  FakeRequest = Struct.new(:remote_ip, :headers)
  Flags = SorumatikOcr::AppFlags

  def setup
    SiteSetting.gemini_ai_solve_bot_username = "sorumatik_ai"
    SiteSetting.sorumatik_app_chat_shell_percent = 0
    SiteSetting.sorumatik_app_chat_shell_beta_usernames = ""
    SiteSetting.sorumatik_app_private_question_percent = 0
    SiteSetting.sorumatik_app_private_question_beta_usernames = ""
  end

  def test_off_by_default_for_users_and_guests
    assert_equal({ "chat_shell" => false, "private_question" => false }, Flags.for_user(FakeUser.new(7, "ayse")))
    assert_equal({ "chat_shell" => false, "private_question" => false }, Flags.for_user(nil))
  end

  def test_guests_get_it_only_at_hundred_percent
    SiteSetting.sorumatik_app_chat_shell_percent = 99
    assert_equal false, Flags.for_user(nil)["chat_shell"]
    SiteSetting.sorumatik_app_chat_shell_percent = 100
    assert_equal true, Flags.for_user(nil)["chat_shell"]
  end

  def test_partial_rollout_is_stable_and_grows_monotonically
    users = (1..2_000).map { |id| FakeUser.new(id, "u#{id}") }
    SiteSetting.sorumatik_app_chat_shell_percent = 10
    at10 = users.select { |u| Flags.for_user(u)["chat_shell"] }
    assert_equal at10, users.select { |u| Flags.for_user(u)["chat_shell"] }, "same users on every request"
    assert_in_delta 200, at10.size, 60

    SiteSetting.sorumatik_app_chat_shell_percent = 50
    at50 = users.select { |u| Flags.for_user(u)["chat_shell"] }
    assert_empty at10 - at50, "raising the percentage never removes a user"
  end

  def test_bucket_is_independent_of_other_rollouts
    users = (1..2_000).map { |id| FakeUser.new(id, "u#{id}") }
    shell = users.map { |u| SorumatikOcr::RolloutFlags.bucket("chat_shell", u.id) < 50 }
    api = users.map { |u| SorumatikOcr::RolloutFlags.bucket("app_api", u.id) < 50 }
    same = shell.zip(api).count { |a, b| a == b }
    assert_operator same, :<, 1_400
  end

  def test_beta_usernames_always_get_it
    SiteSetting.sorumatik_app_chat_shell_beta_usernames = "Dersnotu|qa_user"
    assert_equal true, Flags.for_user(FakeUser.new(3, "dersnotu"))["chat_shell"]
    assert_equal false, Flags.for_user(FakeUser.new(4, "other"))["chat_shell"]
    assert_equal false, Flags.for_user(nil)["chat_shell"]
  end

  def test_ai_config_carries_app_flags
    SiteSetting.sorumatik_app_chat_shell_beta_usernames = "ayse"
    controller = Class.new(SorumatikOcr::AiConfigController) do
      attr_accessor :current_user
      attr_reader :rendered

      def request
        AppFlagsTest::FakeRequest.new("127.0.0.1", {})
      end

      def render(json:, status: 200)
        (@rendered = { json: json, status: status })
      end
    end.new
    controller.current_user = FakeUser.new(1, "ayse")
    controller.show
    json = controller.rendered[:json]
    assert_equal 200, controller.rendered[:status]
    assert_equal({ "chat_shell" => true, "private_question" => false }, json[:app_flags])
    assert_equal "", json[:api_key]
  end

  def test_private_question_rollout_flag
    SiteSetting.sorumatik_app_private_question_beta_usernames = "ozkan"
    assert_equal true, Flags.for_user(FakeUser.new(9, "Ozkan"))["private_question"]
    assert_equal false, Flags.for_user(FakeUser.new(10, "ali"))["private_question"]
    assert_equal false, Flags.for_user(nil)["private_question"]

    SiteSetting.sorumatik_app_private_question_percent = 100
    assert_equal true, Flags.for_user(FakeUser.new(10, "ali"))["private_question"]
  end

  def test_settings_default_to_off_and_have_admin_text
    settings = YAML.load_file(File.expand_path("../config/settings.yml", __dir__))["plugins"]
    assert_equal 0, settings.fetch("sorumatik_app_chat_shell_percent")["default"]
    assert_equal "", settings.fetch("sorumatik_app_chat_shell_beta_usernames")["default"]
    assert_equal 0, settings.fetch("sorumatik_app_private_question_percent")["default"]
    assert_equal "", settings.fetch("sorumatik_app_private_question_beta_usernames")["default"]
    %w[en tr tr_TR].each do |locale|
      texts = YAML.load_file(File.expand_path("../config/locales/server.#{locale}.yml", __dir__))[locale]["site_settings"]
      %w[
        sorumatik_app_chat_shell_percent
        sorumatik_app_chat_shell_beta_usernames
        sorumatik_app_private_question_percent
        sorumatik_app_private_question_beta_usernames
      ].each do |name|
        assert texts.key?(name), "#{name} needs #{locale} admin text"
      end
    end
  end
end
