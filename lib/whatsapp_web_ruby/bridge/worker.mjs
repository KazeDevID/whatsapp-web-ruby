// Force baileys-rec to use the battle-tested `ws` client instead of Node's
// experimental Undici/HTTP2 globalThis.WebSocket (which throws code=500 on Termux/Node 24+).
globalThis.WebSocket = undefined;

import makeWASocket, {
  useMultiFileAuthState,
  DisconnectReason,
  Browsers,
  DEFAULT_CONNECTION_CONFIG,
  fetchLatestBaileysVersion,
  NewsletterHelper,
  fromCloudApiMessage,
  buildInteractiveMessage,
  generateWAMessageFromContent,
  generateMessageIDV2,
  proto
} from "baileys-rec";
import {
  createSignalRepository,
  createResilientKeyStore,
  hydrateProtoBuffers,
  serializeProtoBuffers
} from "signal-wwr";
import pino from "pino";
import readline from "node:readline";
import zlib from "node:zlib";

let sock = null;
let activeSignalRepo = null;
let saveCredsFn = null;
let currentAuthFolder = "./auth_info";
let currentOptions = {};
let reconnectTimer = null;
let reconnectAttempt = 0;
let shuttingDown = false;
const messageStore = new Map();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const t = Buffer.from(type, "ascii");
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(Buffer.concat([t, data])), 0);
  return Buffer.concat([len, t, data, crc]);
}

function createCardBannerPng(w = 320, h = 180, r = 18, g = 140, b = 126) {
  const row = Buffer.alloc(1 + w * 3);
  row[0] = 0;
  for (let x = 0; x < w; x++) {
    row[1 + x * 3] = r;
    row[2 + x * 3] = g;
    row[3 + x * 3] = b;
  }
  const raw = Buffer.concat(Array.from({ length: h }, () => row));
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0);
  ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8;
  ihdr[9] = 2;
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    pngChunk("IHDR", ihdr),
    pngChunk("IDAT", zlib.deflateSync(raw)),
    pngChunk("IEND", Buffer.alloc(0))
  ]);
}

const DEFAULT_CARD_PNG = createCardBannerPng();

function rememberMessage(fullMsg) {
  const id = fullMsg?.key?.id;
  if (!id || !fullMsg?.message) return;
  messageStore.set(id, fullMsg.message);
  if (messageStore.size > 500) {
    const oldestKey = messageStore.keys().next().value;
    if (oldestKey) messageStore.delete(oldestKey);
  }
}

const silentLogger = pino({ level: "silent" });

function sendFrame(payload) {
  process.stdout.write(JSON.stringify(payload) + "\n");
}

function emitEvent(event, data) {
  sendFrame({ event, data });
}

