# anthropic-sdk-pharo — Claude SDK for Pharo
#
# Image lifecycle:
#   make setup      — download Pharo VM + image, load all packages
#   make start      — launch Pharo with eval server on :$(PORT) (default 8422)
#   make stop       — stop the image on :$(PORT)
#   EVAL_PORT=8423 make start — second image on a different port
#   make rebuild    — fresh image from scratch
#
# Development:
#   make filein     — reload all Tonel packages into running image
#   make eval       — interactive Smalltalk eval
#   make test       — run Messaging SDK tests (ClaudeMessagingTestSuite)
#   make lint       — lint all SDK classes
#   make lint-md    — markdownlint all **/*.md (mirrors the docs CI gate)
#   make sync-ref   — reattach Iceberg working copy reference commit to HEAD
#   make check      — verify all packages loaded + Iceberg working copy clean
#   make drift      — compare in-image methods vs on-disk Tonel
#   make status     — health check
#   make transcript — read Pharo Transcript
#   make spec       — build claude-sdk-specification PDFs (requires pdflatex)

PHARO_VERSION := 120
PORT := $(or $(EVAL_PORT),8422)
IMAGE_DIR := $(CURDIR)/pharo
IMAGE := $(IMAGE_DIR)/Pharo.image
CHANGES := $(IMAGE_DIR)/Pharo.changes
VM := $(IMAGE_DIR)/pharo          # headless eval path (get.pharo.org installer symlink)
VM_UI := $(IMAGE_DIR)/pharo-ui   # GUI launcher (not used in this repo)
PID_FILE := $(CURDIR)/.pharo-$(PORT).pid
LOG_FILE := $(CURDIR)/.pharo-$(PORT).log
SRC_DIR := $(CURDIR)/src
URL := http://localhost:$(PORT)/repl
CURL := curl -s -X POST $(URL) -H "Content-Type: text/plain"

# Tonel packages — auto-discovered from src/ directories containing package.st.
# Dependency priority (lower number loads first): PharoKeyring=10, Types=20,
# Errors/Streaming=30, Observability=35, Files/MCP/Skills=39, Client=40, Tools=42, Examples=43,
# *-Tests=100.
# Client loads before Tools (Client=40, Tools=42) — Tools adds extension methods
# to ClaudeMessageRequest; the host class must exist before extensions compile.
# This matches the production claude-agent-sdk-smalltalk Makefile exactly.
# Iceberg repos are matched by checkout location, not by name: a clone's directory
# name (and so its Iceberg name) need not be anthropic-sdk-pharo.
ICEBERG_REPO_MATCH := [ :r | r location notNil and: [ r location resolve fullName = '$(CURDIR)' asFileReference resolve fullName ] ]
LOAD_PACKAGES_EXPR := | dir allPkgs priority sorted lfCount | dir := '$(SRC_DIR)' asFileReference. IceRepository registry detect: $(ICEBERG_REPO_MATCH) ifNone: [ | r | r := IceRepositoryCreator new location: '$(CURDIR)' asFileReference; createRepository. r register. r ]. allPkgs := (dir children select: [ :d | d isDirectory and: [ (d / 'package.st') exists ] ]) collect: [ :d | d basename ]. priority := Dictionary new. priority at: 'PharoKeyring' put: 10. priority at: 'Claude-Messaging-Types' put: 20. priority at: 'Claude-Messaging-Errors' put: 30. priority at: 'Claude-Messaging-Observability' put: 35. priority at: 'Claude-Messaging-Streaming' put: 30. priority at: 'Claude-Messaging-Files' put: 39. priority at: 'Claude-Messaging-MCP' put: 39. priority at: 'Claude-Messaging-Skills' put: 39. priority at: 'Claude-Messaging-Client' put: 40. priority at: 'Claude-Messaging-Tools' put: 42. priority at: 'Claude-Messaging-Examples' put: 43. sorted := allPkgs sorted: [ :a :b | | pa pb | pa := priority at: a ifAbsent: [ (a endsWith: '-Tests') ifTrue: [ 100 ] ifFalse: [ 50 ] ]. pb := priority at: b ifAbsent: [ (b endsWith: '-Tests') ifTrue: [ 100 ] ifFalse: [ 50 ] ]. pa = pb ifTrue: [ a < b ] ifFalse: [ pa < pb ] ]. sorted do: [ :name | | reader version | Transcript show: 'Loading package: ', name; cr. reader := TonelReader on: dir fileName: name. version := reader version. MCPackageLoader updatePackage: (MCPackage named: name) withSnapshot: version snapshot ]. lfCount := 0. Smalltalk globals allClasses do: [ :cls | ((cls package name beginsWith: 'Claude') or: [ cls package name beginsWith: 'PharoKeyring' ]) ifTrue: [ (cls methods, cls class methods) do: [ :m | | src | src := m sourceCode. (src includesSubstring: String lf) ifTrue: [ cls compile: (src copyReplaceAll: String lf with: String cr) classified: m protocolName. lfCount := lfCount + 1 ] ] ] ]. 'Loaded ', sorted size printString, ' packages, normalized ', lfCount printString, ' methods'

