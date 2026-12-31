#!/usr/bin/env node
// Makes the signed list (appcast.xml) that tells installed copies of Windwake about a release. Runs in
// the publish job, after the app was built and signed elsewhere.
//   node scripts/update-feed.mjs VERSION DIR NOTES
// DIR holds Windwake-VERSION-arm64.zip and gets appcast.xml. NOTES is the text of the release.
// The pair of keys comes from WINDWAKE_UPDATE_PUBLIC_KEY and WINDWAKE_UPDATE_PRIVATE_KEY, each 32 bytes
// in base64. Without either there is no list; with one of them, or two that do not belong together,
// nothing is released. No key is ever printed.
import { execFileSync } from "node:child_process";
import { createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const bundleID = "app.openfall.desktop";
const releases = "https://github.com/NullKindLabs/windwake/releases";

const fail = (text) => {
  console.error(`error: ${text}`);
  process.exit(1);
};

function key(name) {
  const text = (process.env[name] ?? "").trim();
  if (!text) return null;
  const bytes = Buffer.from(text, "base64");
  if (bytes.length !== 32 || bytes.toString("base64") !== text) fail(`${name} must be 32 bytes in base64`);
  return bytes;
}

// The fixed beginnings of an Ed25519 key in the form that node reads.
const readPublic = (bytes) =>
  createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), bytes]), format: "der", type: "spki" });
const readPrivate = (bytes) =>
  createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), bytes]), format: "der", type: "pkcs8" });

/** One line for each change, the way GitHub lists them, without who made it and where. */
function plainNotes(text) {
  return text
    .split(/\r?\n/)
    .filter((line) => /^[*-] /.test(line) && !/made their first contribution/.test(line))
    .map((line) => line.slice(2).replace(/ by @\S+ in https:\/\/\S+$/, "").replace(/[*_`]/g, "").trim().slice(0, 200))
    .filter(Boolean)
    .slice(0, 20);
}

const escape = (text) => text.replace(/[&<>"]/g, (sign) => `&#${sign.codePointAt(0)};`);

const [version, folder, notesFile] = process.argv.slice(2);
if (!version || !folder || !notesFile) fail("usage: update-feed.mjs VERSION DIR NOTES");
if (!/^\d+(\.\d+){1,3}(-[0-9A-Za-z.-]+)?$/.test(version)) fail(`the app does not understand the version '${version}'`);

const publicBytes = key("WINDWAKE_UPDATE_PUBLIC_KEY");
const privateBytes = key("WINDWAKE_UPDATE_PRIVATE_KEY");
const name = `Windwake-${version}-arm64.zip`;
const archive = join(folder, name);
if (!publicBytes && !privateBytes) {
  if (existsSync(archive)) fail(`${name} was built for updates, but there is no key to sign it`);
  console.log("no update keys: this release is not offered inside the app");
  process.exit(0);
}
if (!publicBytes || !privateBytes) fail("WINDWAKE_UPDATE_PUBLIC_KEY and WINDWAKE_UPDATE_PRIVATE_KEY belong together; one is missing");
const publicKey = readPublic(publicBytes);
const privateKey = readPrivate(privateBytes);
if (!createPublicKey(privateKey).equals(publicKey)) fail("the two update keys do not belong together");

if (!existsSync(archive)) fail(`${name} is missing`);
const plist = execFileSync("unzip", ["-p", archive, "Windwake.app/Contents/Info.plist"], { encoding: "utf8" });
const value = (field) => plist.match(new RegExp(`<key>${field}</key>\\s*<string>([^<]*)</string>`))?.[1];
if (value("CFBundleIdentifier") !== bundleID) fail("the app in the archive is not Windwake");
if (value("CFBundleShortVersionString") !== version) fail("the app in the archive has another version");
// Installed copies check the next release with the key of this one.
if (value("SUPublicEDKey") !== publicBytes.toString("base64")) fail("the app in the archive has another public key");
const build = value("CFBundleVersion");
const system = value("LSMinimumSystemVersion");
if (!build || !system) fail("the app in the archive does not say its build or the macOS it needs");

const bytes = readFileSync(archive);
const content = `<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Windwake</title>
    <sparkle:bundleIdentifier>${bundleID}</sparkle:bundleIdentifier>
    <item>
      <title>Windwake ${version}</title>
      <link>${releases}/tag/v${version}</link>
      <sparkle:version>${escape(build)}</sparkle:version>
      <sparkle:shortVersionString>${version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>${escape(system)}</sparkle:minimumSystemVersion>
      <description sparkle:format="plain-text">${plainNotes(readFileSync(notesFile, "utf8")).map(escape).join("\n")}</description>
      <enclosure url="${releases}/download/v${version}/${name}" length="${bytes.length}" type="application/octet-stream" sparkle:edSignature="${sign(null, bytes, privateKey).toString("base64")}"/>
    </item>
  </channel>
</rss>
`;
const signature = sign(null, Buffer.from(content), privateKey).toString("base64");
const feed = join(folder, "appcast.xml");
writeFileSync(feed, `${content}<!-- sparkle-signatures:\nedSignature: ${signature}\nlength: ${Buffer.byteLength(content)}\n-->\n`);

// Read again from the disk and checked only with what an installed copy has.
const written = readFileSync(feed, "utf8");
const end = written.lastIndexOf("<!-- sparkle-signatures:\n");
const signed = written.slice(0, end);
const feedSignature = written.slice(end).match(/^edSignature: (\S+)$/m)?.[1] ?? "";
const archiveSignature = signed.match(/sparkle:edSignature="([^"]+)"/)?.[1] ?? "";
if (!verify(null, Buffer.from(signed), publicKey, Buffer.from(feedSignature, "base64"))) fail("the signature of appcast.xml is wrong");
if (!verify(null, readFileSync(archive), publicKey, Buffer.from(archiveSignature, "base64"))) fail(`the signature of ${name} is wrong`);
console.log(`appcast.xml offers Windwake ${version}: ${name}, ${bytes.length} bytes, both signed and checked`);
