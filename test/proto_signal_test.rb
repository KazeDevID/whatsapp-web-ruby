# frozen_string_literal: true

require_relative "test_helper"

class ProtoSignalTest < Minitest::Test
  def test_proto_builder_flexible_messages_and_wrappers
    sock = WhatsappWebRuby.make_wa_socket(mode: :memory).connect

    proto = sock.proto_builder
                .extended_text("Halo proto bebas!")
                .mention("628111111111", "628222222222")
                .set_forwarded(score: 5)
                .set_external_ad_reply(title: "Kaze", body: "Promo", url: "https://example.com", thumbnail: "PNGDATA")
                .with_proto(extendedTextMessage: { contextInfo: { expiration: 3600 } })
                .as_ephemeral(expiration: 3600)

    res = proto.send("081234567890")
    assert_equal "sent", res["status"]

    sent = sock.adapter.sent_messages.last
    assert_equal "6281234567890@s.whatsapp.net", sent[:jid]
    ext = sent[:content].dig(:ephemeralMessage, :message, :extendedTextMessage)
    assert_equal "Halo proto bebas!", ext[:text]
    assert_equal 5, ext.dig(:contextInfo, :forwardingScore)
    assert_equal true, ext.dig(:contextInfo, :isForwarded)
    assert_equal "Buffer", ext.dig(:contextInfo, :externalAdReply, :thumbnail, :__type)
    assert_equal 2, ext.dig(:contextInfo, :mentionedJid).size
  end

  def test_proto_builder_poll_event_and_relay
    sock = WhatsappWebRuby.make_wa_socket(mode: :memory).connect

    poll_payload = WhatsappWebRuby::Proto.new
                                         .poll(name: "Bahasa favorit?", options: %w[Ruby TypeScript], selectable_count: 1)
                                         .build
    assert poll_payload.dig(:pollCreationMessageV3)
    assert_equal "Buffer", poll_payload.dig(:messageContextInfo, :messageSecret, :__type)

    sock.relay_message("628111111111", poll_payload)
    assert_equal true, sock.adapter.sent_messages.last[:options][:relayed]
  end

  def test_builders_support_with_proto_quote_and_view_once
    btn = WhatsappWebRuby::Button.new
                                 .set_title("Menu")
                                 .set_body("Pilih opsi")
                                 .mention("628999888777")
                                 .quote({ key: { id: "Q1", remoteJid: "628999888777@s.whatsapp.net" }, message: { conversation: "hi" } })
                                 .with_proto(viewOnceMessage: { message: { interactiveMessage: { customFlag: true } } })
                                 .raw!
                                 .add_reply("OK", "ok_btn")

    built = btn.build
    assert_equal true, built[:rawProto]
    assert_equal "Q1", built.dig(:viewOnceMessage, :message, :interactiveMessage, :contextInfo, :stanzaId)
    assert_equal true, built.dig(:viewOnceMessage, :message, :interactiveMessage, :customFlag)
  end

  def test_signal_wwr_health_and_session_management_in_memory
    sock = WhatsappWebRuby.make_wa_socket(mode: :memory).connect

    health = sock.signal_health
    assert_equal true, health["healthy"]
    assert_equal "signal-wwr", health["engine"]

    assert_equal false, sock.validate_session("628111111111")["exists"]
    repaired = sock.repair_session("628111111111")
    assert_equal true, repaired["repaired"]

    deleted = sock.delete_session("628111111111", "628222222222")
    assert_equal true, deleted["deleted"]
  end
end
