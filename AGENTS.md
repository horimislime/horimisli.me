# AGENTS.md

Source of https://horimisli.me: org-mode files exported to static HTML in
`out/` by Emacs (`ox-publish`). There is no Node.js or other build tool;
README.md has the basics.

## Layout

- `site-generator.el`: everything about generating the site (export backend,
  templates, archive, feed, sitemap, incremental publishing, image downsizing), plus the
  commands for writing in org-roam (`horimisli.me/export-note`,
  `horimisli.me/preview-note`).
- `og-image.el`, `og-image/`: draws the OG images of entries without `#+IMAGE`
  (title, author, date) as PNGs in Emacs Lisp only, with the fonts (OFL,
  licenses next to them) and the avatar in `og-image/`. The fonts must have
  TrueType (glyf) outlines. `avatar.ppm` is a square P6 PPM, drawn as a circle.
- `index.org`, `404.org`: the top and 404 pages.
- `entry/<slug>/content.org`: entries, with their images next to them
  (downsized to 1920px at most; published as-is).
  The ones with `#+URL` are posts on external sites (Hatena/Qiita): only listed
  in the archive; no page, not in the feed or sitemap.
- `templates/`: page markup in a Mustache subset rendered by
  `horimisli.me/render` (`{{key}}` is inserted as is: escape in the caller).
- `assets/style.css`, `favicon.png`, `.well-known/`: copied to `out/`.
- `scripts/e2e.py`: checks the deployed site (see below).
- `.github/lint/`: pinned versions of the linters for CI (see Linting).
- `out/`: the generated site. Not committed (ignored): CI builds it.

## Building and checking

```
make export      # changed files only (cache in .org-timestamps/)
make export-all  # everything from scratch (what CI runs)
make optimize-images  # downsize images in entry/ larger than 1920px in place
make serve       # Firebase Hosting emulator, http://127.0.0.1:8788
make e2e         # check the live site (URL=... for a preview channel)
make lint        # check .github/ with actionlint, shellcheck and zizmor
```

- Building requires Emacs 31.1 (Org 9.8), the same as CI, and no ImageMagick.
  Always build through `make` (`emacs --batch -Q`): running
  `horimisli.me/publish` in a configured Emacs can change the output.
- Images (png/jpg) are published as they are, so the ones in `entry/` must be
  downsized beforehand: `horimisli.me/export-note` does it for the images of
  a note, `make optimize-images` (ImageMagick) for images added to `entry/`
  directly. Both are idempotent and give the same bytes for the same original.
- `make export` exports everything when `site-generator.el`, `og-image.el`,
  `og-image/`, `templates/` or `assets/style.css` changed (OG images are drawn
  again only if the entry, `og-image.el` or `og-image/` did); the top page, archive, feed and sitemap are
  always written. It also deletes outputs whose source is gone.
- The output is reproducible: exporting unchanged sources gives the same
  `out/` (org element ids are seeded per file, PNGs carry no timestamps, feed
  and sitemap dates come from the newest entry). Keep it that way.
- After changing `site-generator.el` or `og-image.el`, byte-compile it without
  warnings:
  `emacs --batch -Q -f batch-byte-compile site-generator.el && rm site-generator.elc`.

## Making changes

1. Work on a feature branch and push it: CI builds it and deploys a preview.
2. Check that the Deploy run succeeded, then give the owner the preview URL
   and the affected pages. The owner checks every change there: wait for their
   confirmation, and do not merge on your own checks alone.
3. Once the owner has confirmed, merge it directly into `main` (fast-forward)
   and push. No pull request is needed.
4. `main` goes live at once: check that its Deploy run succeeded too.

Changes to docs only (`*.md`) do not run CI and have no preview: they can be
merged as they are.

## Deploying

`.github/workflows/deploy.yaml`, on every push (except to docs):

1. Builds `out/` with `make export-all`. Emacs 31.1 is installed with Nix
   from a tarball of `purcell/nix-emacs-ci` (not through api.github.com, which
   throttles runners). Actions and the `nix-emacs-ci` revision are pinned to
   commit hashes: keep them pinned when updating.
