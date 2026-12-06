# frozen_string_literal: true

module SorumatikOcr
  # Dedicated endpoint for creating a Private Question (Discourse PM strictly
  # addressed to the AI solve bot). Using a server-validated endpoint allows
  # TL0 users to ask private questions without enabling user-to-user PM spam.
  class PrivateQuestionsController < ::ApplicationController
    skip_before_action :check_xhr
    skip_before_action :verify_authenticity_token
    skip_before_action :redirect_to_login_if_required

    MIN_TITLE_CHARS = 3
    MAX_TITLE_CHARS = 250
    MIN_RAW_CHARS = 10
    MAX_RAW_CHARS = 20_000

    # POST /sorumatik/private-question
    def create
      unless SecurityPolicy.active_user?(current_user)
        return render json: { success: false, error: I18n.t("sorumatik_ocr.auth_required") }, status: 401
      end
      unless SecurityPolicy.same_origin_request?(request, current_user: current_user)
        return render json: { success: false, error: "Geçersiz istek kaynağı (CSRF koruması)" }, status: 403
      end
      unless AppFlags.for_user(current_user)["private_question"]
        return render json: {
          success: false,
          error_code: "private_question_disabled",
          error: "Özel soru özelliği şu anda hesabınız için aktif değil."
        }, status: 403
      end

      begin
        RateLimiter.new(current_user, "sorumatik_private_question_min", 5, 1.minute).performed!
        RateLimiter.new(current_user, "sorumatik_private_question_day", 50, 1.day).performed!
      rescue RateLimiter::LimitExceeded
        return render json: {
          success: false,
          error_code: "rate_limited",
          error: "Çok hızlı istek gönderdiniz. Lütfen biraz bekleyin."
        }, status: 429
      end

      title = params[:title].to_s.strip[0, MAX_TITLE_CHARS].to_s.strip
      raw = params[:raw].to_s.strip
      if title.length < MIN_TITLE_CHARS
        return render json: { success: false, error: "Soru başlığı en az #{MIN_TITLE_CHARS} karakter olmalıdır." }, status: 400
      end
      if raw.length < MIN_RAW_CHARS
        return render json: { success: false, error: "Soru içeriği en az #{MIN_RAW_CHARS} karakter olmalıdır." }, status: 400
      end
      if raw.length > MAX_RAW_CHARS
        return render json: { success: false, error: "Soru içeriği izin verilen sınırı aşıyor." }, status: 413
      end

      bot_username = SiteSetting.gemini_ai_solve_bot_username.presence || "sorumatik_ai"
      category_id = params[:category_id].to_i

      topic_fields = { "sorumatik_private_question" => "true" }
      topic_fields["sorumatik_category_id"] = category_id.to_s if category_id > 0

      post_fields = {
        "sorumatik_private_question" => "true",
        "mobile_answer_protocol" => "3",
        "client_edge_solve" => "false",
        "mobile_source" => "true",
        "is_mobile" => "true",
      }
      if params[:sorumatik_ai_backend].to_s.strip == "api"
        post_fields["sorumatik_ai_backend"] = "api"
        raw_tier = params[:sorumatik_client_tier].to_s.strip.downcase
        if %w[free premium].include?(raw_tier)
          post_fields["sorumatik_client_tier"] = raw_tier
        end
      end

      post = PostCreator.create!(
        current_user,
        title: title,
        raw: raw,
        archetype: "private_message",
        target_usernames: bot_username,
        skip_validations: true,
        topic_opts: { custom_fields: topic_fields },
        custom_fields: post_fields,
      )

      topic = post&.topic
      unless topic
        return render json: { success: false, error: "Özel soru oluşturulamadı." }, status: 500
      end

      if topic.respond_to?(:custom_fields)
        topic.custom_fields["sorumatik_private_question"] = "true"
        topic.custom_fields["sorumatik_category_id"] = category_id.to_s if category_id > 0
        topic.save_custom_fields(true) if topic.respond_to?(:save_custom_fields)
      end

      render json: {
        success: true,
        topic_id: topic.id,
        post_id: post.id,
        source_post_id: post.id,
        final_topic_title: topic.title,
        is_private_question: true,
      }, status: 200
    rescue StandardError => e
      Rails.logger.error("[Sorumatik PrivateQuestion] Error: #{e.class}: #{e.message}")
      render json: { success: false, error: "Özel soru oluşturulurken hata oluştu." }, status: 500
    end
  end
end
