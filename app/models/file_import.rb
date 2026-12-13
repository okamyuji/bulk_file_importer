# typed: true
# frozen_string_literal: true

class FileImport < ApplicationRecord
  # アップロードされたファイルの誤り。文面は利用者にそのまま返る。
  class InputError < ArgumentError
  end

  INPUT_KINDS = %w[csv binary].freeze
  CSV_TARGET_KINDS = %w[sales_record ledger_entry].freeze
  BINARY_TARGET_KINDS = %w[binary_asset].freeze
  TARGET_KINDS = (CSV_TARGET_KINDS + BINARY_TARGET_KINDS).freeze
  STATUSES = %w[pending splitting processing completed completed_with_errors partially_failed failed].freeze

  belongs_to :user
  has_many :file_import_chunks, dependent: :destroy
  has_many :sales_records, dependent: :nullify
  has_many :ledger_entries, dependent: :nullify
  has_one :binary_asset, dependent: :destroy
  has_one_attached :source_file

  validates :file_name, presence: true, length: { maximum: 255 }
  validates :input_kind, inclusion: { in: INPUT_KINDS }
  validates :target_kind, inclusion: { in: TARGET_KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :idempotency_key, presence: true, uniqueness: true
  validate :target_kind_matches_input_kind

  scope :recent, -> { order(created_at: :desc) }

  # error_messageは利用者に返る。ライブラリの例外文は接続先や設定を含み得るのでクラス名だけにする。
  def self.public_error_message(error)
    error.is_a?(InputError) ? error.message : error.class.name
  end

  def csv?
    input_kind == "csv"
  end

  def binary?
    input_kind == "binary"
  end

  def completed?
    %w[completed completed_with_errors partially_failed failed].include?(status)
  end

  def s3_prefix_or_default
    s3_prefix.presence || "imports/#{input_kind}/#{id}"
  end

  def progress_denominator
    binary? ? total_bytes : total_rows
  end

  def progress_numerator
    binary? ? processed_bytes + failed_bytes : processed_rows + failed_rows
  end

  # remaining_chunksをアトミックに1減らし、自分の呼び出しでカウンタが
  # 0に到達した場合だけtrueを返す。CsvChunkJobから呼び出して、
  # FileImportFinalizerJobをチャンクごとではなくインポートあたり1回だけ
  # 起動するために使う。
  #
  # 行ロックで並行デクリメントを直列化するため、at-least-once配信下でも
  # 「0を観測した」と判断するのは必ず1人のワーカーだけになる。
  def finish_one_chunk!
    with_lock do
      next false if remaining_chunks <= 0

      decrement!(:remaining_chunks)
      remaining_chunks.zero?
    end
  end

  private

  def target_kind_matches_input_kind
    return if input_kind.blank? || target_kind.blank?
    return if csv? && CSV_TARGET_KINDS.include?(target_kind)
    return if binary? && BINARY_TARGET_KINDS.include?(target_kind)

    errors.add(:target_kind, "is not valid for #{input_kind}")
  end
end
