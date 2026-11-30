# frozen_string_literal: true

require 'spec_helper'
require 'support/iodine_test_batch'
require 'net/http'
require 'openssl'
require 'uri'

# =============================================================================
# Iodine HTTP Integration Tests
#
# Single port with routing — tests both native NeoRack handler and Rack-
# compatible handler on one listener using path-based routing.
#
# HTTP client calls run from Iodine.async (worker thread) so the IO thread
# is never blocked. All results collected into HTTP_RESULTS, assertions after
# start returns.
#
# IMPORTANT: Iodine.listen survives until process exit — the listening socket
# persists across Iodine.stop/start cycles and is shared by all reactor
# restarts. Call Iodine.listen ONCE at the top level (outside any before block
# or on_state callback), never inside on_state(:start).
#
# ROUTING STRUCTURE:
#   /native/*  → TestHTTPHandler (NeoRack native handler with on_http)
#   /rack/*    → RackHandler (Rack-compatible handler with .call interface)
#
# The listener strips the route prefix, so handlers see paths without /native
# or /rack. For example, request to /native/echo arrives as e.path = '/echo'.
# =============================================================================

HTTP_PORT    = (ENV['IODINE_TEST_PORT'] || 19_876).to_i
HTTP_PORT_NO_DEFLATE = HTTP_PORT + 1 # listener with dynamic_deflate: false
HTTP_PORT_HTTPS = HTTP_PORT + 2
HTTP_RESULTS = {}

# ---------------------------------------------------------------------------
# NeoRack native handler — uses on_http(e) interface
# ---------------------------------------------------------------------------
module TestHTTPHandler
  def self.on_http(e)
    case e.path
    when '/echo'
      body = e.read.to_s
      e.finish("method=#{e.method} path=#{e.path} query=#{e.query} " \
               "version=#{e.version} peer=#{e.peer_addr} local=#{e.local_addr} body=#{body}")

    when '/headers'
      e.write_header('X-Echo', e.headers['x-test-input'].to_s)
      e.finish('headers-ok')

    when '/status'
      e.status = 404
      e.finish('not-found-body')

    when '/deflate'
      e.write_header('content-type', 'text/plain')
      e.finish('compressible ' * 512) # > 1024 bytes, text-like

    when '/integers'
      e.status = '201' # String status
      e.write_header('X-Big', 2**64) # Bignum on every platform
      e.finish('integers-ok')

    when '/multi'
      e.finish("multi-#{e.headers['x-seq'].to_s}")

    when '/newlines'
      # Each newline-separated value becomes a separate header line.
      e.write_header('x-lines', "a\nb\r\nc")
      e.write_header('x-edges', "\nd\n")
      e.finish('newlines-ok')

    when '/stream'
      e.write('chunk1 ')
      e.write('chunk2')
      e.finish

    when '/close_body'
      before_len = e.length
      first_read = e.read(5).to_s
      first_close = e.close_body
      second_close = e.close_body
      e.finish("before=#{before_len} first=#{first_read} after=#{e.length} " \
               "post_read=#{e.read.inspect} first_close=#{first_close.inspect} " \
               "second_close=#{second_close.inspect}")

    else
      e.status = 404
      e.finish('unknown-path')
    end
  end
end