# punt-observe-pharo (PuntLog, PuntTelemetry) and its pinned upstreams, loaded
# from the local clones scripts/fetch-observe makes. Must precede the Tonel
# load: Claude-Messaging-Observability subclasses PuntLog and PuntTelemetry classes.
UPSTREAM_DIR := $(CURDIR)/.tmp/upstream
LOAD_OBSERVE_EXPR := | local | local := [ :name | 'gitlocal://$(UPSTREAM_DIR)/', name, '/src' ]. Metacello new baseline: 'SQLite3'; repository: (local value: 'sqlite'); load: 'Core'. Metacello new baseline: 'GRPC'; repository: (local value: 'grpc'); load. Metacello new baseline: 'PharoBackwardCompatibility'; repository: (local value: 'compat'); load. Metacello new baseline: 'OpenTelemetry'; repository: (local value: 'otel'); onConflictUseLoaded; load: \#('traces' 'metrics'). Metacello new baseline: 'PuntObserve'; repository: 'tonel://$(UPSTREAM_DIR)/punt-observe/src'; onConflictUseLoaded; load. 'PuntObserve loaded'

.PHONY: setup start stop save rebuild filein eval smoke smoke-image test test-fast test-full test-gates test-handoff-snapshot ensure-image ensure-observe gate-lint gate-check gate-test-fast status lint lint-md drift sync-ref check check-packages check-baseline transcript spec clean clean-image

# ── Setup ──────────────────────────────────────────────

$(IMAGE_DIR):
	mkdir -p $(IMAGE_DIR)

$(VM): | $(IMAGE_DIR)
	@echo ">> Downloading Pharo $(PHARO_VERSION)..."
	cd $(IMAGE_DIR) && curl -fsSL https://get.pharo.org/64/$(PHARO_VERSION)+vm | bash
	@echo "  ok Pharo downloaded"

# HTTPS (not plaintext HTTP) for the image download: the zip is unzipped and
# executed as a VM image, so a MITM on plaintext HTTP could substitute a
# malicious image (arbitrary code execution). HTTPS gives transport
# authenticity. Checksum pinning is infeasible here — files.pharo.org
# /get-files serves a rolling "latest" image per version (no stable hash) and
# publishes no .sha256 sidecar, so there is no upstream-published digest to pin.
$(IMAGE): $(VM)
	@echo ">> Downloading fresh Pharo $(PHARO_VERSION) image..."
	cd $(IMAGE_DIR) && curl -fsSL https://files.pharo.org/get-files/$(PHARO_VERSION)/pharoImage-x86_64.zip -o image.zip \
		&& rm -f Pharo.image Pharo.changes \
		&& unzip -o image.zip \
		&& mv Pharo*.image Pharo.image \
		&& mv Pharo*.changes Pharo.changes \
		&& rm -f image.zip
	@echo "  ok Fresh image ready"

setup: $(IMAGE)
	@echo ">> Loading punt-observe-pharo (PuntLog, PuntTelemetry)..."
	scripts/fetch-observe --with-postern
	$(VM) --headless $(IMAGE) eval --save "$(LOAD_OBSERVE_EXPR)"
	@echo ">> Loading Postern (eval server) via Metacello..."
	$(VM) --headless $(IMAGE) eval --save "| repository | repository := 'gitlocal://$(UPSTREAM_DIR)/postern/src'. (MetacelloProjectRegistration registrationForClassNamed: 'BaselineOfPostern' ifAbsent: [ nil ]) ifNotNil: [ :registration | registration unregisterProject ]. Metacello new baseline: 'Postern'; repository: repository; get. Metacello new baseline: 'Postern'; repository: repository; onConflictUseLoaded; load"
	@echo "  ok Postern loaded"
	@echo ">> Loading Tonel packages into image..."
	$(VM) --headless $(IMAGE) eval --save "$(LOAD_PACKAGES_EXPR)"
	@echo "  ok All packages loaded and image saved"

# ── Run ────────────────────────────────────────────────

