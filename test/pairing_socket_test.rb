# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "test_helper"

class PairingSocketTest < Minitest::Test
  def test_bridge_adapter_uses_valid_default_browser
    adapter = WhatsappWebRuby::Transport::BridgeAdapter.new
    assert_equal ["Ubuntu", "Chrome", "22.04.4"], adapter.browser
  end

  def test_socket_pairing_code_validation
    sock = WhatsappWebRuby.make_wa_socket(mode: :memory).connect

    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("") }
    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("123") }
    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("6281234567890", "SHORT") }

    res = sock.request_pairing_code("081234567890", "ABCD1234")
    assert_equal "6281234567890", res["phoneNumber"]
    assert_equal "ABCD1234", res["code"]
  end

  def test_bridge_socket_disconnect_requires_connect_before_pairing_and_delivers_shutdown
    dir = File.join(Dir.tmpdir, "whatsapp_web_ruby_pair_test_#{Process.pid}_#{rand(10_000)}")
    FileUtils.mkdir_p(dir)
    shutdown_marker = File.join(dir, "shutdown.ok")
    mock_worker = File.join(dir, "mock_pairing_worker.mjs")

    File.write(mock_worker, <<~JS)
      import fs from "node:fs";
      import readline from "node:readline";
      const rl = readline.createInterface({ input: process.stdin });
      rl.on("line", (line) => {
        const req = JSON.parse(line);
        if (req.method === "init") {
          process.stdout.write(JSON.stringify({ id: req.id, result: { status: "initialized", browser: req.params.browser } }) + "\\n");
        } else if (req.method === "requestPairingCode") {
          process.stdout.write(JSON.stringify({ id: req.id, result: { phoneNumber: req.params.phoneNumber, code: "WWR12345", verified: true } }) + "\\n");
        } else if (req.method === "shutdown") {
          fs.writeFileSync(#{shutdown_marker.inspect}, "1");
          process.stdout.write(JSON.stringify({ id: req.id, result: { shutdown: true } }) + "\\n");
          process.exit(0);
        }
      });
    JS

    adapter = WhatsappWebRuby::Transport::BridgeAdapter.new(worker_path: mock_worker, timeout: 3, auto_restart: false)
    sock = WhatsappWebRuby.make_wa_socket(mode: :bridge, adapter: adapter)

    assert_raises(WhatsappWebRuby::ConnectionError) { sock.request_pairing_code("6281234567890") }

    sock.connect
    res = sock.request_pairing_code("+62 812-3456-7890")
    assert_equal "6281234567890", res["phoneNumber"]
    assert_equal "WWR12345", res["code"]

    sock.end_connection
    assert File.exist?(shutdown_marker)
  ensure
    FileUtils.rm_rf(dir)
  end
end
