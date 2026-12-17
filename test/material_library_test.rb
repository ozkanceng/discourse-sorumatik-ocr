# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "minitest/mock"
require "time"

module Discourse
  class MemoryCache
    attr_reader :store

    def initialize
      @store = {}
    end

    def fetch(key, expires_in:)
      @store.fetch(key) { @store[key] = yield }
    end

    def delete(key)
      @store.delete(key)
    end
  end

  def self.cache
    @cache ||= MemoryCache.new
  end
end

# Stands in for the categories a student may read.
class Category
  Scope = Struct.new(:ids) do
    def where(id:)
      Scope.new(ids & id)
    end

    def pluck(_column)
      ids
    end
  end

  def self.secured(guardian)
    Scope.new(guardian)
  end
end

require_relative "../lib/sorumatik_ocr/material_library"

class MaterialLibraryTest < Minitest::Test
  Library = SorumatikOcr::MaterialLibrary

  def setup
    Library.clear
  end

  def item(**extra)
    Library.item(
      **{
        id: 7, slug: "kesirler", title: "Kesirler", category_id: 166, views: nil,
        created_at: Time.utc(2026, 12, 17, 9, 30)
      }.merge(extra),
    )
  end

  def test_a_student_material_has_only_what_is_known
    assert_equal(
      {
        "id" => 7, "slug" => "kesirler", "title" => "Kesirler", "type" => "quiz", "category_id" => 166,
        "views" => 0, "created_at" => "2026-12-17T09:30:00Z"
      },
      item,
    )
  end

  def test_the_number_of_questions_is_given_where_it_means_something
    assert_equal 12, item(count: 12)["count"]
    assert_equal 12, item(category_id: 167, count: 12)["count"]
    refute item(count: 0).key?("count")
    # The questions at the end of a lesson are not its size.
    refute item(category_id: 168, count: 3).key?("count")
  end

  def test_a_prepared_material_is_marked_with_its_exam_and_subject
    prepared = JSON.generate("key" => "q-1", "exam" => "TYT", "subject" => "Matematik", "other" => "x")
    made = item(prepared: prepared)
    assert_equal true, made["official"]
    assert_equal %w[TYT Matematik], made.values_at("exam", "subject")
    refute made.key?("other")
  end

  def test_a_broken_field_does_not_make_a_material_official
    ["", nil, "{", "[]", "3"].each { |value| refute item(prepared: value).key?("official"), value.inspect }
  end

  def test_a_video_lesson_is_marked
    assert_equal true, item(category_id: 168, video: true)["video"]
    refute item(category_id: 168).key?("video")
  end

  def test_each_student_gets_the_categories_they_may_read
    built = [item(id: 1), item(id: 2, category_id: 168), item(id: 3, category_id: 173)]
    Library.stub(:build, built) do
      assert_equal [1, 2, 3], Library.for_guardian([166, 168, 173, 5]).map { |m| m["id"] }
      assert_equal [2], Library.for_guardian([168]).map { |m| m["id"] }
      assert_empty Library.for_guardian([])
    end
  end

  def test_the_list_is_built_once_until_it_is_cleared
    builds = 0
    counted = lambda do
      builds += 1
      [item]
    end
    Library.stub(:build, counted) do
      2.times { Library.for_guardian([166]) }
      assert_equal 1, builds
      Library.clear
      Library.for_guardian([166])
      assert_equal 2, builds
    end
  end
end
