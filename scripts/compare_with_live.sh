#!/usr/bin/env bash
# Compare the output of `npm run org-export` with https://horimisli.me:
# - out/{feed.xml,feed-internal.xml,sitemap.xml}: whole files. Build-time values
#   (lastBuildDate, generator, lastmod of / and /entry/) are ignored.
# - out/entry/index.html (archive): date, link and title of each entry.
set -euo pipefail

cd "$(dirname "$0")/.."
site=${SITE_URL:-https://horimisli.me}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

normalize() {
  sed -E \
    -e 's|<lastBuildDate>[^<]*</lastBuildDate>|<lastBuildDate/>|' \
    -e 's|<generator>[^<]*</generator>|<generator/>|' \
    "$1" |
    # lastmod right after <loc>$site/</loc> or <loc>$site/entry/</loc>
    awk -v site="$site" '
      prev ~ "<loc>" site "/(entry/)?</loc>" { sub(/<lastmod>[^<]*<\/lastmod>/, "<lastmod/>") }
      { print; prev = $0 }'
}

# One "date<TAB>href<TAB>title" line per archive entry.
archive_entries() {
  python3 -I -c '
import html, re, sys
page = open(sys.argv[1], encoding="utf-8").read()
for li in re.findall(r"<li>(.*?)</li>", page, re.S):
    date = re.search(r"<time>([^<]*)</time>", li)
    link = re.search(r"<a [^>]*href=\"([^\"]*)\"[^>]*>(.*?)</a>", li, re.S)
    if not (date and link):
        continue
    title = re.sub(r"<!--.*?-->|<[^>]+>", "", link.group(2))
    title = " ".join(html.unescape(title).split())
    print(f"{date.group(1)}\t{link.group(1)}\t{title}")
' "$1"
}

status=0
report() {
  if diff -u --label "live/$1" --label "out/$1" "$2" "$3"; then
    echo "OK   $1"
  else
    echo "DIFF $1"
    status=1
  fi
}

for f in feed.xml feed-internal.xml sitemap.xml; do
  curl -sSfL "$site/$f" -o "$tmp/live-$f"
  report "$f" <(normalize "$tmp/live-$f") <(normalize "out/$f")
done

curl -sSfL "$site/entry/" -o "$tmp/live-archive.html"
report "entry/ (archive)" <(archive_entries "$tmp/live-archive.html") <(archive_entries out/entry/index.html)

exit $status
