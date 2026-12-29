EMACS ?= emacs

# Set OVERLOOK_INSTALL_DEPS=1 to install the dependencies into .elpa/ first;
# otherwise list their directories in OVERLOOK_LOAD_PATH.
DEPS = $(if $(OVERLOOK_INSTALL_DEPS),-l test/deps.el)

.PHONY: test test-service lint
test:
	$(EMACS) -Q --batch $(DEPS) -l test/run.el

# With the real daemon and agent-shell.
test-service:
	test/service/run.sh

lint:
	$(EMACS) -Q --batch $(DEPS) -l test/lint.el
