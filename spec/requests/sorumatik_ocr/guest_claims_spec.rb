# frozen_string_literal: true
require "rails_helper"

describe "guest claim" do
  fab!(:user)
  fab!(:other_user) { Fabricate(:user) }
  fab!(:bot) { Fabricate(:user, username: "sorumatik_ai") }
  let(:claim) { "c" * 32 }
  let(:api) { "http://api.test:8000/internal/v1/sorumatik/guest-answers/#{claim}" }

  before do
    SiteSetting.gemini_ocr_enabled = true
    SiteSetting.gemini_ai_solve_enabled = true
    SiteSetting.gemini_ai_solve_bot_username = bot.username
    SiteSetting.sorumatik_api_service_token = "service-token"
    SiteSetting.sorumatik_api_base_url = "http://api.test:8000"
    stub_request(:get, api).to_return(
      status: 200, body: { question: "Üçgenin açıları 50 ve 70 ise üçüncü açı kaçtır?", answer: "180 - 120 = 60", language: "tr" }.to_json,
    )
    stub_request(:post, "#{api}/claimed").to_return(status: 200, body: "{}")
  end

  def take
    post "/sorumatik/guest-claim.json", params: { claim: claim }
  end

  it "needs a login" do
    take
    expect(response.status).to eq(401)
  end

  it "saves the question and the answer as a private question, once" do
    sign_in(user)
    expect_not_enqueued_with(job: :sorumatik_generate_answer) { take }
    expect(response.status).to eq(200)
    topic = Topic.find(response.parsed_body["topic_id"])
    expect(response.parsed_body).to eq(
      "topic_id" => topic.id, "title" => topic.title, "source_post_id" => topic.first_post.id,
    )
    expect(topic).to be_private_message
    expect(topic.topic_allowed_users.pluck(:user_id)).to contain_exactly(user.id, bot.id)
    expect(topic.custom_fields["sorumatik_private_question"].to_s).to eq("true")
    expect(topic.ordered_posts.pluck(:user_id, :raw).last).to eq([bot.id, "180 - 120 = 60"])
    expect(topic.first_post.custom_fields["sorumatik_ai_backend"]).to be_nil
    expect(SorumatikOcr::AiGeneration.where(topic_id: topic.id).pluck(:state)).to eq(["completed"])
    expect(Notification.where(topic_id: topic.id)).to be_empty

    expect { take }.not_to change { Topic.count }
    expect(response.parsed_body["topic_id"]).to eq(topic.id)

    sign_in(other_user)
    take
    expect(response.status).to eq(409)
    expect(response.parsed_body["error_code"]).to eq("already_claimed")
  end

  it "leaves no half topic behind" do
    SorumatikOcr::AiGeneration.stubs(:create!).raises(ActiveRecord::StatementInvalid)
    sign_in(user)
    expect { take }.not_to change { Topic.count }
    expect(response.status).to eq(503)
  end

  it "does not start the recovery job's answer" do
    sign_in(user)
    take
    Topic.find(response.parsed_body["topic_id"]).update_columns(created_at: 10.minutes.ago)
    SorumatikOcr::AnswerGeneration.expects(:start!).never
    Jobs::SorumatikRecoverAnswers.new.execute({})
  end
end
