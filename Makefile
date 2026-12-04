# ============================================================
#  fnwebdesk —— 常用开发命令
#  在 Linux / macOS / Git Bash 下都能跑；Windows 需要 bash + node + python
# ============================================================
SHELL := /bin/bash
ROOT  := $(shell pwd)

.PHONY: help build test test-deploy test-server lint icons clean

help:            ## 列出所有命令
	@awk 'BEGIN {FS = ":.*##"; print "用法: make <目标>\n"} \
	     /^[a-zA-Z_-]+:.*##/ {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

build:           ## 打包 dist/fnwebdesk.fpk（含全部自测）
	bash tools/build.sh

test: lint test-server test-deploy  ## 跑全部检查与测试

lint:            ## 语法检查（bash / node / JSON / manifest）
	@for f in deploy/*.sh tools/*.sh fpk/cmd/*; do bash -n "$$f" || exit 1; done
	@echo "bash 语法 OK"
	@node --check fpk/app/server/server.js && echo "server.js 语法 OK"
	@python3 -c "import json;[json.load(open(p,encoding='utf-8')) for p in ['fpk/config/privilege','fpk/config/resource','fpk/app/ui/config','fpk/wizard/install','fpk/wizard/config','fpk/wizard/uninstall']];print('JSON OK')"
	@command -v shellcheck >/dev/null 2>&1 && shellcheck -S error deploy/*.sh tools/*.sh || true

test-deploy:     ## 部署脚本的沙箱测试（不需要 NAS）
	@bash tools/test-deploy.sh | tail -n 4

test-server:     ## 反向代理的功能测试（不需要 NAS）
	@node tools/test-server.js | tail -n 4

icons:           ## 重新生成图标（需要 Pillow）
	python3 tools/make_icons.py

clean:           ## 清理产物与临时目录
	rm -rf dist .sandbox .pkg .cache .sim .selftest .verify
