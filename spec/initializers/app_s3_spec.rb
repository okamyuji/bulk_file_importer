# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppS3 do
  def endpoint(env, s3_endpoint)
    allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new(env))
    stub_const("ENV", ENV.to_h.merge("S3_ENDPOINT" => s3_endpoint))
    allow(Aws::S3::Client).to receive(:new) { |**params| params }
    described_class.reset!
    described_class.client[:endpoint]
  end

  it "stays on the local emulator in development when S3_ENDPOINT is not set" do
    expect(endpoint("development", nil)).to eq("http://localhost:4566")
  end

  it "uses the AWS default in production when S3_ENDPOINT is not set" do
    expect(endpoint("production", nil)).to be_nil
  end

  it "prefers S3_ENDPOINT" do
    expect(endpoint("production", "http://localhost:14566")).to eq("http://localhost:14566")
  end
end
