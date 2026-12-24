# loki builds itself with its own manifest; `make` uses the compiler directly
# only because a loki needs a loki to bootstrap with.
TANDEM ?= tandem
LOKI   := bin/loki
SRCS   := $(wildcard src/*.tdm)
FIXTURES := $(shell find examples/workspace -name '*.tdm' -o -name 'package.tdm')

.PHONY: all test unit cli clean

all: $(LOKI)

$(LOKI): $(SRCS) package.tdm
	@mkdir -p bin
	$(TANDEM) build src/main.tdm -o $(LOKI)

unit: $(LOKI)
	$(TANDEM) run tests/data.tdm

cli: $(LOKI)
	sh tests/cli.sh $(LOKI)

# The fixtures are inputs to the CLI cases, so `make test` reruns when they move.
tests/cli.sh: $(FIXTURES)

test: unit cli

clean:
	rm -rf bin build
	rm -rf examples/workspace/app/build
