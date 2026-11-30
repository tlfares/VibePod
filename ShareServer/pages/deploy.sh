#!/bin/sh
# Builds the Pages output (the icons and the Worker as _worker.js) and deploys it.
set -e
cd "$(dirname "$0")"
rm -rf dist
cp -R ../public dist
cp ../src/worker.js dist/_worker.js
wrangler pages deploy --project-name vibepod --branch main --commit-dirty=true "$@"