async function initSocket(params = {}) {
  if (reconnectTimer) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }
  currentAuthFolder = params.authFolder || currentAuthFolder;
  currentOptions = params;
  shuttingDown = false;

  const { state, saveCreds } = await useMultiFileAuthState(currentAuthFolder);
  saveCredsFn = saveCreds;

  const resilientKeys = createResilientKeyStore(state.keys, {
    logger: silentLogger,
    maxPreviousStates: 15
  });

  const signalRepoFactory = (auth, logger, pnToLIDFunc) => {
    activeSignalRepo = createSignalRepository({
      baseMakeSignalRepository: DEFAULT_CONNECTION_CONFIG.makeSignalRepository,
      autoRepairThreshold: 2,
      maxPreviousStates: 15,
      enableKeyStoreGuard: true,
      onSessionRepair: (info) => emitEvent("signal.repair", info)
    })(auth, logger, pnToLIDFunc);
    return activeSignalRepo;
  };

  let waVersion;
  try {
    const latest = await fetchLatestBaileysVersion();
    if (latest?.version) waVersion = latest.version;
  } catch {
    waVersion = undefined;
  }

  const browserCfg = Array.isArray(params.browser) && params.browser.length === 3
    ? params.browser
    : Browsers.ubuntu("Chrome");

  const socketConfig = {
    auth: {
      creds: state.creds,
      keys: resilientKeys
    },
    makeSignalRepository: signalRepoFactory,
    printQRInTerminal: Boolean(params.printQRInTerminal),
    browser: browserCfg,
    syncFullHistory: false,
    markOnlineOnConnect: true,
    generateHighQualityLinkPreview: true,
    enableAutoSessionRecreation: true,
    enableRecentMessageCache: true,
    retryRequestDelayMs: 250,
    maxMsgRetryCount: 5,
    getMessage: async (key) => messageStore.get(key?.id) || undefined,
    logger: silentLogger
  };
  if (waVersion) socketConfig.version = waVersion;

  sock = makeWASocket(socketConfig);

  sock.ev.on("creds.update", async () => {
    if (saveCredsFn) await saveCredsFn();
    emitEvent("creds.update", { saved: true });
  });

  sock.ev.on("connection.update", (update) => {
    const lastErr = update?.lastDisconnect?.error;
    const statusCode = lastErr?.output?.statusCode || lastErr?.statusCode || null;
    const errorMessage = lastErr?.message || null;

    if (update.connection === "open") {
      reconnectAttempt = 0;
    }

    emitEvent("connection.update", {
      connection: update.connection || null,
      qr: update.qr || null,
      registered: Boolean(state?.creds?.registered),
      me: sock?.user || state?.creds?.me || null,
      statusCode,
      error: errorMessage
    });

    if (!shuttingDown && update.connection === "close" && statusCode !== DisconnectReason.loggedOut) {
      reconnectAttempt += 1;
      const delayMs = Math.min(30000, 2500 * Math.pow(1.5, Math.min(reconnectAttempt - 1, 5)));
      reconnectTimer = setTimeout(() => {
        initSocket(currentOptions).catch((err) => {
          emitEvent("connection.update", { connection: "close", error: err.message });
        });
      }, delayMs);
    }
  });

  sock.ev.on("messages.upsert", (upsert) => {
    if (Array.isArray(upsert?.messages)) {
      for (const m of upsert.messages) rememberMessage(m);
    }
    emitEvent("messages.upsert", upsert);
  });

  sock.ev.on("messages.update", (updates) => {
    emitEvent("messages.update", updates);
  });

  sock.ev.on("group-participants.update", (ev) => {
    emitEvent("group_participants_update", ev);
  });

  return {
    status: "initialized",
    authFolder: currentAuthFolder,
    registered: Boolean(state?.creds?.registered),
    version: waVersion || null,
    signalEngine: "signal-wwr"
  };
}

function requireSocket() {
  if (!sock) throw new Error("WhatsApp socket is not initialized");
  return sock;
}

function requireSignalRepo() {
  if (!activeSignalRepo) throw new Error("Signal repository is not initialized");
  return activeSignalRepo;
}

function translateRichSubmessages(submessages = []) {
  return submessages.map((s) => {
    if (s.messageType === 2) {
      return { text: s.messageText || "", inlineEntities: s.inlineEntities };
    }
    if (s.messageType === 5 && s.codeMetadata) {
      return {
        language: s.codeMetadata.codeLanguage || "javascript",
        code: s.codeMetadata.codeBlocks || []
      };
    }
    if (s.messageType === 4 && s.tableMetadata) {
      return {
        title: s.tableMetadata.title || "",
        table: s.tableMetadata.rows || []
      };
    }
    if (s.messageType === 3 && s.imageUrl) {
      return { inlineImage: s.imageUrl };
    }
    if (s.messageType === 1 && Array.isArray(s.imageUrls) && s.imageUrls.length > 0) {
      return { inlineImage: s.imageUrls[0] };
    }
    return s;
  });
}

