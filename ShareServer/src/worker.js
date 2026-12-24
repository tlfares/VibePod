// VibePod shared playlists: the page anyone can open, the API the app
// talks to, and the 30-second previews and store links for each song.

const GITHUB = "https://github.com/tlfares/VibePod";
const TESTFLIGHT = "https://testflight.apple.com/join/V6ZZX137";

const LIMITS = {
  tracks: 2000,
  payloadBytes: 1_000_000,
  coverBytes: 700_000,
  trackCoverBytes: 200_000,
  createsPerHour: 30,
};

export default {
  async fetch(request, env, ctx) {
    try {
      return await route(request, env, ctx);
    } catch (error) {
      console.error(error && error.stack ? error.stack : error);
      return json({ error: "server" }, 500);
    }
  },
};

async function route(request, env, ctx) {
  const url = new URL(request.url);
  const path = url.pathname.replace(/\/+$/, "") || "/";
  const method = request.method;
  canonicalOrigin = env.CANONICAL_ORIGIN || "";

  // The pages moved to a shorter address; links already sent follow them
  // there, and the API keeps answering older builds of the app here.
  if (canonicalOrigin && url.origin !== canonicalOrigin && (method === "GET" || method === "HEAD")
    && (path === "/" || path.startsWith("/p/") || path.startsWith("/go/"))) {
    return Response.redirect(canonicalOrigin + url.pathname + url.search, 301);
  }

  if (method === "OPTIONS") return new Response(null, { status: 204, headers: cors() });

  if (path === "/") return html(landingPage(lang(request)), 200);

  // Proves to Discord that this domain is ours (a pages.dev address has no DNS of its own).
  if (path === "/.well-known/discord") {
    return new Response("dh=c24903a447b370e7c589bb39c5419a4dec279c74", { headers: { "content-type": "text/plain; charset=utf-8" } });
  }

  let m;
  if ((m = path.match(/^\/p\/([A-Za-z0-9-]{3,40})$/)) && (method === "GET" || method === "HEAD")) {
    return sharePage(request, env, ctx, m[1]);
  }
  if ((m = path.match(/^\/c\/([A-Za-z0-9-]{3,40})(?:\.jpg)?$/)) && method === "GET") {
    return coverImage(env, m[1]);
  }
  if ((m = path.match(/^\/t\/([0-9a-f]{64})\.jpg$/)) && method === "GET") return trackCover(env, m[1]);
  if ((m = path.match(/^\/go\/(spotify|apple|deezer|tidal|youtube|bandcamp)$/)) && method === "GET") {
    return goToPlatform(request, env, m[1], url.searchParams);
  }
  if (path === "/api/preview" && method === "GET") return preview(url.searchParams, request);
  if (path === "/api/links" && method === "GET") return links(env, url.searchParams);

  if (path === "/api/shares" && method === "POST") return createShare(request, env);
  if ((m = path.match(/^\/api\/shares\/([A-Za-z0-9-]{3,40})$/))) {
    const slug = m[1];
    if (method === "GET") return getShare(request, env, slug);
    if (method === "PUT") return updateShare(request, env, slug);
    if (method === "PATCH") return renameShare(request, env, slug);
    if (method === "DELETE") return deleteShare(request, env, slug);
  }
  if ((m = path.match(/^\/api\/shares\/([A-Za-z0-9-]{3,40})\/owner$/)) && method === "GET") {
    return ownerInfo(request, env, m[1]);
  }
  if ((m = path.match(/^\/api\/shares\/([A-Za-z0-9-]{3,40})\/covers\/([0-9a-f]{64})$/)) && method === "PUT") {
    return putTrackCover(request, env, m[1], m[2]);
  }
  if ((m = path.match(/^\/api\/shares\/([A-Za-z0-9-]{3,40})\/byline$/)) && method === "PUT") {
    return setByline(request, env, m[1]);
  }
  if ((m = path.match(/^\/api\/slugs\/([A-Za-z0-9-]{1,60})$/)) && method === "GET") {
    const slug = m[1].toLowerCase();
    return json({ available: isValidCustomSlug(slug) && !(await slugTaken(env, slug)), valid: isValidCustomSlug(slug) });
  }

  // On Pages the icons come through the assets binding (a Worker serves
  // them before it runs).
  if (env.ASSETS && (method === "GET" || method === "HEAD")) {
    const asset = await env.ASSETS.fetch(request);
    if (asset.status !== 404) return asset;
  }
  return html(notFoundPage(lang(request)), 404);
}

// MARK: - API

async function createShare(request, env) {
  const token = bearer(request);
  if (!token || token.length < 32) return json({ error: "unauthorized" }, 401);
  const body = await readJSON(request);
  if (!body) return json({ error: "invalid" }, 400);
  const payload = sanitizePayload(body.payload);
  if (!payload) return json({ error: "invalid" }, 400);
  const cover = decodeCover(body.cover);
  if (cover === false) return json({ error: "cover" }, 413);

  const ipHash = await sha256(`${request.headers.get("cf-connecting-ip") || ""}|vibepod`);
  const hourAgo = Date.now() - 3_600_000;
  const recent = await env.DB.prepare("SELECT COUNT(*) AS n FROM shares WHERE ip_hash = ? AND created_at > ?").bind(ipHash, hourAgo).first();
  if (recent && recent.n >= LIMITS.createsPerHour) return json({ error: "rate" }, 429);

  let slug = null;
  if (typeof body.slug === "string" && body.slug) {
    slug = body.slug.toLowerCase();
    if (!isValidCustomSlug(slug)) return json({ error: "slug" }, 400);
    if (await slugTaken(env, slug)) return json({ error: "taken" }, 409);
  } else {
    for (let attempt = 0; attempt < 5 && !slug; attempt++) {
      const candidate = randomSlug(8);
      if (!(await slugTaken(env, candidate))) slug = candidate;
    }
    if (!slug) return json({ error: "server" }, 500);
  }

  const now = Date.now();
  await env.DB.prepare(
    "INSERT INTO shares (slug, owner_hash, payload, cover, cover_version, views, created_at, updated_at, ip_hash) VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?)"
  ).bind(slug, await sha256(token), JSON.stringify(payload), cover || null, cover ? now : 0, now, now, ipHash).run();
  const missingCovers = await syncTrackCovers(env, await sha256(token), payload);
  return json({ ...shareResponse(request, slug, payload, now, cover ? now : 0), missingCovers }, 201);
}

async function updateShare(request, env, slug) {
  const row = await ownedRow(request, env, slug);
  if (row instanceof Response) return row;
  const body = await readJSON(request);
  if (!body) return json({ error: "invalid" }, 400);
  const payload = sanitizePayload(body.payload);
  if (!payload) return json({ error: "invalid" }, 400);
  const now = Date.now();
  if ("cover" in body) {
    const cover = body.cover === null ? null : decodeCover(body.cover);
    if (cover === false) return json({ error: "cover" }, 413);
    await env.DB.prepare("UPDATE shares SET payload = ?, cover = ?, cover_version = ?, updated_at = ? WHERE slug = ?")
      .bind(JSON.stringify(payload), cover, cover ? now : 0, now, row.slug).run();
  } else {
    await env.DB.prepare("UPDATE shares SET payload = ?, updated_at = ? WHERE slug = ?").bind(JSON.stringify(payload), now, row.slug).run();
  }
  const fresh = await env.DB.prepare("SELECT cover_version FROM shares WHERE slug = ?").bind(row.slug).first();
  const missingCovers = await syncTrackCovers(env, row.owner_hash, payload);
  return json({ ...shareResponse(request, row.slug, payload, now, fresh ? fresh.cover_version : 0), missingCovers });
}

async function renameShare(request, env, slug) {
  const row = await ownedRow(request, env, slug);
  if (row instanceof Response) return row;
  const body = await readJSON(request);
  const next = typeof body?.slug === "string" ? body.slug.toLowerCase() : "";
  if (!isValidCustomSlug(next)) return json({ error: "slug" }, 400);
  if (next === row.slug) return json({ slug: next, url: shareURL(request, next) });
  // Taking back one of its own former names is fine.
  const alias = await env.DB.prepare("SELECT slug FROM aliases WHERE old_slug = ?").bind(next).first();
  const ownAlias = alias && alias.slug === row.slug;
  if (!ownAlias && (await slugTaken(env, next))) return json({ error: "taken" }, 409);
  await env.DB.batch([
    env.DB.prepare("DELETE FROM aliases WHERE old_slug = ?").bind(next),
    env.DB.prepare("UPDATE shares SET slug = ?, updated_at = ? WHERE slug = ?").bind(next, Date.now(), row.slug),
    env.DB.prepare("UPDATE aliases SET slug = ? WHERE slug = ?").bind(next, row.slug),
    env.DB.prepare("INSERT OR REPLACE INTO aliases (old_slug, slug) VALUES (?, ?)").bind(row.slug, next),
  ]);
  return json({ slug: next, url: shareURL(request, next) });
}

// The "Shared by" name alone: a page that keeps a version keeps its songs.
async function setByline(request, env, slug) {
  const row = await ownedRow(request, env, slug);
  if (row instanceof Response) return row;
  const body = await readJSON(request);
  if (typeof body?.owner !== "string") return json({ error: "invalid" }, 400);
  const share = await env.DB.prepare("SELECT payload FROM shares WHERE slug = ?").bind(row.slug).first();
  if (!share) return json({ error: "notFound" }, 404);
  const payload = JSON.parse(share.payload);
  const owner = body.owner.trim().slice(0, 60);
  if (owner) payload.owner = owner;
  else delete payload.owner;
  await env.DB.prepare("UPDATE shares SET payload = ? WHERE slug = ?").bind(JSON.stringify(payload), row.slug).run();
  return json({ owner });
}

async function deleteShare(request, env, slug) {
  const row = await ownedRow(request, env, slug);
  if (row instanceof Response) return row.status === 404 ? json({ deleted: true }) : row;
  await env.DB.batch([
    env.DB.prepare("DELETE FROM shares WHERE slug = ?").bind(row.slug),
    env.DB.prepare("DELETE FROM aliases WHERE slug = ?").bind(row.slug),
    env.DB.prepare("DELETE FROM track_covers WHERE owner_hash = ?").bind(row.owner_hash),
  ]);
  return json({ deleted: true });
}

// MARK: - Song covers sent by the app

// A song's cover is Spotify's unless its owner picked another: the app then
// sends the picture, named by its SHA-256 ("u:<hash>" in the payload).
function sentCovers(payload) {
  return new Set((payload.tracks || []).map((t) => t.c || "").filter((c) => c.startsWith("u:")).map((c) => c.slice(2)));
}