start: $(IMAGE)
	@if [ -f $(PID_FILE) ] && kill -0 $$(cat $(PID_FILE)) 2>/dev/null; then \
		echo "Pharo already running (PID $$(cat $(PID_FILE)))"; \
	else \
		if $(CURL) -f -d "'ping'" >/dev/null 2>&1; then \
			echo "FAIL: port $(PORT) already in use"; \
			exit 1; \
		fi; \
		echo ">> Starting Pharo on port $(PORT)..."; \
		DISPLAY=$${DISPLAY:-:1} $(VM) $(IMAGE) eval --no-quit \
			"PosternServer startOn: $(PORT)" \
			> $(LOG_FILE) 2>&1 & \
		echo $$! > $(PID_FILE); \
		for i in $$(seq 1 30); do \
			if $(CURL) -d "'ready'" >/dev/null 2>&1; then \
				echo "  ok Eval server ready on port $(PORT)"; \
				exit 0; \
			fi; \
			sleep 1; \
		done; \
		echo "  FAIL Server did not start. Check $(LOG_FILE)"; \
		exit 1; \
	fi

stop:
	@if [ -f $(PID_FILE) ]; then \
		PID=$$(cat $(PID_FILE)); \
		if kill -0 $$PID 2>/dev/null; then \
			echo ">> Stopping Pharo on port $(PORT) (PID $$PID)..."; \
			kill $$PID 2>/dev/null || true; \
			sleep 2; \
			kill -0 $$PID 2>/dev/null && kill -9 $$PID 2>/dev/null || true; \
		fi; \
		rm -f $(PID_FILE); \
		echo "  ok Stopped (port $(PORT))"; \
	else \
		echo "  No PID file for port $(PORT) — nothing to stop"; \
	fi

save:
	@$(CURL) -d "Smalltalk snapshot: true andQuit: false" >/dev/null
	@echo "  ok Image saved"

rebuild: stop clean-image setup
	@echo "  ok Fresh image rebuilt"

# ── Lifecycle gates (ethos commit/handoff checks) ──────
# The gate-* targets make sure the eval server is up before running the
# real target. A running server is used as is. A stopped one is started from
# the existing image and synced with src/ via filein, so the gate checks the
# working tree. No image at all is a setup error: building one downloads Pharo.

ensure-image:
	@if $(CURL) -f -d "'ping'" >/dev/null 2>&1; then exit 0; fi; \
	if [ ! -f $(IMAGE) ]; then \
		echo "FAIL: no Pharo image at $(IMAGE); run 'make setup' first"; exit 1; \
	fi; \
	$(MAKE) --no-print-directory ensure-observe || { echo "FAIL: could not load punt-observe-pharo into $(IMAGE)"; exit 1; }; \
	$(MAKE) --no-print-directory start || { echo "FAIL: could not start the eval server (see $(LOG_FILE))"; exit 1; }; \
	RESULT=$$($(CURL) -f -d "$(LOAD_PACKAGES_EXPR)") && \
	printf '%s\n' "$$RESULT" | grep -Eq "^'?Loaded [0-9]+ packages, normalized [0-9]+ methods'?$$" \
		|| { echo "FAIL: could not file in src/ (reload failed or returned an invalid summary)"; exit 1; }; \
	$(MAKE) --no-print-directory sync-ref >/dev/null

