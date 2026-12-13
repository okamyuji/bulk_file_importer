# typed: true
# frozen_string_literal: true

module Api
  module V1
    class FileImportsController < Api::BaseController
      def index
        scope = policy_scope(FileImport).recent.limit(100)
        render json: { data: FileImportResource.new(scope).serializable_hash }
      end

      def show
        imp = FileImport.find(params[:id])
        authorize imp
        render json: {
                 data: FileImportResource.new(imp).serializable_hash,
                 chunks: FileImportChunkResource.new(imp.file_import_chunks.order(:chunk_index)).serializable_hash,
               }
      end

      def create
        authorize FileImport, :create?

        file = params.require(:file)
        raise ActionController::BadRequest, "file must be an upload" unless file.respond_to?(:tempfile)
        if !file.original_filename.valid_encoding? || file.original_filename.include?("\0")
          raise ActionController::BadRequest, "file name must be valid UTF-8 without NUL"
        end

        target_kind = params.require(:target_kind)
        classification =
          UploadFileClassifier.call(file: file, target_kind: target_kind, requested_input_kind: params[:input_kind])

        imp =
          FileImport.create!(
            user: current_user,
            file_name: file.original_filename,
            input_kind: classification.input_kind,
            target_kind: target_kind,
            content_type: classification.content_type,
            byte_size: file.size,
            total_bytes: classification.input_kind == "binary" ? file.size : 0,
            status: "pending",
            idempotency_key: build_idempotency_key(file),
          )
        file.tempfile.rewind
        imp.source_file.attach(
          io: file.tempfile,
          filename: file.original_filename,
          content_type: classification.content_type,
        )
        imp.update!(s3_prefix: "imports/#{classification.input_kind}/#{imp.id}")

        Current.file_import_id = imp.id
        AuditLogger.event(
          "file_import.created",
          file_name: file.original_filename,
          byte_size: file.size,
          content_type: classification.content_type,
          input_kind: classification.input_kind,
          target_kind: target_kind,
          idempotency_prefix: imp.idempotency_key[0, 12],
        )

        FileImportJob.perform_later(imp.id)

        render json: { data: FileImportResource.new(imp).serializable_hash }, status: :accepted
      rescue UploadFileClassifier::CsvHeaderMismatch, UploadFileClassifier::UnsupportedFileType => e
        # CsvHeaderMismatch < UnsupportedFileType so the second rescue alone would catch it,
        # but enumerate both to keep the 422 contract explicit and survive any future
        # refactor that breaks the inheritance.
        render json: { error: e.message }, status: :unprocessable_entity
      end

      def retry
        imp = FileImport.find(params[:id])
        authorize imp, :retry?
        Current.file_import_id = imp.id
        result = FileImportRetryService.call(imp)
        AuditLogger.event("file_import.retried", retried_chunks: result.retried)
        render json: { retried: result.retried }, status: :accepted
      end

      private

      def build_idempotency_key(file)
        # 秒単位だと同一秒内の再送で衝突し得るため、マイクロ秒（%s%6N）まで含めて
        # 衝突確率を下げる。プラットフォーム依存の Time#to_f ではなく、明示フォーマットを使う
        user = T.must(current_user)
        timestamp = Time.current.strftime("%s%6N")
        Digest::SHA256.hexdigest("#{user.id}|#{file.original_filename}|#{file.size}|#{timestamp}")
      end
    end
  end
end
