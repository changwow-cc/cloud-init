.PHONY: build check clean help

build:
	@bash scripts/build.sh

check: build
	@bash tests/check.sh

clean:
	@rm -f dist/init.sh dist/init.sh.sha256

help:
	@echo "Targets:"
	@echo "  make build  - Bundle src/ into single-file dist/init.sh + .sha256"
	@echo "  make check  - Run syntax checks, unit tests, bundle check, and dry-run test"
	@echo "  make clean  - Remove generated dist/ artifacts"
