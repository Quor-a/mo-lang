cat < r1.sh | head -2
wc -l < r1.sh
more </dev/null
echo "more-rc=$?"
sort < r2.sh | head -1