function prepareOutgoingPayload(rawContent) {
  if (!rawContent || typeof rawContent !== "object") return rawContent;
  const content = hydrateProtoBuffers(rawContent);

  if (content.rawProto === true || content.raw === true) {
    return content;
  }

  // Convert Ruby AIRich payload into baileys-rec native richResponse while preserving contextInfo
  const richMsg = content.botForwardedMessage?.message?.richResponseMessage;
  if (richMsg) {
    const out = {
      richResponse: translateRichSubmessages(richMsg.submessages || [])
    };
    if (richMsg.contextInfo && Object.keys(richMsg.contextInfo).length > 0) {
      out.contextInfo = richMsg.contextInfo;
    }
    return out;
  }

  // Convert Ruby Carousel / Button payload into baileys-rec native high-level structure
  // while preserving contextInfo, collection/shop metadata, thumbnails, and audio footers.
  const interactive = content.viewOnceMessage?.message?.interactiveMessage;
  if (interactive?.carouselMessage) {
    const cards = (interactive.carouselMessage.cards || []).map((card) => {
      const hdr = card.header || {};
      const out = {
        title: hdr.title || "",
        subtitle: hdr.subtitle || "",
        text: card.body?.text || "",
        footer: card.footer?.text,
        nativeFlow: card.nativeFlowMessage?.buttons || []
      };
      if (card.jpegThumbnail) out.thumbnail = card.jpegThumbnail;
      if (hdr.image || hdr.imageMessage) {
        out.image = hdr.image || hdr.imageMessage;
      } else if (hdr.video || hdr.videoMessage) {
        out.video = hdr.video || hdr.videoMessage;
      } else if (hdr.document || hdr.documentMessage) {
        out.document = hdr.document || hdr.documentMessage;
      } else if (!hdr.product && !hdr.productMessage) {
        // WhatsApp Carousel cards require a media header (hasMediaAttachment: true)
        out.image = DEFAULT_CARD_PNG;
      }
      return out;
    });
    const out = {
      title: interactive.header?.title || "",
      subtitle: interactive.header?.subtitle || "",
      text: interactive.body?.text || "",
      footer: interactive.footer?.text,
      cards
    };
    if (interactive.contextInfo) out.contextInfo = interactive.contextInfo;
    return out;
  }

  if (interactive?.nativeFlowMessage) {
    const hdr = interactive.header || {};
    const out = {
      title: hdr.title || "",
      subtitle: hdr.subtitle || "",
      text: interactive.body?.text || "",
      footer: interactive.footer?.text,
      nativeFlow: interactive.nativeFlowMessage.buttons || []
    };
    if (hdr.image || hdr.imageMessage) out.image = hdr.image || hdr.imageMessage;
    if (hdr.video || hdr.videoMessage) out.video = hdr.video || hdr.videoMessage;
    if (hdr.document || hdr.documentMessage) out.document = hdr.document || hdr.documentMessage;
    if (interactive.jpegThumbnail) out.thumbnail = interactive.jpegThumbnail;
    if (interactive.contextInfo) out.contextInfo = interactive.contextInfo;
    if (interactive.collectionMessage?.bizJid) {
      out.bizJid = interactive.collectionMessage.bizJid;
      out.id = interactive.collectionMessage.id;
    }
    if (interactive.shopStorefrontMessage?.surface) {
      out.shopSurface = interactive.shopStorefrontMessage.surface;
      out.id = interactive.shopStorefrontMessage.id;
    }
    return out;
  }

  if (content.raw === undefined && content.buttonsMessage) {
    return { ...content, raw: true };
  }

  return content;
}

async function sendRawProto(jid, protoPayload, rawOptions = {}) {
  const s = requireSocket();
  const hydratedProto = hydrateProtoBuffers(protoPayload || {});
  const opts = hydrateProtoBuffers(rawOptions || {});
  const userJid = s.user?.id || s.authState?.creds?.me?.id || "";
  const messageObj = proto.Message.fromObject(hydratedProto);

  const fullMsg = generateWAMessageFromContent(jid, messageObj, {
    userJid,
    quoted: opts.quoted,
    ephemeralExpiration: opts.ephemeralExpiration,
    messageId: opts.messageId || generateMessageIDV2(userJid),
    timestamp: opts.timestamp ? new Date(opts.timestamp) : undefined
  });

  await s.relayMessage(jid, fullMsg.message, {
    messageId: fullMsg.key.id,
    additionalAttributes: opts.additionalAttributes,
    additionalNodes: opts.additionalNodes,
    participant: opts.participant,
    statusJidList: opts.statusJidList,
    useCachedGroupMetadata: opts.useCachedGroupMetadata
  });

  rememberMessage(fullMsg);
  return fullMsg;
}