# An image built before Claude-Messaging-Observability adopted punt-observe-pharo
# has no PuntLog or PuntTelemetry. Filing src/ into it leaves the Observability
# classes referring to undeclared globals, which lint and the tests report.
# Load the pinned punt-observe-pharo into the stopped image (as `make setup`
# does) when it is missing; an image that has it is left alone.
OBSERVE_PROBE := (Smalltalk globals includesKey: \#BaselineOfPuntObserve) printString
ensure-observe:
	@if $(VM) --headless $(IMAGE) eval "$(OBSERVE_PROBE)" | grep -q true; then exit 0; fi; \
	echo ">> Loading punt-observe-pharo (PuntLog, PuntTelemetry) into $(IMAGE)..."; \
	scripts/fetch-observe || exit 1; \
	$(VM) --headless $(IMAGE) eval --save "$(LOAD_OBSERVE_EXPR)" || exit 1; \
	$(VM) --headless $(IMAGE) eval "$(OBSERVE_PROBE)" | grep -q true \
		|| { echo "FAIL: punt-observe-pharo still absent from $(IMAGE) after load"; exit 1; }; \
	echo "  ok punt-observe-pharo loaded and image saved"

gate-lint: ensure-image
	@$(MAKE) --no-print-directory lint

gate-check: ensure-image
	@$(MAKE) --no-print-directory check

gate-test-fast: ensure-image
	@$(MAKE) --no-print-directory test-fast

# ── Development ────────────────────────────────────────

filein:
	@echo ">> Reloading Tonel packages..."
	@$(CURL) -d "$(LOAD_PACKAGES_EXPR)"
	@echo ""
	@$(MAKE) sync-ref

eval:
	@if [ -t 0 ]; then echo "Type Smalltalk, Ctrl-D to send:"; fi
	@$(CURL) -d @- || echo "Error: is the server running? (make start)"

# Installed-path observability smoke: fresh Pharo 12 image from this
# checkout, isolated HOME, reads the real ~/.punt-labs/anthropic-sdk-pharo
# log and telemetry files. SMOKE_IMAGE_DIR reuses an image built by
# `make smoke-image SMOKE_IMG_DIR=...`.
smoke:
	@scripts/smoke

# Fresh Pharo 12 image with the pinned PuntObserve dependencies and the SDK
# loaded through BaselineOfClaudeSDK (no Postern, no dev-image state).
SMOKE_IMG_DIR ?= $(CURDIR)/.tmp/smoke-image
smoke-image:
	@rm -rf "$(SMOKE_IMG_DIR)"
	@mkdir -p "$(SMOKE_IMG_DIR)"
	@cd "$(SMOKE_IMG_DIR)" && curl -fsSL https://get.pharo.org/64/$(PHARO_VERSION)+vm | bash >/dev/null
	@scripts/fetch-observe
	@"$(SMOKE_IMG_DIR)/pharo" --headless "$(SMOKE_IMG_DIR)/Pharo.image" eval --save "$(LOAD_OBSERVE_EXPR)"
	@"$(SMOKE_IMG_DIR)/pharo" --headless "$(SMOKE_IMG_DIR)/Pharo.image" eval --save \
		"Metacello new baseline: 'ClaudeSDK'; repository: 'tonel://$(SRC_DIR)'; onConflictUseLoaded; load. 'ClaudeSDK loaded'"

test:
	@echo ">> Running Messaging SDK tests..."
	@RESULT=$$($(CURL) -d \
		"| result | \
		result := ClaudeMessagingTestSuite suite run. \
		'Tests: ', result runCount printString, \
		'  Passed: ', result passedCount printString, \
		'  Failures: ', result failureCount printString, \
		'  Errors: ', result errorCount printString") \
		|| { echo "Error: is the server running? (make start)"; exit 1; }; \
	echo "$${RESULT#\'}" | sed "s/'$$//"; \
	printf '%s\n' "$$RESULT" | grep -Eq "^'?Tests: [0-9]+  Passed: [0-9]+  Failures: 0  Errors: 0'?$$" \
		|| { echo "FAIL: tests failed or returned an invalid summary"; exit 1; }

test-fast:
	@echo ">> Running fast Messaging SDK tests (no slow, no integration)..."
	@RESULT=$$($(CURL) -d \
		"| result | \
		result := ClaudeMessagingTestSuite fastSuite run. \
		'Tests: ', result runCount printString, \
		'  Passed: ', result passedCount printString, \
		'  Failures: ', result failureCount printString, \
		'  Errors: ', result errorCount printString") \
		|| { echo "Error: is the server running? (make start)"; exit 1; }; \
	echo "$${RESULT#\'}" | sed "s/'$$//"; \
	printf '%s\n' "$$RESULT" | grep -Eq "^'?Tests: [0-9]+  Passed: [0-9]+  Failures: 0  Errors: 0'?$$" \
		|| { echo "FAIL: tests failed or returned an invalid summary"; exit 1; }

test-gates:
	@echo ">> Checking test target exit codes (no image needed)..."
	@scripts/test-make-gates.sh

test-handoff-snapshot:
	@bash scripts/test-handoff-snapshot.sh "$(HANDOFF_RUNTIME_ARCHIVE)"

test-full:
	@echo ">> Running all Messaging SDK tests (including integration)..."
	@RESULT=$$($(CURL) -d \
		"| result | \
		result := ClaudeMessagingTestSuite runFullWithErrorLogging. \
		'Tests: ', result runCount printString, \
		'  Passed: ', result passedCount printString, \
		'  Failures: ', result failureCount printString, \
		'  Errors: ', result errorCount printString, \
		(result errorCount > 0 \
			ifTrue: [ String cr, 'Error traces: .tmp/test-errors.log (', result errorReports size printString, ' block(s))' ] \
			ifFalse: [ '' ])") \
		&& echo "$${RESULT#\'}" | sed "s/'$$//" \
		|| echo "Error: is the server running? (make start)"

status:
	@echo ">> Checking eval server on port $(PORT)..."
	@RESULT=$$($(CURL) -d \
		"| classes | \
		classes := Smalltalk globals allClasses select: [ :c | \
			(c package name beginsWith: 'Claude-Messaging-') or: [ \
				c package name beginsWith: 'PharoKeyring' ] ]. \
		'alive -- ', classes size printString, ' SDK classes loaded'" 2>/dev/null) \
		&& echo "$${RESULT#\'}" | sed "s/'$$//" \
		|| echo "Not responding on port $(PORT)."

lint:
	@echo ">> Linting SDK classes..."
	@RESULT=$$($(CURL) -d \
		"| classes results | \
		classes := Smalltalk globals allClasses select: [ :c | \
			(c package name beginsWith: 'Claude-Messaging-') or: [ \
				c package name beginsWith: 'PharoKeyring' ] ]. \
		results := OrderedCollection new. \
		classes do: [ :cls | \
			| findings | \
			findings := OrderedCollection new. \
			{ cls. cls class } do: [ :side | \
				[ (ReCriticEngine critiquesOf: side) do: [ :c | \
					findings add: (side name, ': ', c rule name) ]. \
				  side methods do: [ :m | \
					m critiques do: [ :c | \
						findings add: (m methodClass name, ' >> #', m selector, ': ', c rule name) ] ] ] \
					on: Error do: [ :e | findings add: (side name, ': ERROR ', e messageText) ] ]. \
			findings ifEmpty: [ results add: cls name, ': clean' ] \
				ifNotEmpty: [ results addAll: findings ] ]. \
		results ifEmpty: [ 'No SDK classes found' ] \
			ifNotEmpty: [ String cr join: results ]"); \
	if [ -z "$$RESULT" ]; then \
		echo "Error: is the server running? (make start)"; \
		exit 1; \
	fi; \
	LINT_OUTPUT="$${RESULT#\'}"; \
	LINT_OUTPUT="$$(echo "$$LINT_OUTPUT" | sed "s/'$$//")"; \
	echo "$$LINT_OUTPUT"; \
	DIRTY=$$(echo "$$LINT_OUTPUT" | grep -v ': clean$$' | grep -v '^$$' || true); \
	if [ -n "$$DIRTY" ]; then echo "  FAIL lint findings present (see above)"; exit 1; fi; \
	echo "  ok lint clean"

# Mirrors the `docs` CI job (.github/workflows/docs.yml): markdownlint-cli2
# over **/*.md. The root .markdownlint-cli2.jsonc supplies the ignore set
# (.claude/, .tmp/, resume-*.md, docs/resumes/) automatically.
# Runs locally so contributors catch findings before the CI gate does.
lint-md:
	@echo ">> Linting markdown (**/*.md)..."
	@npx markdownlint-cli2 "**/*.md"
	@echo "  ok markdown lint clean"

drift:
	@echo ">> Checking image-vs-disk method drift..."
	@RESULT=$$($(CURL) -d \
		"| dir pkgNames diskSels imageSels results sdkFilter | \
		dir := '$(SRC_DIR)' asFileReference. \
		pkgNames := ((dir children select: [ :d | d isDirectory and: [ (d / 'package.st') exists ] ]) collect: [ :d | d basename ]) \
			select: [ :n | (n beginsWith: 'Claude-Messaging-') or: [ n beginsWith: 'PharoKeyring' ] ]. \
		sdkFilter := [ :cls | (cls package name beginsWith: 'Claude-Messaging-') or: [ cls package name beginsWith: 'PharoKeyring' ] ]. \
		diskSels := Dictionary new. \
		results := OrderedCollection new. \
		pkgNames do: [ :pkg | \
			[ | reader version snapshot | \
			reader := TonelReader on: dir fileName: pkg. \
			version := reader version. \
			snapshot := version snapshot. \
			(snapshot definitions select: [ :d | d isMethodDefinition ]) do: [ :d | \
				| key sideKey entry | \
				key := d className. \
				sideKey := d classIsMeta ifTrue: [ #meta ] ifFalse: [ #inst ]. \
				entry := diskSels at: key ifAbsentPut: [ Dictionary new ]. \
				(entry at: sideKey ifAbsentPut: [ Set new ]) add: d selector ] ] \
			on: Error do: [ :e | results add: (pkg, ': ERROR ', e messageText) ] ]. \
		imageSels := Dictionary new. \
		(Smalltalk globals allClasses select: sdkFilter) do: [ :cls | \
			| entry | \
			entry := imageSels at: cls name ifAbsentPut: [ Dictionary new ]. \
			entry at: #inst put: cls methodDict keys asSet. \
			entry at: #meta put: cls class methodDict keys asSet ]. \
		(diskSels keys asSet union: imageSels keys) sorted do: [ :clsName | \
			| dEntry iEntry | \
			dEntry := diskSels at: clsName ifAbsent: [ Dictionary new ]. \
			iEntry := imageSels at: clsName ifAbsent: [ Dictionary new ]. \
			iEntry notEmpty \
				ifTrue: [ \
					{ #inst. #meta } do: [ :side | \
						| dSet iSet imageOnly diskOnly sideName | \
						dSet := dEntry at: side ifAbsent: [ Set new ]. \
						iSet := iEntry at: side ifAbsent: [ Set new ]. \
						sideName := side = #meta ifTrue: [ clsName, ' class' ] ifFalse: [ clsName ]. \
						imageOnly := iSet difference: dSet. \
						diskOnly := dSet difference: iSet. \
						(imageOnly isEmpty and: [ diskOnly isEmpty ]) \
							ifTrue: [ results add: sideName, ': clean' ] \
							ifFalse: [ results add: sideName, ': +', imageOnly size printString, '/-', diskOnly size printString, ' drift' ] ] ] \
				ifFalse: [ \
					| cls | \
					cls := Smalltalk globals at: clsName asSymbol ifAbsent: [ nil ]. \
					cls ifNotNil: [ results add: clsName, ' (ext): present in image, not found as SDK class' ] \
						ifNil: [ results add: clsName, ' (ext): not in image' ] ] ]. \
		String cr join: results") \
		&& echo "$${RESULT#\'}" | sed "s/'$$//" \
		|| echo "Error: is the server running? (make start)"
	@DRIFT=$$($(CURL) -d \
		"| dir pkgNames diskSels imageSels sdkFilter driftCount | \
		dir := '$(SRC_DIR)' asFileReference. \
		pkgNames := ((dir children select: [ :d | d isDirectory and: [ (d / 'package.st') exists ] ]) collect: [ :d | d basename ]) \
			select: [ :n | (n beginsWith: 'Claude-Messaging-') or: [ n beginsWith: 'PharoKeyring' ] ]. \
		sdkFilter := [ :cls | (cls package name beginsWith: 'Claude-Messaging-') or: [ cls package name beginsWith: 'PharoKeyring' ] ]. \
		diskSels := Dictionary new. \
		driftCount := 0. \
		pkgNames do: [ :pkg | \
			[ | reader version snapshot | \
			reader := TonelReader on: dir fileName: pkg. \
			version := reader version. \
			snapshot := version snapshot. \
			(snapshot definitions select: [ :d | d isMethodDefinition ]) do: [ :d | \
				| key sideKey entry | \
				key := d className. \
				sideKey := d classIsMeta ifTrue: [ #meta ] ifFalse: [ #inst ]. \
				entry := diskSels at: key ifAbsentPut: [ Dictionary new ]. \
				(entry at: sideKey ifAbsentPut: [ Set new ]) add: d selector ] ] \
			on: Error do: [:e | ] ]. \
		imageSels := Dictionary new. \
		(Smalltalk globals allClasses select: sdkFilter) do: [ :cls | \
			| entry | \
			entry := imageSels at: cls name ifAbsentPut: [ Dictionary new ]. \
			entry at: #inst put: cls methodDict keys asSet. \
			entry at: #meta put: cls class methodDict keys asSet ]. \
		(diskSels keys asSet union: imageSels keys) do: [ :clsName | \
			| dEntry iEntry | \
			dEntry := diskSels at: clsName ifAbsent: [ Dictionary new ]. \
			iEntry := imageSels at: clsName ifAbsent: [ Dictionary new ]. \
			iEntry notEmpty \
				ifTrue: [ \
					{ #inst. #meta } do: [ :side | \
						| dSet iSet | \
						dSet := dEntry at: side ifAbsent: [ Set new ]. \
						iSet := iEntry at: side ifAbsent: [ Set new ]. \
						((iSet difference: dSet) isEmpty and: [ (dSet difference: iSet) isEmpty ]) \
							ifFalse: [ driftCount := driftCount + 1 ] ] ] ]. \
		driftCount printString"); \
	case "$$DRIFT" in \
		"'0'") echo "  ok No drift detected" ;; \
		*) echo "  FAIL drift detected ($$DRIFT classes)"; exit 1 ;; \
	esac

