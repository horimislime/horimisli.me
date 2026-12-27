# horimisli.me

This repository is the source of https://horimisli.me .

# Building

The site is exported from the org-mode files in this repository with Emacs
(`ox-publish`, configured in `site-generator.el`) to `out/` as static HTML. Requires
Emacs (Org 9.8). Images in `entry/` are downsized beforehand with ImageMagick
(`make optimize-images`, or `horimisli.me/export-note` for org-roam notes).
OG images of entries without one are drawn by `og-image.el`, also in Emacs only.

```
make export   # emacs --batch -Q -l site-generator.el -f horimisli.me/publish
```

Entries live in `entry/<slug>/content.org`. `/entry/` lists all of them and
`/feed.xml` has the latest. Per-category archives and feeds (`#+CATEGORY:`) are
implemented but hidden for now: see `horimisli.me/categories` in `site-generator.el`.

`out/` is not committed: GitHub Actions builds the site on every push and
deploys it to Firebase Hosting, the live channel on `main` and a preview channel
on other branches (`.github/workflows/deploy.yaml`).

To preview locally:

```
make serve    # http://127.0.0.1:8788
```

See the `Makefile` for deploying from your machine (`make deploy-preview`,
`make deploy`).

# License

MIT
