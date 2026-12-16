# frozen_string_literal: true

module ::Jobs
  class SorumatikRecoverAnswers < ::Jobs::Scheduled
    every 1.minute

    MAX_RECOVER_ATTEMPTS = SorumatikOcr::AnswerGeneration::MAX_RECOVER_ATTEMPTS
    # Longer than the slowest live worker, so a running answer is never taken over.
    STALE_SECONDS = SorumatikOcr::AnswerGeneration::MAX_SECONDS + SorumatikOcr::GeminiAnswerStream::WRITING_SECONDS + 15
    # Without provider credit every call fails at once and costs nothing, so
    # these answers wait for the credit instead of using up their attempts.
    CREDIT_RETRY_INTERVAL = 10.minutes

    def execute(_args)
      # 0. Hand device-generated answers whose heartbeat stopped back to the server
      recover_stale_client_generations!

      stale_cutoff = STALE_SECONDS.seconds.ago
      has_heartbeat = SorumatikOcr::AiGeneration.respond_to?(:column_names) &&
                      SorumatikOcr::AiGeneration.column_names.include?("heartbeat_at")
      stale_sql = has_heartbeat ? "COALESCE(heartbeat_at, updated_at) < ?" : "updated_at < ?"

      # 1. Recover stalled AiGeneration records (queued/persisting/generating stuck > STALE_SECONDS)
      SorumatikOcr::AiGeneration.where(state: %w[queued persisting generating]).where(stale_sql, stale_cutoff).find_each do |generation|
        if generation.state == "generating"
          generation.with_lock do
            last_touch = (has_heartbeat && generation.respond_to?(:heartbeat_at) && generation.heartbeat_at) || generation.updated_at
            next unless generation.state == "generating" && last_touch < stale_cutoff
            generation.update!(state: "failed", sequence: generation.sequence + 1,
                               error: { code: "worker_interrupted", message: "Yanıt üretimi kesildi.", retryable: true })
          end
          generation.publish!
        else
          Jobs.enqueue(:sorumatik_generate_answer, generation_id: generation.id)
        end
      end

      # 2. Retry failed generations (max 5 attempts, cooldown 30s between retries)
      recover_failed_generations!

      # 3. Recover orphaned 'soru-cozumu' topics where neither client nor server posted an answer
      recover_orphaned_topics!
    end

    private

    def recover_stale_client_generations!
      return unless SorumatikOcr::AiGeneration.column_names.include?("execution_id")
      cutoff = SorumatikOcr::AnswerGeneration.client_heartbeat_timeout.seconds.ago
      SorumatikOcr::AiGeneration
        .where(state: "generating")
        .where("execution_id LIKE 'client-%'")
        .where("COALESCE(heartbeat_at, updated_at) < ?", cutoff)
        .find_each do |generation|
          source = generation.source_post
          # Only protocol 4 devices heartbeat; older takeover claims keep the
          # long stale cutoff below.
          next unless source && source.custom_fields["mobile_answer_protocol"].to_i >= SorumatikOcr::AnswerGeneration::CLIENT_GENERATION_PROTOCOL
          interrupted = false
          generation.with_lock do
            last_touch = generation.heartbeat_at || generation.updated_at
            next unless generation.state == "generating" &&
                        generation.execution_id.to_s.start_with?("client-") &&
                        last_touch < cutoff
            generation.update!(state: "failed", sequence: generation.sequence + 1,
                               error: { code: "worker_interrupted", message: "Cihazdan yanıt gelmedi.", retryable: true })
            interrupted = true
          end
          next unless interrupted
          generation.publish!
          SorumatikOcr::AnswerGeneration.start!(source, fallback: true)
        rescue StandardError => e
          Rails.logger.warn("[Sorumatik AI] Client generation takeover failed for #{generation.generation_id}: #{e.class} - #{e.message}")
        end
    end

    def recover_failed_generations!
      SorumatikOcr::AiGeneration
        .where(state: "failed")
        .where("updated_at < ?", 30.seconds.ago)
        .where("created_at > ?", 24.hours.ago)
        .find_each do |generation|
          error_code = (generation.error&.dig("code") || generation.error&.dig(:code)).to_s
          waits_for_credit = error_code == SorumatikOcr::AnswerGeneration::CREDIT_EXHAUSTED
          attempts = (generation.metrics&.dig("recover_attempts") || 0).to_i
          if waits_for_credit
            next if generation.updated_at > CREDIT_RETRY_INTERVAL.ago
          elsif attempts >= MAX_RECOVER_ATTEMPTS
            next
          end

          source = generation.source_post
          next if SorumatikOcr::SecurityPolicy.spam_or_ineligible_post?(source)

          # Don't retry non-retryable errors (e.g. missing_api_key, access_revoked, blocked, ineligible_source)
          retryable = generation.error&.dig("retryable")
          retryable = generation.error&.dig(:retryable) if retryable.nil?
          next if retryable == false && !%w[worker_interrupted persistence_failed].include?(error_code)

          Rails.logger.info(
            "[Sorumatik AI] Recovering failed generation #{generation.generation_id} " \
            "(topic ##{generation.topic_id}, attempt #{attempts + 1}/#{MAX_RECOVER_ATTEMPTS}, " \
            "error: #{error_code})"
          )

          generation.with_lock do
            next unless generation.state == "failed"
            new_state = generation.raw.present? ? "persisting" : "queued"
            generation.update!(
              state: new_state,
              error: nil,
              metrics: (generation.metrics || {}).merge("recover_attempts" => waits_for_credit ? attempts : attempts + 1),
              sequence: generation.sequence + 1
            )
          end
          Jobs.enqueue(:sorumatik_generate_answer, generation_id: generation.id)
        end
    end

    def recover_orphaned_topics!
      return unless SiteSetting.gemini_ai_solve_enabled

      bot_username = SiteSetting.gemini_ai_solve_bot_username.presence || "sorumatik_ai"
      bot = User.find_by_username(bot_username)
      return unless bot

      cat_setting = SiteSetting.respond_to?(:gemini_ai_solve_category_ids) ? SiteSetting.gemini_ai_solve_category_ids.to_s.strip : ""
      if !cat_setting.empty?
        category_ids = cat_setting.split("|").map { |id| id.strip.to_i }.reject(&:zero?)
        orphaned_topics = Topic.left_joins(:tags)
                               .where("tags.name = 'soru-cozumu' OR topics.category_id IN (?)", category_ids)
                               .where("topics.created_at > ? AND topics.created_at < ?", 24.hours.ago, 95.seconds.ago)
                               .where(posts_count: 1)
                               .where(deleted_at: nil)
                               .distinct
      else
        orphaned_topics = Topic.where(archetype: "regular")
                               .where("topics.created_at > ? AND topics.created_at < ?", 24.hours.ago, 95.seconds.ago)
                               .where(posts_count: 1)
                               .where(deleted_at: nil)
      end

      # Also recover orphaned Private Question PMs flagged by PrivateQuestionsController.
      orphaned_private_topics = Topic.joins(:_custom_fields)
                                     .where(archetype: "private_message", posts_count: 1, deleted_at: nil)
                                     .where(topic_custom_fields: { name: "sorumatik_private_question", value: "true" })
                                     .where("topics.created_at > ? AND topics.created_at < ?", 24.hours.ago, 95.seconds.ago)
                                     .distinct

      [orphaned_topics, orphaned_private_topics].each do |scope|
        scope.find_each do |topic|
          first_post = topic.first_post
          next unless first_post && first_post.deleted_at.nil? && first_post.post_type == Post.types[:regular]
          next if first_post.user_id == bot.id
          next if SorumatikOcr::SecurityPolicy.spam_or_ineligible_post?(first_post)

          has_bot_answer = topic.posts.where(user_id: bot.id).exists?
          next if has_bot_answer

          gen = SorumatikOcr::AiGeneration.find_by(source_post_id: first_post.id)
          next if gen && %w[completed persisting generating].include?(gen.state)

          # Track recovery attempts per topic to prevent infinite retries
          attempts = topic.custom_fields["sorumatik_recover_attempts"].to_i
          next if attempts >= MAX_RECOVER_ATTEMPTS

          # A failed answer is recover_failed_generations!'s work: it knows which
          # errors may run again, how often and when.
          next if gen && gen.state == "failed"

          topic.custom_fields["sorumatik_recover_attempts"] = attempts + 1
          topic.save_custom_fields(true)

          Rails.logger.info(
            "[Sorumatik AI] SorumatikRecoverAnswers recovering orphaned topic ##{topic.id} " \
            "(attempt #{attempts + 1}/#{MAX_RECOVER_ATTEMPTS})"
          )
          begin
            SorumatikOcr::AnswerGeneration.start!(first_post, fallback: true)
          rescue StandardError => e
            Rails.logger.warn(
              "[Sorumatik AI] Recovery failed for topic ##{topic.id} " \
              "(attempt #{attempts + 1}/#{MAX_RECOVER_ATTEMPTS}): #{e.class} - #{e.message}"
            )
          end
        end
      end
    end
  end
end