# Reattach the running image's Iceberg working copy to the current git HEAD.
# CLI-side git ops (branch switch, commit, merge) move HEAD, but the image's
# working copy does NOT auto-follow — it enters a "Detached Working Copy" state,
# so any reference-commit-relative probe (see `check`) measures against a stale
# commit. This is the reconciliation the Iceberg UI's "Sync reference commit"
# button performs: set referenceCommit to HEAD, which reattaches the copy.
# It re-baselines the reference ONLY — genuinely uncommitted in-image method
# edits still show as diffs, so `check` still catches them.
sync-ref:
	@echo ">> Syncing Iceberg reference commit to HEAD..."
	@RESULT=$$($(CURL) -d \
		"| repo | \
		repo := IceRepository registry detect: $(ICEBERG_REPO_MATCH) ifNone: [ nil ]. \
		repo ifNil: [ 'ERROR: no repo registered' ] ifNotNil: [ \
			repo workingCopy referenceCommit: repo head commit. \
			'SYNCED detached=', repo workingCopy isDetached printString ]" \
		2>/dev/null) || RESULT="UNREACHABLE"; \
	case "$$RESULT" in \
		*"SYNCED detached=false"*) echo "  ok Iceberg reference commit synced to HEAD" ;; \
		*"SYNCED detached=true"*) echo "  FAIL still detached after sync: $$RESULT"; exit 1 ;; \
		*ERROR*) echo "  FAIL repo not registered: $$RESULT"; exit 1 ;; \
		UNREACHABLE) echo "  FAIL eval server not responding"; exit 1 ;; \
		*) echo "  FAIL unexpected: $$RESULT"; exit 1 ;; \
	esac

