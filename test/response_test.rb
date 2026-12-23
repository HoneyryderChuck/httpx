# frozen_string_literal: true

require_relative "test_helper"

class ResponseTest < Minitest::Test
  include HTTPX
  include ResponseHelpers

  if RUBY_VERSION >= "2.7.0"
    begin
      eval("case 1; in 1 ;then true; end") # rubocop:disable Style/EvalWithLocation
      require_relative "extensions/response_pattern_match"
      include ResponsePatternMatchTests
    rescue SyntaxError
      # for ruby < 3.0 and truffleruby < 24.0
    end
  end

  def test_response_status
    r1 = Response.new(request, 200, "1.1", {})
    assert r1.status == 200, "unexpected status code (#{r1.status})"
    r2 = Response.new(request, "200", "1.1", {})
    assert r2.status == 200, "unexpected status code (#{r2.status})"
  end

  def test_response_headers
    assert resource.headers.is_a?(Headers), "headers should have been coerced"
  end

  def test_response_content_length
    r1 = Response.new(request, 200, "2.0", {})
    assert r1.content_length.nil?, "unexpected content_length (#{r1.content_length})"
    r2 = Response.new(request, 200, "2.0", { "content-length" => "2" })
    assert r2.content_length == 2, "unexpected content_length (#{r1.content_length})"
    r3 = Response.new(request, 200, "2.0", { "content-length" => "a" })
    assert r3.content_length.nil?, "unexpected content_length (#{r1.content_length})"
    r4 = Response.new(request, 200, "2.0", { "content-length" => "" })
    assert r4.content_length.nil?, "unexpected content_length (#{r1.content_length})"
  end

  def test_response_body_write
    assert resource.body.empty?, "body should be empty after init"
    resource << "data"
    assert resource.body == "data", "body should have been updated"
  end

  def test_response_error
    r1 = Response.new(request, 200, "2.0", {})
    assert r1.error.nil?
    r2 = Response.new(request, 404, "2.0", {})
    assert !r2.error.nil?
    assert r2.error.is_a?(HTTPError)
  end

  def test_response_raise_for_status
    r1 = Response.new(request, 200, "2.0", {})
    assert r1.raise_for_status == r1
    r2 = Response.new(request, 302, "2.0", {})
    assert r2.raise_for_status == r2
    r3 = Response.new(request, 404, "2.0", {})
    error = assert_raises(HTTPError) { r3.raise_for_status }
    assert error.status == 404
    r4 = Response.new(request, 500, "2.0", {})
    error = assert_raises(HTTPError) { r4.raise_for_status }
    assert error.status == 500
  end

  def test_response_body_to_s
    body1 = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    assert body1 == "", "body should be empty"
    assert body1.empty?, "body must be empty after initialization"
    body1.write("foo")
    assert body1 == "foo", "body must be updated"
    body2 = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    body2.write("foo")
    body2.write("bar")
    assert body2 == "foobar", "body buffers chunks"

    body3 = Response::Body.new(Response.new(request("HEAD"), 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    assert body3.empty?, "body must be empty after initialization"
    assert body3 == "", "HEAD request body must be empty (#{body3})"

    text = +"heãd"
    text.force_encoding(Encoding::BINARY)
    body4 = Response::Body.new(Response.new(request, 200, "2.0", { "content-type" => "text/html; charset=utf" }),
                               Options.new(body_threshold_size: 1024))
    body4.write(text)
    req_text = body4.to_s
    assert text == req_text, "request body must be in original encoding (#{req_text})"

    payload = "a" * 2048
    body5 = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    body5.write(payload)
    assert body5 == "a" * 2048, "body messed up with file"
    assert body5 == StringIO.new("a" * 2048), "body messed up with file"

    text = ("ã" * 2048).b
    body6 = Response::Body.new(Response.new(request, 200, "2.0", { "content-type" => "text/html; charset=utf" }),
                               Options.new(body_threshold_size: 1024))
    body6.write(text)
    req_text = body6.to_s
    assert text == req_text, "request body must be in original encoding (#{req_text})"
  end

  def test_response_body_write_max_response_body_size_inflated
    limit = 1024 * 1024
    chunk = gzip_zeros(16 * limit)

    inflated_sizes = []
    body = Response::Body.new(Response.new(request, 200, "2.0", { "content-encoding" => "gzip" }),
                              Options.new(max_response_body_size: limit))
    spy_on_inflaters(body, inflated_sizes)
    error = assert_raises(Error) { body.write(chunk) }
    assert error.message == "maximum response body size exceeded"
    # the limit must be enforced while inflating, not after (inflater slices expand ~1000x at most)
    assert inflated_sizes.max <= limit + (Transcoder::GZIP::Inflater::INPUT_SLICE_SIZE * 1100),
           "inflated #{inflated_sizes.max} bytes for a #{limit} bytes limit"
    assert body.empty?, "inflated chunk must not be buffered"

    # the size of the inflated data is the one which is limited, not the compressed one
    body = Response::Body.new(Response.new(request, 200, "2.0", { "content-encoding" => "gzip" }),
                              Options.new(max_response_body_size: 16 * limit))
    body.write(chunk)
    assert body.bytesize == 16 * limit
  end

  def test_response_body_write_max_response_body_size_inflated_across_chunks
    data = "a" * 3000
    chunk = Zlib.gzip(data)
    options = Options.new(max_response_body_size: data.bytesize)
    headers = { "content-encoding" => "gzip", "content-length" => chunk.bytesize.to_s }

    body = Response::Body.new(Response.new(request, 200, "2.0", headers), options)
    body.write(chunk[0, 20])
    body.write(chunk[20..])
    assert body == data

    body = Response::Body.new(Response.new(request, 200, "2.0", headers), Options.new(max_response_body_size: data.bytesize - 1))
    body.write(chunk[0, 20])
    assert_raises(Error) { body.write(chunk[20..]) }
  end

  def test_plugin_stream_inflated_body_not_limited
    session = HTTPX.plugin(:stream).with(max_response_body_size: 1024)
    req = session.build_request("GET", "http://example.com/", stream: true)
    chunks = []
    stream = StreamResponse.new(req, session)
    stream.instance_variable_set(:@on_chunk, ->(chunk) { chunks << chunk.bytesize })
    req.stream = stream
    response = req.options.response_class.new(req, 200, "2.0", { "content-encoding" => "gzip" })

    # the stream plugin does not enforce :max_response_body_size, compressed or not
    response.body.write(gzip_zeros(100 * 1024))
    assert chunks.sum == 100 * 1024
  end

  def test_transcoder_gzip_inflater_bounded
    limit = 1024 * 1024
    chunk = gzip_zeros(16 * limit)
    max_inflated = limit + (Transcoder::GZIP::Inflater::INPUT_SLICE_SIZE * 1100)

    inflated = Transcoder::GZIP::Inflater.new(Float::INFINITY).call(chunk, limit)
    assert inflated.bytesize > limit, "inflater should report the limit being exceeded"
    assert inflated.bytesize <= max_inflated, "inflated #{inflated.bytesize} bytes for a #{limit} bytes limit"

    # no limit, no change in behaviour
    inflated = Transcoder::GZIP::Inflater.new(Float::INFINITY).call(chunk)
    assert inflated == "\0" * (16 * limit)
    inflated = Transcoder::GZIP::Inflater.new(Float::INFINITY).call(chunk, Float::INFINITY)
    assert inflated == "\0" * (16 * limit)

    # under the limit, it inflates everything, and finishes the stream
    data = "a" * 2000
    zipped = Zlib.gzip(data)
    inflater = Transcoder::GZIP::Inflater.new(zipped.bytesize)
    assert inflater.call(zipped, 2000) == data
  end

  def test_transcoder_deflate_inflater_bounded
    limit = 1024 * 1024
    chunk = Zlib::Deflate.deflate("\0" * (16 * limit))

    inflated = Transcoder::Deflate.decode(Response.new(request, 200, "2.0", {})).call(chunk, limit)
    assert inflated.bytesize > limit
    assert inflated.bytesize <= limit + (Transcoder::GZIP::Inflater::INPUT_SLICE_SIZE * 1100)
  end

  def test_plugin_brotli_inflater_bounded
    begin
      HTTPX.plugin(:brotli)
    rescue LoadError
      skip "brotli gem not available"
    end

    limit = 1024 * 1024
    chunk = ::Brotli.deflate("\0" * (16 * limit))

    inflated = Plugins::Brotli::Inflater.new(Float::INFINITY).call(chunk, limit)
    assert inflated.bytesize > limit, "inflater should report the limit being exceeded"
    assert inflated.bytesize <= limit + (2 * Plugins::Brotli::Inflater::OUTPUT_BUFFER_LIMIT),
           "inflated #{inflated.bytesize} bytes for a #{limit} bytes limit"

    # no limit, no change in behaviour
    inflated = Plugins::Brotli::Inflater.new(Float::INFINITY).call(chunk)
    assert inflated == "\0" * (16 * limit)

    # under the limit, it inflates everything, and finishes the stream
    data = "a" * 2000
    compressed = ::Brotli.deflate(data)
    inflater = Plugins::Brotli::Inflater.new(compressed.bytesize)
    assert inflater.call(compressed, 2000) == data
    assert Plugins::Brotli::Inflater.new(Float::INFINITY).call(compressed, 100).bytesize > 100
  end

  def test_response_body_close
    payload = "a" * 512
    body = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    assert !body.closed?
    body.write(payload)
    assert !body.closed?
    body.close
    assert body.closed?
  end

  def test_response_body_copy_to_memory
    payload = "a" * 512
    body = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    body.write(payload)

    memory = StringIO.new
    body.copy_to(memory)
    assert memory.string == payload, "didn't copy all bytes (expected #{payload.bytesize}, was #{memory.size})"
    assert body.closed?
  ensure
    body.close
  end

  def test_response_body_copy_to_file
    payload = "a" * 2048
    body = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    body.write(payload)
    file = Tempfile.new("httpx-file-buffer")
    body.copy_to(file)
    assert File.read(file.path) == payload, "didn't copy all bytes (expected #{payload.bytesize}, was #{File.size(file.path)})"
    assert body.closed?
  ensure
    body.close
    file.unlink
  end

  def test_response_body_read
    body1 = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    body1.write("foo")
    assert body1.read == "foo"
    body1.__send__(:rewind)
    assert body1.bytesize == 3
    assert body1.read(1) == "f"
    assert body1.read(1) == "o"
    assert body1.read(1) == "o"
  ensure
    body1.close
  end

  def test_response_body_each
    body1 = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    body1.write("foo")
    assert body1.each.to_a == %w[foo], "must yield buffer"
    body2 = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 1024))
    body2.write("foo")
    body2.write("bar")
    assert body2.each.to_a == %w[foobar], "must yield buffers"
    assert body2.closed?
  ensure
    body2.close
  end

  def test_response_body_buffer
    body = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 10))
    body.extend(Module.new do
      attr_reader :buffer
    end)
    assert body.buffer.nil?, "body should not buffer anything"
    body.write("hello")
    assert body.buffer.instance_variable_get(:@buffer).is_a?(StringIO), "body should buffer to memory"
    body.write(" world")
    assert body.buffer.instance_variable_get(:@buffer).is_a?(Tempfile), "body should buffer to file after going over threshold"
  ensure
    body.close
  end

  def test_response_body_dup
    body = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new(body_threshold_size: 10))
    body.extend(Module.new do
      attr_reader :buffer
    end)
    assert body.buffer.nil?, "body should not buffer anything"
    body.write("hello")
    body_dup = body.dup
    body_dup.extend(Module.new do
      attr_reader :buffer
    end)
    assert body.buffer != body_dup.buffer
    assert body_dup.buffer.instance_variable_get(:@buffer).is_a?(StringIO), "body should buffer to memory"
    assert body_dup.buffer.instance_variable_get(:@buffer).string == "hello", "body should contain original content"

    body.write(" world")
    body_dup = body.dup
    body_dup.extend(Module.new do
      attr_reader :buffer
    end)
    assert body.buffer != body_dup.buffer
    assert body.buffer.instance_variable_get(:@buffer).is_a?(Tempfile), "body should buffer to file after going over threshold"
    assert File.read(body_dup.buffer.instance_variable_get(:@buffer)) == "hello world", "body should contain original content"
  ensure body.close
  end

  def test_response_body_filename
    body = Response::Body.new(Response.new(request, 200, "2.0", {}), Options.new)
    assert body.filename.nil?
    body = Response::Body.new(Response.new(request, 200, "2.0", { "content-disposition" => "attachment;filename=test.csv" }), Options.new)
    assert body.filename == "test.csv"
    body = Response::Body.new(Response.new(request, 200, "2.0", { "content-disposition" => "attachment;filename=\"test.csv\"" }),
                              Options.new)
    assert body.filename == "test.csv"
    body = Response::Body.new(Response.new(request, 200, "2.0", {
                                             "content-disposition" => "inline; filename=ER886357.pdf; " \
                                                                      "creation-date=9/17/2012 1:51:37 PM; " \
                                                                      "modification-date=9/17/2012 1:51:37 PM; size=3718678",
                                           }),
                              Options.new)
    assert body.filename == "ER886357.pdf"

    body = Response::Body.new(Response.new(request, 200, "2.0", { "content-disposition" => "attachment; filename*=UTF-8''bar" }),
                              Options.new)
    assert body.filename == "bar"
    body = Response::Body.new(Response.new(request, 200, "2.0", {
                                             "content-disposition" => "inline; filename*=UTF-8''%c2%a3%20and%20%e2%82%ac%20rates.pdf",
                                           }),
                              Options.new)

    assert body.filename == "£ and € rates.pdf"
  end

  def test_response_decoders
    json_response = Response.new(request, 200, "2.0", { "content-type" => "application/json" })
    json_response << %({"a": "b"})
    assert json_response.json == { "a" => "b" }
    assert json_response.json(symbolize_names: true) == { :a => "b" }
    json_response << "bogus"
    assert_raises(JSON::ParserError) { json_response.json }
    err = assert_raises(HTTPX::Error) { json_response.form }
    assert err.message == "invalid form mime type (application/json)"

    form_response = Response.new(request, 200, "2.0", { "content-type" => "application/x-www-form-urlencoded" })
    form_response << "a=b&c=d"
    assert form_response.form == { "a" => "b", "c" => "d" }
    err = assert_raises(HTTPX::Error) { form_response.json }
    assert err.message == "invalid json mime type (application/x-www-form-urlencoded)"
    form_response = Response.new(request, 200, "2.0", { "content-type" => "application/x-www-form-urlencoded" })
    form_response << "богус"
    assert_raises(ArgumentError) { form_response.form }

    xml_response = Response.new(request, 200, "2.0", { "content-type" => "application/xml; charset=utf-8" })
    xml_response << "<xml></xml>"
    xml = xml_response.xml
    assert xml.is_a?(Nokogiri::XML::Node)

    form2_response = Response.new(request, 200, "2.0", { "content-type" => "application/x-www-form-urlencoded" })
    form2_response << "a[]=b&a[]=c&d[e]=f&g[h][i][j]=k&l[m][][n]=o&l[m][][p]=q&l[m][][n]=r&s[=t"
    assert form2_response.form == {
      "a" => %w[b c],
      "d" => { "e" => "f" },
      "g" => { "h" => { "i" => { "j" => "k" } } },
      "l" => { "m" => [{ "n" => "o", "p" => "q" }, { "n" => "r" }] },
      "s[" => "t",
    }

    form3_response = Response.new(request, 200, "2.0", { "content-type" => "application/x-www-form-urlencoded" })
    form3_response << "a[][]=3"
    assert form3_response.form == { "a" => [["3"]] }

    form4_response = Response.new(request, 200, "2.0", { "content-type" => "application/x-www-form-urlencoded" })
    form4_response << "[]"
    assert form4_response.form == {}

    json2_response = Response.new(request, 200, "2.0", { "content-type" => "application/hal+json" })
    json2_response << %({"_links": {"self": {"href": "http://example.com/api/abc" } }, "id": "abc", "name": "ABC" })
    assert json2_response.json == {
      "_links" => {
        "self" => {
          "href" => "http://example.com/api/abc",
        },
      },
      "id" => "abc",
      "name" => "ABC",
    }

    json3_response = Response.new(request, 200, "2.0", { "content-type" => "application/vnd.com.acme.customtype+json;charset=UTF-8" })
    json3_response << %({"custom": "data"})
    assert json3_response.json == { "custom" => "data" }

    json4_response = Response.new(request, 200, "2.0", { "content-type" => "application/invalidjson" })
    err = assert_raises(HTTPX::Error) { json4_response.json }
    assert err.message == "invalid json mime type (application/invalidjson)"
  end

  def test_response_content_type_parsing
    ct1 = ContentType.new("application/json")
    assert ct1.mime_type == "application/json"
    assert ct1.charset.nil?
    ct2 = ContentType.new("application/json; charset=utf-8")
    assert ct2.mime_type == "application/json"
    assert ct2.charset == "utf-8"
    ct3 = ContentType.new("application/json;charset=utf-8")
    assert ct3.mime_type == "application/json"
    assert ct3.charset == "utf-8"
    ct4 = ContentType.new("application/json;charset=UTF-8")
    assert ct4.mime_type == "application/json"
    assert ct4.charset == "UTF-8"
    ct5 = ContentType.new("application/json;charset=utf-8")
    assert ct5.mime_type == "application/json"
    assert ct5.charset == "utf-8"
    ct6 = ContentType.new("application/json;charset=\"utf-8\"")
    assert ct6.mime_type == "application/json"
    assert ct6.charset == "utf-8"
  end

  private

  # records the size of every chunk returned by the body inflaters
  def spy_on_inflaters(body, sizes)
    body.instance_variable_get(:@inflaters).each do |inflater|
      inflater.define_singleton_method(:call) do |*args|
        super(*args).tap { |inflated| sizes << inflated.bytesize }
      end
    end
  end

  def gzip_zeros(size)
    Zlib.gzip("\0" * size, level: Zlib::BEST_COMPRESSION)
  end

  def request(verb = "GET", uri = "http://google.com")
    Request.new(verb, uri, Options.new)
  end

  def response(*args)
    Response.new(*args)
  end

  def resource
    @resource ||= Response.new(request, 200, "2.0", {})
  end
end
