PYTHON ?= python3
.PHONY: test test-gui

test:
	$(PYTHON) -B tests/run.py

test-gui:
	$(PYTHON) -B tests/run.py --gui
