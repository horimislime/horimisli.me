#!/usr/bin/env python3
"""Check that a deployed site shows an entry of today.

python3 scripts/e2e.py [URL]   (default: https://horimisli.me)

Run by CI after deploying a push that added an entry: the newest entry of the
top page, the archive (/entry/) and /feed.xml should be dated today or later
(JST). Retries a few times in case the deployed files are not served yet.
Exits with 1 if any of them is older. Uses only the Python standard library.
"""

import re
import sys
import time
import urllib.request
import xml.etree.ElementTree as ET
from datetime import date, datetime, timedelta, timezone
from email.utils import parsedate_to_datetime

JST = timezone(timedelta(hours=9))
ATTEMPTS = 4
WAIT_SECONDS = 15

# The first <time datetime> in an entry list (templates/entry-list.html,
# templates/archive.html).
LIST_DATE_RE = re.compile(r'<ul class="entry-list[^"]*">\s*<li><time datetime="(\d{4}-\d{2}-\d{2})"')


def fetch(url):
    # A query string of its own, so that no cached response is served.
    request = urllib.request.Request(f"{url}?e2e={time.time_ns()}",
                                     headers={"User-Agent": "horimisli.me-e2e"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read().decode("utf-8")


def newest_in_list(body):
    m = LIST_DATE_RE.search(body)
    return date.fromisoformat(m.group(1)) if m else None


def newest_in_feed(body):
    dates = [parsedate_to_datetime(item.findtext("pubDate")).astimezone(JST).date()
             for item in ET.fromstring(body).iter("item")]
    return max(dates, default=None)


def check(site):
    """Problems found on SITE, as messages."""
    today = datetime.now(JST).date()
    problems = []
    for path, newest in (("/", newest_in_list), ("/entry/", newest_in_list),
                         ("/feed.xml", newest_in_feed)):
        url = site + path
        try:
            found = newest(fetch(url))
        except Exception as e:  # network errors, broken XML
            problems.append(f"{url}: {e}")
            continue
        if found is None:
            problems.append(f"{url}: no entries found")
        elif found < today:
            problems.append(f"{url}: the newest entry is of {found}, expected {today} or later")
        else:
            print(f"{url}: the newest entry is of {found}")
    return problems


def main():
    site = (sys.argv[1] if len(sys.argv) > 1 else "https://horimisli.me").rstrip("/")
    for attempt in range(1, ATTEMPTS + 1):
        problems = check(site)
        if not problems:
            print(f"e2e: OK ({site})")
            return 0
        if attempt < ATTEMPTS:
            print(f"e2e: not yet ({'; '.join(problems)}), retrying in {WAIT_SECONDS}s")
            time.sleep(WAIT_SECONDS)
    for message in problems:
        print(message, file=sys.stderr)
    print(f"e2e: {len(problems)} problem(s) on {site}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
