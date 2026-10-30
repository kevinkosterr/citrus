.PHONY: build app run clean
build:
	swift build
app:
	scripts/bundle.sh release
run: app
	open build/Citrus.app
clean:
	rm -rf .build build
