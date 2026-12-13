# frozen_string_literal: true

require "rails_helper"
require "base64"
require "tempfile"

RSpec.describe "Api::V1::FileImports", type: :request do
  let(:alice) { create(:user) }
  let(:bob) { create(:user) }

  def auth_headers(user)
    post "/api/v1/sessions",
         params: { user: { email: user.email, password: user.password } }.to_json,
         headers: {
           "Content-Type" => "application/json",
         }
    { "Authorization" => response.headers["Authorization"] }
  end

  def uploaded_tempfile(name, content_type, bytes)
    basename = File.basename(name, ".*")
    extension = File.extname(name)
    tempfile = Tempfile.new([basename, extension], Rails.root.join("tmp"))
    tempfile.binmode
    tempfile.write(bytes)
    tempfile.rewind
    tempfiles << tempfile
    Rack::Test::UploadedFile.new(tempfile.path, content_type)
  end

  let(:tempfiles) { [] }

  after { tempfiles.each(&:close!) }

  describe "GET /api/v1/file_imports" do
    it "requires authentication" do
      get "/api/v1/file_imports"
      expect(response).to have_http_status(:unauthorized)
    end

    it "only returns the current user's imports" do
      create(:file_import, user: alice, file_name: "mine.csv")
      create(:file_import, user: bob, file_name: "theirs.csv")

      get "/api/v1/file_imports", headers: auth_headers(alice)
      expect(response).to have_http_status(:ok)
      files = JSON.parse(response.body)["data"].pluck("file_name")
      expect(files).to contain_exactly("mine.csv")
    end
  end

  describe "GET /api/v1/file_imports/:id" do
    it "returns 403 when another user requests it" do
      imp = create(:file_import, user: alice)
      allow(AuditLogger).to receive(:event)
      get "/api/v1/file_imports/#{imp.id}", headers: auth_headers(bob)
      expect(response).to have_http_status(:forbidden)
      expect(JSON.parse(response.body)["error"]).to eq("forbidden")
      expect(AuditLogger).to have_received(:event).with(
        "authz.forbidden",
        policy: "FileImportPolicy",
        query: "show?",
        target_type: "FileImport",
        target_id: imp.id,
      )
    end
  end

  describe "POST /api/v1/file_imports" do
    let(:file) do
      uploaded_tempfile(
        "spec_sample.csv",
        "text/csv",
        "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n2026-04-01,C1,P1,1,1,1,ok\n",
      )
    end
    let(:png_file) do
      uploaded_tempfile(
        "spec_sample.png",
        "image/png",
        Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/p9sAAAAASUVORK5CYII="),
      )
    end

    it "creates an import and enqueues FileImportJob" do
      expect {
        post "/api/v1/file_imports",
             params: {
               file: file,
               target_kind: "sales_record",
               input_kind: "csv",
             },
             headers: auth_headers(alice)
      }.to have_enqueued_job(FileImportJob)
      expect(response).to have_http_status(:accepted)
      expect(JSON.parse(response.body).dig("data", "status")).to eq("pending")
    end

    it "accepts a supported binary image import" do
      expect {
        post "/api/v1/file_imports",
             params: {
               file: png_file,
               target_kind: "binary_asset",
               input_kind: "binary",
             },
             headers: auth_headers(alice)
      }.to have_enqueued_job(FileImportJob)
      expect(response).to have_http_status(:accepted)
      body = JSON.parse(response.body).fetch("data")
      expect(body["input_kind"]).to eq("binary")
      expect(body["content_type"]).to eq("image/png")
      expect(body["source_checksum"]).to be_nil
    end

    it "rejects invalid target_kind" do
      post "/api/v1/file_imports", params: { file: file, target_kind: "nope" }, headers: auth_headers(alice)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "rejects a binary file requested as CSV" do
      post "/api/v1/file_imports",
           params: {
             file: png_file,
             target_kind: "sales_record",
             input_kind: "csv",
           },
           headers: auth_headers(alice)
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "POST /api/v1/file_imports with malformed input" do
    it "returns 400 when file is not an upload" do
      post "/api/v1/file_imports",
           params: { file: "x", target_kind: "sales_record" }.to_json,
           headers: auth_headers(alice).merge("Content-Type" => "application/json")
      expect(response).to have_http_status(:bad_request)
    end

    { "is not valid UTF-8" => "%FF.csv", "contains NUL" => "a%00.csv" }.each do |reason, file_name|
      it "returns 400 when the file name #{reason}" do
        header = "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo"
        body = <<~MULTIPART.gsub("\n", "\r\n")
        --b
        Content-Disposition: form-data; name="file"; filename="#{file_name}"
        Content-Type: text/csv

        #{header}
        --b
        Content-Disposition: form-data; name="target_kind"

        sales_record
        --b--
      MULTIPART
        headers = auth_headers(alice).merge("Content-Type" => "multipart/form-data; boundary=b")
        post "/api/v1/file_imports", params: body, headers: headers
        expect(response).to have_http_status(:bad_request)
      end
    end

    it "returns 422 when the file name does not fit the column" do
      file =
        uploaded_tempfile(
          "a.csv",
          "text/csv",
          "recorded_on,customer_code,product_code,quantity,unit_price,amount,memo\n",
        )
      allow(file).to receive(:original_filename).and_return("#{"a" * 252}.csv")
      post "/api/v1/file_imports", params: { file: file, target_kind: "sales_record" }, headers: auth_headers(alice)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["details"]).to eq(["File name is too long (maximum is 255 characters)"])
    end
  end

  describe "POST /api/v1/file_imports/:id/retry" do
    it "forbids non-owner" do
      imp = create(:file_import, user: alice)
      post "/api/v1/file_imports/#{imp.id}/retry", headers: auth_headers(bob)
      expect(response).to have_http_status(:forbidden)
    end

    it "allows the owner even when there are no failed chunks" do
      imp = create(:file_import, user: alice)
      post "/api/v1/file_imports/#{imp.id}/retry", headers: auth_headers(alice)
      expect(response).to have_http_status(:accepted)
      expect(JSON.parse(response.body)["retried"]).to eq(0)
    end

    it "does not re-run failed chunks while automatic retries are still pending" do
      imp = create(:file_import, user: alice, status: "processing", total_chunks: 1, remaining_chunks: 1)
      imp.file_import_chunks.create!(chunk_index: 0, start_row: 1, end_row: 1, status: "failed", s3_key: "k")
      post "/api/v1/file_imports/#{imp.id}/retry", headers: auth_headers(alice)
      expect(JSON.parse(response.body)["retried"]).to eq(0)
      expect(imp.reload.remaining_chunks).to eq(1)
    end
  end
end
