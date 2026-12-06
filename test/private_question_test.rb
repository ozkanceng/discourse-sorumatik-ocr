# frozen_string_literal: true

require "minitest/autorun"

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
  def day; self * 86_400; end unless method_defined?(:day)
end

class ApplicationController
  def self.requires_plugin(*); end
  def self.skip_before_action(*); end
end unless defined?(ApplicationController)

class RateLimiter
  class LimitExceeded < StandardError; end
  class << self
    attr_accessor :next_exceed
  end
  def initialize(*_args); end
  def performed!
    raise LimitExceeded if self.class.next_exceed
    true
  end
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
    attr_accessor :gemini_ai_solve_enabled,
                  :gemini_ai_solve_bot_username,
                  :gemini_ai_solve_category_ids,
                  :sorumatik_app_chat_shell_percent,
                  :sorumatik_app_chat_shell_beta_usernames,
                  :sorumatik_app_private_question_percent,
                  :sorumatik_app_private_question_beta_usernames
  end
end unless defined?(SiteSetting)

class Post
  def self.types
    { regular: 1 }
  end
end unless defined?(Post)

class Guardian
  def initialize(_user); end
  def can_see?(_topic); true; end
end unless defined?(Guardian)

class PostCreator
  class << self
    attr_accessor :last_user, :last_opts, :stub_post
  end

  def self.create!(user, opts)
    self.last_user = user
    self.last_opts = opts
    stub_post
  end
end unless defined?(PostCreator)

module SorumatikOcr
  PLUGIN_NAME = "discourse-sorumatik-ocr" unless const_defined?(:PLUGIN_NAME)
end

require_relative "../lib/sorumatik_ocr/security_policy"
require_relative "../lib/sorumatik_ocr/rollout_flags"
require_relative "../lib/sorumatik_ocr/app_flags"
require_relative "../lib/sorumatik_ocr/answer_generation"
require_relative "../app/controllers/sorumatik_ocr/private_questions_controller"

