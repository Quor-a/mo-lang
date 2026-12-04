f() { echo "f:$#:$1:$2"; return 3; }
f echo a b
echo "rc=$?"
g()
{
  echo "g-body"
  return 0
}
g
echo "g=$?"
