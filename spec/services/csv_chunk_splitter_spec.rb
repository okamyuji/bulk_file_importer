# frozen_string_literal: true

require "rails_helper"

RSpec.describe CsvChunkSplitter do
  let(:fake) { FakeS3.new }

  def call(io, chunk_size: 500)
    described_class.call(io: io, s3_prefix: "file_imports/99", bucket: "b", s3_client: fake, chunk_size: chunk_size)
  end

  it "splits 1250 rows into 3 chunks and preserves header in each chunk" do
    lines = ["h1,h2\n"] + (1..1250).map { |i| "v#{i},x\n" }
    result = call(StringIO.new(lines.join))

    expect(result.total_rows).to eq(1250)
    expect(result.total_chunks).to eq(3)
    expect(fake.keys.size).to eq(3)

    result.chunks.each do |c|
      body = fake.get_object(bucket: "b", key: c.s3_key).body.read
      expect(body.lines.first).to eq("h1,h2\n")
    end
  end

  it "fails on an empty file" do
    expect { call(StringIO.new("")) }.to raise_error(FileImport::InputError, /no header/)
  end

  it "reports a row that is not UTF-8 as an input error" do
    shift_jis = "東京\n".encode("Shift_JIS").b

    ["h".b + shift_jis, "h\n".b + shift_jis, "h\na,".b + shift_jis, "h\nabc\xFF\n".b].each do |bytes|
      expect { call(StringIO.new(bytes.force_encoding("UTF-8"))) }.to raise_error(
        FileImport::InputError,
        "CSV is not valid UTF-8",
      )
    end
  end

  it "rejects a file whose lines end with CR only instead of importing nothing" do
    expect { call(StringIO.new("h1,h2\rv1,v2\r")) }.to raise_error(
      FileImport::InputError,
      "CSV lines must end with LF or CRLF",
    )
  end

  it "does not read a file without LF into memory to reject it" do
    io = StringIO.new("h1,h2\r" + ("\u3042,1\r" * 100_000))
    expect { call(io) }.to raise_error(FileImport::InputError, "CSV lines must end with LF or CRLF")
    expect(io.pos).to be < 100_000
  end

  it "rejects a line longer than 1 MB without reading the rest" do
    io = StringIO.new("h\n" + ("x" * (4 << 20)))
    expect { call(io) }.to raise_error(FileImport::InputError, "CSV line is longer than 1 MB")
    expect(io.pos).to be < (2 << 20)
    expect(call(StringIO.new("h\n" + ("x" * ((1 << 20) - 1)) + "\ny\n")).total_rows).to eq(2)
    expect { call(StringIO.new("h\n" + ("x" * (1 << 20)) + "\n")) }.to raise_error(FileImport::InputError)
  end

  it "starts a new chunk once a chunk holds 8 MB" do
    line = ("x" * ((1 << 20) - 1)) + "\n"
    rows =
      lambda { |body| call(StringIO.new("h\n" + body), chunk_size: 2000).chunks.map { |c| [c.start_row, c.end_row] } }
    expect(rows.call((line[2..] + (line * 7)) * 3)).to eq([[1, 8], [9, 16], [17, 24]])
    expect(rows.call(line[3..] + (line * 8))).to eq([[1, 9]])
  end

  describe "quoted fields that span lines" do
    def chunks(body, size)
      result = call(StringIO.new("a,b\n" + body), chunk_size: size)
      bodies = result.chunks.map { |c| fake.get_object(bucket: "b", key: c.s3_key).body.read }
      [
        result.total_rows,
        result.chunks.map { |c| [c.start_row, c.end_row] },
        bodies.map { |b| b.delete_prefix("a,b\n") },
      ]
    end

    it "keeps the field in one chunk with its blank lines and counts it as one row" do
      expect(chunks("1,x\n2,\"p\n\nq\"\n3,z\n", 2)).to eq([3, [[1, 2], [3, 3]], ["1,x\n2,\"p\n\nq\"\n", "3,z\n"]])
    end

    it "follows a field that closes and another that opens on the same line" do
      expect(chunks("\"p\nq\",\"r\ns\"\n3,z\n", 1)[1]).to eq([[1, 1], [2, 2]])
    end

    it "ignores quotes that do not open a field" do
      expect(chunks("1,5\"\n2,\"a\"\"b\"\n3,\"\"\n", 1)[1]).to eq([[1, 1], [2, 2], [3, 3]])
      expect(chunks("1,\"a\"\"\nb\"\n2,z\n", 1)[1]).to eq([[1, 1], [2, 2]])
    end

    it "reads the fields from the start of the line" do
      closed = ['"Tokyo,"', '"a"",",b', 'x"y,"z"', '"a" b,"c,"', ',"",""', '5",6"']
      expect(chunks(closed.map { |l| "#{l}\n" }.join, 1)[1]).to eq((1..6).map { |n| [n, n] })
      expect(chunks("5\",\"p\nq\"\n\"p\nq\",5\"\n3,z\n", 1)[1]).to eq([[1, 1], [2, 2], [3, 3]])
      expect(chunks("\"a\" b,\"p\nq\"\n,\"r\ns\"\n", 1)[1]).to eq([[1, 1], [2, 2]])
    end

    it "stops following a field after 255 more lines" do
      expect(chunks("1,\"p\n" + ("q\n" * 254) + "r\"\n2,z\n", 1)[1]).to eq([[1, 1], [2, 2]])
      expect(chunks("1,\"p\n" + ("q\n" * 255) + "2,z\n", 1)[1]).to eq([[1, 1], [2, 2]])
    end

    it "finishes an open field past 8 MB" do
      line = ("x" * ((1 << 20) - 1)) + "\n"
      expect(chunks("1,\"p\n" + (line * 9) + "q\"\n2,z\n", 2000)[1]).to eq([[1, 1], [2, 2]])
    end

    it "splits an open field at 16 MB" do
      line = ("x" * ((1 << 20) - 1)) + "\n"
      expect(chunks("1,\"p\n" + line[9..] + (line * 16), 1)[1]).to eq([[1, 1], [2, 2]])
      expect(chunks("1,\"p\n" + line[10..] + (line * 16), 1)[1]).to eq([[1, 1]])
    end
  end

  it "accepts a CRLF file and a header that ends with CR" do
    expect(call(StringIO.new("h1,h2\r\nv1,v2\r\n")).total_rows).to eq(1)
    expect(call(StringIO.new("h1,h2\r")).total_rows).to eq(0)
  end

  it "produces a single chunk for an under-size file" do
    io = StringIO.new("h1\n" + (1..10).map { |i| "v#{i}\n" }.join)
    result = call(io, chunk_size: 500)
    expect(result.total_chunks).to eq(1)
    expect(result.total_rows).to eq(10)
  end

  it "skips blank lines" do
    io = StringIO.new("h1\na\n\nb\n\n")
    result = call(io)
    expect(result.total_rows).to eq(2)
  end
end