class PrivateQuestionTest < Minitest::Test
  FakeUser = Struct.new(:id, :username, :active_flag, :silenced_flag, :suspended_flag) do
    def active?; active_flag.nil? ? true : active_flag; end
    def silenced?; !!silenced_flag; end
    def suspended?; !!suspended_flag; end
  end

  FakeTopic = Struct.new(:id, :title, :pm_flag, :custom_fields, :category_id, :first_post) do
    def private_message?; !!pm_flag; end
    def save_custom_fields(_force = false); @saved = true; end
    def saved_custom_fields?; !!@saved; end
    def tags; nil; end
  end

  FakePost = Struct.new(:id, :post_number, :post_type, :deleted_at, :user, :topic, :custom_fields, :raw, :reply_to_post)

  FakeRequest = Struct.new(:remote_ip, :headers)

  def setup
    SiteSetting.gemini_ai_solve_enabled = true
    SiteSetting.gemini_ai_solve_bot_username = "Akademik_Rehber"
    SiteSetting.gemini_ai_solve_category_ids = ""
    SiteSetting.sorumatik_app_private_question_percent = 0
    SiteSetting.sorumatik_app_private_question_beta_usernames = "ozkan"
    RateLimiter.next_exceed = false
    PostCreator.last_user = nil
    PostCreator.last_opts = nil
    PostCreator.stub_post = nil
  end

  def build_controller(user:, params:)
    controller = Class.new(SorumatikOcr::PrivateQuestionsController) do
      attr_accessor :current_user, :params
      attr_reader :rendered

      def request
        PrivateQuestionTest::FakeRequest.new("127.0.0.1", { "User-Api-Key" => "test-key" })
      end

      def render(json:, status: 200)
        @rendered = { json: json, status: status }
      end
    end.new
    controller.current_user = user
    controller.params = params
    controller
  end

  def test_requires_authenticated_active_user
    c = build_controller(user: nil, params: { title: "Eğik atış", raw: "50 m/s hızla atılan cisim" })
    c.create
    assert_equal 401, c.rendered[:status]
  end

  def test_rejects_when_feature_flag_disabled_for_user
    c = build_controller(user: FakeUser.new(42, "other"), params: { title: "Eğik atış", raw: "50 m/s hızla atılan cisim" })
    c.create
    assert_equal 403, c.rendered[:status]
    assert_equal "private_question_disabled", c.rendered[:json][:error_code]
  end

  def test_validates_title_and_raw_length
    user = FakeUser.new(1, "ozkan")
    c_short_title = build_controller(user: user, params: { title: "ab", raw: "Yeterince uzun soru metni" })
    c_short_title.create
    assert_equal 400, c_short_title.rendered[:status]

    c_short_raw = build_controller(user: user, params: { title: "Fizik sorusu", raw: "kısa" })
    c_short_raw.create
    assert_equal 400, c_short_raw.rendered[:status]
  end

  def test_creates_pm_strictly_addressed_to_ai_bot_and_ignores_client_recipient
    user = FakeUser.new(1, "ozkan")
    topic = FakeTopic.new(501, "Fizik sorusu", true, {}, nil, nil)
    post = FakePost.new(901, 1, 1, nil, user, topic, {}, "50 m/s ile atılan cismin menzili kaçtır?", nil)
    PostCreator.stub_post = post

    c = build_controller(
      user: user,
      params: {
        title: "Fizik sorusu",
        raw: "50 m/s ile atılan cismin menzili kaçtır?",
        category_id: "20",
        target_usernames: "victim_user",
        sorumatik_ai_backend: "api",
        sorumatik_client_tier: "premium",
      }
    )
    c.create

    assert_equal 200, c.rendered[:status]
    assert_equal true, c.rendered[:json][:success]
    assert_equal 501, c.rendered[:json][:topic_id]
    assert_equal 901, c.rendered[:json][:source_post_id]
    assert_equal true, c.rendered[:json][:is_private_question]

    # Security: recipient is ALWAYS the configured AI bot, never client-supplied target_usernames.
    assert_equal "private_message", PostCreator.last_opts[:archetype]
    assert_equal "Akademik_Rehber", PostCreator.last_opts[:target_usernames]
    assert_equal true, PostCreator.last_opts[:skip_validations]
    assert_equal "true", PostCreator.last_opts[:custom_fields]["sorumatik_private_question"]
    assert_equal "3", PostCreator.last_opts[:custom_fields]["mobile_answer_protocol"]
    assert_equal "api", PostCreator.last_opts[:custom_fields]["sorumatik_ai_backend"]
    assert_equal "premium", PostCreator.last_opts[:custom_fields]["sorumatik_client_tier"]
    assert_equal "true", topic.custom_fields["sorumatik_private_question"]
    assert_equal "20", topic.custom_fields["sorumatik_category_id"]
    assert_equal true, topic.saved_custom_fields?
  end

  def test_rate_limit_returns_429
    RateLimiter.next_exceed = true
    c = build_controller(
      user: FakeUser.new(1, "ozkan"),
      params: { title: "Fizik sorusu", raw: "50 m/s hızla atılan cisim menzili" }
    )
    c.create
    assert_equal 429, c.rendered[:status]
    assert_equal "rate_limited", c.rendered[:json][:error_code]
  end

  def test_question_topic_accepts_private_question_pm_and_rejects_regular_dms
    SiteSetting.gemini_ai_solve_category_ids = "6|163"

    private_q = FakeTopic.new(10, "Özel soru", true, { "sorumatik_private_question" => "true" }, nil, nil)
    regular_dm = FakeTopic.new(11, "Merhaba", true, {}, nil, nil)
    study_pm = FakeTopic.new(12, "Quiz sonucu", true, { "ai_module_handled" => "true" }, nil, nil)

    assert_equal true, SorumatikOcr::AnswerGeneration.question_topic?(private_q)
    assert_equal false, SorumatikOcr::AnswerGeneration.question_topic?(regular_dm)
    assert_equal false, SorumatikOcr::AnswerGeneration.question_topic?(study_pm)
  end

  def test_managed_source_allows_private_question_follow_up_without_mention
    user = FakeUser.new(1, "ozkan")
    first = FakePost.new(100, 1, 1, nil, user, nil, { "sorumatik_private_question" => "true" }, "İlk soru", nil)
    topic = FakeTopic.new(10, "Özel soru", true, { "sorumatik_private_question" => "true" }, nil, first)
    first.topic = topic
    follow_up = FakePost.new(102, 3, 1, nil, user, topic, {}, "İkinci adımı biraz daha açar mısın?", nil)

    assert_equal true, SorumatikOcr::AnswerGeneration.managed_source?(follow_up)
  end

  def test_charge_for_uses_private_question_feature_for_first_post_and_follow_up_later
    user = FakeUser.new(1, "ozkan")
    priv_first = FakePost.new(201, 1, 1, nil, user, nil, {
      "sorumatik_ai_backend" => "api",
      "sorumatik_private_question" => "true",
      "sorumatik_client_tier" => "free",
    }, "Özel soru", nil)
    priv_topic = FakeTopic.new(20, "Özel", true, { "sorumatik_private_question" => "true" }, nil, priv_first)
    priv_first.topic = priv_topic
    priv_followup = FakePost.new(203, 3, 1, nil, user, priv_topic, {}, "Devam sorusu", nil)

    pub_first = FakePost.new(301, 1, 1, nil, user, nil, {
      "sorumatik_ai_backend" => "api",
      "sorumatik_client_tier" => "premium",
    }, "Genel soru", nil)
    pub_topic = FakeTopic.new(30, "Genel", false, {}, 20, pub_first)
    pub_first.topic = pub_topic

    assert_equal(
      { feature: "private_question", key: "qa:post:201", tier: "free" },
      SorumatikOcr::AnswerBackend.charge_for(priv_first)
    )
    assert_equal(
      { feature: "follow_up", key: "qa:post:203", tier: "free" },
      SorumatikOcr::AnswerBackend.charge_for(priv_followup)
    )
    assert_equal(
      { feature: "ask_question", key: "qa:post:301", tier: "premium" },
      SorumatikOcr::AnswerBackend.charge_for(pub_first)
    )
  end
end
