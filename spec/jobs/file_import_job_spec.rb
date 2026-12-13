# frozen_string_literal: true

require "rails_helper"

RSpec.describe FileImportJob do
  it "finalizes an import whose CSV has only a header" do
    file_import = create(:file_import)
    file_import.source_file.attach(
      io: StringIO.new("recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n"),
      filename: "empty.csv",
      content_type: "text/csv",
    )

    expect { described_class.perform_now(file_import.id) }.to have_enqueued_job(FileImportFinalizerJob).with(
      file_import.id,
    ).exactly(:once)

    FileImportFinalizerJob.perform_now(file_import.id)
    expect(file_import.reload).to have_attributes(status: "completed", total_rows: 0)
  end

  it "resumes an import whose previous worker stopped while splitting" do
    file_import = create(:file_import, status: "splitting")
    file_import.source_file.attach(
      io:
        StringIO.new("recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n2026-01-01,C,P,1,1,1,\n"),
      filename: "resumed.csv",
      content_type: "text/csv",
    )

    expect { described_class.perform_now(file_import.id) }.to have_enqueued_job(CsvChunkJob).exactly(:once)
    expect(file_import.reload).to have_attributes(status: "processing", total_rows: 1)
  end

  it "keeps the reason when the CSV itself is wrong" do
    file_import = create(:file_import)
    file_import.source_file.attach(io: StringIO.new("\n"), filename: "blank.csv", content_type: "text/csv")

    expect { described_class.perform_now(file_import.id) }.to raise_error(ArgumentError)
    expect(file_import.reload.error_message).to eq("CSV is empty or has no header")
  end

  it "does not expose the text of an ArgumentError raised by a library" do
    file_import = create(:file_import)
    allow(ImportSourceOpener).to receive(:call).and_raise(ArgumentError, "missing required parameter params[:bucket]")

    expect { described_class.perform_now(file_import.id) }.to raise_error(ArgumentError)
    expect(file_import.reload.error_message).to eq("ArgumentError")
  end

  it "does not expose the text of an internal error" do
    file_import = create(:file_import)
    allow(ImportSourceOpener).to receive(:call).and_raise(IOError, "connection to 10.0.0.1 refused")

    expect { described_class.perform_now(file_import.id) }.to raise_error(IOError)
    expect(file_import.reload.error_message).to eq("IOError")
  end
end
