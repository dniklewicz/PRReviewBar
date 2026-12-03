#!/bin/bash
# Updates the README screenshots in docs/: the app draws its panel with made-up data
# (Sources/PRReviewBar/Demo.swift), once per tab, in the system's appearance.
set -euo pipefail
cd "$(dirname "$0")/.."
./build.sh >/dev/null
mkdir -p docs

for shot in toReview:review-queue mine:my-prs runner:runners; do
    tab=${shot%%:*}
    file="docs/${shot#*:}.png"
    open -n -W --env "PRREVIEWBAR_DEMO=$tab" --env "PRREVIEWBAR_SNAPSHOT=$PWD/$file" build/PRReviewBar.app
    echo "Wrote $file"
done
