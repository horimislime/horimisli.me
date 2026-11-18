# horimisli.me

This repository is the source of https://horimisli.me .

# Building

The site is exported from org-mode files with Emacs (`ox-publish`): `org/` is
published to `out/` as static HTML. Requires Emacs (Org 9.8) and ImageMagick.

```
make export   # emacs --batch -Q -l org/publish.el -f horimislime/publish
```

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
