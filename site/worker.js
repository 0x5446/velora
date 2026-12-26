import { DurableObject } from "cloudflare:workers";

const ALLOWED_ORIGINS = new Set([
  "https://velora.novabox.ai",
  "http://localhost:8787",
  "http://127.0.0.1:8787",
]);

const PRO_INTERESTS = new Set([
  "meeting_notes",
  "personal_lora",
  "repo_context",
  "ios_sync",
  "voice_agent",
]);

const ENTERPRISE_INTERESTS = new Set([
  "mdm_deploy",
  "offline_mirror",
  "team_glossary",
  "compliance_pack",
  "domain_finetune",
]);

const TEAM_SIZES = new Set(["", "2-10", "11-50", "51-200", "200+"]);
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/;
const MAX_BODY_BYTES = 4096;
const RATE_WINDOW_MS = 10 * 60 * 1000;
const RATE_MAX_HITS = 8;
const RATE_MAX_KEYS = 5000;

function jsonResponse(payload, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
      "Cache-Control": "no-store",
      ...extraHeaders,
    },
  });
}

function isPlainObject(value) {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

async function readTextWithByteLimit(request, maxBytes) {
  const headerLen = request.headers.get("Content-Length");
  if (headerLen !== null) {
    const parsedLen = Number(headerLen);
    if (!Number.isFinite(parsedLen) || parsedLen < 0) {
      return { ok: false, status: 400, error: "invalid_content_length" };
    }
    if (parsedLen > maxBytes) {
      return { ok: false, status: 413, error: "payload_too_large" };
    }
  }
  if (!request.body) {
    return { ok: true, text: "" };
  }

  const reader = request.body.getReader();
  const chunks = [];
  let totalBytes = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value) {
        totalBytes += value.byteLength;
        if (totalBytes > maxBytes) {
          await reader.cancel();
          return { ok: false, status: 413, error: "payload_too_large" };
        }
        chunks.push(value);
      }
    }
  } finally {
    reader.releaseLock();
  }

  const merged = new Uint8Array(totalBytes);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { ok: true, text: new TextDecoder().decode(merged) };
}

async function sha256Bytes(text) {
  const data = new TextEncoder().encode(text);
  const digest = await crypto.subtle.digest("SHA-256", data);
  return new Uint8Array(digest);
}

