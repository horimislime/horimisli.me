// Migrate posts/blog/<year>/<slug>/content.{md,org} to org/entry/<slug>/.
//
// - Markdown is converted to org with pandoc (+ md-to-org.lua).
// - Attachments in the post directory are copied as-is.
// - Images referenced as /images/... (body or OG image) are copied from the
//   images submodule (public/images) into the entry directory and rewritten
//   to ./<file>, so every entry is self-contained.
// - [[/entry/...]] links are rewritten to [[site:/entry/...]].
//
// Posts published on external sites (posts/{hatena,qiita}_exports/**/content.md)
// go to org/external/<slug>.org with their URL in #+URL. They are listed in the
// archive as links to the external site and not published as pages.
//
// Usage: node scripts/migrate_posts_to_org.ts
import { spawnSync } from 'child_process';
import fs from 'fs';
import matter from 'gray-matter';
import path from 'path';

const root = process.cwd();
const srcRoot = path.join(root, 'posts/blog');
const destRoot = path.join(root, 'org/entry');
const externalSrcRoots = ['posts/hatena_exports', 'posts/qiita_exports'].map((d) => path.join(root, d));
const externalDestRoot = path.join(root, 'org/external');
const imagesRoot = path.join(root, 'public');
const luaFilter = path.join(root, 'scripts/md-to-org.lua');

const warnings: string[] = [];

const pad = (n: number) => String(n).padStart(2, '0');

