# horimisli.me

[![Build Status](https://github.com/horimislime/horimisli.me/workflows/CI/badge.svg)](https://github.com/horimislime/horimisli.me) ![Dependabot Badge](https://api.dependabot.com/badges/status?host=github&repo=horimislime/horimisli.me) ![Lighthouse CI](.assets/lighthouse.svg)

This repository is the source of https://horimisli.me .

# Building

The site is exported from org-mode files with Emacs (`ox-publish`): `org/` is
published to `out/` as static HTML. Requires Emacs (Org 9.8) and ImageMagick.

```
npm run org-export   # emacs --batch -Q -l org/publish.el -f horimislime/publish
```

`out/` is committed. Pushing changes to `out/` deploys it to Firebase Hosting:
the live channel on `main`, a preview channel on other branches.

To preview locally:

```
firebase emulators:start --only hosting   # http://127.0.0.1:8788
```

# License

MIT