# sync-ref is a prerequisite of check (alongside check-packages and lint), so
# the reference commit is reattached to HEAD before this recipe's workingCopyDiff
# probe runs. This relies on recipes executing only after all prerequisites
# complete — not on prerequisite ordering — so it holds even under parallel make
# (-j). check-packages and lint don't consult the reference commit; only the
# probe below does.
check: check-packages lint sync-ref
	@RESULT=$$($(CURL) -d \
		"| repo diff | \
		repo := IceRepository registry detect: $(ICEBERG_REPO_MATCH) ifNone: [ nil ]. \
		repo ifNil: [ 'ERROR: no repo registered' ] ifNotNil: [ \
			diff := repo workingCopyDiff. \
			diff isEmpty ifTrue: [ 'clean' ] ifFalse: [ 'DIRTY' ] ]" \
		2>/dev/null) || RESULT="UNREACHABLE"; \
	case "$$RESULT" in \
		*clean*) echo "  ok Iceberg working copy clean" ;; \
		*DIRTY*) echo "  FAIL Iceberg has uncommitted image changes"; exit 1 ;; \
		UNREACHABLE) echo "  FAIL eval server not responding"; exit 1 ;; \
		*) echo "  FAIL unexpected: $$RESULT"; exit 1 ;; \
	esac

