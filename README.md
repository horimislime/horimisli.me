# horimisli.me

This repository is the source of https://horimisli.me .

# Building

The site is exported from the org-mode files in this repository with Emacs
(`ox-publish`, configured in `site-generator.el`) to `out/` as static HTML. Requires
Emacs (Org 9.8) and ImageMagick.

```
make export   # emacs --batch -Q -l site-generator.el -f horimisli.me/publish
```

Entries live in `entry/<slug>/content.org`. `#+CATEGORY:` (`blog`, the default,
`diary` or `photos`) decides which archive (`/entry/<category>/`) and feed
(`/entry/<category>/feed.xml`) they appear in; `/entry/` and `/feed.xml` have
all of them.

`out/` is committed. Pushing changes to `out/` deploys it to Firebase Hosting:
the live channel on `main`, a preview channel on other branches.

To preview locally:

```
make serve    # http://127.0.0.1:8788
```

See the `Makefile` for deploying from your machine (`make deploy-preview`,
`make deploy`).

# License

MIT
