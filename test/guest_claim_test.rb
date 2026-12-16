# frozen_string_literal: true

require "minitest/autorun"

# POST /sorumatik/guest-claim against minimal Discourse stand-ins (same
# approach as private_question_test.rb).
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
  def self.skip_before_action(*); end
end unless defined?(ApplicationController)

class RateLimiter
  class LimitExceeded < StandardError; end
  def initialize(*_args); end
  def performed!; true; end
end unless defined?(RateLimiter)

class Rails
  class LineLogger
    def lines; @lines ||= []; end
    %i[info warn error].each { |level| define_method(level) { |line| lines << line } }
  end

  def self.logger
    @logger ||= LineLogger.new
  end
end unless defined?(Rails)

module I18n
  def self.t(key, default: nil, **)
    default || key.to_s
  end
end unless defined?(I18n)

module SiteSetting
  class << self
    attr_accessor :gemini_ai_solve_bot_username, :sorumatik_api_service_token, :sorumatik_api_base_url
  end
end unless defined?(SiteSetting)

module DistributedMutex
  def self.synchronize(_key, validity:)
    yield
  end
end

class Topic
  attr_accessor :id, :title, :user_id, :deleted_at, :custom_fields, :posts
  def self.all; @all ||= []; end
  def self.with_deleted; self; end
  def self.find_by(id:); all.find { |topic| topic.id == id }; end
  def self.transaction; yield; end
  def first_post; posts.first; end
  def save_custom_fields(_force); TopicCustomField.save(self); end
end

module TopicCustomField
  Rows = Struct.new(:topics) do
    def pick(_column); topics.first&.id; end
  end
  def self.saved; @saved ||= {}; end
  def self.save(topic); saved[topic.id] = topic.custom_fields.dup; end
  def self.where(name:, value:); Rows.new(Topic.all.select { |topic| (saved[topic.id] || {})[name] == value }); end
end

class PostCreator
  FakePost = Struct.new(:id, :topic, :topic_id, :post_number, :raw, :user)
  class << self
    attr_accessor :calls, :fail_on

    def create!(user, opts)
      calls << [user, opts]
      raise "a message with the question text" if fail_on == calls.size
      topic = Topic.find_by(id: opts[:topic_id])
      unless topic
        topic = Topic.new
        topic.id = 500 + Topic.all.size
        topic.title = opts[:title]
        topic.user_id = user.id
        topic.custom_fields = {}
        topic.posts = []
        Topic.all << topic
      end
      post = FakePost.new(900 + calls.size, topic, topic.id, topic.posts.size + 1, opts[:raw], user)
      topic.posts << post
      post
    end
  end
end

User = Struct.new(:id, :username) do
  def active?; true; end
  def self.find_by_username(name); name == "Akademik_Rehber" ? new(-5, name) : nil; end
end

module SorumatikOcr
  PLUGIN_NAME = "discourse-sorumatik-ocr" unless const_defined?(:PLUGIN_NAME)
  class AiGeneration
    class << self
      attr_accessor :created
      def create!(attrs); created << attrs; end
    end
  end
end

require_relative "../lib/sorumatik_ocr/security_policy"
require_relative "../lib/sorumatik_ocr/guest_claim"
require_relative "../app/controllers/sorumatik_ocr/guest_claims_controller"

