#!/bin/bash

# Build hugo
hugo

if [ $? -ne 0 ]; then
  echo "Hugo build failed!"
  exit 1
fi

# Search index for the /search/ page: Pagefind indexes the built HTML in public/
# (only post bodies, marked data-pagefind-body in single.html). Pagefind does not
# clear its output folder, so remove the old index first or stale files pile up.
rm -rf public/pagefind
npx -y pagefind@1.6.0 --site public

if [ $? -ne 0 ]; then
  echo "Pagefind indexing failed!"
  exit 1
fi

rm -rf docs/*

cp -r public/* docs/

echo "Successfully completed."


# cd themes/aafu
# hugo new blog/blog-post-name.md

