# frozen_string_literal: true

require_relative "rollout_flags"

module SorumatikOcr
  # Kara Tahta v5 feature flags for /sorumatik/ai-config (`blackboard_flags`).
  #
  # Each flag has a rollout percentage setting. A signed-in user lands in a
  # stable bucket per flag (hash of flag name and user id), so the same user
  # keeps the same answer between requests and raising the percentage only
  # adds users. Anonymous requests get a flag only at 100%. Usernames in
  # `sorumatik_blackboard_beta_usernames` get every flag (QA accounts).
  #
  # Features the app ships switched on are not in KEYS. The admin switches one
  # off with `sorumatik_blackboard_disabled_features`: it is then sent as false
  # to everybody, beta accounts included. A feature that is not listed is not
  # sent at all, so each app version keeps its own default and the server never
  # turns on something an older version shipped switched off.
  module BlackboardFlags
    KEYS = %w[engine_v5 generation_v5 segment_tts export_v2 verify_answers server_quota answer_mark
              lesson_pool step_build graph_points photo_marks
              show_figure end_card_v2 end_quiz step_explain step_report resume_video figure_request
              share_page summary_card graph_explorer].freeze
    FEATURE_KEY = /\A[a-z0-9_]{1,64}\z/.freeze

    module_function

    def for_user(user, site_setting: SiteSetting)
      beta = beta_user?(user, site_setting)
      flags = KEYS.each_with_object({}) do |key, result|
        result[key] = beta || enabled?(key, user, site_setting)
      end
      disabled_features(site_setting).each { |key| flags[key] = false }
      flags
    end

    # Keys outside the setting's choices count too, so a feature added to the
    # app later can be switched off before the plugin knows it.
    def disabled_features(site_setting)
      RolloutFlags.setting(site_setting, :sorumatik_blackboard_disabled_features, "").to_s
        .split(/[|,]/).map(&:strip).select { |key| key.match?(FEATURE_KEY) }.uniq
    end

    def enabled?(key, user, site_setting)
      RolloutFlags.enabled?(key, user, percent: percent_for(key, site_setting))
    end

    def percent_for(key, site_setting)
      name = :"sorumatik_blackboard_#{key}_percent"
      return 0 unless site_setting.respond_to?(name)

      site_setting.public_send(name).to_i.clamp(0, 100)
    end

    def bucket(key, user_id)
      RolloutFlags.bucket(key, user_id)
    end

    def beta_user?(user, site_setting)
      return false unless site_setting.respond_to?(:sorumatik_blackboard_beta_usernames)

      RolloutFlags.beta?(user, site_setting.sorumatik_blackboard_beta_usernames)
    end
  end
end