class GuestClaimTest < Minitest::Test
  CLAIM = "k" * 32
  FakeRequest = Struct.new(:headers)
  Reply = Struct.new(:code, :body)
  Claim = SorumatikOcr::GuestClaim

  def setup
    SiteSetting.gemini_ai_solve_bot_username = "Akademik_Rehber"
    SiteSetting.sorumatik_api_service_token = "service-token"
    SiteSetting.sorumatik_api_base_url = "http://api.test:8000/"
    Topic.all.clear
    TopicCustomField.saved.clear
    PostCreator.calls = []
    PostCreator.fail_on = nil
    SorumatikOcr::AiGeneration.created = []
    Rails.logger.lines.clear
    @owner = nil
    @sent = []
    @api = lambda do |req|
      if req.method == "GET"
        Reply.new("200", JSON.generate(question: "$\\frac{1}{2}x = 6$ ise $x$ kaçtır?\n\nA) 12  B) 3", answer: "İki yana böl.\n\n**Cevap:** A) 12", language: "tr"))
      else
        user = JSON.parse(req.body)["forum_user_id"]
        @owner ||= user
        Reply.new(@owner == user ? "200" : "409", "{}")
      end
    end
  end

  def claim(user: User.new(7, "ayse"), claim: CLAIM)
    controller = Class.new(SorumatikOcr::GuestClaimsController) do
      attr_accessor :current_user, :params
      attr_reader :rendered

      def request
        FakeRequest.new({ "User-Api-Key" => "test-key" })
      end

      def render(json:, status: 200)
        @rendered = [status, json]
      end
    end.new
    controller.current_user = user
    controller.params = { claim: claim }
    http = Object.new
    sent = @sent
    api = @api
    http.define_singleton_method(:request) { |req| sent << req; api.call(req) }
    Net::HTTP.stub(:start, ->(*_args, **_options, &block) { block.call(http) }) { controller.create }
    controller.rendered
  end

  def test_the_answer_becomes_a_private_question_without_a_new_answer_or_a_charge
    status, json = claim
    assert_equal 200, status
    assert_equal({ topic_id: 500, title: "1/2x = 6 ise x kaçtır?", source_post_id: 901 }, json)
    assert_equal [["GET", "/internal/v1/sorumatik/guest-answers/#{CLAIM}"], ["POST", "/internal/v1/sorumatik/guest-answers/#{CLAIM}/claimed"]],
                 @sent.map { |req| [req.method, req.path] }
    assert(@sent.all? { |req| req["X-Sorumatik-Service-Token"] == "service-token" })

    (asker, question), (bot, reply) = PostCreator.calls
    assert_equal ["ayse", "Akademik_Rehber"], [asker.username, bot.username]
    assert_equal ["private_message", "Akademik_Rehber"], question.values_at(:archetype, :target_usernames)
    assert_equal "true", question[:custom_fields]["sorumatik_private_question"]
    refute question[:custom_fields].key?("sorumatik_ai_backend"), "that field would charge the student"
    assert_equal "İki yana böl.\n\n**Cevap:** A) 12", reply[:raw]
    [question, reply].each { |opts| assert_equal [true, true, true], opts.values_at(:skip_validations, :skip_jobs, :skip_events) }

    generation = SorumatikOcr::AiGeneration.created.first
    assert_equal ["completed", 901, 902], generation.values_at(:state, :source_post_id, :post_id)
    assert_equal reply[:custom_fields]["sorumatik_generation_id"], generation[:generation_id]
  end

  def test_once_per_claim
    first = claim
    assert_equal first, claim
    assert_equal 2, PostCreator.calls.size
    status, json = claim(user: User.new(8, "ali"))
    assert_equal [409, "already_claimed"], [status, json[:error_code]]
    assert_equal 2, @sent.size, "a known claim does not ask the API again"
  end

  def test_a_claim_the_api_gave_to_another_account
    @owner = 99
    status, json = claim
    assert_equal [409, "already_claimed"], [status, json[:error_code]]
    assert_empty PostCreator.calls
  end

  def test_a_deleted_topic_is_not_made_again
    claim
    Topic.all.first.deleted_at = Time.now
    assert_equal 404, claim.first
    assert_equal 2, PostCreator.calls.size
  end

  def test_unknown_old_and_malformed_claims
    @api = ->(_req) { Reply.new("404", "{}") }
    assert_equal [404, "claim_not_found"], [claim.first, claim.last[:error_code]]
    @sent.clear
    ["", "short", "../../entitlements/1", "a" * 200, "#{CLAIM}\n"].each { |value| assert_equal 400, claim(claim: value).first }
    assert_empty @sent
    assert_equal 401, claim(user: nil).first
  end

  def test_an_outage_can_be_tried_again
    [-> { raise Errno::ECONNREFUSED }, -> { Reply.new("500", "") }, -> { Reply.new("200", "<html>") }].each do |answer|
      @api = ->(_req) { answer.call }
      assert_equal [503, "unavailable"], [claim.first, claim.last[:error_code]]
    end
    SiteSetting.sorumatik_api_service_token = ""
    assert_equal 503, claim.first
    assert_empty PostCreator.calls
  end

  def test_the_text_never_reaches_the_log
    PostCreator.fail_on = 1
    assert_equal 503, claim.first
    refute_empty Rails.logger.lines
    refute_match(/question text|kaçtır|Cevap|#{CLAIM}/, Rails.logger.lines.join("\n"))
  end

  def test_titles
    assert_equal Claim::EMPTY_TITLE, Claim.title_for("")
    assert_equal Claim::EMPTY_TITLE, Claim.title_for("$x$")
    assert_equal "Bir üçgenin açıları kaçtır?", Claim.title_for("**\n\n Bir  üçgenin açıları kaçtır?\nA) 3")
    long = Claim.title_for("kelime " * 40)
    assert_operator long.length, :<=, Claim::MAX_TITLE_CHARS + 1
    assert long.end_with?("kelime…")
  end
end