check-packages:
	@echo ">> Checking package completeness..."
	@RESULT=$$($(CURL) -d \
		"| dir expected loaded missing | \
		dir := '$(SRC_DIR)' asFileReference. \
		expected := ((dir children select: [ :d | d isDirectory and: [ (d / 'package.st') exists ] ]) collect: [ :d | d basename ]) asSet. \
		loaded := ((Smalltalk globals allClasses select: [ :c | \
			(c package name beginsWith: 'Claude-Messaging-') or: [ \
				(c package name beginsWith: 'PharoKeyring') or: [ \
					c package name = 'BaselineOfClaudeSDK' ] ] ]) \
			collect: [ :c | c package name ]) asSet. \
		missing := expected difference: loaded. \
		missing isEmpty \
			ifTrue: [ 'OK:', expected size printString, ' packages on disk, all loaded' ] \
			ifFalse: [ 'MISSING:', (', ' join: missing sorted) ]" \
		2>/dev/null) || RESULT="UNREACHABLE"; \
	case "$$RESULT" in \
		*OK*) echo "  ok $$RESULT" ;; \
		*MISSING*) echo "  FAIL Packages not loaded: $$RESULT"; exit 1 ;; \
		UNREACHABLE) echo "  FAIL eval server not responding"; exit 1 ;; \
		*) echo "  FAIL unexpected: $$RESULT"; exit 1 ;; \
	esac

# check-baseline proves a COLD `Metacello baseline: 'ClaudeSDK'` load
# resolves in a FRESH image where the SDK is NOT already present. This is
# the guard that would have caught the class-side <baseline> pragma
# regression (commit 5846b46): `make setup`/`make filein` load packages via
# TonelReader directly and never exercise the Metacello baseline, so a broken
# baseline (e.g. `baseline:`/`projectClass` defined class-side instead of
# instance-side) passes every other gate. Only a cold Metacello load —
# which resolves the <baseline> pragma via a fresh BaselineOfClaudeSDK
# instance — exercises that path.
#
# Self-contained: downloads its OWN throwaway stock image into
# .tmp/baseline-check (NEVER the SDK-loaded pharo/Pharo.image) and reuses the
# VM downloaded by `$(VM)`. Order-independent — does not care whether `setup`
# has already mutated pharo/Pharo.image. Fails loudly on "No #baseline pragma
# found" or any load error.
BASELINE_IMG_DIR := $(CURDIR)/.tmp/baseline-check
BASELINE_IMG := $(BASELINE_IMG_DIR)/Pharo.image

