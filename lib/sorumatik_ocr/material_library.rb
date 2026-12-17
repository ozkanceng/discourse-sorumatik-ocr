# frozen_string_literal: true

module SorumatikOcr
  # Every study material students shared, in one list, so the app can show and
  # search all of them without paging through eight categories.
  #
  # The list is built once per ten minutes for everybody; what a student may
  # see is decided per request by the category permissions.
  module MaterialLibrary
    TYPES = {
      166 => "quiz",
      167 => "flashcard",
      168 => "lesson",
      169 => "table",
      170 => "composition",
      171 => "mindmap",
      172 => "infographic",
      173 => "exam",
    }.freeze
    # The answer is in the second post, as JSON: one of these keys per question or card.
    COUNT_SQL = %q{(SELECT count(*) FROM regexp_matches(posts.raw, '"(soru|on_yuz|soru_metni)"\s*:', 'g'))}
    COUNTED = %w[quiz flashcard exam].freeze
    VIDEO_TAG = "video-lesson"
    # Set by the loader of the materials Sorumatik prepared:
    # {"key": "...", "exam": "TYT", "subject": "Matematik", "lesson": "<ready lesson key>"}
    FIELD = "sorumatik_material"
    CACHE_KEY = "sorumatik_material_library_v1"
    CACHE_AGE = 600
    LIMIT = 1_000

    module_function

    def for_guardian(guardian)
      open = Category.secured(guardian).where(id: TYPES.keys).pluck(:id)
      all = Discourse.cache.fetch(CACHE_KEY, expires_in: CACHE_AGE) { build }
      all.select { |item| open.include?(item["category_id"]) }
    end

    def clear
      Discourse.cache.delete(CACHE_KEY)
    end

    def build
      topics = Topic.listable_topics.visible
        .where(category_id: TYPES.keys)
        .where("topics.posts_count > 1")
        .order(created_at: :desc).limit(LIMIT)
        .pluck(:id, :slug, :title, :category_id, :views, :created_at)
      ids = topics.map(&:first)
      counts = Post.where(topic_id: ids, post_number: 2).pluck(:topic_id, Arel.sql(COUNT_SQL)).to_h
      videos = TopicTag.joins(:tag).where(topic_id: ids, tags: { name: VIDEO_TAG }).pluck(:topic_id)
      prepared = TopicCustomField.where(topic_id: ids, name: FIELD).pluck(:topic_id, :value).to_h

      topics.map do |id, slug, title, category_id, views, created_at|
        item(
          id: id, slug: slug, title: title, category_id: category_id, views: views, created_at: created_at,
          count: counts[id], video: videos.include?(id), prepared: prepared[id]
        )
      end
    end

    def item(id:, slug:, title:, category_id:, views:, created_at:, count: nil, video: false, prepared: nil)
      type = TYPES.fetch(category_id)
      extra = details(prepared)
      {
        "id" => id,
        "slug" => slug,
        "title" => title,
        "type" => type,
        "category_id" => category_id,
        "views" => views.to_i,
        "created_at" => created_at.utc.iso8601,
        "count" => COUNTED.include?(type) && count.to_i > 0 ? count.to_i : nil,
        "video" => video || nil,
        "official" => extra.empty? ? nil : true,
        "exam" => extra["exam"],
        "subject" => extra["subject"],
        "lesson" => extra["lesson"],
      }.compact
    end

    def details(value)
      data = JSON.parse(value.to_s)
      data.is_a?(Hash) ? data.slice("key", "exam", "subject", "lesson") : {}
    rescue JSON::ParserError
      {}
    end
  end
end