async function timingSafeTokenEqual(provided, expected) {
  if (!provided || !expected) return false;
  const [a, b] = await Promise.all([sha256Bytes(provided), sha256Bytes(expected)]);
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

async function hashRateKey(salt, ip) {
  const bytes = await sha256Bytes(`${salt}:${ip || "unknown"}`);
  let hex = "";
  for (let i = 0; i < 8; i += 1) {
    hex += bytes[i].toString(16).padStart(2, "0");
  }
  return hex;
}

export class WaitlistStore extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.rateMap = new Map();
    this.rateSalt = null;
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS waitlist (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        kind TEXT NOT NULL,
        email TEXT NOT NULL,
        email_norm TEXT NOT NULL,
        interests TEXT NOT NULL DEFAULT '[]',
        team_size TEXT NOT NULL DEFAULT '',
        note TEXT NOT NULL DEFAULT '',
        lang TEXT NOT NULL DEFAULT 'en',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        UNIQUE(kind, email_norm)
      );
    `);
  }

  _checkRateLimit(key) {
    const now = Date.now();
    const cutoff = now - RATE_WINDOW_MS;
    const prev = (this.rateMap.get(key) || []).filter((ts) => ts > cutoff);
    if (prev.length >= RATE_MAX_HITS) {
      this.rateMap.delete(key);
      this.rateMap.set(key, prev);
      return false;
    }
    prev.push(now);
    this.rateMap.delete(key);
    this.rateMap.set(key, prev);

    if (this.rateMap.size > RATE_MAX_KEYS) {
      for (const [k, v] of this.rateMap.entries()) {
        if (!v.length || v[v.length - 1] <= cutoff) {
          this.rateMap.delete(k);
        }
      }
      while (this.rateMap.size > RATE_MAX_KEYS) {
        const oldestKey = this.rateMap.keys().next().value;
        if (oldestKey === undefined) break;
        this.rateMap.delete(oldestKey);
      }
    }
    return true;
  }

  _computeStats() {
    const votes = {};
    for (const k of PRO_INTERESTS) votes[k] = 0;
    const enterpriseVotes = {};
    for (const k of ENTERPRISE_INTERESTS) enterpriseVotes[k] = 0;

    let proCount = 0;
    let enterpriseCount = 0;

    const rows = this.ctx.storage.sql
      .exec("SELECT kind, interests FROM waitlist")
      .toArray();
    for (const row of rows) {
      let list = [];
      try {
        list = JSON.parse(row.interests || "[]");
      } catch (_) {
        list = [];
      }
      if (row.kind === "pro") {
        proCount += 1;
        for (const item of list) {
          if (Object.prototype.hasOwnProperty.call(votes, item)) {
            votes[item] += 1;
          }
        }
      } else if (row.kind === "enterprise") {
        enterpriseCount += 1;
        for (const item of list) {
          if (Object.prototype.hasOwnProperty.call(enterpriseVotes, item)) {
            enterpriseVotes[item] += 1;
          }
        }
      }
    }

    return {
      pro_count: proCount,
      enterprise_count: enterpriseCount,
      votes,
      enterprise_votes: enterpriseVotes,
    };
  }

  async fetch(request) {
    const url = new URL(request.url);

    if (request.method === "GET" && url.pathname === "/stats") {
      return jsonResponse(
        { ok: true, ...this._computeStats() },
        200,
        { "Cache-Control": "public, max-age=30" }
      );
    }

    if (request.method === "POST" && url.pathname === "/submit") {
      if (!this.rateSalt) {
        this.rateSalt = crypto.randomUUID();
      }
      const clientIp = request.headers.get("X-Velora-Client-IP") || "";
      const rateKey = await hashRateKey(this.rateSalt, clientIp);
      if (!this._checkRateLimit(rateKey)) {
        return jsonResponse({ ok: false, error: "rate_limited" }, 429);
      }

      let body;
      try {
        body = await request.json();
      } catch (_) {
        return jsonResponse({ ok: false, error: "invalid_json" }, 400);
      }
      if (!isPlainObject(body)) {
        return jsonResponse({ ok: false, error: "invalid_json" }, 400);
      }

      if (body.kind !== "pro" && body.kind !== "enterprise") {
        return jsonResponse({ ok: false, error: "invalid_kind" }, 400);
      }
      const kind = body.kind;
      const email = String(body.email || "").trim();
      const emailNorm = email.toLowerCase();
      if (email.length < 5 || email.length > 200 || !EMAIL_RE.test(email)) {
        return jsonResponse({ ok: false, error: "invalid_email" }, 400);
      }

      const allowed = kind === "enterprise" ? ENTERPRISE_INTERESTS : PRO_INTERESTS;
      const rawInterests = Array.isArray(body.interests) ? body.interests : [];
      const interests = [...new Set(rawInterests.map(String).filter((x) => allowed.has(x)))];
      if (kind === "pro" && interests.length === 0) {
        return jsonResponse({ ok: false, error: "select_interest" }, 400);
      }

      const teamSize = TEAM_SIZES.has(String(body.team_size || "")) ? String(body.team_size || "") : "";
      const note = String(body.note || "").trim().slice(0, 600);
      const lang = body.lang === "zh" ? "zh" : "en";
      const nowIso = new Date().toISOString();

      const existing = this.ctx.storage.sql
        .exec("SELECT id FROM waitlist WHERE kind = ? AND email_norm = ?", kind, emailNorm)
        .toArray();
      const updated = existing.length > 0;

      this.ctx.storage.sql.exec(
        `INSERT INTO waitlist (kind, email, email_norm, interests, team_size, note, lang, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(kind, email_norm) DO UPDATE SET
           email = excluded.email,
           interests = excluded.interests,
           team_size = excluded.team_size,
           note = excluded.note,
           lang = excluded.lang,
           updated_at = excluded.updated_at`,
        kind,
        email,
        emailNorm,
        JSON.stringify(interests),
        teamSize,
        note,
        lang,
        nowIso,
        nowIso
      );

      return jsonResponse({ ok: true, updated, stats: this._computeStats() }, 200);
    }

    if (request.method === "GET" && url.pathname === "/export") {
      const rows = this.ctx.storage.sql
        .exec(
          "SELECT id, kind, email, interests, team_size, note, lang, created_at, updated_at FROM waitlist ORDER BY created_at DESC"
        )
        .toArray()
        .map((r) => ({
          ...r,
          interests: (() => {
            try {
              return JSON.parse(r.interests || "[]");
            } catch (_) {
              return [];
            }
          })(),
        }));
      return jsonResponse({ ok: true, count: rows.length, rows }, 200);
    }

    if (request.method === "DELETE" && url.pathname === "/export") {
      const kind = url.searchParams.get("kind") || "";
      const emailNorm = (url.searchParams.get("email") || "").trim().toLowerCase();
      if (!emailNorm || (kind !== "pro" && kind !== "enterprise")) {
        return jsonResponse({ ok: false, error: "invalid_delete_params" }, 400);
      }
      this.ctx.storage.sql.exec(
        "DELETE FROM waitlist WHERE kind = ? AND email_norm = ?",
        kind,
        emailNorm
      );
      return jsonResponse({ ok: true, deleted: { kind, email: emailNorm }, stats: this._computeStats() }, 200);
    }

    return jsonResponse({ ok: false, error: "not_found" }, 404);
  }
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (!url.pathname.startsWith("/api/")) {
      return env.ASSETS.fetch(request);
    }

    const stub = env.WAITLIST_STORE.get(env.WAITLIST_STORE.idFromName("global"));

    if (request.method === "GET" && url.pathname === "/api/waitlist/stats") {
      return stub.fetch("https://waitlist.internal/stats");
    }

    if (request.method === "POST" && url.pathname === "/api/waitlist") {
      const origin = request.headers.get("Origin") || "";
      if (!ALLOWED_ORIGINS.has(origin)) {
        return jsonResponse({ ok: false, error: "forbidden_origin" }, 403);
      }
      const readRes = await readTextWithByteLimit(request, MAX_BODY_BYTES);
      if (!readRes.ok) {
        return jsonResponse({ ok: false, error: readRes.error }, readRes.status);
      }
      let parsed;
      try {
        parsed = JSON.parse(readRes.text);
      } catch (_) {
        return jsonResponse({ ok: false, error: "invalid_json" }, 400);
      }
      if (!isPlainObject(parsed)) {
        return jsonResponse({ ok: false, error: "invalid_json" }, 400);
      }
      // Silent anti-bot honeypot
      if (String(parsed.website || "").trim() !== "") {
        return jsonResponse({ ok: true, updated: false }, 200);
      }

      const clientIp = request.headers.get("CF-Connecting-IP") || "";
      return stub.fetch("https://waitlist.internal/submit", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Velora-Client-IP": clientIp,
        },
        body: readRes.text,
      });
    }

    if ((request.method === "GET" || request.method === "DELETE") && url.pathname === "/api/waitlist/export") {
      const expected = env.WAITLIST_ADMIN_TOKEN || "";
      if (!expected) {
        return jsonResponse({ ok: false, error: "not_found" }, 404);
      }
      const auth = request.headers.get("Authorization") || "";
      const provided = auth.startsWith("Bearer ") ? auth.slice(7).trim() : "";
      const valid = await timingSafeTokenEqual(provided, expected);
      if (!valid) {
        return jsonResponse({ ok: false, error: "unauthorized" }, 401);
      }
      return stub.fetch(`https://waitlist.internal/export${url.search}`, {
        method: request.method,
      });
    }

    return jsonResponse({ ok: false, error: "not_found" }, 404);
  },
};