check-baseline: $(VM)
	@echo ">> Cold Metacello baseline load in a throwaway fresh image..."
	@rm -rf $(BASELINE_IMG_DIR)
	@mkdir -p $(BASELINE_IMG_DIR)
	@cd $(BASELINE_IMG_DIR) && curl -fsSL https://files.pharo.org/get-files/$(PHARO_VERSION)/pharoImage-x86_64.zip -o image.zip \
		&& unzip -oq image.zip \
		&& mv Pharo*.image Pharo.image \
		&& mv Pharo*.changes Pharo.changes \
		&& rm -f image.zip
	@scripts/fetch-observe
	@$(VM) --headless $(BASELINE_IMG) eval --save "$(LOAD_OBSERVE_EXPR)"
	@$(VM) --headless $(BASELINE_IMG) eval \
		"(Smalltalk globals includesKey: #ClaudeClient) \
			ifTrue: [ Stdio stdout nextPutAll: 'BASELINE-CHECK FAIL: ClaudeClient present before load (not a cold image)'; lf; flush. Smalltalk exitFailure ]. \
		[ Metacello new baseline: 'ClaudeSDK'; repository: 'tonel://$(SRC_DIR)'; onConflictUseLoaded; load ] \
			on: Error \
			do: [ :e | Stdio stdout nextPutAll: 'BASELINE-CHECK FAIL: ', e messageText; lf; flush. Smalltalk exitFailure ]. \
		(Smalltalk globals includesKey: #ClaudeClient) \
			ifTrue: [ Stdio stdout nextPutAll: 'BASELINE-CHECK OK'; lf; flush. Smalltalk exitSuccess ] \
			ifFalse: [ Stdio stdout nextPutAll: 'BASELINE-CHECK FAIL: ClaudeClient absent after load'; lf; flush. Smalltalk exitFailure ]" \
		2>&1 | tee $(BASELINE_IMG_DIR)/baseline-check.log
	@# Verdict is read from the log sentinels, not $$? — `| tee` masks the VM
	@# exit code under make's default /bin/sh (dash has no PIPESTATUS). A caught
	@# pragma error prints "BASELINE-CHECK FAIL: No #baseline pragma found", so
	@# the pragma-specific check below fires first with the actionable message.
	@if grep -q 'No #baseline pragma found' $(BASELINE_IMG_DIR)/baseline-check.log; then \
		echo "  FAIL <baseline> pragma not resolved — baseline:/projectClass must be instance-side"; exit 1; fi
	@if grep -q 'BASELINE-CHECK FAIL' $(BASELINE_IMG_DIR)/baseline-check.log; then \
		echo "  FAIL cold baseline load reported failure (see above)"; exit 1; fi
	@if ! grep -q 'BASELINE-CHECK OK' $(BASELINE_IMG_DIR)/baseline-check.log; then \
		echo "  FAIL no success sentinel — cold load crashed or did not complete"; exit 1; fi
	@echo "  ok Cold baseline load resolved the <baseline> pragma and loaded all packages"

transcript:
	@$(CURL) -d "Transcript contents" || echo "Error: is the server running? (make start)"

spec:
	@echo ">> Building all spec PDFs (two-pass): claude-sdk-specification, claude-sdk-specification-pharo-notes, bootstrapping-pharo..."
	cd docs/specifications && pdflatex -interaction=nonstopmode claude-sdk-specification.tex
	cd docs/specifications && pdflatex -interaction=nonstopmode claude-sdk-specification.tex
	cd docs/specifications && pdflatex -interaction=nonstopmode claude-sdk-specification-pharo-notes.tex
	cd docs/specifications && pdflatex -interaction=nonstopmode claude-sdk-specification-pharo-notes.tex
	cd docs/specifications && pdflatex -interaction=nonstopmode bootstrapping-pharo.tex
	cd docs/specifications && pdflatex -interaction=nonstopmode bootstrapping-pharo.tex
	@echo "  ok PDFs built: claude-sdk-specification.pdf, claude-sdk-specification-pharo-notes.pdf, bootstrapping-pharo.pdf"

# ── Clean ──────────────────────────────────────────────

clean-image:
	rm -f $(IMAGE) $(CHANGES) $(CURDIR)/.pharo-*.pid $(CURDIR)/.pharo-*.log
	rm -f $(IMAGE_DIR)/PharoDebug.log
	@echo "  ok Image removed"

clean:
	$(MAKE) stop 2>/dev/null || true
	rm -rf $(IMAGE_DIR) $(CURDIR)/.pharo-*.pid $(CURDIR)/.pharo-*.log
	rm -f PharoDebug.log
	@echo "  ok Clean"
