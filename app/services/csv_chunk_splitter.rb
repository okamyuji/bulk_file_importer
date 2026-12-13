# typed: true
# frozen_string_literal: true

# Streams a CSV from an IO and uploads CHUNK_SIZE-row chunks to S3.
# Accepts any IO that responds to `gets` and `each_line`
# so callers can pass File, Tempfile, or StringIO.
class CsvChunkSplitter
  # 1チャンクあたりの行数。チャンク数が増えるほど Solid Queue ジョブの enqueue/poll
  # オーバーヘッドが支配的になり、500 行では 1M 行で 2,000 チャンクになって律速していた。
  # 2,000 行/チャンクに上げて 100 万行 → 500 チャンクに圧縮する。
  CHUNK_SIZE = 2000

  Chunk = Data.define(:index, :start_row, :end_row, :s3_key, :byte_size)
  # LFのないファイルを1行として丸ごとメモリに読まないための上限。
  MAX_HEADER_BYTES = 64.kilobytes
  MAX_LINE_BYTES = 1.megabyte
  # ジョブは分割を丸ごとメモリに読むため、長い行が続くときは行数に達する前に区切る。
  MAX_CHUNK_BYTES = 8.megabytes

  Result = Data.define(:total_rows, :total_chunks, :chunks)

  class << self
    def call(io:, s3_prefix:, bucket:, s3_client:, chunk_size: CHUNK_SIZE)
      new(io, s3_prefix, bucket, s3_client, chunk_size).call
    end
  end

  def initialize(io, s3_prefix, bucket, s3_client, chunk_size)
    @io = io
    @s3_prefix = s3_prefix
    @bucket = bucket
    @s3_client = s3_client
    @chunk_size = chunk_size
  end

  def call
    header = @io.gets(MAX_HEADER_BYTES)
    raise FileImport::InputError, "CSV is empty or has no header" if header.nil? || blank_line?(header)
    # getsはCRで区切らないため、ファイル全体が見出しになり0行で完了してしまう。
    raise FileImport::InputError, "CSV lines must end with LF or CRLF" if header.chomp.include?("\r")

    buffer = []
    chunk_bytes = header.bytesize
    row_number = 0
    chunks = []
    chunk_index = 0

    @io.each_line(MAX_LINE_BYTES + 1) do |line|
      raise FileImport::InputError, "CSV line is longer than 1 MB" if line.bytesize > MAX_LINE_BYTES
      next if blank_line?(line)

      row_number += 1
      buffer << line
      chunk_bytes += line.bytesize
      next if buffer.size < @chunk_size && chunk_bytes < MAX_CHUNK_BYTES

      chunks << flush_chunk(header, buffer, chunk_index, row_number)
      chunk_index += 1
      buffer = []
      chunk_bytes = header.bytesize
    end

    if buffer.any?
      chunks << flush_chunk(header, buffer, chunk_index, row_number)
      chunk_index += 1
    end

    Result.new(total_rows: row_number, total_chunks: chunk_index, chunks: chunks)
  end

  private

  def blank_line?(line)
    raise FileImport::InputError, "CSV is not valid UTF-8" unless line.valid_encoding?

    line.strip.empty?
  end

  def flush_chunk(header, buffer, chunk_index, end_row)
    key = "#{@s3_prefix}/chunk_#{chunk_index.to_s.rjust(6, "0")}.csv"
    body = String.new(header)
    buffer.each { |line| body << line }

    @s3_client.put_object(bucket: @bucket, key: key, body: body)

    Chunk.new(
      index: chunk_index,
      start_row: end_row - buffer.size + 1,
      end_row: end_row,
      s3_key: key,
      byte_size: body.bytesize,
    )
  end
end
