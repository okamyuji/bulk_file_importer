# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Registrations", type: :request do
  describe "POST /api/v1/registrations" do
    it "creates a user and returns a bearer token without relying on session cookies" do
      post "/api/v1/registrations",
           params: {
             user: {
               email: "new-user@example.com",
               password: "password",
               password_confirmation: "password",
               name: "New User",
             },
           }.to_json,
           headers: {
             "Content-Type" => "application/json",
             "Origin" => "http://localhost:5173",
           }

      expect(response).to have_http_status(:created)
      body = JSON.parse(response.body)
      expect(body.dig("user", "email")).to eq("new-user@example.com")
      expect(body["token"]).to be_present
      expect(response.headers["Authorization"]).to match(/\ABearer /)
      expect(response.headers["Set-Cookie"]).to be_blank
    end

    it "returns validation errors" do
      post "/api/v1/registrations",
           params: { user: { email: "", password: "password", password_confirmation: "password", name: "" } }.to_json,
           headers: {
             "Content-Type" => "application/json",
           }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["error"]).to eq("invalid")
    end

    it "returns 422 when the email does not fit the column" do
      post "/api/v1/registrations",
           params: { user: { email: "#{"a" * 250}@example.com", password: "password", name: "Long" } }.to_json,
           headers: {
             "Content-Type" => "application/json",
           }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["details"]).to eq(["Email is too long (maximum is 255 characters)"])
    end

    it "returns 422 when the password contains NUL" do
      post "/api/v1/registrations",
           params: { user: { email: "nul@example.com", password: "pass\0word", name: "Nul" } }.to_json,
           headers: {
             "Content-Type" => "application/json",
           }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["details"]).to eq(["Password is invalid"])
    end

    it "returns 422 when a concurrent sign-up takes the email after validation" do
      create(:user, email: "taken@example.com")
      allow_any_instance_of(User).to receive(:valid?).and_return(true)

      post "/api/v1/registrations",
           params: { user: { email: "taken@example.com", password: "password", name: "Late" } }.to_json,
           headers: {
             "Content-Type" => "application/json",
           }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["details"]).to eq(["Email has already been taken"])
    end

    it "returns 422 when the email is taken between the two validations" do
      allow_any_instance_of(User).to receive(:save!) do |user|
        user.errors.add(:email, :taken)
        raise ActiveRecord::RecordInvalid, user
      end

      post "/api/v1/registrations",
           params: { user: { email: "late@example.com", password: "password", name: "Late" } }.to_json,
           headers: {
             "Content-Type" => "application/json",
           }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["details"]).to eq(["Email has already been taken"])
    end

    it "audits sign-up failures with attribute names instead of full messages to avoid PII leak" do
      events = []
      allow(AuditLogger).to receive(:event) { |name, **payload| events << [name, payload] }

      post "/api/v1/registrations",
           params: {
             user: {
               email: "leaks@example.com",
               password: "x",
               password_confirmation: "y",
               name: "",
             },
           }.to_json,
           headers: {
             "Content-Type" => "application/json",
           }

      failure = events.find { |name, _| name == "auth.sign_up_failure" }
      expect(failure).not_to be_nil
      reasons = failure.last[:reasons]
      expect(reasons).to all(be_a(Symbol))
      expect(reasons).not_to include(match(/leaks@example\.com/i))
    end

    it "rolls back the user when JWT issuance fails so the email is not orphaned" do
      stub_const(
        "Warden::JWTAuth::UserEncoder",
        Class.new do
          def call(*)
            raise JWT::EncodeError, "boom"
          end
        end,
      )

      expect {
        post "/api/v1/registrations",
             params: {
               user: {
                 email: "rollback@example.com",
                 password: "password",
                 password_confirmation: "password",
                 name: "Rollback",
               },
             }.to_json,
             headers: {
               "Content-Type" => "application/json",
             }
      }.not_to change(User, :count)

      expect(response).to have_http_status(:service_unavailable)
      expect(JSON.parse(response.body)["error"]).to eq("service_unavailable")
    end
  end
end
