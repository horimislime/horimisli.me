# Build and deploy https://horimisli.me
# Requires Emacs (Org 9.8), ImageMagick for optimize-images and, for
# serving/deploying, the Firebase CLI.

.PHONY: export export-all optimize-images serve deploy-preview deploy release release-watch

# Export what changed since the last export to out/. Everything is exported
# again when site-generator.el, templates/ or assets/style.css changed.
export:
	emacs --batch -Q -l site-generator.el -f horimisli.me/publish

# Export everything from scratch, ignoring the timestamp cache (.org-timestamps/).
export-all:
	rm -rf out .org-timestamps
	emacs --batch -Q -l site-generator.el -f horimisli.me/publish-all

# Downsize the images in entry/ larger than 1920px in place (needs ImageMagick).
# Images are published as-is; horimisli.me/export-note downsizes those of notes.
optimize-images:
	emacs --batch -Q -l site-generator.el -f horimisli.me/optimize-images

# Serve out/ like Firebase Hosting does: http://127.0.0.1:8788
serve:
	firebase emulators:start --only hosting

# Deploy out/ from this machine. Usually pushing out/ is enough: GitHub
# Actions deploys it (main: live, other branches: preview channel).
deploy-preview:
	firebase hosting:channel:deploy preview --expires 7d

deploy:
	firebase deploy --only hosting

# Run the Release workflow on GitHub (deploys out/ of main).
release:
	gh workflow run release.yml

release-watch: release
	gh run list --workflow=release.yml --json=databaseId --limit=1 --jq '.[].databaseId' \
	  | xargs -IJOB_ID gh run watch JOB_ID
