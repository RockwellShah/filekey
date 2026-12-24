// Serves the website as Vercel does, at https://filekey.app on this machine.   node serve.mjs SITE KEY CERTIFICATE [PORT]
import { createServer } from "node:https";
import { existsSync, readFileSync, statSync } from "node:fs";
import { extname, join, normalize } from "node:path";
const [site, key, cert, port = "443"] = process.argv.slice(2);
const { headers, redirects } = JSON.parse(readFileSync(join(site, "../vercel.json")));
const kinds = { ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".json": "application/json", ".svg": "image/svg+xml", ".png": "image/png", ".woff2": "font/woff2", ".ico": "image/x-icon", ".txt": "text/plain", ".mp4": "video/mp4" };
const fits = (source, path) => new RegExp(`^${source}$`).test(path);
createServer({ key: readFileSync(key), cert: readFileSync(cert) }, (request, answer) => {
  const path = decodeURIComponent(new URL(request.url, "https://filekey.app").pathname);
  answer.setHeader("Server", "the trial");
  for (const rule of headers) if (!rule.has && fits(rule.source, path)) for (const one of rule.headers) answer.setHeader(one.key, one.value);
  const moved = redirects.find((rule) => fits(rule.source, path));
  if (moved) { answer.writeHead(308, { Location: moved.destination }); return answer.end(); }
  let file = join(site, normalize(path));
  if (existsSync(file) && statSync(file).isDirectory()) file = join(file, "index.html");
  if (!existsSync(file)) { answer.writeHead(404); return answer.end(); }
  answer.setHeader("Content-Type", kinds[extname(file)] ?? "application/octet-stream");
  answer.end(readFileSync(file));
// Only for this machine: Windows' firewall asks about anything else, in a window that's in the way.
}).listen(Number(port), "127.0.0.1", () => console.log("serving", site));
