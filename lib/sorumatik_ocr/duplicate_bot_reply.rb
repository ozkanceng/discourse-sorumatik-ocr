# frozen_string_literal: true

module SorumatikOcr
  # Stops a second bot answer to the same message.
  module DuplicateBotReply
    module_function

    # An answer saved by AnswerGeneration names the message it answers, so only
    # an answer to that same message is a duplicate. Students often send a
    # second message before the first answer is saved; comparing with "any bot
    # post after the last message" rejected the second answer for good.
    # Every other bot post keeps the strict rule.
    def exists?(post, topic)
      bot_posts = topic.posts.where(user_id: post.user_id)
      bot_posts = bot_posts.where.not(id: post.id) if post.id

      target = post.reply_to_post_number
      generation_id = post.custom_fields && post.custom_fields["sorumatik_generation_id"]
      if target && !generation_id.to_s.empty?
        return bot_posts.where(reply_to_post_number: target == 1 ? [nil, 1] : target).exists?
      end

      last_user_post = topic.posts.where.not(user_id: post.user_id).order(:post_number).last
      return false unless last_user_post

      bot_posts.where("post_number > ?", last_user_post.post_number).exists?
    end
  end
end
