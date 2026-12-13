# frozen_string_literal: true

require "rails_helper"

RSpec.describe CsvChunkJob, "finalizer enqueue rules" do
  let(:user) { create(:user) }
  let(:s3_prefix) { "file_imports/finalizer-spec" }

  let(:file_import) do
    create(
      :file_import,
      user: user,
      target_kind: "sales_record",
      status: "processing",
      s3_prefix: s3_prefix,
      total_chunks: 3,
      remaining_chunks: 3,
    )
  end

  let(:csv_body) do
    "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n" \
      "2026-04-01,C001,P001,2,100.50,201.00,ok1\n"
  end

  def make_chunk(index)
    chunk =
      file_import.file_import_chunks.create!(
        chunk_index: index,
        start_row: index + 1,
        end_row: index + 1,
        status: "pending",
        s3_key: "#{s3_prefix}/chunk_#{format("%06d", index)}.csv",
      )
    AppS3.client.put_object(bucket: AppS3.bucket, key: chunk.s3_key, body: csv_body)
    chunk
  end

  it "enqueues FileImportFinalizerJob exactly once when the last chunk completes" do
    chunks = 3.times.map { |i| make_chunk(i) }

    expect do
      described_class.perform_now(chunks[0].id)
      described_class.perform_now(chunks[1].id)
    end.not_to(have_enqueued_job(FileImportFinalizerJob))

    expect { described_class.perform_now(chunks[2].id) }.to have_enqueued_job(FileImportFinalizerJob).with(
      file_import.id,
    ).exactly(:once)

    expect(file_import.reload.remaining_chunks).to eq(0)
  end

  it "only the final caller sees zero across re-deliveries (idempotent)" do
    chunks = 3.times.map { |i| make_chunk(i) }
    chunks.each { |c| described_class.perform_now(c.id) }
    expect(file_import.reload.remaining_chunks).to eq(0)
    FileImportFinalizerJob.perform_now(file_import.id)

    # Solid Queueのat-least-once再配信: すでに完了したチャンクを
    # 再実行しても、カウンタを再度デクリメントしたりFinalizerを再enqueueしない。
    expect { described_class.perform_now(chunks[0].id) }.not_to(have_enqueued_job(FileImportFinalizerJob))
    expect(file_import.reload.remaining_chunks).to eq(0)
  end

  describe "when the worker stops around the last chunk" do
    it "does not save the chunk as completed unless it is also counted down" do
      chunk = make_chunk(0)
      allow_any_instance_of(FileImport).to receive(:finish_one_chunk!).and_raise(Interrupt)

      expect { described_class.perform_now(chunk.id) }.to raise_error(Interrupt)

      expect(chunk.reload.status).to eq("processing")
    end

    it "does not enqueue the finalizer for a completed chunk while others remain" do
      chunk = make_chunk(0)
      described_class.perform_now(chunk.id)

      expect { described_class.perform_now(chunk.id) }.not_to(have_enqueued_job(FileImportFinalizerJob))
    end

    it "enqueues the finalizer on the next run when the first run could not" do
      file_import.update!(total_chunks: 1, remaining_chunks: 1)
      chunk = make_chunk(0)
      allow(FileImportFinalizerJob).to receive(:perform_later).and_raise(IOError, "queue is down")
      described_class.perform_now(chunk.id)
      expect(chunk.reload).to have_attributes(status: "completed", retry_count: 0)
      expect(file_import.reload.remaining_chunks).to eq(0)

      allow(FileImportFinalizerJob).to receive(:perform_later).and_call_original
      expect { described_class.perform_now(chunk.id) }.to have_enqueued_job(FileImportFinalizerJob).exactly(:once)

      file_import.update!(status: "completed")
      expect { described_class.perform_now(chunk.id) }.not_to(have_enqueued_job(FileImportFinalizerJob))
    end
  end

  describe "when a chunk fails" do
    def run_attempt(chunk, number)
      job = described_class.new(chunk.id)
      job.executions = number - 1
      job.exception_executions = { "[StandardError]" => number - 1 }
      job.perform_now
    end

    it "keeps remaining_chunks while retries are left, so the finalizer waits for every chunk" do
      chunks = 3.times.map { |i| make_chunk(i) }
      allow(AppS3.client).to receive(:get_object).and_raise(IOError, "transient")
      expect { run_attempt(chunks[0], 1) }.not_to(have_enqueued_job(FileImportFinalizerJob))
      run_attempt(chunks[0], 2)
      expect(file_import.reload.remaining_chunks).to eq(3)

      allow(AppS3.client).to receive(:get_object).and_call_original
      run_attempt(chunks[0], 3)
      described_class.perform_now(chunks[1].id)
      expect { described_class.perform_now(chunks[2].id) }.to have_enqueued_job(FileImportFinalizerJob).exactly(:once)

      FileImportFinalizerJob.perform_now(file_import.id)
      expect(file_import.reload.status).to eq("completed")
    end

    it "counts the chunk down once its last attempt fails, after marking it failed" do
      chunks = 3.times.map { |i| make_chunk(i) }
      chunks.first(2).each { |chunk| described_class.perform_now(chunk.id) }
      allow(AppS3.client).to receive(:get_object).and_raise(IOError, "permanent")
      status_at_enqueue = nil
      allow(FileImportFinalizerJob).to receive(:perform_later) { status_at_enqueue = chunks[2].reload.status }

      expect { run_attempt(chunks[2], 3) }.to raise_error(IOError)

      expect(status_at_enqueue).to eq("failed")
      expect(file_import.reload.remaining_chunks).to eq(0)
    end
  end
end