# ---------------------------------------------------------------------------
# Rack-compatible handler — uses .call(env) interface
# ---------------------------------------------------------------------------
module RackHandler
  def self.call(env)
    case env['PATH_INFO']
    when '/scheme'
      body = "#{env['rack.url_scheme']} tls=#{env['neorack.client'].tls?}"
    when '/logger'
      logger = env['rack.logger']
      logger.debug { 'rack.logger block form' } # must not raise
      body = "#{logger.equal?(Iodine::Logger)} #{defined?(::Logger).inspect}"
    when '/rewind'
      # Rails reads rack.input, rewinds it and reads it again.
      input = env['rack.input']
      first = input.read(5)
      position = input.seek
      rewound = input.rewind
      body = [first, position, rewound, input.read].join('|')
    when '/newlines'
      # Rack 2 style: multiple Set-Cookie values joined with "\n".
      return [200, { 'set-cookie' => "a=1\nb=2", 'x-edges' => "\nc\r\n" }, ['newlines-ok']]
    when '/content_length'
      body = "#{env['CONTENT_LENGTH'].inspect} #{env.key?('HTTP_CONTENT_LENGTH')}"
    when '/input_encoding'
      # Rack SPEC: rack.input's external encoding, when it has one, is ASCII-8BIT.
      input = env['rack.input']
      encoding = input.respond_to?(:external_encoding) ? input.external_encoding : Encoding::ASCII_8BIT
      body = "#{encoding} #{input.read.inspect}"
    when '/', '/script_name'
      body = "#{env['SCRIPT_NAME'].inspect} #{env['PATH_INFO'].inspect}"
    else
      body = "rack:#{env['REQUEST_METHOD']}:#{env['PATH_INFO']}"
    end
    [200, { 'content-type' => 'text/plain' }, [body]]
  end
end

# ---------------------------------------------------------------------------
# Default handler for unmapped routes (returns 404)
# ---------------------------------------------------------------------------
module DefaultHandler
  def self.on_http(e)
    e.status = 404
    e.finish('route-not-found')
  end
end

# Register single listener with routing at file-load time.
# The listener persists until process exit, surviving Iodine.stop/start cycles.
# If the port is already in use (e.g. from a previous run held in TIME_WAIT),
# override with: IODINE_TEST_PORT=<free_port> bundle exec rspec spec/http_spec.rb
listener = Iodine.listen(url: "http://127.0.0.1:#{HTTP_PORT}", handler: DefaultHandler)
listener.map('/native', TestHTTPHandler)
listener.map('/rack',   RackHandler)

# Boolean listener options (no `no-*` keywords); nil keeps the default (on).
Iodine.listen(url: "http://127.0.0.1:#{HTTP_PORT_NO_DEFLATE}",
              handler: TestHTTPHandler, log: false, dynamic_deflate: false)

# HTTPS uses the listener's self-signed local certificate.
Iodine.listen(url: "https://127.0.0.1:#{HTTP_PORT_HTTPS}", handler: RackHandler)

