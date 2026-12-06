# frozen_string_literal: true

require_relative "rollout_flags"

module SorumatikOcr
  # App feature flags for /sorumatik/ai-config (`app_flags`).
  #
  # `chat_shell`: the chat-first home (Ask · Community · Tools · Profile).
  # Signed-in users land in a stable bucket, so raising the percentage only
  # adds users; anonymous requests get it only at 100%. Usernames in
  # `sorumatik_app_chat_shell_beta_usernames` always get it. The app reads
  # the value once per cold start, so a change applies at the next launch.
  module AppFlags
    KEYS = %w[chat_shell private_question].freeze

    module_function

    def for_user(user, site_setting: SiteSetting)
      {
        "chat_shell" => RolloutFlags.enabled?(
          "chat_shell",
          user,
          percent: RolloutFlags.setting(site_setting, :sorumatik_app_chat_shell_percent, 0),
          beta_usernames: RolloutFlags.setting(site_setting, :sorumatik_app_chat_shell_beta_usernames, ""),
        ),
        "private_question" => RolloutFlags.enabled?(
          "private_question",
          user,
          percent: RolloutFlags.setting(site_setting, :sorumatik_app_private_question_percent, 0),
          beta_usernames: RolloutFlags.setting(site_setting, :sorumatik_app_private_question_beta_usernames, ""),
        ),
      }
    end
  end
end
