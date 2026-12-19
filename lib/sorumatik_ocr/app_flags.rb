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
  #
  # The flags of 3.3.35 share one list of test accounts,
  # `sorumatik_app_beta_usernames`. VISITOR_KEYS also work before the login:
  # the visitor's bucket comes from the random id the app sends. The bucket of
  # the account is another one, so the app keeps what a visitor already saw.
  #
  # `center_camera`: a camera button in the middle of the app's bottom bar
  # (Camera / Gallery from every tab). Apps before it ignore the key.
  #
  # `cinematic_guide`: the 7-scene continuous chalk-line cinematic showcase in
  # the app's "How it works" guide screen. Apps before 3.3.36 ignore the key.
  module AppFlags
    OWN_BETA_KEYS = %w[chat_shell private_question].freeze
    KEYS = (OWN_BETA_KEYS + %w[pro_after_answer guest_question lesson_shelf exam_goal reminders_v2 design_v2 center_camera cinematic_guide]).freeze
    VISITOR_KEYS = %w[pro_after_answer guest_question lesson_shelf design_v2 center_camera cinematic_guide].freeze
    VISITOR_ID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/.freeze

    module_function

    def for_user(user, visitor: nil, site_setting: SiteSetting)
      visitor = visitor.to_s.downcase[VISITOR_ID]
      KEYS.each_with_object({}) do |key, flags|
        beta = OWN_BETA_KEYS.include?(key) ? :"sorumatik_app_#{key}_beta_usernames" : :sorumatik_app_beta_usernames
        flags[key] = RolloutFlags.enabled?(
          key,
          user,
          percent: RolloutFlags.setting(site_setting, :"sorumatik_app_#{key}_percent", 0),
          beta_usernames: RolloutFlags.setting(site_setting, beta, ""),
          visitor: VISITOR_KEYS.include?(key) ? visitor : nil,
        )
      end
    end
  end
end
