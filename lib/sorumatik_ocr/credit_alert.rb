# frozen_string_literal: true

module SorumatikOcr
  # Tells the human admins that the AI provider refuses calls because the
  # prepaid credit ran out (HTTP 402). At most one message per window.
  module CreditAlert
    KEY = "sorumatik:ai_credit_alert"
    WINDOW_SECONDS = 12 * 60 * 60

    module_function

    def notify!
      return false unless Discourse.redis.set(KEY, "1", ex: WINDOW_SECONDS, nx: true)

      User.human_users.where(admin: true, active: true).each do |admin|
        SystemMessage.create_from_system_user(admin, :sorumatik_ai_credit)
      end
      true
    rescue StandardError => e
      # The alert must never change the fate of the student's answer.
      Rails.logger.error("sorumatik_ai credit_alert_failed error=#{e.class} message=#{e.message}")
      false
    end
  end
end