// Drops the pictures the page no longer shows; returns those still to send.
async function syncTrackCovers(env, ownerHash, payload) {
  const wanted = sentCovers(payload);
  const { results } = await env.DB.prepare("SELECT hash FROM track_covers WHERE owner_hash = ?").bind(ownerHash).all();
  const stale = results.filter((r) => !wanted.has(r.hash));
  if (stale.length) {
    await env.DB.batch(stale.map((r) => env.DB.prepare("DELETE FROM track_covers WHERE owner_hash = ? AND hash = ?").bind(ownerHash, r.hash)));
  }
  for (const r of results) wanted.delete(r.hash);
  return [...wanted];
}

async function putTrackCover(request, env, slug, hash) {
  const row = await ownedRow(request, env, slug);
  if (row instanceof Response) return row;
  if (Number(request.headers.get("content-length") || 0) > LIMITS.trackCoverBytes) return json({ error: "cover" }, 413);
  // Only what this page shows.
  const share = await env.DB.prepare("SELECT payload FROM shares WHERE slug = ?").bind(row.slug).first();
  if (!share || !sentCovers(JSON.parse(share.payload)).has(hash)) return json({ error: "invalid" }, 400);
  const data = await request.arrayBuffer();
  const bytes = new Uint8Array(data);
  if (bytes.length > LIMITS.trackCoverBytes) return json({ error: "cover" }, 413);
  if (bytes[0] !== 0xff || bytes[1] !== 0xd8) return json({ error: "invalid" }, 400);
  const digest = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", data)), (b) => b.toString(16).padStart(2, "0")).join("");
  if (digest !== hash) return json({ error: "invalid" }, 400);
  await env.DB.prepare("INSERT OR REPLACE INTO track_covers (owner_hash, hash, data) VALUES (?, ?, ?)").bind(row.owner_hash, hash, bytes).run();
  return json({ saved: true });
}

async function trackCover(env, hash) {
  const row = await env.DB.prepare("SELECT data FROM track_covers WHERE hash = ? LIMIT 1").bind(hash).first();
  if (!row) return new Response("Not found", { status: 404, headers: { "cache-control": "no-store" } });
  return new Response(new Uint8Array(row.data), {
    headers: { "content-type": "image/jpeg", "x-content-type-options": "nosniff", "cache-control": "public, max-age=604800", ...cors() },
  });
}

async function ownerInfo(request, env, slug) {
  const row = await ownedRow(request, env, slug);
  if (row instanceof Response) return row;
  return json({ slug: row.slug, url: shareURL(request, row.slug), views: row.views, createdAt: row.created_at, updatedAt: row.updated_at });
}

async function getShare(request, env, slug) {
  const row = await findShare(env, slug, "slug, payload, updated_at, cover_version");
  if (!row) return json({ error: "notFound" }, 404);
  return json(shareResponse(request, row.slug, JSON.parse(row.payload), row.updated_at, row.cover_version), 200, { "cache-control": "no-store" });
}

function shareResponse(request, slug, payload, updatedAt, coverVersion) {
  const origin = new URL(request.url).origin;
  return {
    slug,
    url: shareURL(request, slug),
    coverURL: coverVersion ? `${origin}/c/${slug}.jpg?v=${coverVersion}` : null,
    updatedAt,
    playlist: payload,
  };
}

async function ownedRow(request, env, slug) {
  const token = bearer(request);
  if (!token) return json({ error: "unauthorized" }, 401);
  const row = await findShare(env, slug, "slug, owner_hash, views, created_at, updated_at");
  if (!row) return json({ error: "notFound" }, 404);
  if (row.owner_hash !== (await sha256(token))) return json({ error: "forbidden" }, 403);
  return row;
}

async function findShare(env, slug, columns) {
  const key = slug.toLowerCase();
  let row = await env.DB.prepare(`SELECT ${columns} FROM shares WHERE slug = ?`).bind(key).first();
  if (row) return row;
  const alias = await env.DB.prepare("SELECT slug FROM aliases WHERE old_slug = ?").bind(key).first();
  if (!alias) return null;
  return env.DB.prepare(`SELECT ${columns} FROM shares WHERE slug = ?`).bind(alias.slug).first();
}

async function slugTaken(env, slug) {
  const a = await env.DB.prepare("SELECT 1 FROM shares WHERE slug = ?").bind(slug).first();
  if (a) return true;
  const b = await env.DB.prepare("SELECT 1 FROM aliases WHERE old_slug = ?").bind(slug).first();
  return !!b;
}

const RESERVED = new Set(["api", "admin", "app", "www", "vibepod", "share", "shared", "help", "about", "new", "edit"]);

function isValidCustomSlug(slug) {
  return /^[a-z0-9](?:[a-z0-9-]{1,38}[a-z0-9])$/.test(slug) && !slug.includes("--") && !RESERVED.has(slug);
}

function randomSlug(length) {
  const alphabet = "abcdefghijkmnpqrstuvwxyz23456789";
  const bytes = crypto.getRandomValues(new Uint8Array(length));
  return Array.from(bytes, (b) => alphabet[b % alphabet.length]).join("");
}

