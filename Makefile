# Build and deploy https://horimisli.me
# Requires Emacs (Org 9.8), ImageMagick for optimize-images and, for
# serving/deploying, the Firebase CLI.

.PHONY: export export-all optimize-images e2e lint serve deploy-preview deploy release release-watch

# Export what changed since the last export to out/. Everything is exported
# again when site-generator.el, og-image.el, og-image/, templates/ or
# assets/style.css changed.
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

# Check that the deployed site shows an entry of today (run by CI after
# deploying a new entry): make e2e [URL=https://...web.app]
URL ?= https://horimisli.me
e2e:
	python3 scripts/e2e.py $(URL)

# Check the GitHub Actions workflows and the Dependabot config (run by CI too).
# Needs actionlint, shellcheck and zizmor. Without shellcheck, actionlint would
# silently skip the scripts in the workflows.
lint:
	@command -v shellcheck >/dev/null || { echo 'shellcheck is not installed' >&2; exit 1; }
	actionlint
	zizmor .github

# Serve out/ like Firebase Hosting does: http://127.0.0.1:8788
serve:
	firebase emulators:start --only hosting

# Deploy out/ from this machine. Usually pushing is enough: GitHub Actions
# builds and deploys the site (main: live, other branches: preview channel).
deploy-preview:
	firebase hosting:channel:deploy preview --expires 7d

deploy:
	firebase deploy --only hosting

# Run the Deploy workflow on GitHub for main (builds and deploys the live site).
release:
	gh workflow run deploy.yaml --ref main

release-watch: release
	gh run list --workflow=deploy.yaml --json=databaseId --limit=1 --jq '.[].databaseId' \
	  | xargs -IJOB_ID gh run watch JOB_ID
