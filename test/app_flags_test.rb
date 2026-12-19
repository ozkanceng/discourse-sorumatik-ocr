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
                  :sorumatik_app_private_question_beta_usernames,
                  :sorumatik_app_pro_after_answer_percent, :sorumatik_app_guest_question_percent,
                  :sorumatik_app_lesson_shelf_percent, :sorumatik_app_exam_goal_percent,
                  :sorumatik_app_reminders_v2_percent, :sorumatik_app_beta_usernames,
                  :sorumatik_app_design_v2_percent, :sorumatik_app_center_camera_percent,
                  :sorumatik_app_cinematic_guide_percent,
                  :sorumatik_exam_date_lgs, :sorumatik_exam_date_tyt, :sorumatik_exam_date_ayt,
                  :sorumatik_exam_dates_confirmed
  end
end unless defined?(SiteSetting)

module SorumatikOcr
  PLUGIN_NAME = "discourse-sorumatik-ocr" unless const_defined?(:PLUGIN_NAME)
end

require_relative "../lib/sorumatik_ocr/security_policy"
require_relative "../lib/sorumatik_ocr/answer_generation"
require_relative "../lib/sorumatik_ocr/blackboard_flags"
require_relative "../lib/sorumatik_ocr/app_flags"
require_relative "../lib/sorumatik_ocr/exam_dates"
require_relative "../app/controllers/sorumatik_ocr/ai_controller"
require_relative "../app/controllers/sorumatik_ocr/ai_config_controller"