2. Deploys to the live channel on `main`, to a preview channel (per branch,
   expires in 7 days) on other branches. Authenticates without a key, by
   Workload Identity Federation: the provider `horimisli-me` (pool `github`,
   project `blog-70591`) accepts only this repository, and the job impersonates
   the service account `github-actions-deploy`.
3. If the push added an `entry/<slug>/content.org`, runs `scripts/e2e.py`
   against the deployed site: the newest entry of the top page, `/entry/` and
   `/feed.xml` must be dated today or later (JST). Edits to existing entries
   and posts on external sites are not checked.

`make release` runs the workflow for `main` again.

## Linting

`.github/workflows/lint.yaml` runs `make lint` on pushes that change `.github/`
or the `Makefile`. It is separate from the Deploy workflow and does not stop a
deploy.

- Run `make lint` after changing anything in `.github/`
  (`brew install actionlint shellcheck zizmor`). Fix findings rather than
  ignoring them; an unavoidable one gets a `# zizmor: ignore[rule]` or
  `# shellcheck disable=...` with the reason.
- zizmor does more checks (against GitHub) with `GH_TOKEN` set, as in CI.
- `.github/lint/requirements.txt` pins shellcheck and zizmor by hash (updated by
  Dependabot; the command to regenerate it is at its top). actionlint is pinned
  in `lint.yaml` by version and checksum: update both by hand.
- Workflows start from no or read-only `permissions`; jobs add what they need.

## Entries

```org
#+title: Title
#+DATE: 2025-07-08 00:01
#+TAGS: tag1 tag2
#+IMAGE: ./og.png
#+DRAFT: t
```

- `#+DATE` is JST, `YYYY-MM-DD HH:MM[:SS]`.
- `#+IMAGE` is the OG image, relative to the entry directory.
  `horimisli.me/export-note` resizes images of a note named `og` (`og.png`,
  `og-image.jpg`, ...; png/jpg/gif/webp) to 1200x630, cropping what does not
  fit around the center. They still need `#+IMAGE` to be used.
  Entries without it get a generated one, `out/entry/<slug>/og-card.png` (not
  committed; its URL has a hash of its contents, `?v=...`, to bust caches);
  the other pages use the profile image, `images/og_profile.jpg`.
- `#+OG_TITLE` replaces the title on the generated OG image, e.g. to break
  lines at better places: `First line \\ second line`.
- `#+URL` marks a post on an external site and is what the archive links to.
- `#+DRAFT: t` keeps the entry out of the top page, archive, feed and
  sitemap. Its page is still generated.
- The tags `share` and `blog` are not shown on pages. `#+CATEGORY` (per-category
  archives and feeds) is implemented but hidden: see `horimisli.me/categories`.
- Link to other entries with `[[site:/entry/<slug>/][title]]`: a plain
  `[[/entry/...]]` is exported as `file:///...`.
- Org markup next to Japanese text (`=code=`, `*bold*`) needs a zero-width
  space (U+200B) between them to be recognized.
- New entries are written as org-roam notes outside this repository
  (`~/Dropbox/org/roam/`). Only notes with `#+SLUG: <slug>` are exported, by
  `horimisli.me/export-note`, which overwrites `entry/<slug>/` (content.org
  and files) and runs `make export`. Edit such entries in the note, not in
  `entry/`, or the next export loses the edit. Entries without a note (most
  older ones) are edited in `entry/` directly.

## site-generator.el

- Prefix: `horimisli.me/` for public names, `horimisli.me--` for internal ones
  (`horimisli.me-html` and `horimisli.me-preview-mode` follow Emacs naming).
- It is also loaded into the owner's everyday Emacs (from `init.el` in their
  dotfiles), for the org-roam commands. Loading it must have no side effects
  beyond defining things and adding this site's projects to
  `org-publish-project-alist`; it must work both in batch and interactively.

## scripts/e2e.py

- Standard library only (Python 3.9+), so that it runs anywhere without setup.
- It finds the newest entry by markup from `templates/entry-list.html` and
  `templates/archive.html` (`<ul class="entry-list...">` followed by
  `<li><time datetime="YYYY-MM-DD">`). Update it together with them.

## Not part of the site

- `out/`, `.org-timestamps/`: build output and publish cache (ignored).
- `session.md`: the owner's local notes (ignored).
- `posts/`, `public/images`: sources of the migration from the former Next.js
  site (ignored, separate repositories).
