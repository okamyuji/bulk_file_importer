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

    ["Bearer garbage", "Basic Zm9vOmJhcg==", "bearer garbage", "Bearer"].each do |authorization|
      it "returns 401 for #{authorization.inspect}" do
        events = audit_events { delete "/api/v1/sessions", headers: { "Authorization" => authorization } }

        expect(response).to have_http_status(:unauthorized)
        expect(events).to be_empty
      end
    end

    %w[/api/v1/sessions.json /api/v1/sessions/ //api/v1/sessions].each do |path|
      it "revokes the token when it is sent to #{path}" do
        token, = Warden::JWTAuth::UserEncoder.new.call(create(:user), :user, nil)
        headers = { "Authorization" => "Bearer #{token}" }

        delete path, headers: headers
        expect(response).to have_http_status(:no_content)

        get "/api/v1/me", headers: headers
        expect(response).to have_http_status(:unauthorized)
      end
    end

    it "records the user of a token issued for an audience" do
      user = create(:user)
      token, = Warden::JWTAuth::UserEncoder.new.call(user, :user, "app")

      events = audit_events { delete "/api/v1/sessions", headers: { "Authorization" => "Bearer #{token}" } }

      expect(events).to contain_exactly(a_hash_including("event" => "auth.sign_out", "user_id" => user.id))
    end
  end

  describe "POST /api/v1/sessions" do
    def sign_in(email, password)
      post "/api/v1/sessions",
           params: { user: { email: email, password: password } }.to_json,
           headers: {
             "Content-Type" => "application/json",
           }
    end

    it "records a failure without the email address" do
      user = create(:user, email: "known@example.com")

      events = audit_events { sign_in(user.email, "wrong") }

      expect(response).to have_http_status(:unauthorized)
      expect(events).to contain_exactly(a_hash_including("event" => "auth.sign_in_failure", "reasons" => ["invalid"]))
      expect(events.to_json).not_to include(user.email)
    end

    it "does not record a token error message as a reason" do
      events =
        audit_events do
          post "/api/v1/sessions.json",
               params: {
                 user: {
                 },
               },
               headers: {
                 "Authorization" => "Bearer garbage",
               },
               as: :json
        end

      expect(response).to have_http_status(:unauthorized)
      expect(events).to contain_exactly(a_hash_including("event" => "auth.sign_in_failure", "reasons" => []))
    end

    it "rejects a password containing NUL like any wrong password" do
      user = create(:user, email: "known@example.com")

      events = audit_events { sign_in(user.email, "#{user.password}\0") }

      expect(response).to have_http_status(:unauthorized)
      expect(events).to contain_exactly(a_hash_including("event" => "auth.sign_in_failure", "reasons" => ["invalid"]))
    end

    it "records a success once" do
      user = create(:user, email: "known@example.com")

      events = audit_events { sign_in(user.email, user.password) }

      expect(response).to have_http_status(:ok)
      expect(events.pluck("event")).to eq(["auth.sign_in_success"])
    end
  end
end