class AppFlagsTest < Minitest::Test
  FakeUser = Struct.new(:id, :username) do
    def active?; true; end
  end
  FakeRequest = Struct.new(:remote_ip, :headers)
  Flags = SorumatikOcr::AppFlags
  NEW_KEYS = %w[pro_after_answer guest_question lesson_shelf exam_goal reminders_v2 design_v2 center_camera cinematic_guide].freeze
  VISITOR = "3f2b8c1e-5d4a-4b6f-9c7d-0a1b2c3d4e5f"

  def setup
    SiteSetting.gemini_ai_solve_bot_username = "sorumatik_ai"
    Flags::KEYS.each { |key| set_percent(key, 0) }
    SiteSetting.sorumatik_app_chat_shell_beta_usernames = ""
    SiteSetting.sorumatik_app_private_question_beta_usernames = ""
    SiteSetting.sorumatik_app_beta_usernames = ""
    SiteSetting.sorumatik_exam_date_lgs = "2027-06-13"
    SiteSetting.sorumatik_exam_date_tyt = "2027-06-19"
    SiteSetting.sorumatik_exam_date_ayt = "2027-06-20"
    SiteSetting.sorumatik_exam_dates_confirmed = false
  end

  def set_percent(key, value)
    SiteSetting.public_send(:"sorumatik_app_#{key}_percent=", value)
  end

  def test_off_by_default_for_users_and_guests
    assert_equal %w[chat_shell private_question] + NEW_KEYS, Flags::KEYS
    off = Flags::KEYS.to_h { |key| [key, false] }
    assert_equal off, Flags.for_user(FakeUser.new(7, "ayse"))
    assert_equal off, Flags.for_user(nil)
    assert_equal off, Flags.for_user(nil, visitor: VISITOR)
  end

  def test_a_visitor_gets_a_stable_share_of_the_flags_that_work_without_login
    visitors = (1..2_000).map { |n| format("%08x-0000-4000-8000-%012x", n, n) }
    Flags::KEYS.each { |key| set_percent(key, 50) }
    Flags::VISITOR_KEYS.each do |key|
      on = visitors.select { |id| Flags.for_user(nil, visitor: id)[key] }
      assert_in_delta 1_000, on.size, 120, key
      assert_equal on, visitors.select { |id| Flags.for_user(nil, visitor: id.upcase)[key] }
    end
    (Flags::KEYS - Flags::VISITOR_KEYS).each do |key|
      assert(visitors.none? { |id| Flags.for_user(nil, visitor: id)[key] }, "#{key} needs a login")
    end
  end

  def test_only_a_uuid_counts_as_a_visitor
    set_percent("guest_question", 99)
    [nil, "", "7", "ayse", "#{VISITOR}x", "x\n#{VISITOR}", ["a"], { "a" => 1 }].each do |id|
      assert_equal false, Flags.for_user(nil, visitor: id)["guest_question"], id.inspect
    end
    set_percent("guest_question", 100)
    assert_equal true, Flags.for_user(nil)["guest_question"]
  end

  def test_the_account_decides_after_the_login
    set_percent("lesson_shelf", 50)
    users = (1..200).map { |id| FakeUser.new(id, "u#{id}") }
    users.each { |user| assert_equal Flags.for_user(user)["lesson_shelf"], Flags.for_user(user, visitor: VISITOR)["lesson_shelf"] }
  end

  def test_one_list_of_test_accounts_for_the_new_flags
    SiteSetting.sorumatik_app_beta_usernames = "Dersnotu"
    assert_equal NEW_KEYS, Flags.for_user(FakeUser.new(3, "dersnotu")).select { |_, on| on }.keys
  end

  def test_exam_dates_come_from_the_settings
    assert_equal({ "lgs" => "2027-06-13", "tyt" => "2027-06-19", "ayt" => "2027-06-20", "confirmed" => false },
                 SorumatikOcr::ExamDates.current)
    SiteSetting.sorumatik_exam_date_lgs = " 2027-06-06 "
    SiteSetting.sorumatik_exam_date_tyt = "2027-02-31"
    SiteSetting.sorumatik_exam_date_ayt = "20 Haziran"
    SiteSetting.sorumatik_exam_dates_confirmed = true
    assert_equal({ "lgs" => "2027-06-06", "tyt" => nil, "ayt" => nil, "confirmed" => true }, SorumatikOcr::ExamDates.current)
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
      attr_accessor :current_user, :params
      attr_reader :rendered

      def request
        AppFlagsTest::FakeRequest.new("127.0.0.1", {})
      end

      def render(json:, status: 200)
        (@rendered = { json: json, status: status })
      end
    end.new
    controller.params = {}
    controller.current_user = FakeUser.new(1, "ayse")
    controller.show
    json = controller.rendered[:json]
    assert_equal 200, controller.rendered[:status]
    assert_equal Flags::KEYS.to_h { |key| [key, key == "chat_shell"] }, json[:app_flags]
    assert_equal "2027-06-19", json[:exam_dates]["tyt"]
    assert_equal "", json[:api_key]

    bucket = SorumatikOcr::RolloutFlags.bucket("guest_question", VISITOR)
    controller.current_user = nil
    controller.params = { visitor: VISITOR }
    [[bucket, false], [bucket + 1, true]].each do |percent, expected|
      set_percent("guest_question", percent)
      controller.show
      assert_equal expected, controller.rendered[:json][:app_flags]["guest_question"]
    end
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
    percents = Flags::KEYS.map { |key| "sorumatik_app_#{key}_percent" }
    betas = %w[sorumatik_app_chat_shell_beta_usernames sorumatik_app_private_question_beta_usernames sorumatik_app_beta_usernames]
    dates = SorumatikOcr::ExamDates::EXAMS.map { |exam| "sorumatik_exam_date_#{exam}" }
    percents.each { |name| assert_equal [0, 0, 100], settings.fetch(name).values_at("default", "min", "max"), name }
    betas.each { |name| assert_equal "", settings.fetch(name)["default"], name }
    dates.each { |name| assert_match Regexp.new(settings.fetch(name)["regex"]), settings[name]["default"] }
    assert_equal false, settings.fetch("sorumatik_exam_dates_confirmed")["default"]
    %w[en tr tr_TR].each do |locale|
      texts = YAML.load_file(File.expand_path("../config/locales/server.#{locale}.yml", __dir__))[locale]["site_settings"]
      (percents + betas + dates + ["sorumatik_exam_dates_confirmed"]).each do |name|
        assert texts.key?(name), "#{name} needs #{locale} admin text"
      end
    end
  end
end
