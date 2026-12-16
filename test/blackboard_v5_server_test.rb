# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "yaml"

# Kara Tahta v5 server pieces: rollout flags, structured-output schema
# forwarding and the TTS login switch. Loads the real controllers against
# minimal Discourse stand-ins (same approach as ai_config_limits_test.rb).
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
    attr_accessor :gemini_ai_solve_bot_username, :gemini_tts_require_login,
                  :sorumatik_blackboard_beta_usernames,
                  :sorumatik_blackboard_engine_v5_percent, :sorumatik_blackboard_generation_v5_percent,
                  :sorumatik_blackboard_segment_tts_percent, :sorumatik_blackboard_export_v2_percent,
                  :sorumatik_blackboard_verify_answers_percent, :sorumatik_blackboard_server_quota_percent,
                  :sorumatik_blackboard_answer_mark_percent, :sorumatik_blackboard_lesson_pool_percent,
                  :sorumatik_blackboard_step_build_percent, :sorumatik_blackboard_graph_points_percent,
                  :sorumatik_blackboard_photo_marks_percent,
                  :sorumatik_blackboard_show_figure_percent, :sorumatik_blackboard_end_card_v2_percent,
                  :sorumatik_blackboard_end_quiz_percent, :sorumatik_blackboard_step_explain_percent,
                  :sorumatik_blackboard_step_report_percent, :sorumatik_blackboard_resume_video_percent,
                  :sorumatik_blackboard_figure_request_percent, :sorumatik_blackboard_share_page_percent,
                  :sorumatik_blackboard_summary_card_percent, :sorumatik_blackboard_graph_explorer_percent,
                  :sorumatik_blackboard_disabled_features
  end
end

module SorumatikOcr
  PLUGIN_NAME = "discourse-sorumatik-ocr" unless const_defined?(:PLUGIN_NAME)
end

require_relative "../lib/sorumatik_ocr/security_policy"
require_relative "../lib/sorumatik_ocr/answer_generation"
require_relative "../lib/sorumatik_ocr/blackboard_flags"
require_relative "../lib/sorumatik_ocr/app_flags"
require_relative "../lib/sorumatik_ocr/exam_dates"
require_relative "../lib/sorumatik_ocr/response_schema"
require_relative "../app/controllers/sorumatik_ocr/ai_controller"
require_relative "../app/controllers/sorumatik_ocr/ai_config_controller"

