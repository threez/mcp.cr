.PHONY: fmt fmtcheck lint docs spec conformance conformance-suite clean version tag all

all: fmt lint docs spec

fmt:
	crystal tool format

fmtcheck:
	crystal tool format --check

spec:
	crystal spec --order=random

# Validates every message the server sends (per supported revision) against
# the official MCP JSON schemas in spec/fixtures/schema. Needs python3.11+.
PYTHON ?= python3.11
.venv/bin/python:
	$(PYTHON) -m venv .venv
	.venv/bin/pip install -q jsonschema

conformance: .venv/bin/python
	MCP_CONFORMANCE_OUT=conformance.jsonl crystal spec spec/conformance_spec.cr
	.venv/bin/python script/validate_schema.py conformance.jsonl spec/fixtures/schema

# Runs the official MCP conformance suite (needs Node.js) against the
# fixture server in examples/conformance_server.cr, once per revision.
# Client scenarios run individually; the OAuth extension scenarios
# (client credentials, DPoP, enterprise, workload identity) are out of scope.
CONFORMANCE ?= npx -y @modelcontextprotocol/conformance@0.2.0
conformance-suite:
	mkdir -p bin
	crystal build examples/conformance_server.cr -o bin/conformance_server
	crystal build examples/conformance_client.cr -o bin/conformance_client
	bin/conformance_server --port 3917 & PID=$$!; sleep 1; \
	status=0; \
	for v in 2026-07-28 2025-11-25 2025-06-18; do \
		$(CONFORMANCE) server --url http://localhost:3917/mcp --spec-version $$v --suite all || status=1; \
	done; \
	kill $$PID; \
	for s in tools_call request-metadata sep-2322-client-request-state http-standard-headers http-custom-headers \
	         http-invalid-tool-headers json-schema-ref-no-deref json-schema-2020-12-preservation; do \
		$(CONFORMANCE) client --command bin/conformance_client --scenario $$s --spec-version 2026-07-28 || status=1; \
	done; \
	for s in initialize tools_call elicitation-sep1034-client-defaults sse-retry json-schema-2020-12-preservation; do \
		$(CONFORMANCE) client --command bin/conformance_client --scenario $$s --spec-version 2025-11-25 || status=1; \
	done; \
	for s in initialize tools_call; do \
		$(CONFORMANCE) client --command bin/conformance_client --scenario $$s --spec-version 2025-06-18 || status=1; \
	done; \
	for s in metadata-default metadata-var1 metadata-var2 metadata-var3 basic-cimd scope-from-www-authenticate \
	         scope-from-scopes-supported scope-omitted-when-undefined scope-step-up scope-retry-limit \
	         token-endpoint-auth-basic token-endpoint-auth-post token-endpoint-auth-none pre-registration \
	         resource-mismatch offline-access-scope offline-access-not-supported authorization-server-migration \
	         iss-supported iss-not-advertised iss-supported-missing iss-wrong-issuer iss-unexpected iss-normalized \
	         metadata-issuer-mismatch; do \
		$(CONFORMANCE) client --command bin/conformance_client --scenario auth/$$s --spec-version 2026-07-28 || status=1; \
	done; \
	for s in 2025-03-26-oauth-metadata-backcompat 2025-03-26-oauth-endpoint-fallback; do \
		$(CONFORMANCE) client --command bin/conformance_client --scenario auth/$$s --spec-version 2025-03-26 || status=1; \
	done; \
	exit $$status

AMEBA=./lib/ameba/bin/ameba

$(AMEBA): $(AMEBA).cr
	crystal build -o $@ $(AMEBA).cr

lint: $(AMEBA)
	$(AMEBA)

docs:
	crystal docs

clean:
	rm -rf docs/ conformance.jsonl

# Sync the VERSION constant in src/ to match shard.yml's version field.
# Bump shard.yml's version first, then run `make version`.
version:
	@V=$$(grep '^version:' shard.yml | sed -E 's/^version:[[:space:]]*//'); \
	for f in $$(grep -rl '^[[:space:]]*VERSION[[:space:]]*=[[:space:]]*"[^"]*"' src/ 2>/dev/null); do \
		sed -E "s/^([[:space:]]*VERSION[[:space:]]*=[[:space:]]*)\"[^\"]*\"/\\1\"$$V\"/" "$$f" > "$$f.tmp" && mv "$$f.tmp" "$$f"; \
		echo "updated $$f to $$V"; \
	done

# Create an annotated git tag "vX.Y.Z" from shard.yml's version field.
tag:
	@V=$$(grep '^version:' shard.yml | sed -E 's/^version:[[:space:]]*//'); \
	git tag -a "v$$V" -m "Release v$$V"; \
	echo "tagged v$$V"
