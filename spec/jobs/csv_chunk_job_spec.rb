# frozen_string_literal: true

require "rails_helper"

RSpec.describe CsvChunkJob do
  let(:user) { create(:user) }

  let(:csv_body) do
    header = "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n"
    rows = %w[
      2026-04-01,C001,P001,2,100.50,201.00,ok1
      2026-04-02,C002,P001,3,100.50,301.50,ok2
      not-a-date,CX,PX,1,100,100,bad_date
      2026-04-05,C003,P003,-1,50,100,neg_qty
    ].join("\n")
    header + rows
  end

  let(:file_import) do
    create(:file_import, user: user, target_kind: "sales_record", status: "processing", s3_prefix: "file_imports/ci")
  end

  let(:chunk) do
    file_import.file_import_chunks.create!(
      chunk_index: 0,
      start_row: 1,
      end_row: 4,
      status: "pending",
      s3_key: "file_imports/ci/chunk_000000.csv",
    )
  end

  before { AppS3.client.put_object(bucket: AppS3.bucket, key: chunk.s3_key, body: csv_body) }

  it "inserts valid rows via upsert_all and records failures" do
    expect { described_class.perform_now(chunk.id) }.to change(SalesRecord, :count).by(2)

    chunk.reload
    expect(chunk.status).to eq("completed_with_errors")
    expect(chunk.processed_rows).to eq(2)
    expect(chunk.failed_rows).to eq(2)
    expect(chunk.error_details.size).to eq(2)
  end

  it "is idempotent — re-running does not duplicate rows" do
    described_class.perform_now(chunk.id)
    chunk.update!(status: "pending") # force re-entry
    expect { described_class.perform_now(chunk.id) }.not_to change(SalesRecord, :count)
  end

  it "counts rows saved by an earlier attempt as processed when the chunk is re-run" do
    described_class.perform_now(chunk.id)
    first_errors = chunk.reload.error_details
    chunk.update!(status: "pending")

    described_class.perform_now(chunk.id)

    expect(chunk.reload).to have_attributes(processed_rows: 2, failed_rows: 2, error_details: first_errors)
  end

  context "when a later chunk holds more valid rows than one batch" do
    let(:csv_body) do
      "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n" \
        "2026-04-01,C0,P001,9999999999,1,1,\nbad,C0,P001,1,1,1,\n" +
        (1..100).map { |i| "2026-04-01,C#{i},P001,1,1,1,\"a\" b\n" }.join
    end

    before { chunk.update!(start_row: 2001, end_row: 2102) }

    it "saves them batch by batch and keeps the failures of every batch" do
      sizes = []
      allow(SalesRecord).to receive(:upsert_all).and_wrap_original do |original, rows, **options|
        sizes << rows.size
        original.call(rows, **options)
      end

      described_class.perform_now(chunk.id)

      expect(sizes.reject { |n| n == 1 }).to eq([100])
      expect(sizes.last).to eq(1)
      expect(chunk.reload).to have_attributes(processed_rows: 100, failed_rows: 2)
      expect(chunk.error_details.pluck("row")).to contain_exactly(2002, "db_fallback")
      expect(SalesRecord.distinct.pluck(:memo)).to eq(['"a" b'])
    end
  end

  context "when no row is valid" do
    let(:csv_body) { "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\nbad,C,P,1,1,1,\n" }

    it "does not call upsert_all" do
      expect(SalesRecord).not_to receive(:upsert_all)
      described_class.perform_now(chunk.id)
      expect(chunk.reload.failed_rows).to eq(1)
    end
  end

  context "when a CR inside an LF file joins two rows" do
    let(:csv_body) do
      "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n" \
        "2026-04-01,C001,P001,1,1,1,m1\r2026-04-02,C002,P001,1,1,1,m2\n2026-04-03,C003,P001,1,1,1,m3\n"
    end

    it "fails the joined row instead of dropping the second one" do
      described_class.perform_now(chunk.id)

      expect(chunk.reload).to have_attributes(processed_rows: 1, failed_rows: 1)
      expect(chunk.error_details).to eq([{ "row" => 1, "errors" => ["row has more columns than the header"] }])
    end
  end

  context "when an unclosed quote swallows the following rows" do
    let(:csv_body) do
      "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n" \
        "2026-04-01,C001,P001,1,1,1,\"m1\n2026-04-02,C002,P001,1,1,1,m2\n2026-04-03,C003,P001,1,1,1,\"m3\"\n"
    end

    it "fails the joined row instead of saving it" do
      expect { described_class.perform_now(chunk.id) }.not_to change(SalesRecord, :count)

      expect(chunk.reload.error_details).to eq([{ "row" => 1, "errors" => ["row has an unclosed quote"] }])
    end
  end

  context "when a quoted memo spans two lines" do
    let(:csv_body) do
      "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n2026-04-01,C001,P001,1,1,1,\"a\nb\"\n"
    end

    it "saves the memo with the line break" do
      described_class.perform_now(chunk.id)

      expect(SalesRecord.last.memo).to eq("a\nb")
    end
  end

  context "when a row ends with extra commas" do
    let(:csv_body) do
      "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n2026-04-01,C001,P001,1,1,1,ok,, \n"
    end

    it "ignores the blank columns" do
      described_class.perform_now(chunk.id)

      expect(chunk.reload).to have_attributes(status: "completed", processed_rows: 1)
    end
  end

  context "when one row is out of the column range" do
    let(:csv_body) do
      "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n" \
        "2026-04-01,C001,P001,9999999999,1,1,too_big\n2026-04-02,C002,P001,3,100.50,301.50,ok\n"
    end

    it "fails only that row" do
      expect { described_class.perform_now(chunk.id) }.to change(SalesRecord, :count).by(1)

      expect(chunk.reload).to have_attributes(status: "completed_with_errors", processed_rows: 1, failed_rows: 1)
      expect(chunk.error_details.first["errors"]).to eq(["could not be saved (ActiveModel::RangeError)"])
    end

    it "keeps the value out of the application log" do
      allow(Rails.logger).to receive(:warn)
      described_class.perform_now(chunk.id)
      expect(Rails.logger).to have_received(:warn).with(
        satisfy { |m| m.include?("ActiveModel::RangeError") && m.exclude?("9999999999") },
      )
    end
  end

  it "marks the chunk failed, increments retry_count and logs csv_chunk.failed when the chunk body is missing" do
    missing =
      file_import.file_import_chunks.create!(
        chunk_index: 1,
        start_row: 5,
        end_row: 5,
        status: "pending",
        s3_key: "file_imports/ci/missing.csv",
      )
    allow(AuditLogger).to receive(:event)

    expect { described_class.new.perform(missing.id) }.to raise_error(StandardError, /missing/)

    missing.reload
    expect(missing.status).to eq("failed")
    expect(missing.error_details).to eq([{ "fatal" => "RuntimeError" }])
    expect(missing.retry_count).to eq(1)
    expect(AuditLogger).to have_received(:event).with(
      "csv_chunk.failed",
      chunk_id: missing.id,
      error_class: a_kind_of(String),
      error_message: a_string_matching(/missing/),
    )
  end

  it "skips already-completed chunks (at-least-once delivery safety)" do
    chunk.update!(status: "completed", processed_rows: 999)
    expect { described_class.perform_now(chunk.id) }.not_to change(SalesRecord, :count)
  end
end
