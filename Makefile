PYTHON ?= $(shell for p in python3.13 python3.12 "$$HOME/.local/bin/python3.13" "$$HOME/.local/bin/python3.12" python3; do command -v "$$p" 2>/dev/null && break; done)

PY_CHECK = import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)

APP_BUILT := app/build/OxEarth.app
APP_INSTALLED := /Applications/OxEarth.app

# The only captures the website uses; README-only posters stay in assets/.
SITE_SHOTS := oxearth-popover-light oxearth-popover-dark oxearth-onboarding-light oxearth-onboarding-dark oxearth-confirm-light oxearth-confirm-dark
SITE_PUBLIC_ASSETS := $(SITE_SHOTS) oxearth-og

.PHONY: venv venv-base venv-dev app app-stable app-debug install run-app test test-py test-swift probe-site shots assets bench bench-clocks site clean e2e bench-pointer dmg

# Create .venv with Python >= 3.9 and install the runtime package (no [dev] extras).
# Every step fails loudly; nothing here is allowed to be skipped silently.
venv-base:
	@test -n "$(PYTHON)" || { echo "error: no Python found; install Python 3.9+ or run: make PYTHON=/path/to/python3 $(MAKECMDGOALS)" >&2; exit 1; }
	@"$(PYTHON)" -c '$(PY_CHECK)' || { echo "error: $(PYTHON) is older than Python 3.9" >&2; exit 1; }
	@test -x .venv/bin/python || "$(PYTHON)" -m venv .venv
	@.venv/bin/python -c '$(PY_CHECK)' || { echo "error: .venv uses Python older than 3.9; run: rm -rf .venv" >&2; exit 1; }

venv: venv-base
	.venv/bin/python -m pip install --quiet -e .
	@test -x .venv/bin/oxearth || { echo "error: .venv/bin/oxearth was not created" >&2; exit 1; }

venv-dev: venv-base
	.venv/bin/python -m pip install --quiet -e ".[dev]"
	@test -x .venv/bin/oxearth || { echo "error: .venv/bin/oxearth was not created" >&2; exit 1; }

app: app-stable

app-stable: venv
	cd app && OXEARTH_LOCAL_SIGN=1 OXEARTH_CONFIG=release ./scripts/bundle.sh

app-debug: venv
	cd app && OXEARTH_LOCAL_SIGN=1 OXEARTH_CONFIG=debug ./scripts/bundle.sh

install: app-stable
	rm -rf $(APP_INSTALLED) && ditto $(APP_BUILT) $(APP_INSTALLED) && codesign --verify --strict $(APP_INSTALLED)

run-app:
	@if [ -d $(APP_INSTALLED) ]; then open $(APP_INSTALLED); \
	elif [ -d $(APP_BUILT) ]; then open $(APP_BUILT); \
	else echo "error: OxEarth.app not found; run 'make app' or 'make install' first" >&2; exit 1; fi

test: test-py test-swift

test-py: venv-dev
	.venv/bin/python -m pytest -v

test-swift:
	cd app && ./scripts/test.sh

probe-site: venv
	.venv/bin/python scripts/probe_site.py

# Render the SwiftUI app captures into assets/ and copy only the 6 site captures into the website.
shots:
	@test -x $(APP_BUILT)/Contents/MacOS/OxEarthApp || { echo "error: $(APP_BUILT) missing; run 'make app' first" >&2; exit 1; }
	./$(APP_BUILT)/Contents/MacOS/OxEarthApp --render-assets assets
	cp $(foreach s,$(SITE_SHOTS),assets/$(s).png) website/public/assets/

# Regenerate README posters + OG image, render SwiftUI captures, and keep only approved assets in website/public/assets/.
assets: venv
	.venv/bin/python scripts/render_assets.py
	$(MAKE) shots
	@for f in website/public/assets/*.png website/public/assets/*.gif; do \
	  [ -e "$$f" ] || continue; \
	  case " $(SITE_PUBLIC_ASSETS) " in *" $$(basename "$$f" .png) "*) ;; *) rm -f "$$f";; esac; \
	done

bench: venv
	.venv/bin/python scripts/bench.py --runs 10 --offline

bench-clocks: venv
	.venv/bin/python scripts/bench_clocks.py --runs 25 --out benchmarks/local-runtime.json

clean:
	find . -type d \( -name .git -prune -o \( -name __pycache__ -o -name .pytest_cache \) -prune -exec rm -rf {} + \)
	rm -rf app/.build dist

e2e: venv
	bash app/scripts/e2e_background.sh
	bash app/scripts/e2e_scroll_notes.sh
	bash app/scripts/e2e_guide.sh
	bash app/scripts/e2e_privacy.sh
	$(MAKE) bench-pointer

bench-pointer: venv
	.venv/bin/python scripts/bench_pointer.py

dmg:
	bash scripts/build_dmg.sh

site:
	python3 -m http.server 8090 --directory website/public
