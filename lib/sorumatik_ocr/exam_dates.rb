# frozen_string_literal: true

require "date"
require_relative "rollout_flags"

module SorumatikOcr
  # Dates of the university and high school exams for the countdown of the app
  # (`exam_dates` in /sorumatik/ai-config). The admin corrects them when ÖSYM or
  # MEB announces the calendar, then switches `confirmed` on.
  module ExamDates
    EXAMS = %w[lgs tyt ayt].freeze

    module_function

    # A missing or broken date is sent as nil; the app then shows no countdown.
    def current(site_setting: SiteSetting)
      dates = EXAMS.to_h { |exam| [exam, date(RolloutFlags.setting(site_setting, :"sorumatik_exam_date_#{exam}", ""))] }
      dates.merge("confirmed" => RolloutFlags.setting(site_setting, :sorumatik_exam_dates_confirmed, false) == true)
    end

    def date(value)
      text = value.to_s.strip
      text if text.match?(/\A\d{4}-\d{2}-\d{2}\z/) && Date.valid_date?(*text.split("-").map(&:to_i))
    end
  end
end
