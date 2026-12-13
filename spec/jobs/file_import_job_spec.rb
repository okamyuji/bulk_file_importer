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
end
