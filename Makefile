# loki builds itself with its own manifest; `make` uses the compiler directly
# only because a loki needs a loki to bootstrap with.
TANDEM ?= tandem
LOKI   := bin/loki
SRCS   := $(filter-out src/stamp.tdm,$(wildcard src/*.tdm))
BUILD  := $(shell git rev-parse HEAD 2>/dev/null || echo dev)
STAMP  := src/stamp.tdm
FIXTURES := $(shell find examples/workspace -name '*.tdm' -o -name 'package.tdm')

.PHONY: all test unit cli release-check clean FORCE

all: $(LOKI)

$(STAMP): FORCE
	@mkdir -p src
	@printf 'export const BUILD = "%s";\n' "$(BUILD)" > $(STAMP).tmp
	@if cmp -s $(STAMP).tmp $(STAMP) 2>/dev/null; then rm -f $(STAMP).tmp; else mv $(STAMP).tmp $(STAMP); fi

$(LOKI): $(SRCS) package.tdm $(STAMP)
	@mkdir -p bin
	$(TANDEM) build src/main.tdm -o $(LOKI)

unit: $(LOKI)
	$(TANDEM) run tests/data.tdm

cli: $(LOKI)
	sh tests/cli.sh $(LOKI)

release-check: $(LOKI)
	sh tests/release.sh $(LOKI)

# The fixtures are inputs to the CLI cases, so `make test` reruns when they move.
tests/cli.sh: $(FIXTURES)

test: unit cli

clean:
	rm -rf bin build $(STAMP)
	rm -rf examples/workspace/app/build
