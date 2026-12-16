# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "openssl"
require "securerandom"
require_relative "rollout_flags"

module SorumatikOcr
  # A student may ask one question without an account. After the login the
  # question and its answer become a private question of that account. Both are
  # read from the API, never from the app, and saved silently: no generation,
  # no charge, no push and no alert.
  module GuestClaim
    CLAIM = /\A[A-Za-z0-9_-]{16,128}\z/.freeze
    # Topic custom field with the SHA256 of the claim.
    FIELD = "sorumatik_guest_claim"
    MAX_TITLE_CHARS = 90
    EMPTY_TITLE = "Fotoğraflı soru"
    UNREACHABLE = [SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, JSON::ParserError].freeze

    class Refused < StandardError
      attr_reader :code, :status

      def initialize(code, status)
        @code = code
        @status = status
        super(code)
      end
    end

    module_function

    # The topic of [claim], created on the first call. The same user gets the
    # same topic again; anybody else is refused.
    def take!(user, claim)
      raise Refused.new("invalid_claim", 400) unless claim.to_s.match?(CLAIM)

      digest = Digest::SHA256.hexdigest(claim)
      DistributedMutex.synchronize("sorumatik_guest_claim_#{digest}", validity: 60) do
        earlier_topic(user, digest) || create!(user, digest, fetch(user, claim))
      end
    end

    def earlier_topic(user, digest)
      topic_id = TopicCustomField.where(name: FIELD, value: digest).pick(:topic_id)
      topic = topic_id && Topic.with_deleted.find_by(id: topic_id)
      return unless topic
      raise Refused.new("already_claimed", 409) unless topic.user_id == user.id
      raise Refused.new("claim_not_found", 404) if topic.deleted_at

      topic
    end

    # The API ties the claim to this account before anything is written here.
    # Asking again for the same account is fine, so a crash in between heals.
    def fetch(user, claim)
      answer = request(Net::HTTP::Get, claim)
      raise Refused.new("claim_not_found", 404) if answer["answer"].to_s.strip.empty?
      request(Net::HTTP::Post, "#{claim}/claimed", { forum_user_id: user.id })
      answer
    end

    def create!(user, digest, answer)
      bot = User.find_by_username(SiteSetting.gemini_ai_solve_bot_username.presence || "sorumatik_ai")
      raise Refused.new("unavailable", 503) unless bot

      question_text = answer["question"].to_s.strip
      topic_fields = { "sorumatik_private_question" => "true", FIELD => digest }
      # Without the jobs and events nobody is notified and no bot starts.
      quiet = { skip_validations: true, skip_jobs: true, skip_events: true }
      generation_id = SecureRandom.uuid
      Topic.transaction do
        question = PostCreator.create!(
          user,
          title: title_for(question_text),
          raw: question_text.empty? ? EMPTY_TITLE : question_text,
          archetype: "private_message",
          target_usernames: bot.username,
          topic_opts: { custom_fields: topic_fields },
          # No sorumatik_ai_backend: that field makes the API charge the topic.
          custom_fields: {
            "sorumatik_private_question" => "true",
            "mobile_answer_protocol" => "3",
            "client_edge_solve" => "false",
            "mobile_source" => "true",
            "is_mobile" => "true",
          },
          **quiet,
        )
        topic = question.topic
        topic_fields.each { |name, value| topic.custom_fields[name] = value }
        topic.save_custom_fields(true)
        reply = PostCreator.create!(
          bot,
          topic_id: topic.id,
          raw: answer["answer"].to_s.strip,
          reply_to_post_number: question.post_number,
          skip_guardian: true,
          custom_fields: { "sorumatik_generation_id" => generation_id },
          **quiet,
        )
        # A finished answer, so neither the app nor the recovery job asks for one.
        AiGeneration.create!(
          generation_id: generation_id, source_post_id: question.id, topic_id: topic.id, user_id: user.id,
          post_id: reply.id, state: "completed", raw: reply.raw, content_sha256: Digest::SHA256.hexdigest(reply.raw),
          provider_completed: true, metrics: { "backend" => "guest" },
        )
        topic
      end
    end

    # The first line of the question in plain letters.
    def title_for(question)
      text = question.gsub(/\\[dt]?frac\{([^{}]*)\}\{([^{}]*)\}/, '\1/\2').gsub(/\\[A-Za-z]+/, " ").gsub(/[\\${}*#`]/, "")
      line = text.lines.map { |part| part.gsub(/\s+/, " ").strip }.find { |part| part.length >= 3 }
      return EMPTY_TITLE unless line
      line.length > MAX_TITLE_CHARS ? "#{line[0, MAX_TITLE_CHARS].sub(/\s+\S*\z/, "")}…" : line
    end

    def request(type, path, body = nil)
      token = RolloutFlags.setting(SiteSetting, :sorumatik_api_service_token, "").to_s.strip
      raise Refused.new("unavailable", 503) if token.empty?

      uri = URI("#{AnswerBackend.base_url.chomp("/")}/internal/v1/sorumatik/guest-answers/#{path}")
      req = type.new(uri)
      req["X-Sorumatik-Service-Token"] = token
      req["Content-Type"] = "application/json"
      req.body = JSON.generate(body) if body
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 3, read_timeout: 8) do |http|
        http.request(req)
      end
      case response.code.to_i
      when 200 then JSON.parse(response.body)
      when 404 then raise Refused.new("claim_not_found", 404)
      when 409 then raise Refused.new("already_claimed", 409)
      else raise Refused.new("unavailable", 503)
      end
    rescue *UNREACHABLE => e
      Rails.logger.warn("sorumatik guest_claim api_unreachable error=#{e.class}")
      raise Refused.new("unavailable", 503)
    end
  end
end
