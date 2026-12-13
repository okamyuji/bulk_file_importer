# frozen_string_literal: true

require "rails_helper"

RSpec.describe FileImportFinalizerJob, "binary imports" do
  let(:user) { create(:user) }
  let(:bytes) { "aaabbbbcc".b }
  let(:checksum) { Digest::SHA256.hexdigest(bytes) }
  let(:file_import) do
    create(
      :file_import,
      user: user,
      input_kind: "binary",
      target_kind: "binary_asset",
      file_name: "sample.png",
      content_type: "image/png",
      byte_size: bytes.bytesize,
      total_bytes: bytes.bytesize,
      total_chunks: 3,
      remaining_chunks: 0,
      source_checksum: checksum,
      status: "processing",
      s3_prefix: "imports/binary/finalizer",
    )
  end

  def make_chunk(index, chunk_bytes, status: "completed")
    start_byte = file_import.file_import_chunks.sum(:byte_size)
    chunk =
      file_import.file_import_chunks.create!(
        chunk_index: index,
        status: status,
        start_byte: start_byte,
        end_byte: start_byte + chunk_bytes.bytesize - 1,
        byte_size: chunk_bytes.bytesize,
        s3_key: "imports/binary/finalizer/chunk_#{format("%06d", index)}.bin",
      )
    AppS3.client.put_object(bucket: AppS3.bucket, key: chunk.s3_key, body: chunk_bytes)
    chunk
  end

  it "reassembles all completed chunks and records a binary asset" do
    make_chunk(0, "aaa")
    make_chunk(1, "bbbb")
    make_chunk(2, "cc")

    described_class.perform_now(file_import.id)

    file_import.reload
    expect(file_import.status).to eq("completed")
    expect(file_import.processed_bytes).to eq(bytes.bytesize)
    expect(file_import.reassembled_checksum).to eq(checksum)
    expect(AppS3.client.get_object(bucket: AppS3.bucket, key: file_import.reassembled_s3_key).body.read).to eq(bytes)
    expect(file_import.binary_asset.status).to eq("completed")
  end

  it "is idempotent after a completed import already has a completed asset" do
    create(
      :binary_asset,
      file_import: file_import,
      file_name: file_import.file_name,
      content_type: file_import.content_type,
      byte_size: file_import.byte_size,
      checksum: file_import.source_checksum,
      status: "completed",
      idempotency_key: file_import.idempotency_key,
    )
    file_import.update!(status: "completed")

    expect(BinaryFileReassembler).not_to receive(:call)

    described_class.perform_now(file_import.id)
  end

  it "updates the asset that a concurrent finalizer created after the lookup" do
    make_chunk(0, "aaa")
    make_chunk(1, "bbbb")
    make_chunk(2, "cc")
    create(:binary_asset, file_import: file_import, idempotency_key: file_import.idempotency_key, status: "failed")
    lookups = 0
    allow(BinaryAsset).to receive(:find_by).and_wrap_original do |original, *args|
      (lookups += 1) == 1 ? nil : original.call(*args)
    end

    described_class.perform_now(file_import.id)

    expect(BinaryAsset.where(file_import: file_import).pluck(:status)).to eq(["completed"])
  end

  it "does not expose the text of an internal error" do
    make_chunk(0, "aaa")
    allow(BinaryFileReassembler).to receive(:call).and_raise(IOError, "connection to 10.0.0.1 refused")

    expect { described_class.perform_now(file_import.id) }.to raise_error(IOError)

    expect(file_import.reload).to have_attributes(status: "failed", error_message: "IOError")
  end

  it "does not reassemble when a chunk failed" do
    make_chunk(0, "aaa")
    make_chunk(1, "bbbb", status: "failed")

    described_class.perform_now(file_import.id)

    file_import.reload
    expect(file_import.status).to eq("partially_failed")
    expect(file_import.reassembled_s3_key).to be_nil
  end
end
