# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "test_helper"

class PairingSocketTest < Minitest::Test
  def test_bridge_adapter_uses_valid_default_browser
    adapter = WhatsappWebRuby::Transport::BridgeAdapter.new
    assert_equal ["Ubuntu", "Chrome", "22.04.4"], adapter.browser
  end

  def test_socket_pairing_code_validation_and_custom_normalization
    sock = WhatsappWebRuby.make_wa_socket(mode: :memory).connect
    emitted = []
    sock.ev.on(:pairing_code) { |payload| emitted << payload }

    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("") }
    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("123") }
    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("6281234567890", "SHORT") }
    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("6281234567890", "ABCD!234") }
    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("6281234567890", "KAZE2026") }
    assert_raises(WhatsappWebRuby::ValidationError) { sock.request_pairing_code("6281234567890", "ABCDIOU1") }

    res = sock.request_pairing_code("081234567890", "ABCD1234")
    assert_equal "6281234567890", res["phoneNumber"]
    assert_equal "ABCD1234", res["code"]
    assert_equal true, res["custom"]
    assert_equal "ABCD1234", sock.pairing_code

    res2 = sock.request_pairing_code("6281234567890", custom_pairing_code: "kaze-2126")
    assert_equal "KAZE2126", res2["code"]
    assert_equal true, res2["custom"]

    res3 = sock.requestPairingCode(phone_number: "081234567890", custom_code: "mybt1234")
    assert_equal "6281234567890", res3["phoneNumber"]
    assert_equal "MYBT1234", res3["code"]
    assert_equal 3, emitted.size
  end

  def test_socket_auto_pairing_on_connect
    assert_raises(WhatsappWebRuby::ValidationError) do
      WhatsappWebRuby.make_wa_socket(mode: :memory, phone_number: "6281234567890", custom_pairing_code: "BAD")
    end

    emitted = nil
    sock = WhatsappWebRuby.make_wa_socket(
      mode: :memory,
      phone_number: "081234567890",
      custom_pairing_code: "kaze-2126"
    )
    sock.ev.on(:pairing_code) { |payload| emitted = payload }
    sock.connect

    assert_equal "KAZE2126", sock.pairing_code
    assert_equal "6281234567890", emitted["phoneNumber"]
    assert_equal "KAZE2126", emitted["code"]
    assert_equal true, emitted["custom"]
  end

  def test_auto_pairing_skips_when_already_registered
    dir = File.join(Dir.tmpdir, "whatsapp_web_ruby_reg_test_#{Process.pid}_#{rand(10_000)}")
    FileUtils.mkdir_p(dir)
    mock_worker = File.join(dir, "mock_registered_worker.mjs")

    File.write(mock_worker, <<~JS)
      import readline from "node:readline";
      const rl = readline.createInterface({ input: process.stdin });
      rl.on("line", (line) => {
        const req = JSON.parse(line);
        if (req.method === "init") {
          process.stdout.write(JSON.stringify({ id: req.id, result: { status: "initialized", registered: true } }) + "\\n");
        } else if (req.method === "requestPairingCode") {
          process.stdout.write(JSON.stringify({ id: req.id, error: { message: "Should not request pairing when registered" } }) + "\\n");
        } else if (req.method === "shutdown") {
          process.stdout.write(JSON.stringify({ id: req.id, result: { shutdown: true } }) + "\\n");
          process.exit(0);
        }
      });
    JS

    adapter = WhatsappWebRuby::Transport::BridgeAdapter.new(worker_path: mock_worker, timeout: 3, auto_restart: false)
    sock = WhatsappWebRuby.make_wa_socket(
      mode: :bridge,
      adapter: adapter,
      phone_number: "6281234567890",
      custom_pairing_code: "KAZE2126"
    )
    sock.connect
    assert_nil sock.pairing_code
    sock.end_connection
  ensure
    FileUtils.rm_rf(dir)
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
          process.stdout.write(JSON.stringify({ id: req.id, result: { status: "initialized", registered: false, browser: req.params.browser } }) + "\\n");
        } else if (req.method === "requestPairingCode") {
          const code = req.params.customCode || "WWR12345";
          process.stdout.write(JSON.stringify({ id: req.id, result: { phoneNumber: req.params.phoneNumber, code, verified: true, custom: Boolean(req.params.customCode) } }) + "\\n");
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
    assert_equal false, res["custom"]

    custom_res = sock.request_pairing_code("+62 812-3456-7890", "kaze-2126")
    assert_equal "6281234567890", custom_res["phoneNumber"]
    assert_equal "KAZE2126", custom_res["code"]
    assert_equal true, custom_res["custom"]

    sock.end_connection
    assert File.exist?(shutdown_marker)
  ensure
    FileUtils.rm_rf(dir)
  end
end
