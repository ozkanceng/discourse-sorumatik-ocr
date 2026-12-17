# frozen_string_literal: true

module SorumatikOcr
  # GET /sorumatik/materials: the shared study materials the student may see.
  class MaterialsController < ::ApplicationController
    skip_before_action :check_xhr
    skip_before_action :redirect_to_login_if_required

    def index
      unless SecurityPolicy.active_user?(current_user)
        return refuse("auth_required", I18n.t("sorumatik_ocr.auth_required"), 401)
      end

      RateLimiter.new(current_user, "sorumatik_materials_min", 20, 1.minute).performed!
      render json: { success: true, materials: MaterialLibrary.for_guardian(guardian) }
    rescue RateLimiter::LimitExceeded
      refuse("rate_limited", I18n.t("sorumatik_ocr.rate_limited"), 429)
    end

    private

    def refuse(code, message, status)
      render json: { success: false, error_code: code, error: message }, status: status
    end
  end
end
