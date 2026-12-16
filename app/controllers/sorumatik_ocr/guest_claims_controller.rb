# frozen_string_literal: true

module SorumatikOcr
  # POST /sorumatik/guest-claim {"claim": "..."}: moves the question a student
  # asked before the login into the account, as a private question.
  class GuestClaimsController < ::ApplicationController
    skip_before_action :check_xhr
    skip_before_action :verify_authenticity_token
    skip_before_action :redirect_to_login_if_required

    ERRORS = {
      "invalid_claim" => "Bu cevap bulunamadı.",
      "claim_not_found" => "Bu cevap artık saklanmıyor.",
      "already_claimed" => "Bu cevap başka bir hesaba kaydedildi.",
      "unavailable" => "Cevabın şu anda kaydedilemedi. Biraz sonra yeniden dene.",
    }.freeze

    def create
      unless SecurityPolicy.active_user?(current_user)
        return refuse("auth_required", I18n.t("sorumatik_ocr.auth_required"), 401)
      end
      unless SecurityPolicy.same_origin_request?(request, current_user: current_user)
        return refuse("invalid_origin", "Geçersiz istek kaynağı (CSRF koruması)", 403)
      end

      RateLimiter.new(current_user, "sorumatik_guest_claim_min", 10, 1.minute).performed!
      RateLimiter.new(current_user, "sorumatik_guest_claim_day", 50, 1.day).performed!

      topic = GuestClaim.take!(current_user, params[:claim].to_s)
      render json: { topic_id: topic.id, title: topic.title, source_post_id: topic.first_post.id }
    rescue RateLimiter::LimitExceeded
      refuse("rate_limited", "Çok hızlı istek gönderdiniz. Lütfen biraz bekleyin.", 429)
    rescue GuestClaim::Refused => e
      refuse(e.code, ERRORS.fetch(e.code), e.status)
    rescue StandardError => e
      # Only the class: the message can hold the text of the question.
      Rails.logger.error("sorumatik guest_claim failed user_id=#{current_user&.id} error=#{e.class}")
      refuse("unavailable", ERRORS["unavailable"], 503)
    end

    private

    def refuse(code, message, status)
      render json: { success: false, error_code: code, error: message }, status: status
    end
  end
end
