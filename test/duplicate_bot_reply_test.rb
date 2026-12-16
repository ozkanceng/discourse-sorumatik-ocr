# frozen_string_literal: true
require "minitest/autorun"
require_relative "../lib/sorumatik_ocr/duplicate_bot_reply"

class DuplicateBotReplyTest < Minitest::Test
  BOT = 99
  STUDENT = 1
  FakePost = Struct.new(:id, :user_id, :post_number, :reply_to_post_number, :custom_fields)

  # The few ActiveRecord calls the guard makes, over an array.
  class Scope
    def initialize(posts); @posts = posts; end
    def where(conditions = nil, value = nil)
      return Negation.new(@posts) if conditions.nil?
      if conditions.is_a?(String)
        raise conditions unless conditions == "post_number > ?"
        return Scope.new(@posts.select { |post| post.post_number > value })
      end
      Scope.new(@posts.select { |post| conditions.all? { |key, wanted| wanted.is_a?(Array) ? wanted.include?(post[key]) : post[key] == wanted } })
    end
    def order(key); Scope.new(@posts.sort_by { |post| post[key] }); end
    def last; @posts.last; end
    def exists?; !@posts.empty?; end
  end

  class Negation
    def initialize(posts); @posts = posts; end
    def not(conditions); Scope.new(@posts.reject { |post| conditions.all? { |key, value| post[key] == value } }); end
  end

  def topic(*posts)
    Struct.new(:posts).new(Scope.new(posts))
  end

  def student(number); FakePost.new(number, STUDENT, number, nil, {}); end
  def bot(number, to); FakePost.new(number, BOT, number, to, { "sorumatik_generation_id" => "g#{number}" }); end
  def answer(to, generation: "new"); FakePost.new(nil, BOT, nil, to, generation ? { "sorumatik_generation_id" => generation } : {}); end

  def duplicate?(post, *posts)
    SorumatikOcr::DuplicateBotReply.exists?(post, topic(*posts))
  end

  def test_second_question_is_answered_after_the_first_answer_was_saved_late
    # 1: question, 2: "explain", 3: answer to 1. The answer to 2 was rejected here before.
    refute duplicate?(answer(2), student(1), student(2), bot(3, 1))
  end

  def test_first_question_is_answered_when_the_second_was_answered_first
    refute duplicate?(answer(1), student(1), student(2), bot(3, 2))
  end

  def test_same_message_is_never_answered_twice
    assert duplicate?(answer(2), student(1), student(2), bot(3, 2))
    assert duplicate?(answer(1), student(1), bot(2, 1))
    assert duplicate?(answer(1), student(1), student(2), bot(3, 1))
  end

  def test_answer_without_a_target_counts_for_the_first_message
    assert duplicate?(answer(1), student(1), bot(2, nil))
    refute duplicate?(answer(3), student(1), bot(2, nil), student(3))
  end

  def test_other_bot_posts_keep_the_strict_rule
    assert duplicate?(answer(2, generation: nil), student(1), student(2), bot(3, 1))
    assert duplicate?(answer(nil), student(1), bot(2, 1))
    refute duplicate?(answer(nil, generation: nil), student(1), bot(2, 1), student(3))
  end

  def test_saving_an_existing_answer_again_is_not_a_duplicate_of_itself
    saved = bot(2, 1)
    refute duplicate?(saved, student(1), saved)
  end
end