# ---------------------------------------------------------------------------
# HTTP test suite — one reactor start, all scenarios run inside one async block
# ---------------------------------------------------------------------------
RSpec.describe 'Iodine HTTP server' do
  # Guard: on_state(:start) callbacks persist across reactor restarts.
  # This flag ensures the HTTP tests only run once.
  HTTP_STARTED = [false]  # rubocop:disable RSpec/LeakyConstantDeclaration

  before(:context) do

    Iodine.workers   = 0
    Iodine.threads   = 4   # async HTTP clients need worker threads

    # Capture the test runner as a local proc so it's accessible from the
    # on_state(:start) closure (before(:context) runs in instance context,
    # not class context, so class methods are not directly accessible).
    http_finished = false
    run_tests = proc do
      base = "http://127.0.0.1:#{HTTP_PORT}"

      # GET /native/echo?foo=bar (routed to TestHTTPHandler)
      resp = Net::HTTP.get_response(URI("#{base}/native/echo?foo=bar"))
      HTTP_RESULTS[:get_status] = resp.code.to_i
      HTTP_RESULTS[:get_body]   = resp.body

      # POST /native/echo with body (routed to TestHTTPHandler)
      resp = Net::HTTP.post(URI("#{base}/native/echo"), 'hello-body', 'Content-Type' => 'text/plain')
      HTTP_RESULTS[:post_status] = resp.code.to_i
      HTTP_RESULTS[:post_body]   = resp.body

      # Custom request header reflected as response header (routed to TestHTTPHandler)
      req = Net::HTTP::Get.new('/native/headers')
      req['X-Test-Input'] = 'reflected-value'
      resp = Net::HTTP.start('127.0.0.1', HTTP_PORT) { |h| h.request(req) }
      HTTP_RESULTS[:hdr_echo]   = resp['X-Echo']
      HTTP_RESULTS[:hdr_status] = resp.code.to_i

      # Custom status code (routed to TestHTTPHandler)
      resp = Net::HTTP.get_response(URI("#{base}/native/status"))
      HTTP_RESULTS[:custom_status] = resp.code.to_i
      HTTP_RESULTS[:status_body]   = resp.body

      # String status and Bignum header value (routed to TestHTTPHandler)
      resp = Net::HTTP.get_response(URI("#{base}/native/integers"))
      HTTP_RESULTS[:int_status] = resp.code.to_i
      HTTP_RESULTS[:int_header] = resp['X-Big']

      # Multiple sequential requests on one keep-alive connection (routed to TestHTTPHandler)
      statuses = []
      bodies   = []
      Net::HTTP.start('127.0.0.1', HTTP_PORT) do |http|
        3.times do |i|
          r = http.get("/native/multi", 'X-Seq' => i.to_s)
          statuses << r.code.to_i
          bodies   << r.body
        end
      end
      HTTP_RESULTS[:multi_statuses] = statuses
      HTTP_RESULTS[:multi_bodies]   = bodies

      # Header values containing newlines (native write_header and Rack)
      resp = Net::HTTP.get_response(URI("#{base}/native/newlines"))
      HTTP_RESULTS[:nl_native] = [resp.code.to_i, resp.get_fields('x-lines'),
                                  resp.get_fields('x-edges'), resp.body]
      resp = Net::HTTP.get_response(URI("#{base}/rack/newlines"))
      HTTP_RESULTS[:nl_rack] = [resp.code.to_i, resp.get_fields('set-cookie'),
                                resp.get_fields('x-edges'), resp.body]

      # dynamic_deflate: default (on) vs. explicitly false
      [[:deflate_on, HTTP_PORT, '/native/deflate'],
       [:deflate_off, HTTP_PORT_NO_DEFLATE, '/deflate']].each do |key, port, path|
        req = Net::HTTP::Get.new(path)
        req['Accept-Encoding'] = 'gzip' # explicit: Net::HTTP won't auto-decode
        resp = Net::HTTP.start('127.0.0.1', port) { |h| h.request(req) }
        HTTP_RESULTS[key] = resp['Content-Encoding']
      end

      # Streaming response (write without finish, then finish) (routed to TestHTTPHandler)
      resp = Net::HTTP.get_response(URI("#{base}/native/stream"))
      HTTP_RESULTS[:stream_status] = resp.code.to_i
      HTTP_RESULTS[:stream_body]   = resp.body

      # Rack-compatible handler on /rack/* route (routed to RackHandler)
      resp = Net::HTTP.get_response(URI("#{base}/rack/test-path"))
      HTTP_RESULTS[:rack_status] = resp.code.to_i
      HTTP_RESULTS[:rack_body]   = resp.body

      # The request body length is CONTENT_LENGTH (Rack SPEC), not HTTP_CONTENT_LENGTH
      resp = Net::HTTP.post(URI("#{base}/rack/content_length"), 'hello-body')
      HTTP_RESULTS[:rack_content_length] = [resp.code.to_i, resp.body]

      # SCRIPT_NAME is the mount prefix, and empty (never "/") at the root
      HTTP_RESULTS[:rack_script_names] = ['/rack', '/rack/', '/rack/script_name'].map do |path|
        resp = Net::HTTP.get_response(URI("#{base}#{path}"))
        [path, resp.code.to_i, resp.body]
      end
      https = Net::HTTP.new('127.0.0.1', HTTP_PORT_HTTPS)
      https.use_ssl = true
      https.verify_mode = OpenSSL::SSL::VERIFY_NONE
      HTTP_RESULTS[:rack_script_names] += ['/', '/script_name'].map do |path|
        resp = https.start { |client| client.get(path) }
        ["https #{path}", resp.code.to_i, resp.body]
      end

      # rack.logger is Iodine::Logger (iodine must not need the `logger` gem)
      resp = Net::HTTP.get_response(URI("#{base}/rack/logger"))
      HTTP_RESULTS[:rack_logger] = [resp.code.to_i, resp.body]

      # rack.input can be read again after #rewind; #seek with no argument keeps the position
      resp = Net::HTTP.post(URI("#{base}/rack/rewind"), 'hello-body')
      HTTP_RESULTS[:rack_rewind] = [resp.code.to_i, resp.body]

      # rack.input is ASCII-8BIT with or without a request body
      HTTP_RESULTS[:rack_input_encoding] = [
        Net::HTTP.get_response(URI("#{base}/rack/input_encoding")),
        Net::HTTP.post(URI("#{base}/rack/input_encoding"), 'hello-body')
      ].map { |r| [r.code.to_i, r.body] }

      # Alternate between listeners to detect a shared Rack env template leaking
      # the previous request's scheme. Disable verification only on this local
      # self-signed HTTPS client's connection.
      HTTP_RESULTS[:rack_schemes] = [:http, :https, :http, :https].map do |scheme|
        https = scheme == :https
        http = Net::HTTP.new('127.0.0.1', https ? HTTP_PORT_HTTPS : HTTP_PORT)
        if https
          http.use_ssl = true
          http.verify_mode = OpenSSL::SSL::VERIFY_NONE
        end
        response = http.start { |client| client.get(https ? '/scheme' : '/rack/scheme') }
        [response.code.to_i, response.body]
      end

      # POST /native/close_body - small (RAM buffered) body released mid-request
      resp = Net::HTTP.post(URI("#{base}/native/close_body"), 'x' * 300, 'Content-Type' => 'text/plain')
      HTTP_RESULTS[:close_body_status] = resp.code.to_i
      HTTP_RESULTS[:close_body]        = resp.body

      # POST /native/close_body - empty body has nothing to close
      resp = Net::HTTP.post(URI("#{base}/native/close_body"), '', 'Content-Type' => 'text/plain')
      HTTP_RESULTS[:close_body_empty] = resp.body

      # POST /native/close_body - large body (> 128KiB RAM limit, spills to a temp file)
      resp = Net::HTTP.post(URI("#{base}/native/close_body"), 'y' * (200 * 1024), 'Content-Type' => 'text/plain')
      HTTP_RESULTS[:close_body_fd_status] = resp.code.to_i
      HTTP_RESULTS[:close_body_fd]        = resp.body

    rescue => e
      HTTP_RESULTS[:error] = "#{e.class}: #{e.message}\n#{e.backtrace.first(3).join("\n")}"
    ensure
      http_finished = true
      Iodine.run_after(100) { Iodine.stop }
    end

    Iodine.on_state(:start) do
      next if HTTP_STARTED[0]
      HTTP_STARTED[0] = true
      # Give the listener a moment to finish binding before hitting it
      Iodine.run_after(50) { Iodine.async { run_tests.call } }
      # Timers survive reactor restarts, so an obsolete watchdog must not stop
      # a later spec's reactor cycle after this test completes normally.
      Iodine.run_after(5000) { Iodine.stop unless http_finished }
    end

    Iodine.start
  end

  # -------------------------------------------------------------------------
  # Sanity check
  # -------------------------------------------------------------------------
  it 'completes without unexpected errors' do
    expect(HTTP_RESULTS[:error]).to be_nil, "HTTP test error: #{HTTP_RESULTS[:error]}"
  end

  # -------------------------------------------------------------------------
  # GET request
  # -------------------------------------------------------------------------
  describe 'GET request' do
    it 'returns status 200' do
      expect(HTTP_RESULTS[:get_status]).to eq(200)
    end

    it 'e.method returns "GET"' do
      expect(HTTP_RESULTS[:get_body]).to include('method=GET')
    end

    it 'e.path returns the request path' do
      expect(HTTP_RESULTS[:get_body]).to include('path=/echo')
    end

    it 'e.query returns the query string' do
      expect(HTTP_RESULTS[:get_body]).to include('query=foo=bar')
    end

    it 'e.peer_addr returns a non-empty IP address' do
      expect(HTTP_RESULTS[:get_body]).to match(/peer=\d+\.\d+\.\d+\.\d+/)
    end

    it 'e.local_addr returns the local IP address' do
      expect(HTTP_RESULTS[:get_body]).to match(/local=\d+\.\d+\.\d+\.\d+ /)
    end

    it 'e.version returns the HTTP version string' do
      expect(HTTP_RESULTS[:get_body]).to match(/version=HTTP\/\d+\.\d+/)
    end
  end

  # -------------------------------------------------------------------------
  # POST request with body
  # -------------------------------------------------------------------------
  describe 'POST request' do
    it 'returns status 200' do
      expect(HTTP_RESULTS[:post_status]).to eq(200)
    end

    it 'e.method returns "POST"' do
      expect(HTTP_RESULTS[:post_body]).to include('method=POST')
    end

    it 'e.read returns the request body' do
      expect(HTTP_RESULTS[:post_body]).to include('body=hello-body')
    end
  end

  # -------------------------------------------------------------------------
  # Headers
  # -------------------------------------------------------------------------
  describe 'request and response headers' do
    it 'handler reads a custom request header via e.headers[]' do
      expect(HTTP_RESULTS[:hdr_echo]).to eq('reflected-value')
    end

    it 'returns 200 for the headers endpoint' do
      expect(HTTP_RESULTS[:hdr_status]).to eq(200)
    end
  end

  # -------------------------------------------------------------------------
  # Custom status via e.status=
  # -------------------------------------------------------------------------
  describe 'custom response status' do
    it 'e.status= changes the response code' do
      expect(HTTP_RESULTS[:custom_status]).to eq(404)
    end

    it 'e.finish(body) sends the body with the custom status' do
      expect(HTTP_RESULTS[:status_body]).to eq('not-found-body')
    end
  end

  describe 'integer conversions' do
    it 'e.status= accepts a numeric String' do
      expect(HTTP_RESULTS[:int_status]).to eq(201)
    end

    it 'write_header accepts Bignum values' do
      expect(HTTP_RESULTS[:int_header]).to eq((2**64).to_s)
    end
  end

  describe 'dynamic_deflate listener option' do
    it 'compresses by default' do
      expect(HTTP_RESULTS[:deflate_on]).to eq('gzip')
    end

    it 'does not compress when dynamic_deflate: false' do
      expect(HTTP_RESULTS[:deflate_off]).to be_nil
    end
  end

  # -------------------------------------------------------------------------
  # Multiple sequential requests (keep-alive)
  # -------------------------------------------------------------------------
  describe 'multiple sequential requests on one connection' do
    it 'all three return 200' do
      expect(HTTP_RESULTS[:multi_statuses]).to eq([200, 200, 200])
    end

    it 'each request receives the correct body' do
      expect(HTTP_RESULTS[:multi_bodies]).to eq(['multi-0', 'multi-1', 'multi-2'])
    end
  end

  # -------------------------------------------------------------------------
  # Streaming response
  # -------------------------------------------------------------------------
  describe 'streaming response (e.write + e.finish)' do
    it 'returns status 200' do
      expect(HTTP_RESULTS[:stream_status]).to eq(200)
    end

    it 'body contains all written chunks' do
      expect(HTTP_RESULTS[:stream_body]).to include('chunk1')
      expect(HTTP_RESULTS[:stream_body]).to include('chunk2')
    end
  end

  # -------------------------------------------------------------------------
  # Rack-compatible handler (routed via /rack/*)
  # -------------------------------------------------------------------------
  describe 'Rack-compatible handler (.call interface)' do
    it 'returns status 200' do
      expect(HTTP_RESULTS[:rack_status]).to eq(200)
    end

    it 'body is generated by the Rack handler with stripped route prefix' do
      expect(HTTP_RESULTS[:rack_body]).to eq('rack:GET:/test-path')
    end
  end

  describe 'Rack CONTENT_LENGTH' do
    it 'sets CONTENT_LENGTH, without the HTTP_ prefix, for a request with a body' do
      expect(HTTP_RESULTS[:rack_content_length]).to eq([200, '"10" false'])
    end
  end

  describe 'Rack SCRIPT_NAME and PATH_INFO' do
    it 'sets SCRIPT_NAME to the mount prefix, and to "" (never "/") at the root' do
      expect(HTTP_RESULTS[:rack_script_names]).to eq([
        ['/rack',              200, '"/rack" "/"'],
        ['/rack/',             200, '"/rack" "/"'],
        ['/rack/script_name',  200, '"/rack" "/script_name"'],
        ['https /',            200, '"" "/"'],
        ['https /script_name', 200, '"" "/script_name"'],
      ])
    end
  end

  describe 'Rack URL scheme across HTTP and HTTPS listeners' do
    it 'reports the transport scheme and Connection#tls? for alternating requests' do
      expect(HTTP_RESULTS[:rack_schemes]).to eq([[200, 'http tls=false'], [200, 'https tls=true'],
                                                [200, 'http tls=false'], [200, 'https tls=true']])
    end
  end

  describe 'rack.input' do
    it 'reads the body again after #rewind, and #seek with no argument keeps the position' do
      expect(HTTP_RESULTS[:rack_rewind]).to eq([200, 'hello|5|0|hello-body'])
    end

    it 'is ASCII-8BIT for requests with and without a body' do
      expect(HTTP_RESULTS[:rack_input_encoding]).to eq([[200, 'ASCII-8BIT ""'], [200, 'ASCII-8BIT "hello-body"']])
    end
  end

  describe 'rack.logger' do
    it 'is Iodine::Logger, so iodine does not load the logger gem' do
      expect(HTTP_RESULTS[:rack_logger]).to eq([200, 'true nil'])
    end
  end

  describe 'header values containing newlines' do
    it 'splits native write_header values into separate header lines' do
      expect(HTTP_RESULTS[:nl_native]).to eq([200, %w[a b c], %w[d], 'newlines-ok'])
    end

    it 'splits Rack header values into separate header lines' do
      expect(HTTP_RESULTS[:nl_rack]).to eq([200, %w[a=1 b=2], %w[c], 'newlines-ok'])
    end
  end

  # -------------------------------------------------------------------------
  # close_body (Iodine::Connection#close_body)
  # -------------------------------------------------------------------------
  describe 'Iodine::Connection#close_body' do
    it 'returns status 200 for a RAM-buffered body' do
      expect(HTTP_RESULTS[:close_body_status]).to eq(200)
    end

    it 'releases a RAM-buffered body' do
      expect(HTTP_RESULTS[:close_body]).to include('before=300')
      expect(HTTP_RESULTS[:close_body]).to include('first=xxxxx')
      expect(HTTP_RESULTS[:close_body]).to include('after=0')
    end

    it 'subsequent reads return nil' do
      expect(HTTP_RESULTS[:close_body]).to include('post_read=nil')
    end

    it 'returns true when body data is released and false after it is gone' do
      expect(HTTP_RESULTS[:close_body]).to include('first_close=true second_close=false')
    end

    it 'returns false when there is no body data to close' do
      expect(HTTP_RESULTS[:close_body_empty]).to include('before=0')
      expect(HTTP_RESULTS[:close_body_empty]).to include('first_close=false second_close=false')
    end

    it 'returns status 200 for a file-backed body' do
      expect(HTTP_RESULTS[:close_body_fd_status]).to eq(200)
    end

    it 'releases a file-backed (temp file) body' do
      expect(HTTP_RESULTS[:close_body_fd]).to include("before=#{200 * 1024}")
      expect(HTTP_RESULTS[:close_body_fd]).to include('after=0')
      expect(HTTP_RESULTS[:close_body_fd]).to include('post_read=nil')
      expect(HTTP_RESULTS[:close_body_fd]).to include('first_close=true second_close=false')
    end
  end
end
