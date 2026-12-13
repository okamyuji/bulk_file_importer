# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Sessions", type: :request do
  def audit_events
    lines = []
    allow(Rails.logger).to receive(:info).and_wrap_original do |original, message = nil, &block|
      lines << message.delete_prefix("AUDIT ") if message.to_s.start_with?("AUDIT ")
      original.call(message, &block)
    end
    yield
    lines.map { |line| JSON.parse(line) }
  end

  describe "GET /api/v1/sessions" do
    it "does not record a sign-in failure" do
      events = audit_events { get "/api/v1/sessions" }

      expect(response).to have_http_status(:ok)
      expect(events).to be_empty
    end
  end

  describe "DELETE /api/v1/sessions" do
    it "revokes the token" do
      user = create(:user)
      token, = Warden::JWTAuth::UserEncoder.new.call(user, :user, nil)
      headers = { "Authorization" => "Bearer #{token}" }

      delete "/api/v1/sessions", headers: headers
      expect(response).to have_http_status(:no_content)

      get "/api/v1/me", headers: headers
      expect(response).to have_http_status(:unauthorized)
    end

    it "records who signed out and in which request" do
      user = create(:user)
      token, = Warden::JWTAuth::UserEncoder.new.call(user, :user, nil)

      events = audit_events { delete "/api/v1/sessions", headers: { "Authorization" => "Bearer #{token}" } }

      expect(response.headers["Set-Cookie"]).to be_nil
      expect(events).to contain_exactly(
        a_hash_including(
          "event" => "auth.sign_out",
          "user_id" => user.id,
          "request_id" => response.headers["X-Request-Id"],
        ),
      )
    end

    it "returns 401 for a token that cannot be verified" do
      delete "/api/v1/sessions", headers: { "Authorization" => "Bearer garbage" }
      expect(response).to have_http_status(:unauthorized)
    end
  end
end
