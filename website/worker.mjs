const HTML_ROUTES = new Set(["/", "/trust/", "/benchmarks/", "/vs/"]);
const ALTERNATE = '</llms.txt>; rel="alternate"; type="text/plain"';
const CSP = [
  "default-src 'none'",
  "base-uri 'none'",
  "frame-ancestors 'none'",
  "form-action 'none'",
  "img-src 'self'",
  "style-src 'self' https://api.fontshare.com https://fonts.googleapis.com",
  "font-src https://cdn.fontshare.com https://fonts.gstatic.com",
  // Hashes of the inline theme bootstrap and home page structured data.
  "script-src 'self' 'sha256-GvFuKOgpkgpOSVEWm8r4O9j4n0NT6+Zz/JNS6LUphok=' 'sha256-/CjEtQylcvortot//zo01wYt4oY8/SNOPDTQSsMdBSw='",
].join("; ");

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const negotiable = HTML_ROUTES.has(url.pathname) && (request.method === "GET" || request.method === "HEAD");
    const markdown = negotiable && wantsMarkdown(request.headers.get("Accept") || "");
    const assetRequest = markdown ? new Request(new URL("/llms.txt", url), request) : request;
    const resp = await env.ASSETS.fetch(assetRequest);
    const headers = new Headers(resp.headers);

    if (negotiable) {
      const vary = (headers.get("Vary") || "").split(",").map((field) => field.trim().toLowerCase());
      if (!vary.includes("*") && !vary.includes("accept")) headers.append("Vary", "Accept");
      if (resp.ok || resp.status === 304) {
        headers.append("Link", ALTERNATE);
        const contentType = headers.get("Content-Type") || "";
        if (markdown && !/^multipart\/byteranges\b/i.test(contentType)) {
          headers.set("Content-Type", "text/markdown; charset=utf-8");
        }
      }
    }

    headers.set("X-Content-Type-Options", "nosniff");
    headers.set("Referrer-Policy", "strict-origin-when-cross-origin");
    headers.set("Strict-Transport-Security", "max-age=31536000; includeSubDomains");
    headers.set("Content-Security-Policy", CSP);
    return new Response(request.method === "HEAD" ? null : resp.body, {
      status: resp.status,
      statusText: resp.statusText,
      headers,
    });
  },
};

function wantsMarkdown(accept) {
  const ranges = splitHeader(accept, ",").map(parseRange);
  return quality(ranges, "text/markdown") > quality(ranges, "text/html");
}

function splitHeader(value, delimiter) {
  const parts = [];
  let start = 0;
  let quoted = false;
  for (let i = 0; i < value.length; i++) {
    if (quoted && value[i] === "\\") {
      i++;
    } else if (value[i] === '"') {
      quoted = !quoted;
    } else if (!quoted && value[i] === delimiter) {
      parts.push(value.slice(start, i));
      start = i + 1;
    }
  }
  if (!quoted) parts.push(value.slice(start));
  return parts;
}

function parseRange(part) {
  const [type, ...params] = splitHeader(part.toLowerCase(), ";").map((value) => value.trim());
  let q = 1;
  let charset = false;
  let weighted = false;
  for (const param of params) {
    const [name, ...tail] = param.split("=");
    const value = tail.join("=").trim();
    if (name.trim() === "q") {
      if (weighted || !/^(?:0(?:\.\d{0,3})?|1(?:\.0{0,3})?|\.\d{1,3})$/.test(value)) q = 0;
      else q = Number(value);
      weighted = true;
    } else if (!weighted && name.trim() === "charset" && !charset && /^(?:utf-8|"utf-8")$/.test(value)) {
      charset = true;
    } else if (!weighted && param) {
      return null;
    }
  }
  return { type, q, charset };
}

function quality(ranges, mime) {
  let specificity = -1;
  let q = 0;
  for (const range of ranges) {
    if (!range) continue;
    const rank = range.type === mime ? 4 : range.type === "text/*" ? 2 : range.type === "*/*" ? 0 : -1;
    if (rank < 0) continue;
    const score = rank + Number(range.charset);
    // A narrower media range controls the quality even when its weight is zero.
    if (score > specificity || (score === specificity && range.q > q)) {
      specificity = score;
      q = range.q;
    }
  }
  return q;
}