// Only the fields the page shows, trimmed to sane sizes.
function sanitizePayload(input) {
  if (!input || typeof input !== "object" || !Array.isArray(input.tracks)) return null;
  if (input.tracks.length > LIMITS.tracks) return null;
  const text = (value, max) => (typeof value === "string" ? value.trim().slice(0, max) : "");
  const tracks = input.tracks.map((track) => {
    if (!track || typeof track !== "object") return null;
    const out = { t: text(track.t, 300), a: text(track.a, 300) };
    if (!out.t) return null;
    const album = text(track.al, 300);
    if (album) out.al = album;
    if (Number.isFinite(track.d) && track.d > 0) out.d = Math.round(Math.min(track.d, 86_400_000));
    if (typeof track.s === "string" && /^[A-Za-z0-9]{22}$/.test(track.s)) out.s = track.s;
    const spotifyArtist = text(track.sa, 300);
    if (out.s && spotifyArtist) out.sa = spotifyArtist;
    if (typeof track.ap === "string" && /^[0-9]{1,15}$/.test(track.ap)) out.ap = track.ap;
    if (typeof track.c === "string" && /^https:\/\/i\.scdn\.co\/image\/[A-Za-z0-9]{20,64}$/.test(track.c)) out.c = track.c;
    else if (typeof track.c === "string" && /^u:[0-9a-f]{64}$/.test(track.c)) out.c = track.c;
    return out;
  }).filter(Boolean);
  const payload = {
    v: 1,
    name: text(input.name, 200) || "Playlist",
    description: text(input.description, 1000),
    owner: text(input.owner, 60),
    mode: input.mode === "live" ? "live" : "fixed",
    tracks,
  };
  // The playlist page's color in the app, so the web page matches it.
  if (typeof input.color === "string" && /^#[0-9a-fA-F]{6}$/.test(input.color)) payload.color = input.color.toLowerCase();
  if (JSON.stringify(payload).length > LIMITS.payloadBytes) return null;
  return payload;
}

function decodeCover(value) {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string") return false;
  try {
    const binary = atob(value);
    if (binary.length > LIMITS.coverBytes) return false;
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    // JPEG only.
    if (bytes[0] !== 0xff || bytes[1] !== 0xd8) return false;
    return bytes;
  } catch {
    return false;
  }
}

async function coverImage(env, slug) {
  const row = await findShare(env, slug, "cover");
  if (!row || !row.cover) return new Response("Not found", { status: 404 });
  return new Response(new Uint8Array(row.cover), {
    headers: { "content-type": "image/jpeg", "cache-control": "public, max-age=86400", ...cors() },
  });
}

// MARK: - Previews and store links

async function preview(params, request) {
  const track = trackParams(params);
  if (!track) return new Response("Bad request", { status: 400 });
  // The Spotify version the owner checked in the app comes first: it is
  // the right song even when it's released under another name.
  if (track.spotify) {
    const spotify = await cachedJSON(`spotify-preview/${track.spotify}`, 86400, async () => {
      const response = await fetch(`https://open.spotify.com/embed/track/${track.spotify}`, {
        headers: { "user-agent": BROWSER_AGENT },
      });
      if (!response.ok) return null;
      const match = (await response.text()).match(/"audioPreview":\{"url":"(https:\/\/p\.scdn\.co\/[^"]+)"/);
      return { preview: match ? match[1] : null };
    });
    if (spotify && spotify.preview) return redirect(spotify.preview, "private, max-age=3600");
  }
  const deezer = await resolveDeezer(track);
  if (deezer) {
    const fresh = await cachedJSON(`deezer-track/${deezer.id}`, 600, async () => {
      const response = await fetch(`https://api.deezer.com/track/${deezer.id}`);
      if (!response.ok) return null;
      const data = await response.json();
      return data && data.preview ? { preview: data.preview } : null;
    });
    if (fresh && fresh.preview) return redirect(fresh.preview, "private, max-age=300");
  }
  return new Response("No preview", { status: 404, headers: { "cache-control": "public, max-age=3600" } });
}

async function goToPlatform(request, env, platform, params) {
  const track = trackParams(params);
  if (!track) return redirect("/", "no-store");
  const query = `${track.title} ${track.artist}`.trim();
  const q = encodeURIComponent(query);
  switch (platform) {
    case "spotify":
      return redirect(track.spotify ? `https://open.spotify.com/track/${track.spotify}` : `https://open.spotify.com/search/${q}`);
    case "deezer": {
      const deezer = await resolveDeezer(track);
      return redirect(deezer ? `https://www.deezer.com/track/${deezer.id}` : `https://www.deezer.com/search/${q}`);
    }
    case "apple":
      // The app finds the Apple Music ID; without one, a search.
      return redirect(track.apple ? `https://music.apple.com/${country(request)}/song/${track.apple}` : `https://music.apple.com/search?term=${q}`);
    case "tidal":
      return redirect(`https://tidal.com/search?q=${q}`);
    case "bandcamp": {
      const bandcamp = await resolveBandcamp(track);
      return redirect(bandcamp || `https://bandcamp.com/search?q=${q}&item_type=t`);
    }
    case "youtube": {
      const youtube = await resolveYouTube(track, env);
      return redirect(youtube ? `https://music.youtube.com/watch?v=${youtube}` : `https://music.youtube.com/search?q=${q}`);
    }
  }
  return redirect("/", "no-store");
}

// The song's own pages the server can find, for the page's menu.
async function links(env, params) {
  const track = trackParams(params);
  if (!track) return json({ error: "Missing title" }, 400);
  const [deezer, youtube, bandcamp] = await Promise.all([resolveDeezer(track), resolveYouTube(track, env), resolveBandcamp(track)]);
  return json({
    deezer: deezer ? `https://www.deezer.com/track/${deezer.id}` : null,
    youtube: youtube ? `https://music.youtube.com/watch?v=${youtube}` : null,
    bandcamp,
  }, 200, {
    "cache-control": "public, max-age=86400",
  });
}

// Bandcamp, rare for most songs: only the same title by the same artist
// counts, and the page offers it only then. A week in the cache.
async function resolveBandcamp(track) {
  const key = `bandcamp2/${normalize(track.title)}|${normalize(track.artist)}|${normalize(track.spotifyArtist)}|${normalize(track.album)}`;
  const found = await cachedJSON(key, 604800, async () => {
    const response = await fetch("https://bandcamp.com/api/bcsearch_public_api/1/autocomplete_elastic", {
      method: "POST",
      headers: { "content-type": "application/json", "user-agent": BROWSER_AGENT },
      body: JSON.stringify({ search_text: `${track.title} ${track.spotifyArtist || track.artist}`.trim(), search_filter: "t", full_page: false, fan_id: null }),
    });
    if (!response.ok) throw new Error(`bandcamp ${response.status}`);
    const data = await response.json();
    const title = normalize(track.title);
    const artists = [track.artist, track.spotifyArtist].filter(Boolean).map(normalize);
    const hits = ((data.auto && data.auto.results) || []).filter((r) =>
      r.type === "t" && normalize(r.name || "") === title && artists.includes(normalize(r.band_name || ""))
      && /^https:\/\/[a-z0-9-]+\.bandcamp\.com\/track\/[A-Za-z0-9-]+$/.test(r.item_url_path || ""));
    // The same song may be on several albums: the listener's comes first.
    const album = normalize(track.album);
    const hit = (album && hits.find((r) => normalize(r.album_name || "") === album)) || hits[0];
    return { url: hit ? hit.item_url_path : null };
  });
  return found ? found.url : null;
}

function trackParams(params) {
  const title = (params.get("t") || "").slice(0, 300).trim();
  if (!title) return null;
  const spotify = params.get("s");
  return {
    title,
    artist: (params.get("a") || "").slice(0, 300).trim(),
    // The name the song is released under on Spotify, when it differs.
    spotifyArtist: (params.get("sa") || "").slice(0, 300).trim(),
    album: (params.get("al") || "").slice(0, 300).trim(),
    duration: Number(params.get("d")) || 0,
    spotify: spotify && /^[A-Za-z0-9]{22}$/.test(spotify) ? spotify : null,
    apple: /^[0-9]{1,15}$/.test(params.get("ap") || "") ? params.get("ap") : null,
  };
}

function country(request) {
  const c = (request.cf && request.cf.country) || "US";
  return /^[A-Z]{2}$/.test(c) ? c.toLowerCase() : "us";
}

// Spotify's embed page answers browsers only.
const BROWSER_AGENT = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.1 Safari/605.1.15";

// YouTube Music has no open search; the YouTube Data API does it, at 101 of
// the 10,000 free daily units per song. Answers are kept in D1, shared by
// every data center: a month when found, a week when not.
async function resolveYouTube(track, env) {
  if (!env.YOUTUBE_KEY) return null;
  const key = `youtube1/${normalize(track.title)}|${normalize(track.artist)}|${normalize(track.spotifyArtist)}|${Math.round(track.duration / 5)}`;
  const now = Date.now();
  try {
    const row = await env.DB.prepare("SELECT value FROM lookups WHERE key = ? AND expires_at > ?").bind(key, now).first();
    if (row) return JSON.parse(row.value).id || null;
  } catch {}
  if (await caches.default.match(YOUTUBE_PAUSE)) return null;
  let id;
  try {
    id = await searchYouTube(track, env.YOUTUBE_KEY);
  } catch (error) {
    // Out of quota or a refused key: stop asking for an hour. Never log the
    // request, it carries the key.
    console.error("YouTube lookup failed", error.status || "network");
    if ([400, 403, 429].includes(error.status)) {
      await caches.default.put(YOUTUBE_PAUSE, new Response("1", { headers: { "cache-control": "public, max-age=3600" } }));
    }
    return null;
  }
  try {
    await env.DB.prepare("INSERT OR REPLACE INTO lookups (key, value, expires_at) VALUES (?, ?, ?)")
      .bind(key, JSON.stringify({ id }), now + (id ? 30 : 7) * 86_400_000).run();
  } catch {}
  return id;
}

const YOUTUBE_PAUSE = new Request("https://cache.vibepod.internal/youtube-paused");

async function searchYouTube(track, apiKey) {
  const api = "https://www.googleapis.com/youtube/v3";
  const auth = `key=${encodeURIComponent(apiKey)}`;
  const query = `${track.title} ${track.spotifyArtist || track.artist}`.trim();
  const search = await youTubeJSON(`${api}/search?part=snippet&type=video&videoCategoryId=10&maxResults=10&q=${encodeURIComponent(query)}&${auth}`);
  const items = (search.items || []).filter((item) => item.id && item.id.videoId && item.snippet);
  if (!items.length) return null;
  const details = await youTubeJSON(`${api}/videos?part=contentDetails&id=${items.map((item) => item.id.videoId).join(",")}&${auth}`);
  const durations = new Map((details.items || []).map((item) => [item.id, isoSeconds(item.contentDetails && item.contentDetails.duration)]));
  const candidates = items.map((item) => {
    const channel = decodeEntities(item.snippet.channelTitle || "");
    let title = decodeEntities(item.snippet.title || "");
    let artist = channel.replace(/ - Topic$/, "");
    const topic = artist !== channel;
    // "Artist - Song (Official Video)" on the artist's own channel.
    const dash = title.indexOf(" - ");
    if (!topic && dash > 0) {
      artist = title.slice(0, dash);
      title = title.slice(dash + 3);
    }
    return { id: item.id.videoId, title, artist, duration: durations.get(item.id.videoId) || 0, topic };
  });
  // The "Topic" channels carry the songs the way YouTube Music lists them.
  const best = pickBest(track, candidates.filter((candidate) => candidate.topic)) || pickBest(track, candidates);
  return best ? best.id : null;
}

async function youTubeJSON(url) {
  const response = await fetch(url);
  if (!response.ok) {
    const error = new Error("YouTube API");
    error.status = response.status;
    throw error;
  }
  return response.json();
}

function isoSeconds(value) {
  const m = /^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?$/.exec(value || "");
  return m ? Number(m[1] || 0) * 3600 + Number(m[2] || 0) * 60 + Number(m[3] || 0) : 0;
}

function decodeEntities(value) {
  const named = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" };
  return value.replace(/&(?:#(\d+)|#x([0-9a-f]+)|(amp|lt|gt|quot|apos));/gi, (_, dec, hex, name) =>
    dec ? String.fromCodePoint(Number(dec)) : hex ? String.fromCodePoint(parseInt(hex, 16)) : named[name.toLowerCase()]);
}

async function resolveDeezer(track) {
  const key = `deezer6/${normalize(track.title)}|${normalize(track.artist)}|${normalize(track.spotifyArtist)}|${Math.round(track.duration / 5)}`;
  const found = await cachedJSON(key, 30 * 86400, async () => {
    const queries = [];
    for (const artist of [track.spotifyArtist, track.artist]) {
      if (artist) queries.push(`artist:"${artist.replace(/"/g, "")}" track:"${track.title.replace(/"/g, "")}"`);
    }
    // Deezer's field search misses some titles (apostrophes); the plain one finds them.
    if (track.spotifyArtist) queries.push(`${track.title} ${track.spotifyArtist}`);
    queries.push(`${track.title} ${track.artist}`.trim());
    // "Song (redux)" may be listed as "Song".
    const base = track.title.replace(/\s*[([].*?[)\]]/g, "").trim();
    if (base && base !== track.title) queries.push(`${base} ${track.spotifyArtist || track.artist}`.trim());
    // Released under another name: only the title and length can tell.
    if (track.artist && track.duration) queries.push(track.title);
    for (const q of queries) {
      const response = await fetch(`https://api.deezer.com/search?limit=15&q=${encodeURIComponent(q)}`);
      if (!response.ok) continue;
      const data = await response.json();
      const best = pickBest(track, (data.data || []).map((item) => ({
        id: item.id,
        title: item.title || "",
        artist: (item.artist && item.artist.name) || "",
        duration: item.duration || 0,
      })));
      if (best) return { id: best.id };
    }
    return { id: null };
  });
  return found && found.id ? found : null;
}

// The candidate whose title and artist match, closest in length.
function pickBest(track, candidates) {
  const title = normalize(track.title);
  const artists = [track.artist, track.spotifyArtist].map(normalize).filter(Boolean);
  let best = null;
  let bestScore = 0;
  for (const candidate of candidates) {
    const t = normalize(candidate.title);
    const a = normalize(candidate.artist);
    let score = 0;
    if (t === title) score += 4;
    else if (t && title && (t.includes(title) || title.includes(t))) score += 2;
    else continue;
    const artistScore = artists.length ? Math.max(...artists.map((artist) => artistMatch(a, artist))) : 1;
    if (artistScore) score += artistScore;
    // Released under a project name: the same distinctive title, same length.
    else if (!sameUnderAnotherName(title, t, track.duration, candidate.duration)) continue;
    if (track.duration && candidate.duration) {
      const gap = Math.abs(track.duration - candidate.duration);
      if (gap <= 3) score += 2;
      else if (gap <= 10) score += 1;
      else if (gap > 40) score -= 2;
    }
    if (score > bestScore) {
      best = candidate;
      bestScore = score;
    }
  }
  return bestScore >= 5 ? best : null;
}

function artistMatch(a, artist) {
  if (a === artist) return 3;
  return a && (a.includes(artist) || artist.includes(a) || firstArtist(a) === firstArtist(artist)) ? 2 : 0;
}

const GENERIC_TITLES = new Set(["intro", "outro", "interlude", "skit", "untitled", "prelude", "reprise", "bonus track", "hidden track"]);

// Durations in seconds.
function sameUnderAnotherName(title, candidateTitle, duration, candidateDuration) {
  return title === candidateTitle && title.length >= 4 && !GENERIC_TITLES.has(title)
    && duration > 0 && candidateDuration > 0 && Math.abs(duration - candidateDuration) <= 2;
}

function firstArtist(value) {
  return value.split(/ (?:feat|ft|featuring|x|and|with) | & |, /)[0];
}

function normalize(value) {
  return (value || "")
    .normalize("NFD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/\([^)]*\)|\[[^\]]*\]/g, " ")
    .replace(/ - (?:remaster|remastered|live|radio edit|single version|mono|stereo).*$/, " ")
    .replace(/[^a-z0-9 ]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

async function cachedJSON(key, ttl, compute) {
  const cache = caches.default;
  const cacheKey = new Request(`https://cache.vibepod.internal/${encodeURIComponent(key)}`);
  const hit = await cache.match(cacheKey);
  if (hit) {
    try {
      return await hit.json();
    } catch {}
  }
  let value = null;
  try {
    value = await compute();
  } catch (error) {
    console.error("lookup failed", key, String(error));
    return null;
  }
  if (value !== null) {
    await cache.put(cacheKey, new Response(JSON.stringify(value), {
      headers: { "content-type": "application/json", "cache-control": `public, max-age=${ttl}` },
    }));
  }
  return value;
}

// MARK: - Pages

const STRINGS = {
  fr: {
    playlist: "Playlist",
    sharedBy: (name) => `Partagée par ${name}`,
    songs: (n) => (n === 1 ? "1 morceau" : `${n} morceaux`),
    hours: (h, m) => `${h} h ${m} min`,
    minutes: (m) => `${m} min`,
    play: "Lire",
    playPreviews: "Lire des extraits",
    shuffle: "Aléatoire",
    noPreview: "Pas d’extrait pour ce titre.",
    openIn: "Ouvrir dans…",
    more: "Plus",
    searchOn: "Rechercher sur {p}",
    pause: "Pause",
    next: "Suivant",
    previous: "Précédent",
    sharedFrom: (link) => `Partagée depuis ${link}`,
    tryBeta: "Essayer la bêta sur TestFlight",
    exploreFeatures: "Découvrir les fonctionnalités",
    notFoundTitle: "Lien introuvable",
    notFoundText: "Cette playlist n’existe pas ou n’est plus partagée.",
    landingTitle: "VibePod",
    landingText: "Lecteur de musique locale ou selfhost, avec les fonctionnalités des plateformes de streaming.",
    landingMeta: "iPhone, iPad et Mac · Gratuit, sans compte ni publicité",
    locale: "fr-FR",
  },
  en: {
    playlist: "Playlist",
    sharedBy: (name) => `Shared by ${name}`,
    songs: (n) => (n === 1 ? "1 song" : `${n} songs`),
    hours: (h, m) => `${h} hr ${m} min`,
    minutes: (m) => `${m} min`,
    play: "Play",
    playPreviews: "Play Previews",
    shuffle: "Shuffle",
    noPreview: "No preview for this song.",
    openIn: "Open in…",
    more: "More",
    searchOn: "Search {p}",
    pause: "Pause",
    next: "Next",
    previous: "Previous",
    sharedFrom: (link) => `Shared from ${link}`,
    tryBeta: "Try the beta on TestFlight",
    exploreFeatures: "Explore the Features",
    notFoundTitle: "Link not found",
    notFoundText: "This playlist doesn’t exist or is no longer shared.",
    landingTitle: "VibePod",
    landingText: "Player for your local or self-hosted music, with the features of streaming platforms.",
    landingMeta: "iPhone, iPad and Mac · Free, no account, no ads",
    locale: "en-US",
  },
};

function lang(request) {
  const header = (request.headers.get("accept-language") || "").toLowerCase();
  return header.startsWith("fr") || /(^|,)\s*fr/.test(header.split(";")[0]) ? "fr" : "en";
}

const BOT = /bot|crawl|spider|facebookexternalhit|whatsapp|telegram|slack|discord|preview|embed/i;

async function sharePage(request, env, ctx, slug) {
  const row = await findShare(env, slug, "slug, payload, updated_at, cover_version");
  const l = lang(request);
  if (!row) return html(notFoundPage(l), 404);
  if (row.slug !== slug.toLowerCase()) return redirect(`/p/${row.slug}`, "no-store", 301);
  if (request.method === "GET" && !BOT.test(request.headers.get("user-agent") || "")) {
    ctx.waitUntil(env.DB.prepare("UPDATE shares SET views = views + 1 WHERE slug = ?").bind(row.slug).run());
  }
  const payload = JSON.parse(row.payload);
  const origin = new URL(request.url).origin;
  return html(playlistPage(request, l, origin, row.slug, payload, row.updated_at, row.cover_version), 200, {
    "cache-control": "no-store",
  });
}

function formatDuration(s, totalMS) {
  const minutes = Math.max(1, Math.round(totalMS / 60000));
  return minutes >= 60 ? s.hours(Math.floor(minutes / 60), minutes % 60) : s.minutes(minutes);
}

// The playlist page mirrors the app's: the artwork edge to edge, carried on
// below as its own bottom edge mirrored and blurred, melting into the page
// color (the artwork's dominant color, dark and rich); the title, Play and
// the shuffle toggle on the fade; then the songs on the page color.
function playlistPage(request, l, origin, slug, payload, updatedAt, coverVersion) {
  const s = STRINGS[l];
  const tracks = (payload.tracks || []).map((t) => (t.c && t.c.startsWith("u:") ? { ...t, c: `/t/${t.c.slice(2)}.jpg` } : t));
  const total = tracks.reduce((sum, t) => sum + (t.d || 0), 0);
  const coverURL = coverVersion ? `/c/${slug}.jpg?v=${coverVersion}` : (tracks.find((t) => t.c) || {}).c || "";
  const absoluteCover = coverURL.startsWith("/") ? origin + coverURL : coverURL;
  const meta = [s.songs(tracks.length), total ? formatDuration(s, total) : null].filter(Boolean).join(" · ");
  const description = payload.description || (payload.owner ? `${s.sharedBy(payload.owner)} · ${meta}` : meta);
  const colors = pageColors(payload.color);
  const data = {
    slug,
    country: country(request),
    tracks,
    cover: coverURL,
    hasColor: Boolean(payload.color),
    strings: {
      noPreview: s.noPreview, pause: s.pause, play: s.play, searchOn: s.searchOn,
      platforms: [
        ["spotify", "Spotify"], ["apple", "Apple Music"], ["deezer", "Deezer"], ["tidal", "Tidal"], ["youtube", "YouTube Music"],
      ],
    },
  };
  const rows = tracks.map((t, i) => `
<li class="row"><button class="track" type="button"><span class="art">${t.c ? `<img src="${esc(t.c)}" alt="" loading="lazy" decoding="async" crossorigin="anonymous">` : `<span class="ph"></span>`}</span><span class="text"><span class="title">${esc(t.t)}</span><span class="artist">${esc(t.a)}</span></span><span class="acc" aria-hidden="true"></span></button><button class="more" type="button" aria-label="${esc(s.more)}"><svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="5" cy="12" r="1.9"/><circle cx="12" cy="12" r="1.9"/><circle cx="19" cy="12" r="1.9"/></svg></button></li>`).join("");
  // Under the sharp square, its edges mirrored out to the sides (a wide
  // page) and blurred; the mirrored copies below repeat the same layer.
  const layer = (flip) => `<div class="layer${flip ? " flip" : ""}"><div class="bd"><i class="l"></i><i class="c"></i><i class="r"></i></div><i class="sq"></i></div>`;
  const artwork = coverURL
    ? `<div class="artwork" aria-hidden="true"><div class="layer"><div class="bd"><i class="l"></i><i class="c"></i><i class="r"></i></div><img class="sq" id="cover" src="${esc(coverURL)}" alt="" crossorigin="anonymous"></div><div class="scrim"></div></div>
  <div class="extension" aria-hidden="true"><div class="mirror">${layer(false)}${layer(true)}</div></div>`
    : `<div class="artwork empty" aria-hidden="true"><svg viewBox="0 0 24 24"><path d="M3 5.5h11v1.8H3zm0 4h11v1.8H3zm0 4h7v1.8H3zM16.2 4.5 21 3.6v2l-3 .6v9.9a2.9 2.9 0 1 1-1.8-2.7z"/></svg><div class="scrim"></div></div>`;
  const coverStyle = coverURL ? `;--cover:url(&quot;${esc(coverURL)}&quot;)` : "";

  return `<!doctype html>
<html lang="${l}" style="--page:${colors.page};--tint:${colors.tint}${coverStyle}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>${esc(payload.name)} · VibePod</title>
<meta name="description" content="${esc(description)}">
<meta property="og:type" content="music.playlist">
<meta property="og:site_name" content="VibePod">
<meta property="og:title" content="${esc(payload.name)}">
<meta property="og:description" content="${esc(description)}">
<meta property="og:url" content="${origin}/p/${slug}">
${absoluteCover ? `<meta property="og:image" content="${esc(absoluteCover)}">\n<meta name="twitter:card" content="summary_large_image">` : ""}
<meta name="theme-color" content="${colors.hex}">
<link rel="icon" href="/favicon.png">
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
<style>${PAGE_CSS}</style>
</head>
<body>
<div class="edge" aria-hidden="true"></div>
<header class="bar">
  <a class="glass brand" href="/"><img src="/icon.png" alt="" width="28" height="28"><span>VibePod</span></a>
</header>
<section class="hero">
  ${artwork}
  <div class="fade" aria-hidden="true"></div>
  <div class="side-fade" aria-hidden="true"></div>
  <div class="heading">
    <h1>${esc(payload.name)}</h1>
    ${payload.owner ? `<p class="subtitle">${esc(s.sharedBy(payload.owner))}</p>` : ""}
    <p class="detail">${esc(meta)}</p>
  </div>
  <div class="buttons">
    <button class="glass play" id="play" type="button"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M7.5 5.2v13.6c0 .8.9 1.3 1.6.9l10.8-6.8a1 1 0 0 0 0-1.8L9.1 4.3c-.7-.4-1.6.1-1.6.9z"/></svg>${esc(s.playPreviews)}</button>
    <button class="glass shuffle" id="shuffle" type="button" aria-pressed="false" aria-label="${esc(s.shuffle)}"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M17 4.5 20.5 8 17 11.5M20.5 8h-3.4c-2 0-3.2.9-4.3 2.6l-1.6 2.8c-1.1 1.7-2.3 2.6-4.3 2.6H3.5M17 12.5l3.5 3.5-3.5 3.5M20.5 16h-3.4c-1.3 0-2.2-.4-3-1.1M3.5 8h3.4c1.3 0 2.2.4 3 1.1" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg></button>
  </div>
</section>
<main class="songs">
  ${payload.description ? `<p class="description">${esc(payload.description)}</p>` : ""}
  <ol class="list">${rows}
  </ol>
  <footer>${s.sharedFrom(`<a href="${GITHUB}">VibePod</a>`)}</footer>
</main>
<div class="glass player" id="player" hidden>
  <img id="p-art" alt="">
  <button class="p-text" id="p-text" type="button"><span id="p-title"></span><span id="p-artist"></span></button>
  <button class="icon" id="p-toggle" type="button" aria-label="${esc(s.pause)}"></button>
  <button class="icon next" id="p-next" type="button" aria-label="${esc(s.next)}"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M2.5 7v10c0 .7.8 1.1 1.4.7L11 12.9v4.1c0 .7.8 1.1 1.4.7l8.1-5a.8.8 0 0 0 0-1.4l-8.1-5c-.6-.4-1.4 0-1.4.7v4.1L3.9 6.3c-.6-.4-1.4 0-1.4.7z"/></svg></button>
  <div class="progress"><span id="progress"></span></div>
</div>
<div class="glass menu" id="menu" role="menu" hidden></div>
<div class="glass toast" id="toast" role="status" hidden></div>
<script type="application/json" id="data">${jsonForScript(data)}</script>
<script>${PAGE_JS}</script>
</body>
</html>`;
}

/// The page color as CSS channels, and the pale tint of the playing song
/// (`contentTint(from:)` in the app). Without a color from the app, a neutral
/// dark gray until the page reads the artwork's.
function pageColors(hex) {
  const page = hex ? [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255) : [0.16, 0.16, 0.16];
  const css = (c) => c.map((v) => Math.round(v * 255)).join(" ");
  return { page: css(page), tint: css(contentTint(page)), hex: hex || "#292929" };
}

function contentTint([r, g, b]) {
  const max = Math.max(r, g, b), d = max - Math.min(r, g, b), s = max ? d / max : 0;
  if (s < 0.12) return [1, 1, 1];
  let h = max === r ? (g - b) / d : max === g ? (b - r) / d + 2 : (r - g) / d + 4;
  h /= 6;
  if (h < 0) h += 1;
  return hsbToRGB(h, Math.min(Math.max(s, 0.12), 0.22), 1);
}

function hsbToRGB(h, s, v) {
  const i = Math.floor(h * 6), f = h * 6 - i, p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s);
  return [[v, t, p], [q, v, p], [p, v, t], [p, q, v], [t, p, v], [v, p, q]][i % 6];
}

function landingPage(l) {
  const s = STRINGS[l];
  // The app icon's own Cover Flow, unfolded around it.
  const sleeves = [-3, -2, -1, 1, 2, 3].map((n) => `<i class="sleeve c${n + 3}" style="--n:${n};--d:${Math.abs(n)};--s:${Math.sign(n)}"></i>`).join("");
  return simplePage(l, s.landingTitle, `
    <div class="flow" aria-hidden="true">${sleeves}<img src="/icon.png" alt=""></div>
    <h1>VibePod</h1>
    <p>${esc(s.landingText)}</p>
    <div class="actions">
      <a class="button primary" href="${TESTFLIGHT}">${esc(s.tryBeta)}</a>
      <a class="glass button" href="https://tlfares.pages.dev/vibepod">${esc(s.exploreFeatures)}</a>
    </div>
    <small>${esc(s.landingMeta)}</small>`, { className: "landing", theme: "#0a0a0b", description: s.landingText });
}

function notFoundPage(l) {
  const s = STRINGS[l];
  return simplePage(l, s.notFoundTitle, `
    <img class="app-icon" src="/icon.png" alt="" width="88" height="88">
    <h1>${esc(s.notFoundTitle)}</h1>
    <p>${esc(s.notFoundText)}</p>
    <a class="glass button" href="/">VibePod</a>`);
}

function simplePage(l, title, body, { className = "", theme = "#292929", description = "" } = {}) {
  return `<!doctype html>
<html lang="${l}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>${esc(title)}</title>
${description ? `<meta name="description" content="${esc(description)}">` : ""}
<meta name="theme-color" content="${theme}">
<link rel="icon" href="/favicon.png">
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
<style>${PAGE_CSS}</style>
</head>
<body class="simple ${className}"><main class="center">${body}</main></body>
</html>`;
}

// The fade runs 4 px past the extension's end, so their two edges never
// meet on the same row (a light seam).
const EASED_FADE = [[0, 0], [14, 0.08], [28, 0.22], [42, 0.42], [58, 0.64], [76, 0.85]]
  .map(([at, alpha]) => `rgb(var(--page) / ${alpha}) ${at}%`).join(",") + ",rgb(var(--page)) calc(100% - 4px)";

const PAGE_CSS = `
:root{--page:41 41 41;--tint:255 255 255;--h:min(100vw,60vh);--ext:0px;--sub:rgba(235,235,245,.6);color-scheme:dark}
@supports (height:1svh){:root{--h:min(100vw,60svh)}}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html{background:rgb(var(--page))}
body{margin:0;min-height:100vh;background:rgb(var(--page));color:#fff;font:17px/1.3 -apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI",Roboto,Helvetica,Arial,sans-serif;-webkit-font-smoothing:antialiased;transition:background-color .5s ease}
a{color:inherit}
button{font:inherit;color:inherit;background:none;border:0;padding:0;margin:0;cursor:pointer;text-align:inherit}
svg{display:block;fill:currentColor}
img{display:block}

.glass{position:relative;isolation:isolate;background:rgba(255,255,255,.1);-webkit-backdrop-filter:blur(14px) saturate(1.7);backdrop-filter:blur(14px) saturate(1.7);box-shadow:0 6px 22px rgba(0,0,0,.14);transition:transform .4s cubic-bezier(.3,1.7,.5,1),background-color .2s ease}
.glass::before{content:"";position:absolute;inset:0;z-index:-1;border-radius:inherit;padding:1px;background:linear-gradient(160deg,rgba(255,255,255,.5),rgba(255,255,255,.08) 32%,rgba(255,255,255,0) 58%,rgba(255,255,255,.2));-webkit-mask:linear-gradient(#000 0 0) content-box,linear-gradient(#000 0 0);-webkit-mask-composite:xor;mask:linear-gradient(#000 0 0) content-box,linear-gradient(#000 0 0);mask-composite:exclude;pointer-events:none}
a.glass:active,button.glass:active{transform:scale(1.05);background:rgba(255,255,255,.2);transition:transform .2s ease,background-color .1s}

.bar{position:fixed;z-index:10;top:0;left:0;right:0;display:flex;align-items:center;justify-content:flex-end;gap:12px;padding:calc(8px + env(safe-area-inset-top)) max(16px,env(safe-area-inset-right)) 8px max(16px,env(safe-area-inset-left));pointer-events:none}
.bar a{pointer-events:auto;display:inline-flex;align-items:center;gap:8px;height:44px;padding:0 18px;border-radius:22px;text-decoration:none;font-size:15px;font-weight:600;white-space:nowrap}
.bar .brand{padding:0 16px 0 8px}
.brand img{width:28px;height:28px;border-radius:7px}
.edge{position:fixed;z-index:9;top:0;left:0;right:0;height:calc(76px + env(safe-area-inset-top));background:linear-gradient(rgb(var(--page)) 15%,rgb(var(--page) / .7) 55%,rgb(var(--page) / 0));-webkit-backdrop-filter:blur(6px);backdrop-filter:blur(6px);-webkit-mask-image:linear-gradient(#000 50%,transparent);mask-image:linear-gradient(#000 50%,transparent);opacity:0;transition:opacity .3s ease;pointer-events:none}
.scrolled .edge{opacity:1}

.hero{position:relative;padding:calc(var(--h) + 12px) 0 20px;text-align:center}
.artwork{position:absolute;top:0;left:0;right:0;height:var(--h);overflow:hidden;background:rgb(var(--page))}
.artwork.empty{display:grid;place-items:center;background:linear-gradient(rgba(255,255,255,.08),rgba(255,255,255,.08)),rgb(var(--page))}
.artwork.empty svg{width:96px;height:96px;fill:rgba(255,255,255,.5)}
.layer{position:absolute;top:0;left:0;right:0;height:var(--h)}
.layer i,.layer img{position:absolute;top:0;width:var(--h);height:var(--h);background:var(--cover) center/cover;object-fit:cover}
.layer .c,.layer .sq{left:calc(50% - var(--h) / 2)}
.layer .l{left:calc(50% - var(--h) * 1.5);transform:scaleX(-1)}
.layer .r{left:calc(50% + var(--h) / 2);transform:scaleX(-1)}
.bd{position:absolute;inset:0;filter:blur(30px)}
.artwork .bd{display:none}
@media (min-aspect-ratio:3/5){
  .artwork .bd{display:block}
  .artwork .sq{-webkit-mask-image:linear-gradient(to right,transparent,rgba(0,0,0,.55) 3%,#000 6%,#000 94%,rgba(0,0,0,.55) 97%,transparent);mask-image:linear-gradient(to right,transparent,rgba(0,0,0,.55) 3%,#000 6%,#000 94%,rgba(0,0,0,.55) 97%,transparent)}
}
.scrim{position:absolute;top:0;left:0;right:0;height:calc(110px + env(safe-area-inset-top));background:linear-gradient(rgba(0,0,0,.32),rgba(0,0,0,0))}
.extension{position:absolute;left:0;right:0;top:calc(var(--h) - 56px);bottom:44px;overflow:hidden;background:rgb(var(--page));-webkit-mask-image:linear-gradient(transparent,#000 56px);mask-image:linear-gradient(transparent,#000 56px)}
.mirror{position:absolute;left:0;right:0;top:calc(56px - var(--h));height:calc(var(--h) * 2);filter:blur(min(5.6vw,36px))}
.mirror .bd{filter:none}
.mirror .flip{top:var(--h);transform:scaleY(-1)}
.fade{position:absolute;left:0;right:0;top:calc(var(--h) * .55);bottom:40px;background:linear-gradient(${EASED_FADE})}
.side-fade{display:none;position:absolute;top:0;bottom:40px;left:calc(var(--h) * .55);right:0;background:linear-gradient(to right,${EASED_FADE})}
.heading{position:relative;padding:0 24px;text-shadow:0 0 8px rgba(0,0,0,.2)}
h1{margin:0;font-size:28px;line-height:34px;font-weight:700;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;overflow-wrap:anywhere}
.subtitle{margin:2px 0 0;font-size:20px;line-height:25px;font-weight:500;color:rgba(255,255,255,.8);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.detail{margin:2px 0 0;font-size:13px;line-height:18px;color:rgba(255,255,255,.7)}
.buttons{position:relative;display:flex;gap:12px;width:calc(100% - 64px);max-width:340px;height:48px;margin:20px auto 0}
.play{flex:1;display:flex;align-items:center;justify-content:center;gap:6px;border-radius:24px;font-size:17px;font-weight:600}
.play svg{width:19px;height:19px}
.shuffle{flex:none;width:48px;border-radius:50%;display:grid;place-items:center}
.shuffle svg{width:21px;height:21px}
.shuffle.on{background:#fff;color:rgb(var(--page))}
.shuffle.on:active{background:#fff}

.songs{position:relative;padding-bottom:calc(112px + env(safe-area-inset-bottom))}
.description{max-width:640px;margin:0 auto;padding:0 24px 14px;text-align:left;font-size:15px;line-height:20px;color:rgba(255,255,255,.7);white-space:pre-line;overflow-wrap:anywhere}
.list{list-style:none;margin:0;padding:0}
.row{position:relative;display:flex;align-items:stretch}
.row::after{content:"";position:absolute;left:76px;right:20px;bottom:0;border-bottom:.5px solid rgba(255,255,255,.14);pointer-events:none}
.row:last-child::after{display:none}
.row:active{background:rgba(255,255,255,.1)}
@media (hover:hover){.row:hover{background:rgba(255,255,255,.05)}}
.track{flex:1;min-width:0;display:flex;align-items:center;gap:12px;min-height:60px;padding:8px 0 8px 20px}
.art{flex:none;width:44px;height:44px;border-radius:5px;overflow:hidden;background:rgba(118,118,128,.24)}
.art img{width:100%;height:100%;object-fit:cover}
.ph{display:block;width:100%;height:100%;background:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='%23ebebf5' fill-opacity='.3'%3E%3Cpath d='M17 3v10.6A3.5 3.5 0 1 1 15 10.5V6.3L9 7.6v8a3.5 3.5 0 1 1-2-3.1V5.4z'/%3E%3C/svg%3E") center/17px no-repeat}
.text{flex:1;min-width:0;display:flex;flex-direction:column;gap:1px}
.title,.artist{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.title{font-size:17px;line-height:22px}
.artist{font-size:15px;line-height:20px;color:var(--sub)}
.row.playing .title{color:rgb(var(--tint))}
.row.unavailable .track{opacity:.4}
.acc{flex:none;display:none;width:18px;height:18px;color:rgb(var(--tint))}
.row.playing .acc{display:block}
.acc svg{width:100%;height:100%}
.wave rect{animation:wave 1.2s ease-in-out infinite;opacity:.35}
.wave rect:nth-child(2){animation-delay:.15s}.wave rect:nth-child(3){animation-delay:.3s}.wave rect:nth-child(4){animation-delay:.45s}.wave rect:nth-child(5){animation-delay:.6s}
@keyframes wave{0%,100%{opacity:.35}30%{opacity:1}}
.more{flex:none;width:52px;display:grid;place-items:center;color:var(--sub)}
.more svg{width:20px;height:20px}

footer{padding:28px 24px 0;text-align:center;font-size:13px;line-height:18px;color:var(--sub)}
footer a{color:rgba(255,255,255,.85);font-weight:600;text-decoration:none}
@media (hover:hover){footer a:hover{text-decoration:underline}}

.player{position:fixed;z-index:12;left:50%;bottom:calc(12px + env(safe-area-inset-bottom));width:min(calc(100% - 32px),480px);height:56px;display:flex;align-items:center;gap:10px;padding:0 6px 0 10px;border-radius:28px;background:rgb(var(--page) / .55);transform:translateX(-50%);animation:rise .55s cubic-bezier(.2,1.25,.35,1)}
.player[hidden]{display:none}
@keyframes rise{from{transform:translate(-50%,28px) scale(.94);opacity:0}}
#p-art{flex:none;width:36px;height:36px;border-radius:7px;object-fit:cover;background:rgba(118,118,128,.24)}
.p-text{flex:1;min-width:0;display:flex;flex-direction:column;align-self:stretch;justify-content:center}
#p-title,#p-artist{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
#p-title{font-size:15px;line-height:20px;font-weight:600}
#p-artist{font-size:13px;line-height:17px;color:var(--sub)}
.icon{flex:none;width:40px;height:40px;display:grid;place-items:center;border-radius:50%;transition:transform .2s ease}
.icon:active{transform:scale(.88)}
.icon svg{width:21px;height:21px}
.icon.next svg{width:24px;height:24px}
.progress{position:absolute;left:28px;right:28px;bottom:0;height:2px;border-radius:1px;overflow:hidden;background:rgba(255,255,255,.1)}
.progress span{display:block;height:100%;background:rgba(255,255,255,.55);transform:scaleX(0);transform-origin:left;transition:transform .25s linear}

.menu{position:fixed;z-index:20;width:min(270px,calc(100vw - 24px));padding:6px;border-radius:26px;background:rgba(36,36,38,.6);-webkit-backdrop-filter:blur(30px) saturate(1.8);backdrop-filter:blur(30px) saturate(1.8);box-shadow:0 18px 50px rgba(0,0,0,.35);transform-origin:top right;animation:pop .38s cubic-bezier(.2,1.3,.35,1)}
.menu.up{transform-origin:bottom right}
.menu[hidden]{display:none}
@keyframes pop{from{transform:scale(.6);opacity:0}}
.menu .head{display:flex;flex-direction:column;padding:10px 14px 8px}
.menu .head b,.menu .head span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.menu .head b{font-size:15px;line-height:20px;font-weight:600}
.menu .head span{font-size:13px;line-height:18px;color:var(--sub)}
.menu hr{height:.5px;margin:2px 12px 4px;border:0;background:rgba(255,255,255,.14)}
.menu a{display:flex;align-items:center;gap:12px;height:44px;padding:0 14px;border-radius:20px;text-decoration:none;font-size:17px}
.menu a .ic{display:flex;flex:none;width:19px;height:19px;color:rgb(var(--tint))}
.menu a .ok{display:flex;flex:none;width:15px;height:15px;margin-left:auto;color:var(--sub);opacity:0;transform:scale(.4);transition:opacity .2s,transform .45s cubic-bezier(.2,1.4,.35,1)}
.menu a svg{width:100%;height:100%}
.menu a.direct .ok{opacity:1;transform:none}
.menu a:hover,.menu a:focus-visible{background:rgba(255,255,255,.1);outline:none}
.toast{position:fixed;z-index:13;left:50%;bottom:calc(80px + env(safe-area-inset-bottom));padding:11px 18px;border-radius:22px;background:rgba(36,36,38,.6);font-size:15px;white-space:nowrap;transform:translateX(-50%);animation:rise .4s cubic-bezier(.2,1.25,.35,1)}
.toast[hidden]{display:none}

.split .hero{position:fixed;z-index:1;top:0;left:0;width:calc(var(--h) + var(--ext))}
.split .layer .c,.split .layer .sq{left:0}
.split .layer .l{display:none}
.split .layer .r{left:var(--h)}
.split .artwork .bd{display:block}
.split .artwork .sq{-webkit-mask-image:linear-gradient(to right,#000 calc(100% - 56px),transparent);mask-image:linear-gradient(to right,#000 calc(100% - 56px),transparent)}
.split .side-fade{display:block}
.split .heading{width:var(--h)}
.split .buttons{width:min(calc(var(--h) - 64px),340px);margin-left:calc((var(--h) - min(calc(var(--h) - 64px),340px)) / 2)}
.split .songs{z-index:2;margin-left:var(--h);padding-top:calc(68px + env(safe-area-inset-top))}
.split .description{margin:0;text-align:left;padding:0 20px 14px}
.split .edge{left:var(--h)}
.split .player,.split .toast{left:calc(var(--h) + (100% - var(--h)) / 2)}

.simple{background:rgb(41 41 41)}
.simple .center{min-height:100vh;display:flex;flex-direction:column;align-items:center;justify-content:center;padding:24px;text-align:center}
.simple h1{-webkit-line-clamp:unset}
.simple p{max-width:420px;margin:8px 0 24px;font-size:17px;line-height:23px;color:rgba(255,255,255,.7)}
.app-icon{margin-bottom:18px;border-radius:22.5%;box-shadow:0 12px 36px rgba(0,0,0,.35)}
.button{display:inline-flex;justify-content:center;min-width:260px;margin:6px 0;align-items:center;height:48px;padding:0 24px;border-radius:24px;text-decoration:none;font-size:17px;font-weight:600}

html:has(.landing){background:#0a0a0b}
.landing{background:#0a0a0b}
.landing .center{position:relative;isolation:isolate;overflow:hidden;min-height:100svh;padding:32px 24px calc(32px + env(safe-area-inset-bottom))}
.landing .center::before{content:"";position:absolute;z-index:-1;left:50%;top:50%;width:min(1100px,190vw);height:760px;transform:translate(-50%,-72%);background:radial-gradient(closest-side,rgba(255,45,85,.26),rgba(255,45,85,.09) 48%,transparent);pointer-events:none}
.flow{--w:clamp(116px,34vw,168px);position:relative;width:var(--w);height:var(--w);margin-bottom:52px;perspective:900px}
.flow img,.sleeve{position:absolute;inset:0;width:100%;height:100%}
.flow img{z-index:9;border-radius:22.5%;box-shadow:0 18px 50px rgba(255,45,85,.42),0 4px 16px rgba(0,0,0,.5);animation:rise .7s cubic-bezier(.2,.9,.3,1) backwards}
.sleeve{--x:calc(var(--s)*(34% + var(--d)*34%));z-index:calc(8 - var(--d));border-radius:12px;box-shadow:0 14px 34px rgba(0,0,0,.55);filter:brightness(calc(1.05 - var(--d)*.2));transform:translateX(var(--x)) rotateY(calc(var(--s)*-52deg)) scale(calc(.94 - var(--d)*.05));animation:unfold 1s calc(.15s + var(--d)*.07s) cubic-bezier(.2,.9,.25,1) backwards}
.sleeve::after{content:"";position:absolute;inset:0;border-radius:inherit;box-shadow:inset 0 0 0 1px rgba(255,255,255,.14)}
.c0{background:radial-gradient(circle at 50% 118%,#ffd9a0 0 34%,transparent 34.5%),linear-gradient(#3b2a7a,#c4527e)}
.c1{background:repeating-linear-gradient(135deg,#0d5c63 0 12px,#12808a 12px 24px)}
.c2{background:radial-gradient(circle,#0b1a3a 0 9%,#ffb199 9.5% 24%,#ff5d5d 24.5% 42%,transparent 42.5%),#17346e}
.c4{background:radial-gradient(circle at 30% 34%,#ffe9c9 0 17%,transparent 17.5%),linear-gradient(160deg,#f08a4b 0 58%,#a63a50 58.5%)}
.c5{background:conic-gradient(from 45deg,#5a3fc0,#9d7bff,#5a3fc0,#9d7bff,#5a3fc0)}
.c6{background:linear-gradient(90deg,#1f6f54 0 33%,#e8d9a8 33% 66%,#d2553f 66%)}
@keyframes unfold{from{opacity:0;transform:translateX(0) rotateY(0) scale(.7)}}
@keyframes rise{from{opacity:0;transform:scale(.8)}}
.landing h1{margin:0;font-size:clamp(46px,13vw,68px);line-height:1.05;font-weight:700;letter-spacing:-.035em}
.landing p{max-width:460px;margin:14px 0 30px;font-size:clamp(17px,4.6vw,20px);line-height:1.42;color:rgba(255,255,255,.72);text-wrap:balance}
.actions{display:grid;gap:12px;width:min(100%,320px)}
.actions .button{min-width:0;margin:0;height:52px;border-radius:26px;padding:0 20px}
.primary{background:#e0213f;box-shadow:0 8px 28px rgba(255,45,85,.32);transition:transform .4s cubic-bezier(.3,1.7,.5,1),background-color .2s ease}
.actions .button:active{transform:scale(.97)}
.actions .button:focus-visible{outline:3px solid #fff;outline-offset:3px}
@media (hover:hover){.primary:hover{background:#ee2f4d}.actions .glass:hover{background:rgba(255,255,255,.17)}}
.landing small{margin-top:24px;font-size:14px;line-height:19px;color:rgba(255,255,255,.58);text-wrap:balance}
@media (min-width:700px){.actions{grid-template-columns:1fr 1fr;width:auto}.actions .button{padding:0 26px;white-space:nowrap}}
@media (max-height:620px){.flow{--w:96px;margin-bottom:28px}.landing p{margin:10px 0 20px}.landing small{margin-top:16px}}
@media (prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}
`;

const PAGE_JS = `
(function(){
var D=JSON.parse(document.getElementById('data').textContent),S=D.strings,T=D.tracks,root=document.documentElement;
function $(id){return document.getElementById(id)}
document.addEventListener('touchstart',function(){},{passive:true});
var audio=new Audio();audio.preload='none';
var order=[],pos=-1,current=-1,failed={},shuffled=false;
var rows=[].slice.call(document.querySelectorAll('.row'));
var player=$('player'),bar=$('progress'),toggle=$('p-toggle'),shuffleButton=$('shuffle');
var PLAY='<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M7.5 5.2v13.6c0 .8.9 1.3 1.6.9l10.8-6.8a1 1 0 0 0 0-1.8L9.1 4.3c-.7-.4-1.6.1-1.6.9z"/></svg>';
var PAUSE='<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="5.5" y="4" width="4.6" height="16" rx="1.3"/><rect x="13.9" y="4" width="4.6" height="16" rx="1.3"/></svg>';
var WAVE='<svg class="wave" viewBox="0 0 24 24"><rect x="2" y="9" width="2.4" height="6" rx="1.2"/><rect x="6.4" y="5.5" width="2.4" height="13" rx="1.2"/><rect x="10.8" y="2.5" width="2.4" height="19" rx="1.2"/><rect x="15.2" y="6.5" width="2.4" height="11" rx="1.2"/><rect x="19.6" y="9.5" width="2.4" height="5" rx="1.2"/></svg>';
var SPEAKER='<svg viewBox="0 0 24 24"><path d="M3.5 9.2c0-.6.5-1 1-1h3.2l4.6-3.9c.6-.5 1.5-.1 1.5.7v14c0 .8-.9 1.2-1.5.7l-4.6-3.9H4.5c-.5 0-1-.4-1-1z"/><path d="M17 8.6a4.8 4.8 0 0 1 0 6.8M19.6 6.2a8.3 8.3 0 0 1 0 11.6" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg>';
var ARROW='<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M7 17 17 7M9 7h8v8" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"/></svg>';
var CHECK='<svg viewBox="0 0 24 24" aria-hidden="true"><path d="m5 12.5 4.5 4.5L19 7.5" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/></svg>';

// Beside the songs on a page wider than tall, as in the app: the artwork as
// large as the page allows with the title and buttons still on screen.
var heading=document.querySelector('.heading'),artwork=document.querySelector('.artwork');
function layout(){
  var w=innerWidth,h=innerHeight,split=w>=700&&w>h;
  root.classList.toggle('split',split);
  if(!split){root.style.removeProperty('--h');root.style.removeProperty('--ext');edge();return}
  var max=Math.min(Math.max(Math.round(w*.55),400),820),side=Math.round(max*.75),ext=0;
  for(var k=0;k<3;k++){root.style.setProperty('--h',side+'px');var below=12+heading.offsetHeight+20+48+20;ext=Math.max(below-44,0);side=Math.max(Math.min(h-below,max-ext),200)}
  root.style.setProperty('--h',side+'px');root.style.setProperty('--ext',ext+'px');edge();
}
function edge(){root.classList.toggle('scrolled',root.classList.contains('split')?scrollY>0:scrollY>artwork.offsetHeight-116)}
layout();addEventListener('resize',layout);addEventListener('scroll',edge,{passive:true});

function q(t){var p=new URLSearchParams({t:t.t,a:t.a||''});if(t.d)p.set('d',String(Math.round(t.d/1000)));if(t.s)p.set('s',t.s);if(t.sa)p.set('sa',t.sa);if(t.al)p.set('al',t.al);if(t.ap)p.set('ap',t.ap);return p.toString()}
function art(t){return t.c||D.cover||'/icon.png'}
function mix(list){for(var i=list.length-1;i>0;i--){var j=Math.floor(Math.random()*(i+1)),k=list[i];list[i]=list[j];list[j]=k}return list}
function all(){return T.map(function(_,i){return i})}
// Shuffle doesn't start anything: it decides what Play, or a song, starts.
function start(i){
  if(!shuffled){order=all();playAt(i==null?0:i);return}
  var rest=mix(all().filter(function(k){return k!==i}));order=i==null?rest:[i].concat(rest);playAt(0)}
function playAt(p,skips){
  skips=skips||0;if(p<0||p>=order.length||skips>order.length){stop();return}
  pos=p;var i=order[p];if(failed[i]){playAt(p+1,skips+1);return}
  current=i;var t=T[i];audio.src='/api/preview?v=2&'+q(t);
  var x=audio.play();if(x&&x.catch)x.catch(function(){update()});
  player.hidden=false;$('p-art').src=art(t);$('p-title').textContent=t.t;$('p-artist').textContent=t.a||'';
  bar.style.transition='none';bar.style.transform='scaleX(0)';bar.offsetWidth;bar.style.transition='';update();
  if('mediaSession' in navigator){try{navigator.mediaSession.metadata=new MediaMetadata({title:t.t,artist:t.a||'',album:t.al||'',artwork:[{src:art(t),sizes:'300x300'}]})}catch(e){}}
}
function stop(){audio.pause();current=-1;update()}
function update(){
  var paused=audio.paused;
  rows.forEach(function(r,i){var on=i===current;if(r.classList.contains('playing')!==on||(on&&r.classList.contains('paused')!==paused)){r.classList.toggle('playing',on);r.classList.toggle('paused',on&&paused);r.querySelector('.acc').innerHTML=on?(paused?SPEAKER:WAVE):''}});
  toggle.innerHTML=paused?PLAY:PAUSE;toggle.setAttribute('aria-label',paused?S.play:S.pause)}
function toast(text){var el=$('toast');el.textContent=text;el.hidden=false;clearTimeout(toast.t);toast.t=setTimeout(function(){el.hidden=true},2200)}
audio.addEventListener('play',update);
audio.addEventListener('pause',update);
audio.addEventListener('ended',function(){playAt(pos+1)});
audio.addEventListener('timeupdate',function(){if(audio.duration)bar.style.transform='scaleX('+(audio.currentTime/audio.duration)+')'});
var triedApple={};
audio.addEventListener('error',function(){var i=current;if(i<0)return;
  if(!triedApple[i]){triedApple[i]=true;itunes(i).then(function(b){if(current!==i)return;if(b&&b.preview){audio.src=b.preview;audio.play().catch(function(){})}else fail(i)});return}
  fail(i)});
function fail(i){failed[i]=true;rows[i]&&rows[i].classList.add('unavailable');toast(S.noPreview);if(current===i)playAt(pos+1)}
toggle.addEventListener('click',function(){if(audio.paused){if(current<0)start(null);else audio.play()}else audio.pause()});
$('p-next').addEventListener('click',function(){playAt(pos+1)});
$('p-text').addEventListener('click',function(){var r=rows[current];r&&r.scrollIntoView({behavior:'smooth',block:'center'})});
if('mediaSession' in navigator){try{
  navigator.mediaSession.setActionHandler('play',function(){audio.play()});
  navigator.mediaSession.setActionHandler('pause',function(){audio.pause()});
  navigator.mediaSession.setActionHandler('nexttrack',function(){playAt(pos+1)});
  navigator.mediaSession.setActionHandler('previoustrack',function(){if(audio.currentTime>3)audio.currentTime=0;else playAt(Math.max(0,pos-1))})}catch(e){}}
$('play').addEventListener('click',function(){start(null)});
shuffleButton.addEventListener('click',function(){
  shuffled=!shuffled;shuffleButton.classList.toggle('on',shuffled);shuffleButton.setAttribute('aria-pressed',String(shuffled));
  if(current<0)return;
  if(shuffled){order=[current].concat(mix(all().filter(function(k){return k!==current})));pos=0}else{order=all();pos=current}});
rows.forEach(function(r,i){
  r.querySelector('.track').addEventListener('click',function(){if(i===current){audio.paused?audio.play():audio.pause();return}start(i)});
  var more=r.querySelector('.more');more.addEventListener('click',function(e){e.stopPropagation();openMenu(i,this)});
  more.addEventListener('pointerenter',function(){direct(i)});more.addEventListener('focus',function(){direct(i)});
});

function norm(v){return(v||'').normalize('NFD').replace(/[\\u0300-\\u036f]/g,'').toLowerCase().replace(/\\([^)]*\\)|\\[[^\\]]*\\]/g,' ').replace(/[^a-z0-9 ]+/g,' ').replace(/\\s+/g,' ').trim()}
var GENERIC=['intro','outro','interlude','skit','untitled','prelude','reprise','bonus track','hidden track'];
function best(t,list){var ti=norm(t.t),ars=[norm(t.a),norm(t.sa||'')].filter(Boolean),d=(t.d||0)/1000,top=null,score=0;
  list.forEach(function(c){var ct=norm(c.trackName),ca=norm(c.artistName),sc=0,am=0;
    if(ct===ti)sc+=4;else if(ct&&ti&&(ct.indexOf(ti)>=0||ti.indexOf(ct)>=0))sc+=2;else return;
    ars.forEach(function(ar){am=Math.max(am,ca===ar?3:ca&&(ca.indexOf(ar)>=0||ar.indexOf(ca)>=0)?2:0)});
    if(!ars.length)sc+=1;else if(am)sc+=am;
    else if(!(ct===ti&&ti.length>=4&&GENERIC.indexOf(ti)<0&&d&&c.trackTimeMillis&&Math.abs(d-c.trackTimeMillis/1000)<=2))return;
    if(d&&c.trackTimeMillis){var gap=Math.abs(d-c.trackTimeMillis/1000);sc+=gap<=3?2:gap<=10?1:gap>40?-2:0}
    if(sc>score){score=sc;top=c}});
  return score>=5?{url:top.trackViewUrl&&top.trackViewUrl.replace(/[?&]uo=\\d+/,''),preview:top.previewUrl}:null}
var lookups={};
function search(t,artist){return fetch('https://itunes.apple.com/search?media=music&entity=song&limit=10&country='+D.country+'&term='+encodeURIComponent((t.t+' '+artist).trim()))
  .then(function(r){return r.ok?r.json():{results:[]}}).then(function(d){return best(t,d.results||[])}).catch(function(){return null})}
function itunes(i){var t=T[i];if(!lookups[i])lookups[i]=search(t,t.a||'').then(function(r){return r||!t.sa?r:search(t,t.sa)});return lookups[i]}
// The song's own page on each service, when one can be found; the others
// open a search.
var found={},finding={};
// Apple Music: the ID the app found, else the browser's own search (Safari
// on iPhone can't run it: iTunes sends it to the Music app).
function appleURL(t){return t.ap?'https://music.apple.com/'+D.country+'/song/'+t.ap:null}
function direct(i){var t=T[i];if(!finding[i])finding[i]=Promise.all([
    fetch('/api/links?'+q(t)).then(function(r){return r.ok?r.json():{}}).catch(function(){return{}}),
    t.ap?null:itunes(i)])
  .then(function(x){return found[i]={spotify:t.s?'https://open.spotify.com/track/'+t.s:null,apple:appleURL(t)||x[1]&&x[1].url||null,deezer:x[0].deezer||null,youtube:x[0].youtube||null,bandcamp:x[0].bandcamp||null}});return finding[i]}
// A discreet check marks the services that open the song itself.
function setLink(a,p,url){a.classList.toggle('direct',!!url);
  if(url){a.href=url;a.removeAttribute('aria-label')}else a.setAttribute('aria-label',S.searchOn.replace('{p}',p[1]))}

var menu=$('menu');
function openMenu(i,anchor){
  var t=T[i],params=q(t);menu.innerHTML='';
  var head=document.createElement('div'),b=document.createElement('b'),a0=document.createElement('span');head.className='head';b.textContent=t.t;a0.textContent=t.a||'';head.appendChild(b);head.appendChild(a0);menu.appendChild(head);
  menu.appendChild(document.createElement('hr'));
  var known=found[i],links=[];menu.dataset.i=i;
  S.platforms.forEach(function(p){var a=document.createElement('a'),ic=document.createElement('span'),ok=document.createElement('span');a.href='/go/'+p[0]+'?'+params;a.target='_blank';a.rel='noopener';a.setAttribute('role','menuitem');
    ic.className='ic';ic.innerHTML=ARROW;ok.className='ok';ok.innerHTML=CHECK;a.appendChild(ic);a.appendChild(document.createTextNode(p[1]));a.appendChild(ok);menu.appendChild(a);links.push(a);
    if(known)setLink(a,p,known[p[0]]);
    else if(p[0]==='spotify')setLink(a,p,t.s?'https://open.spotify.com/track/'+t.s:null);
    else if(p[0]==='apple'&&t.ap)setLink(a,p,appleURL(t))});
  // Bandcamp only when the song itself is there: a search would rarely find it.
  function addBandcamp(url){if(!url||menu.querySelector('.bandcamp'))return;var a=document.createElement('a'),ic=document.createElement('span'),ok=document.createElement('span');a.className='bandcamp direct';a.href=url;a.target='_blank';a.rel='noopener';a.setAttribute('role','menuitem');
    ic.className='ic';ic.innerHTML=ARROW;ok.className='ok';ok.innerHTML=CHECK;a.appendChild(ic);a.appendChild(document.createTextNode('Bandcamp'));a.appendChild(ok);menu.appendChild(a)}
  if(known)addBandcamp(known.bandcamp);
  if(!known)direct(i).then(function(l){if(menu.dataset.i!==String(i))return;S.platforms.forEach(function(p,k){setLink(links[k],p,l[p[0]])});addBandcamp(l.bandcamp)});
  menu.classList.remove('up');menu.hidden=false;menu.style.animation='none';
  var r=anchor.getBoundingClientRect(),w=menu.offsetWidth,h=menu.offsetHeight,top=r.bottom+2,limit=player.hidden?innerHeight-12:player.getBoundingClientRect().top-8;
  if(top+h>limit){top=Math.max(12,r.top-h-2);menu.classList.add('up')}
  menu.style.top=top+'px';menu.style.left=Math.max(12,Math.min(innerWidth-w-12,r.right-w-6))+'px';menu.offsetWidth;menu.style.animation='';
  var first=menu.querySelector('a');first&&first.focus({preventScroll:true});
}
document.addEventListener('click',function(e){if(!menu.hidden&&!menu.contains(e.target))menu.hidden=true});
document.addEventListener('keydown',function(e){if(e.key==='Escape')menu.hidden=true});
addEventListener('scroll',function(){menu.hidden=true},{passive:true});

// Without a color from the app, the page reads it from the artwork the way
// the app does: the most vibrant sample, made dark and rich.
function hsb(c){var r=c[0],g=c[1],b=c[2],mx=Math.max(r,g,b),d=mx-Math.min(r,g,b),h=0;if(d){h=mx===r?(g-b)/d:mx===g?(b-r)/d+2:(r-g)/d+4;h/=6;if(h<0)h+=1}return[h,mx?d/mx:0,mx]}
function rgb(h,s,v){var i=Math.floor(h*6),f=h*6-i,p=v*(1-s),q=v*(1-f*s),t=v*(1-(1-f)*s);return[[v,t,p],[q,v,p],[p,v,t],[p,q,v],[t,p,v],[v,p,q]][i%6]}
function clamp(x,a,b){return Math.min(Math.max(x,a),b)}
function dominant(img){var c=document.createElement('canvas');c.width=c.height=18;var x=c.getContext('2d');x.drawImage(img,0,0,18,18);var d=x.getImageData(0,0,18,18).data,top=null,best=-1;
  for(var k=0;k<d.length;k+=4){var r=d[k]/255,g=d[k+1]/255,b=d[k+2]/255,mx=Math.max(r,g,b),s=mx?(mx-Math.min(r,g,b))/mx:0,br=(r+g+b)/3;if(br<=.12||br>=.92||s<=.12)continue;var v=s*.72+Math.min(1,br)*.28;if(v>best){best=v;top=[r,g,b]}}
  return top?top.map(function(v){return Math.min(v*1.08,1)}):[.34,.34,.36]}
function pageOf(c){var x=hsb(c);if(x[1]<.12){var w=x[2]>.65?.22:clamp(x[2]*.48,.13,.24);return[w,w,w]}return rgb(x[0],clamp(x[1]*1.1,.38,.86),clamp(x[2]*.34,.12,.27))}
function tintOf(c){var x=hsb(c);return x[1]<.12?[1,1,1]:rgb(x[0],clamp(x[1],.12,.22),1)}
function channels(c){return c.map(function(v){return Math.round(v*255)})}
function paint(){try{var p=pageOf(dominant(cover));root.style.setProperty('--page',channels(p).join(' '));root.style.setProperty('--tint',channels(tintOf(p)).join(' '));
  var m=document.querySelector('meta[name=theme-color]');m&&m.setAttribute('content','rgb('+channels(p).join(',')+')')}catch(e){}}
var cover=$('cover');
if(cover&&!D.hasColor){if(cover.complete&&cover.naturalWidth)paint();else cover.addEventListener('load',paint)}
})();
`;

// MARK: - Helpers

function esc(value) {
  return String(value ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
}

function jsonForScript(value) {
  return JSON.stringify(value).replace(/</g, "\\u003c").replace(/\u2028/g, "\\u2028").replace(/\u2029/g, "\\u2029");
}

function clock(ms) {
  const total = Math.round(ms / 1000);
  return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, "0")}`;
}

// Where the pages live; set by the deployment, empty when they live here.
let canonicalOrigin = "";

function shareURL(request, slug) {
  return `${canonicalOrigin || new URL(request.url).origin}/p/${slug}`;
}

function bearer(request) {
  const header = request.headers.get("authorization") || "";
  const match = header.match(/^Bearer\s+([A-Za-z0-9_-]{16,200})$/);
  return match ? match[1] : null;
}

async function readJSON(request) {
  const length = Number(request.headers.get("content-length") || 0);
  if (length > LIMITS.payloadBytes + LIMITS.coverBytes * 1.4 + 10_000) return null;
  try {
    return await request.json();
  } catch {
    return null;
  }
}

async function sha256(value) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

function cors() {
  return {
    "access-control-allow-origin": "*",
    "access-control-allow-methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS",
    "access-control-allow-headers": "authorization, content-type",
  };
}

function json(value, status = 200, headers = {}) {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store", ...cors(), ...headers },
  });
}

function html(body, status = 200, headers = {}) {
  return new Response(body, {
    status,
    headers: {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "public, max-age=300",
      "x-content-type-options": "nosniff",
      "referrer-policy": "strict-origin-when-cross-origin",
      "content-security-policy": "default-src 'self'; img-src 'self' https://i.scdn.co data:; media-src 'self' https:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self' https://itunes.apple.com; frame-ancestors 'none'; base-uri 'none'",
      ...headers,
    },
  });
}

function redirect(location, cacheControl = "public, max-age=86400", status = 302) {
  return new Response(null, { status, headers: { location, "cache-control": cacheControl } });
}
