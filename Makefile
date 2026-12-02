.PHONY: test lint

test: lint
	python3 -m unittest discover -s tests -v
	bash tests/deploy_test.sh

lint:
	python3 -m compileall -q app tests
	shellcheck scripts/*.sh tests/*.sh