const handlers = {
  init: (p) => initSocket(p),
  sendMessage: async (p) => {
    const payload = prepareOutgoingPayload(p.content);
    const opts = hydrateProtoBuffers(p.options || {});

    if (payload && typeof payload === "object" && (payload.rawProto === true || payload.proto)) {
      const targetProto = payload.proto ? payload.proto : { ...payload };
      delete targetProto.rawProto;
      delete targetProto.raw;
      return sendRawProto(p.jid, targetProto, opts);
    }

    const res = await requireSocket().sendMessage(p.jid, payload, opts);
    rememberMessage(res);
    return res;
  },
  sendProto: async (p) => {
    return sendRawProto(p.jid, p.proto || p.message || p.content, p.options);
  },
  relayMessage: async (p) => {
    const s = requireSocket();
    const hydratedMsg = hydrateProtoBuffers(p.message || p.proto || p.content || {});
    const opts = hydrateProtoBuffers(p.options || {});
    const messageObj = proto.Message.fromObject(hydratedMsg);
    const msgId = await s.relayMessage(p.jid, messageObj, opts);
    return { key: { remoteJid: p.jid, id: msgId, fromMe: true }, messageId: msgId };
  },
  encodeProto: async (p) => {
    const hydrated = hydrateProtoBuffers(p.proto || p.message || {});
    const msgObj = proto.Message.fromObject(hydrated);
    const bytes = proto.Message.encode(msgObj).finish();
    return { base64: Buffer.from(bytes).toString("base64"), byteLength: bytes.length };
  },
  decodeProto: async (p) => {
    const buf = Buffer.from(String(p.base64 || ""), "base64");
    const decoded = proto.Message.decode(buf);
    const obj = proto.Message.toObject(decoded, { longs: Number, enums: String, bytes: Buffer, defaults: false });
    return serializeProtoBuffers(obj);
  },
  sendInteractive: async (p) => {
    const message = buildInteractiveMessage(hydrateProtoBuffers(p.content));
    const res = await requireSocket().sendMessage(p.jid, message, hydrateProtoBuffers(p.options || {}));
    rememberMessage(res);
    return res;
  },
  sendCloudApi: async (p) => {
    const res = await requireSocket().sendMessage(p.jid, fromCloudApiMessage(p.payload), hydrateProtoBuffers(p.options || {}));
    rememberMessage(res);
    return res;
  },
  requestPairingCode: async (p) => {
    const cleanPhone = String(p.phoneNumber || "").replace(/[^0-9]/g, "");
    const code = await requireSocket().requestPairingCode(cleanPhone, p.customCode || undefined);
    return { phoneNumber: cleanPhone, code };
  },
  sendPresenceUpdate: async (p) => requireSocket().sendPresenceUpdate(p.type, p.jid),
  onWhatsApp: async (p) => requireSocket().onWhatsApp(...(p.phoneNumbers || [])),
  groupCreate: async (p) => requireSocket().groupCreate(p.subject, p.participants || []),
  groupMetadata: async (p) => requireSocket().groupMetadata(p.jid),
  groupParticipantsUpdate: async (p) => requireSocket().groupParticipantsUpdate(p.jid, p.participants || [], p.action),
  newsletterFollow: async (p) => NewsletterHelper.follow(requireSocket(), p.jid),
  newsletterUnfollow: async (p) => NewsletterHelper.unfollow(requireSocket(), p.jid),
  newsletterMute: async (p) => NewsletterHelper.mute(requireSocket(), p.jid),
  newsletterUnmute: async (p) => NewsletterHelper.unmute(requireSocket(), p.jid),
  newsletterMetadata: async (p) => NewsletterHelper.getMetadata(requireSocket(), p.jid),
  query: async (p) => requireSocket().query(p.node),
  signalHealth: async () => (activeSignalRepo ? activeSignalRepo.getHealth() : { healthy: false, engine: "signal-wwr", reason: "not_initialized" }),
  validateSession: async (p) => requireSignalRepo().validateSession(p.jid),
  repairSession: async (p) => requireSignalRepo().repairSession(p.jid),
  deleteSession: async (p) => {
    const jids = Array.isArray(p.jids) ? p.jids : [p.jid].filter(Boolean);
    await requireSignalRepo().deleteSession(jids);
    return { deleted: true, jids };
  },
  migrateSession: async (p) => requireSignalRepo().migrateSession(p.fromJid, p.toJid),
  logout: async () => requireSocket().logout(),
  shutdown: async () => {
    shuttingDown = true;
    if (reconnectTimer) clearTimeout(reconnectTimer);
    if (sock) await sock.end(undefined);
    setTimeout(() => process.exit(0), 50);
    return { shutdown: true };
  }
};

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", async (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;

  let req;
  try {
    req = JSON.parse(trimmed);
  } catch {
    return;
  }

  const { id, method, params } = req;
  try {
    const fn = handlers[method];
    if (!fn) throw new Error(`Unknown RPC method: ${method}`);
    const result = await fn(params || {});
    sendFrame({ id, result });
  } catch (err) {
    sendFrame({
      id,
      error: {
        message: err?.message || String(err),
        code: err?.output?.statusCode || err?.statusCode || 500
      }
    });
  }
});
