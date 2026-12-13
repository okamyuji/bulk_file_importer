require "rails_helper"

RSpec.describe "Solid Queue supervisor start hooks" do
  self.use_transactional_tests = false

  it "closes every database connection before the workers are forked" do
    ApplicationRecord.connection.select_value("SELECT 1")
    SolidQueue::Record.connection.select_value("SELECT 1")

    SolidQueue::Supervisor.new(SolidQueue::Configuration.new).send(:run_start_hooks)

    connected = ActiveRecord::Base.connection_handler.connection_pool_list(:all).select(&:connected?)
    expect(connected).to be_empty
  end
end