class BlackboardV5ServerTest < Minitest::Test
  FakeUser = Struct.new(:id, :username) do
    def active?; true; end
  end
  FakeRequest = Struct.new(:remote_ip, :headers)
  Flags = SorumatikOcr::BlackboardFlags

  def setup
    SiteSetting.gemini_ai_solve_bot_username = "sorumatik_ai"
    SiteSetting.gemini_tts_require_login = false
    SiteSetting.sorumatik_blackboard_beta_usernames = ""
    SiteSetting.sorumatik_blackboard_disabled_features = ""
    Flags::KEYS.each { |key| SiteSetting.public_send(:"sorumatik_blackboard_#{key}_percent=", 0) }
  end

  # --- flags -------------------------------------------------------------

  def test_every_flag_is_off_by_default
    flags = Flags.for_user(FakeUser.new(7, "ayse"))
    assert_equal Flags::KEYS.sort, flags.keys.sort
    assert(flags.values.none?)
  end

  def test_the_flags_of_3_3_35_are_known
    assert_empty %w[show_figure end_card_v2 end_quiz step_explain step_report resume_video figure_request
                    share_page summary_card graph_explorer] - Flags::KEYS
  end

  def test_hundred_percent_reaches_anonymous_requests_too
    SiteSetting.sorumatik_blackboard_engine_v5_percent = 100
    assert_equal true, Flags.for_user(nil)["engine_v5"]
    assert_equal false, Flags.for_user(nil)["export_v2"]
  end

  def test_partial_rollout_is_stable_and_grows_monotonically
    users = (1..2_000).map { |id| FakeUser.new(id, "u#{id}") }
    SiteSetting.sorumatik_blackboard_engine_v5_percent = 10
    at10 = users.select { |u| Flags.for_user(u)["engine_v5"] }
    assert_equal at10, users.select { |u| Flags.for_user(u)["engine_v5"] }, "same users on every request"
    assert_in_delta 200, at10.size, 60
    SiteSetting.sorumatik_blackboard_engine_v5_percent = 50
    at50 = users.select { |u| Flags.for_user(u)["engine_v5"] }
    assert_empty at10 - at50, "raising the percentage never removes a user"
    assert_equal false, Flags.for_user(nil)["engine_v5"], "anonymous only at 100%"
  end

  def test_flags_use_independent_buckets
    users = (1..2_000).map { |id| FakeUser.new(id, "u#{id}") }
    SiteSetting.sorumatik_blackboard_engine_v5_percent = 50
    SiteSetting.sorumatik_blackboard_export_v2_percent = 50
    same = users.count { |u| Flags.for_user(u).values_at("engine_v5", "export_v2").uniq.size == 1 }
    assert_operator same, :<, 1_400
  end

  def test_beta_usernames_get_every_flag
    SiteSetting.sorumatik_blackboard_beta_usernames = "Dersnotu|qa_user"
    assert(Flags.for_user(FakeUser.new(3, "dersnotu")).values.all?)
    assert(Flags.for_user(FakeUser.new(4, "other")).values.none?)
  end

  def test_a_feature_is_sent_only_while_it_is_switched_off
    refute Flags.for_user(nil).key?("pinned_figure"), "not listed: the app keeps its own default"
    SiteSetting.sorumatik_blackboard_disabled_features = "pinned_figure|video_lesson"
    flags = Flags.for_user(nil)
    assert_equal false, flags["pinned_figure"]
    assert_equal false, flags["video_lesson"]
    refute flags.key?("board_table")
    SiteSetting.sorumatik_blackboard_disabled_features = ""
    refute Flags.for_user(nil).key?("pinned_figure")
  end

  def test_the_off_switch_wins_over_beta_and_rollout
    SiteSetting.sorumatik_blackboard_beta_usernames = "dersnotu"
    SiteSetting.sorumatik_blackboard_answer_mark_percent = 100
    SiteSetting.sorumatik_blackboard_disabled_features = "answer_mark|stage_layout"
    flags = Flags.for_user(FakeUser.new(3, "dersnotu"))
    assert_equal false, flags["answer_mark"]
    assert_equal false, flags["stage_layout"]
    assert_equal true, flags["engine_v5"]
  end

  def test_the_off_switch_ignores_malformed_keys_and_takes_new_ones
    SiteSetting.sorumatik_blackboard_disabled_features = " future_feature ,<script>| |Solid 3D|future_feature"
    assert_equal ["future_feature"], Flags.disabled_features(SiteSetting)
  end

  def test_a_missing_setting_switches_nothing_off
    bare = Object.new
    assert_equal Flags::KEYS.sort, Flags.for_user(nil, site_setting: bare).keys.sort
  end

  def test_the_off_switch_setting_lists_valid_features_and_has_locale_text
    settings = YAML.load_file(File.expand_path("../config/settings.yml", __dir__))["plugins"]
    setting = settings.fetch("sorumatik_blackboard_disabled_features")
    assert_equal "list", setting["type"]
    assert_equal "", setting["default"], "nothing is switched off by an update"
    assert_equal setting["choices"].uniq, setting["choices"]
    assert(setting["choices"].all? { |key| key.match?(Flags::FEATURE_KEY) })
    assert_empty setting["choices"] & Flags::KEYS, "rollout flags have their own percentage"
    { "en" => "en", "tr" => "tr", "tr_TR" => "tr_TR" }.each do |file, root|
      texts = YAML.load_file(File.expand_path("../config/locales/server.#{file}.yml", __dir__))[root]["site_settings"]
      assert texts.key?("sorumatik_blackboard_disabled_features"), file
      assert texts.key?("sorumatik_blackboard_answer_mark_percent"), file
      Flags::KEYS.each do |key|
        assert texts.key?("sorumatik_blackboard_#{key}_percent"), "#{file}: #{key}"
        assert settings.key?("sorumatik_blackboard_#{key}_percent"), key
      end
    end
  end

  def test_ai_config_carries_the_flags_and_never_a_key
    SiteSetting.sorumatik_blackboard_server_quota_percent = 100
    SiteSetting.sorumatik_blackboard_disabled_features = "pinned_figure"
    controller = Class.new(SorumatikOcr::AiConfigController) do
      attr_accessor :current_user
      attr_reader :rendered
      def request
        BlackboardV5ServerTest::FakeRequest.new("127.0.0.1", {})
      end
      def params
        {}
      end
      def render(json:, status: 200)
        (@rendered = { json: json, status: status })
      end
    end.new
    controller.current_user = FakeUser.new(1, "ayse")
    controller.show
    json = controller.rendered[:json]
    assert_equal true, json[:blackboard_flags]["server_quota"]
    assert_equal false, json[:blackboard_flags]["engine_v5"]
    assert_equal false, json[:blackboard_flags]["pinned_figure"]
    assert_equal "", json[:api_key]
  end

  def test_every_flag_has_a_percent_setting_and_locale_text
    settings = YAML.load_file(File.expand_path("../config/settings.yml", __dir__))["plugins"]
    en = YAML.load_file(File.expand_path("../config/locales/server.en.yml", __dir__))["en"]["site_settings"]
    Flags::KEYS.each do |key|
      name = "sorumatik_blackboard_#{key}_percent"
      assert_equal 0, settings.fetch(name)["default"], name
      assert en.key?(name), "#{name} needs an admin description"
    end
    assert_equal false, settings.fetch("gemini_tts_require_login")["default"]
  end

  # --- structured output ---------------------------------------------------

  def test_schema_keeps_supported_keywords_only
    schema = SorumatikOcr::ResponseSchema.sanitize(
      "type" => "object",
      "required" => ["steps"],
      "properties" => {
        "id" => { "type" => "string", "pattern" => "^seg_\\d+$", "minLength" => 3 },
        "steps" => { "type" => "array", "minItems" => 3, "items" => { "$ref" => "#/$defs/Step" } },
      },
      "$defs" => { "Step" => { "type" => "object", "properties" => { "n" => { "type" => "integer", "maximum" => 9 } } } },
    )
    assert_equal({ "type" => "string" }, schema["properties"]["id"])
    assert_equal 3, schema["properties"]["steps"]["minItems"]
    assert_equal 9, schema["$defs"]["Step"]["properties"]["n"]["maximum"]
  end

  def test_schema_accepts_a_json_string_and_rejects_bad_input
    assert_equal({ "type" => "object" }, SorumatikOcr::ResponseSchema.sanitize('{"type":"object"}'))
    assert_nil SorumatikOcr::ResponseSchema.sanitize(nil)
    assert_raises(SorumatikOcr::ResponseSchema::Invalid) { SorumatikOcr::ResponseSchema.sanitize("[1]") }
    assert_raises(SorumatikOcr::ResponseSchema::Invalid) { SorumatikOcr::ResponseSchema.sanitize("{oops") }
    big = { "type" => "object", "description" => "x" * 40_000 }
    assert_raises(SorumatikOcr::ResponseSchema::Invalid) { SorumatikOcr::ResponseSchema.sanitize(big) }
    deep = { "type" => "object" }
    30.times { deep = { "type" => "object", "properties" => { "a" => deep } } }
    assert_raises(SorumatikOcr::ResponseSchema::Invalid) { SorumatikOcr::ResponseSchema.sanitize(deep) }
  end

  class CapturingAiController < SorumatikOcr::AiController
    attr_accessor :params, :current_user
    attr_reader :rendered, :sent_payload

    def request
      BlackboardV5ServerTest::FakeRequest.new("127.0.0.1", {})
    end
    def render(json:, status: 200)
      (@rendered = { json: json, status: status })
    end
    def render_json_error(message, status:)
      (@rendered = { json: { error: message }, status: status })
    end
    def ensure_authenticated_user!
      true
    end
    def ensure_plugin_and_key!
      true
    end
    def enforce_rate_limit!
      true
    end
    def resolve_api_key
      "server-key"
    end

    def call_gemini_sync(_model, _key, payload)
      @sent_payload = payload
      { success: true, text: "{}" }
    end
  end

  def generate(params)
    controller = CapturingAiController.new
    controller.params = params
    controller.current_user = FakeUser.new(1, "ayse")
    controller.generate
    controller
  end

  def test_generate_forwards_the_schema_for_json_requests
    c = generate(prompt: "Çöz", is_json: "true", response_schema: { "type" => "object", "pattern" => "x" })
    config = c.sent_payload[:generationConfig]
    assert_equal "application/json", config[:responseMimeType]
    assert_equal({ "type" => "object" }, config[:responseJsonSchema])
  end

  def test_generate_ignores_the_schema_for_text_requests
    c = generate(prompt: "Çöz", response_schema: { "type" => "object" })
    refute c.sent_payload[:generationConfig].key?(:responseJsonSchema)
  end

  def test_generate_rejects_an_invalid_schema
    c = generate(prompt: "Çöz", is_json: "true", response_schema: "{nope")
    assert_equal 400, c.rendered[:status]
    assert_nil c.sent_payload
  end

  # --- TTS login switch ----------------------------------------------------

  class TtsAuthController < SorumatikOcr::AiController
    attr_accessor :current_user, :client_id
    attr_reader :rendered
    def request
      BlackboardV5ServerTest::FakeRequest.new("127.0.0.1", { "User-Api-Client-Id" => client_id })
    end
    def render_json_error(message, status:)
      (@rendered = { error: message, status: status })
    end
    def ensure_same_origin!
      true
    end
    def check!
      ensure_tts_authorized!
    end
  end

  def tts_auth(user:, client_id:)
    c = TtsAuthController.new
    c.current_user = user
    c.client_id = client_id
    [c.check!, c.rendered]
  end

  def test_tts_login_switch
    mobile = SorumatikOcr::SecurityPolicy::MOBILE_CLIENT_ID
    assert_equal true, tts_auth(user: nil, client_id: mobile).first, "old app builds keep working while the switch is off"
    SiteSetting.gemini_tts_require_login = true
    ok, rendered = tts_auth(user: nil, client_id: mobile)
    assert_equal false, ok
    assert_equal 401, rendered[:status]
    assert_equal true, tts_auth(user: FakeUser.new(1, "ayse"), client_id: mobile).first
  end
end