// Normalize a front matter date to "YYYY-MM-DD HH:MM[:SS]" in JST.
// The Next.js site interpreted dates as JST, except unquoted
// "YYYY-MM-DD HH:MM:SS" (no offset), which YAML parses as UTC.
const normalizeDate = (raw: string): string => {
  const quoted = /^["']/.test(raw);
  const s = raw.replace(/^["']|["']$/g, '').trim();
  const m = s.match(
    /^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{1,2}):(\d{2})(?::(\d{2}))?)?(?:\s*([+-]\d{2}):?(\d{2}))?$/,
  );
  if (!m) throw new Error(`Unknown date format: ${raw}`);
  const [, y, mo, d, h = '0', mi = '0', sec, oh, om] = m;
  let offsetMin = 9 * 60;
  if (oh) {
    offsetMin = Number(oh) * 60 + Math.sign(Number(oh)) * Number(om);
  } else if (sec !== undefined && !quoted) {
    offsetMin = 0;
  }
  const utc =
    Date.UTC(+y, +mo - 1, +d, +h, +mi, Number(sec ?? 0)) - offsetMin * 60000;
  const jst = new Date(utc + 9 * 3600000);
  const date = `${jst.getUTCFullYear()}-${pad(jst.getUTCMonth() + 1)}-${pad(jst.getUTCDate())}`;
  const time = `${pad(jst.getUTCHours())}:${pad(jst.getUTCMinutes())}`;
  const seconds = jst.getUTCSeconds();
  return `${date} ${time}${seconds ? `:${pad(seconds)}` : ''}`;
};

const toList = (v: unknown): string[] =>
  v === undefined || v === null
    ? []
    : Array.isArray(v)
      ? v.map(String)
      : String(v).split(/[\s,]+/).filter(Boolean);

const mdToOrg = (file: string): string => {
  const text = fs.readFileSync(file, 'utf8');
  const fm = matter(text);
  const rawDate = text.match(/^(?:date|Date):\s*(.+)$/m)?.[1].trim();
  if (!rawDate) throw new Error(`No date: ${file}`);

  const pandoc = spawnSync(
    'pandoc',
    // No autolinking of bare URLs / e-mail addresses: the Next.js site
    // rendered them as plain text, and pandoc would nest links in link
    // descriptions ([site - http://...](http://...)) or link "icon@2x.png".
    ['-f', 'gfm-autolink_bare_uris', '-t', 'org', '--wrap=preserve', `--lua-filter=${luaFilter}`],
    { input: fm.content, encoding: 'utf8' },
  );
  if (pandoc.status !== 0) throw new Error(`pandoc failed: ${file}\n${pandoc.stderr}`);

  const tags = [
    ...toList(fm.data['category']),
    ...toList(fm.data['Category']),
    ...toList(fm.data['categories']),
    ...toList(fm.data['tags']),
  ];
  const header = [
    `#+title: ${fm.data['title'] ?? fm.data['Title']}`,
    `#+DATE: ${normalizeDate(rawDate)}`,
    tags.length ? `#+TAGS: ${[...new Set(tags)].join(' ')}` : undefined,
    fm.data['image'] ? `#+IMAGE: ${fm.data['image']}` : undefined,
    fm.data['URL'] ? `#+URL: ${fm.data['URL']}` : undefined,
    fm.data['published'] === false ? '#+DRAFT: t' : undefined,
  ].filter((l) => l !== undefined);
  // md-to-org.lua emits images as raw blocks, which pandoc does not separate
  // from the following block. Without a blank line the image would be part of
  // the next paragraph and lose its caption.
  const body = pandoc.stdout.replace(/^(#\+ATTR_HTML: .*\n\[\[[^\]\n]+\]\])\n(?!\n)/gm, '$1\n\n');
  return `${header.join('\n')}\n\n${body}`;
};

// Copy public/images/... into the entry directory and return "./<file>".
const localizeImage = (ref: string, slug: string, destDir: string): string => {
  const name = path.basename(ref);
  const dest = path.join(destDir, name);
  if (!fs.existsSync(dest)) {
    const src = path.join(imagesRoot, ref);
    if (!fs.existsSync(src)) {
      warnings.push(`${slug}: image not found: ${ref}`);
      return ref;
    }
    fs.copyFileSync(src, dest);
  }
  return `./${name}`;
};

const rewrite = (org: string, slug: string, destDir: string): string =>
  org
    .replace(/^(#\+IMAGE:\s*)(\/images\/\S+)/im, (_, k, ref) => k + localizeImage(ref, slug, destDir))
    .replace(/\[\[(?:file:)?(\/images\/[^\]]+)\]/g, (_, ref) => `[[${localizeImage(ref, slug, destDir)}]`)
    .replace(/\[\[(?:file:)?\/entry\//g, '[[site:/entry/');

const entries = fs
  .readdirSync(srcRoot)
  .filter((y) => /^\d{4}$/.test(y))
  .flatMap((y) =>
    fs
      .readdirSync(path.join(srcRoot, y))
      .filter((s) => !s.startsWith('.'))
      .map((s) => path.join(srcRoot, y, s)),
  );

for (const dir of entries) {
  const slug = path.basename(dir);
  const files = fs.readdirSync(dir);
  const content = files.find((f) => f === 'content.org') ?? files.find((f) => f === 'content.md');
  if (!content) {
    warnings.push(`${slug}: no content file`);
    continue;
  }
  const destDir = path.join(destRoot, slug);
  fs.mkdirSync(destDir, { recursive: true });
  for (const f of files) {
    if (f.startsWith('.') || f.startsWith('content.')) continue;
    fs.copyFileSync(path.join(dir, f), path.join(destDir, f));
  }
  const src = path.join(dir, content);
  const org = content.endsWith('.md') ? mdToOrg(src) : fs.readFileSync(src, 'utf8');
  fs.writeFileSync(path.join(destDir, 'content.org'), rewrite(org, slug, destDir));
}

const findContents = (dir: string): string[] =>
  fs.readdirSync(dir, { withFileTypes: true }).flatMap((d) =>
    d.isDirectory()
      ? findContents(path.join(dir, d.name))
      : d.name === 'content.md'
        ? [path.join(dir, d.name)]
        : [],
  );

const externals = externalSrcRoots.flatMap(findContents);
fs.mkdirSync(externalDestRoot, { recursive: true });
for (const src of externals) {
  const slug = path.basename(path.dirname(src));
  fs.writeFileSync(path.join(externalDestRoot, `${slug}.org`), mdToOrg(src));
}

console.log(`Migrated ${entries.length} entries to ${path.relative(root, destRoot)}`);
console.log(`Migrated ${externals.length} external entries to ${path.relative(root, externalDestRoot)}`);
for (const w of warnings) console.warn(`warning: ${w}`);
