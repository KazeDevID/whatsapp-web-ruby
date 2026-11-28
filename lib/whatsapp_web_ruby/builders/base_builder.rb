# frozen_string_literal: true

module WhatsappWebRuby
  module Builders
    class BaseBuilder
      attr_reader :_title, :_subtitle, :_body, :_footer, :_context_info,
                  :_extra_payload, :_proto_overrides, :_wrap_mode, :_raw_proto

      def initialize
        @_title = ""
        @_subtitle = ""
        @_body = ""
        @_footer = ""
        @_context_info = nil
        @_extra_payload = {}
        @_proto_overrides = {}
        @_wrap_mode = nil
        @_raw_proto = false
      end

      def set_title(title)
        @_title = title.to_s
        self
      end
      alias title set_title

      def set_subtitle(subtitle)
        @_subtitle = subtitle.to_s
        self
      end
      alias subtitle set_subtitle

      def set_body(body)
        @_body = body.to_s
        self
      end
      alias text set_body

      def set_footer(footer)
        @_footer = footer.to_s
        self
      end
      alias footer set_footer

      def set_context_info(obj)
        @_context_info = obj
        self
      end

      def merge_context_info(obj)
        return self unless obj.is_a?(Hash)

        @_context_info = deep_merge(@_context_info || {}, obj)
        self
      end

      def quote(quoted_msg)
        return self unless quoted_msg.is_a?(Hash)

        raw_msg = quoted_msg[:raw] || quoted_msg["raw"] || quoted_msg
        key = raw_msg[:key] || raw_msg["key"] || quoted_msg[:key] || quoted_msg["key"] || {}
        stanza_id = key[:id] || key["id"] || quoted_msg[:id] || quoted_msg["id"]
        remote_jid = key[:remoteJid] || key["remoteJid"] || quoted_msg[:from] || quoted_msg["from"]
        participant = key[:participant] || key["participant"] || quoted_msg[:sender] || quoted_msg["sender"] || remote_jid
        inner = raw_msg[:message] || raw_msg["message"] || quoted_msg[:message] || quoted_msg["message"]

        ctx = {}
        ctx[:stanzaId] = stanza_id.to_s if stanza_id
        ctx[:participant] = Utils::Jid.jid_normalized_user(participant) if participant
        ctx[:remoteJid] = remote_jid.to_s if remote_jid
        ctx[:quotedMessage] = inner if inner.is_a?(Hash)

        merge_context_info(ctx)
      end

      def mention(*jids)
        list = jids.flatten.compact.map { |j| Utils::Jid.to_jid(j) }
        return self if list.empty?

        existing = Array((@_context_info || {})[:mentionedJid])
        merge_context_info(mentionedJid: (existing + list).uniq)
      end

      def mention_all!
        merge_context_info(nonJidMentions: 1)
      end

      def set_forwarded(score: 1, is_forwarded: true)
        merge_context_info(forwardingScore: score.to_i, isForwarded: is_forwarded)
      end

      def set_external_ad_reply(title: nil, body: nil, url: nil, thumbnail: nil, media_type: 1, large_thumbnail: false)
        ad = {
          title: title,
          body: body,
          mediaType: media_type,
          renderLargerThumbnail: large_thumbnail,
          sourceUrl: url,
          mediaUrl: url
        }.compact
        ad[:thumbnail] = encode_buffer(thumbnail) if thumbnail
        merge_context_info(externalAdReply: ad)
      end

      def as_view_once(version: 1)
        @_wrap_mode = case version.to_i
                      when 2 then :viewOnceMessageV2
                      when 3 then :viewOnceMessageV2Extension
                      else :viewOnceMessage
                      end
        self
      end

      def as_ephemeral(expiration: 86_400)
        @_wrap_mode = :ephemeralMessage
        merge_context_info(expiration: expiration.to_i)
      end

      def as_group_status
        @_wrap_mode = :groupStatusMessageV2
        merge_context_info(isGroupStatus: true)
      end

      def with_proto(hash)
        return self unless hash.is_a?(Hash)

        @_proto_overrides = deep_merge(@_proto_overrides, hash)
        self
      end
      alias merge_proto with_proto

      def raw!(enabled = true)
        @_raw_proto = !!enabled
        self
      end

      def add_payload(obj)
        @_extra_payload.merge!(obj) if obj.is_a?(Hash)
        self
      end

      protected


      def encode_buffer(bytes)
        return bytes if bytes.is_a?(Hash)

        { __type: "Buffer", data: [bytes.to_s].pack("m0") }
      end

      def apply_proto_extensions(payload)
        result = @_proto_overrides.empty? ? payload : deep_merge(payload, @_proto_overrides)
        result = apply_wrapper(result) if @_wrap_mode
        result[:rawProto] = true if @_raw_proto && result.is_a?(Hash)
        result
      end

      def apply_wrapper(payload)
        case @_wrap_mode
        when :viewOnceMessage
          payload.key?(:viewOnceMessage) ? payload : { viewOnceMessage: { message: payload } }
        when :viewOnceMessageV2
          { viewOnceMessageV2: { message: payload } }
        when :viewOnceMessageV2Extension
          { viewOnceMessageV2Extension: { message: payload } }
        when :ephemeralMessage
          { ephemeralMessage: { message: payload } }
        when :groupStatusMessageV2
          { groupStatusMessageV2: { message: payload } }
        else
          payload
        end
      end

      def deep_merge(base, extra)
        return extra unless base.is_a?(Hash) && extra.is_a?(Hash)

        merged = base.dup
        extra.each do |k, v|
          merged[k] = if merged[k].is_a?(Hash) && v.is_a?(Hash)
                        deep_merge(merged[k], v)
                      else
                        v
                      end
        end
        merged
      end
    end
  end
end
